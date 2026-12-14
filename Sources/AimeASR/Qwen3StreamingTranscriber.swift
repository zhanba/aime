import AudioCommon
import Foundation
import MLX
import Qwen3ASR

/// Qwen3-ASR 增量流式解码器（8 秒 AudioEncoder 块缓存 + Decoder Prefix Rollback）。
///
/// 原理：
/// 1. `Qwen3AudioEncoder` 采用 8 秒块对角窗口注意力（100 帧/chunk × 8 chunk = 800 mel 帧 → 104 audio tokens），
///    已满 8 秒的音频块在后续新增音频时编码结果独立不变，缓存后每次只编码最后一个未满 8 秒的尾巴；
/// 2. Decoder 侧遵循 Qwen3-ASR 官方流式协议（Prefix Rollback）：前 `unfixedChunks` 轮整段从头解码让语种与句首稳定，
///    之后每轮将上轮已生成 token 回退末尾 `rollbackTokens` 个，作为 `<|asr_text|>` 后的已知前缀并行 prefill，
///    仅自回归续解尾部新增 token，将 20–60 秒长语音的预览与定稿耗时从秒级压到数百毫秒。
///
/// 非线程安全：调用方需在同一串行 actor（如 `Qwen3Inference`）内持有并调用。
public final class Qwen3StreamingTranscriber {
    public struct Config: Sendable {
        /// 前几轮不锁定前缀（让语种和开头的 1–2 秒稳定）
        public var unfixedChunks: Int
        /// 流式预览每轮回退尾部 token 数（给句尾边界留出重改空间）
        public var rollbackTokens: Int
        /// 定稿时回退尾部 token 数（更宽的重解窗口，确保句末标点与收尾准确）
        public var finalRollbackTokens: Int
        /// 短于该时长（秒）的定稿直接全量解码（本身 < 300ms，省去任何前缀误差风险）
        public var minFinalPrefixDurationSeconds: Double
        /// 单轮预览最大新增 token 数（防单轮退化循环）
        public var maxPreviewNewTokens: Int
        /// 定稿最大新增 token 数
        public var maxFinalNewTokens: Int

        public init(
            unfixedChunks: Int = 2,
            rollbackTokens: Int = 5,
            finalRollbackTokens: Int = 8,
            minFinalPrefixDurationSeconds: Double = 6.0,
            maxPreviewNewTokens: Int = 128,
            maxFinalNewTokens: Int = 256
        ) {
            self.unfixedChunks = unfixedChunks
            self.rollbackTokens = rollbackTokens
            self.finalRollbackTokens = finalRollbackTokens
            self.minFinalPrefixDurationSeconds = minFinalPrefixDurationSeconds
            self.maxPreviewNewTokens = maxPreviewNewTokens
            self.maxFinalNewTokens = maxFinalNewTokens
        }

        public static let `default` = Config()
    }

    /// 8 秒音频对应的 mel 帧数（16kHz / 160 hop = 100 帧/秒；与 Qwen3AudioEncoder 8-chunk 窗口对齐）
    static let blockMelFrames = 800
    /// 首部对齐指纹采样数：检测 VAD 修剪起点是否漂移
    private static let leadingFingerprintCount = 64

    private let model: Qwen3ASRModel
    private let tokenizer: Qwen3Tokenizer
    private let config: Config

    /// 已完成的 8 秒音频块编码缓存，每个元素形状 `[104, hiddenDim]`
    private var cachedBlocks: [MLXArray] = []
    /// 上一次缓存时的首部样本指纹（若 VAD 起点变化则清空块缓存防错位）
    private var leadingFingerprint: [Float] = []
    /// 已完成的推理轮次
    private var chunkCount = 0
    /// 上一轮生成的完整文本 token 序列（不含 EOS）
    private var lastTokens: [Int32] = []
    /// 上一轮开始前的状态快照：当外层 sanitize 判为幻觉/空文本时回滚，避免毒化后续前缀
    private var previousChunkCount = 0
    private var previousTokens: [Int32] = []

    /// 诊断统计：最近一轮命中的缓存块数与新增生成 token 数
    public private(set) var lastStepStats = StepStats()

    public struct StepStats: Sendable {
        public var cachedBlocksReused: Int = 0
        public var newBlocksEncoded: Int = 0
        public var prefixTokensReused: Int = 0
        public var generatedTokens: Int = 0
    }

    public init(model: Qwen3ASRModel, tokenizer: Qwen3Tokenizer, config: Config = .default) {
        self.model = model
        self.tokenizer = tokenizer
        self.config = config
    }

    /// 重置全部会话状态（新录音开始时调用）
    public func reset() {
        cachedBlocks = []
        leadingFingerprint = []
        chunkCount = 0
        lastTokens = []
        previousChunkCount = 0
        previousTokens = []
        lastStepStats = StepStats()
    }

    /// 撤销最近一轮的解码前缀提交（外层 sanitize 判为幻觉时调用），保留 8 秒音频块缓存。
    public func rollbackLastStep() {
        chunkCount = previousChunkCount
        lastTokens = previousTokens
    }

    /// 清空解码前缀（定稿复用前缀仍触发幻觉时，清前缀重做全量解码），保留 8 秒音频块缓存。
    public func resetPrefix() {
        chunkCount = 0
        lastTokens = []
        previousChunkCount = 0
        previousTokens = []
    }

    /// 执行一次增量流式转写。
    /// - Parameters:
    ///   - samples: 16kHz 单声道 Float 音频（自本次语音开始累积，可经 VAD 修剪首尾静音）
    ///   - language: 语种提示（如 `"zh"`），`nil` 为自动检测
    ///   - context: system 槽位上下文/热词偏置
    ///   - isFinal: 是否为松手定稿轮
    public func transcribeStep(
        samples: [Float],
        language: String?,
        context: String?,
        isFinal: Bool
    ) throws -> String {
        guard let textDecoder = model.textDecoder else {
            throw AimeError.transcriberNotReady
        }
        guard !samples.isEmpty else { return "" }

        let (audioEmbeds, reusedBlocks, encodedBlocks) = encodeAudioIncremental(samples)
        let durationSeconds = Double(samples.count) / 16000.0
        let prefixTokens = selectPrefixTokens(isFinal: isFinal, durationSeconds: durationSeconds)
        let maxNewTokens = isFinal ? config.maxFinalNewTokens : config.maxPreviewNewTokens

        let newTokens = decodeContinuation(
            audioEmbeds: audioEmbeds,
            textDecoder: textDecoder,
            language: language,
            context: context,
            prefixTokens: prefixTokens,
            maxNewTokens: maxNewTokens,
            enableNgramGuard: true
        )

        previousChunkCount = chunkCount
        previousTokens = lastTokens
        let fullTokens = prefixTokens + newTokens
        lastTokens = fullTokens
        chunkCount += 1
        lastStepStats = StepStats(
            cachedBlocksReused: reusedBlocks,
            newBlocksEncoded: encodedBlocks,
            prefixTokensReused: prefixTokens.count,
            generatedTokens: newTokens.count
        )

        let rawText = tokenizer.decode(tokens: fullTokens.map { Int($0) })
        if let range = rawText.range(of: "<asr_text>") {
            return String(rawText[range.upperBound...]).trimmingCharacters(in: .whitespaces)
        }
        return rawText
    }

    // MARK: - 8 秒块缓存增量音频编码

    private func encodeAudioIncremental(_ samples: [Float]) -> (embeds: MLXArray, reused: Int, newlyEncoded: Int) {
        let fingerprint = Array(samples.prefix(Self.leadingFingerprintCount))
        if fingerprint != leadingFingerprint {
            cachedBlocks = []
            leadingFingerprint = fingerprint
        }

        let mel = model.featureExtractor.process(samples, sampleRate: 16000) // [128, T]
        let totalFrames = mel.dim(1)
        let completedBlocks = totalFrames / Self.blockMelFrames

        if completedBlocks < cachedBlocks.count {
            cachedBlocks = []
        }

        let reused = cachedBlocks.count
        var newlyEncoded = 0
        if completedBlocks > cachedBlocks.count {
            for blockIndex in cachedBlocks.count ..< completedBlocks {
                let start = blockIndex * Self.blockMelFrames
                let end = start + Self.blockMelFrames
                let blockMel = mel[0..., start ..< end].expandedDimensions(axis: 0)
                let blockEmbed = model.audioEncoder(blockMel)
                eval(blockEmbed)
                cachedBlocks.append(blockEmbed)
                newlyEncoded += 1
            }
        }

        var parts = cachedBlocks
        let tailStart = completedBlocks * Self.blockMelFrames
        if tailStart < totalFrames {
            let tailMel = mel[0..., tailStart ..< totalFrames].expandedDimensions(axis: 0)
            let tailEmbed = model.audioEncoder(tailMel)
            parts.append(tailEmbed)
        }

        let combined: MLXArray
        if parts.count == 1 {
            combined = parts[0].expandedDimensions(axis: 0)
        } else {
            combined = concatenated(parts, axis: 0).expandedDimensions(axis: 0)
        }
        return (combined, reused, newlyEncoded)
    }

    // MARK: - Prefix Rollback 选择策略

    private func selectPrefixTokens(isFinal: Bool, durationSeconds: Double) -> [Int32] {
        guard chunkCount >= config.unfixedChunks else { return [] }
        if isFinal {
            guard durationSeconds >= config.minFinalPrefixDurationSeconds,
                  lastTokens.count > config.finalRollbackTokens else {
                return []
            }
            return Array(lastTokens.dropLast(config.finalRollbackTokens))
        }
        guard lastTokens.count > config.rollbackTokens else { return [] }
        return Array(lastTokens.dropLast(config.rollbackTokens))
    }

    // MARK: - 带前缀续解的 Decoder 循环

    private func decodeContinuation(
        audioEmbeds: MLXArray,
        textDecoder: QuantizedTextModel,
        language: String?,
        context: String?,
        prefixTokens: [Int32],
        maxNewTokens: Int,
        enableNgramGuard: Bool
    ) -> [Int32] {
        let imStartId: Int32 = 151644
        let imEndId: Int32 = 151645
        let audioStartId: Int32 = 151669
        let audioEndId: Int32 = 151670
        let audioPadId: Int32 = 151676
        let asrTextId: Int32 = 151704
        let newlineId: Int32 = 198
        let systemId: Int32 = 8948
        let userId: Int32 = 872
        let assistantId: Int32 = 77091

        let numAudioTokens = audioEmbeds.dim(1)
        var inputIds: [Int32] = []
        inputIds.reserveCapacity(numAudioTokens + prefixTokens.count + 48)

        // <|im_start|>system\n{context}<|im_end|>\n
        inputIds.append(contentsOf: [imStartId, systemId, newlineId])
        if let context, !context.isEmpty {
            inputIds.append(contentsOf: tokenizer.encode(context).map { Int32($0) })
        }
        inputIds.append(contentsOf: [imEndId, newlineId])

        // <|im_start|>user\n<|audio_start|><|audio_pad|>*N<|audio_end|><|im_end|>\n
        inputIds.append(contentsOf: [imStartId, userId, newlineId, audioStartId])
        let audioStartIndex = inputIds.count
        inputIds.append(contentsOf: repeatElement(audioPadId, count: numAudioTokens))
        let audioEndIndex = inputIds.count
        inputIds.append(contentsOf: [audioEndId, imEndId, newlineId])

        // <|im_start|>assistant\n[language XX]<|asr_text|>[prefixTokens...]
        inputIds.append(contentsOf: [imStartId, assistantId, newlineId])
        if let language {
            inputIds.append(contentsOf: tokenizer.encode("language \(language)").map { Int32($0) })
        }
        inputIds.append(asrTextId)
        if !prefixTokens.isEmpty {
            inputIds.append(contentsOf: prefixTokens)
        }

        let inputIdsTensor = MLXArray(inputIds).expandedDimensions(axis: 0)
        var inputEmbeds = textDecoder.embedTokens(inputIdsTensor)
        let audioEmbedsTyped = audioEmbeds.asType(inputEmbeds.dtype)
        let beforeAudio = inputEmbeds[0..., 0 ..< audioStartIndex, 0...]
        let afterAudio = inputEmbeds[0..., audioEndIndex..., 0...]
        inputEmbeds = concatenated([beforeAudio, audioEmbedsTyped, afterAudio], axis: 1)

        // 一次并行 prefill（含系统上下文 + 音频特征 + 已知稳定文本前缀）
        let (hiddenStates, initialCache) = textDecoder(inputsEmbeds: inputEmbeds, cache: nil)
        let seqLen = hiddenStates.dim(1)
        let lastHidden = hiddenStates[0..., (seqLen - 1) ..< seqLen, 0...]
        let initialLogits = textDecoder.embedTokens.asLinear(lastHidden)

        // 双缓冲 asyncEval 贪心续解（仅生成尾部新增 token）
        guard maxNewTokens > 0 else { return [] }
        var generated: [Int32] = []
        generated.reserveCapacity(min(maxNewTokens, 64))

        var nextTokenArr = argMax(initialLogits, axis: -1).squeezed().asType(.int32)
        var cache = initialCache
        asyncEval(nextTokenArr, cache)

        let eosToken = Int32(Qwen3ASRTokens.eosTokenId)
        let padToken = Int32(Qwen3ASRTokens.padTokenId)
        // 用于防长音频尾部复读退化（检测连续 3-gram 重复 3 次即早停）
        var history = enableNgramGuard ? prefixTokens : []

        for step in 0 ..< maxNewTokens {
            var nextTokenArrN1: MLXArray?
            var cacheN1: [(MLXArray, MLXArray)]?
            if step + 1 < maxNewTokens {
                let nextEmbed = textDecoder.embedTokens(
                    nextTokenArr.expandedDimensions(axis: 0).expandedDimensions(axis: 0)
                )
                let (hiddenN1, newCacheN1) = textDecoder(inputsEmbeds: nextEmbed, cache: cache)
                let lastHiddenN1 = hiddenN1[0..., (-1)..., .ellipsis]
                let logitsN1 = textDecoder.embedTokens.asLinear(lastHiddenN1)
                let argN1 = argMax(logitsN1, axis: -1).squeezed().asType(.int32)
                asyncEval(argN1, newCacheN1)
                nextTokenArrN1 = argN1
                cacheN1 = newCacheN1
            }

            let nextToken = nextTokenArr.item(Int32.self)
            if nextToken == eosToken || nextToken == padToken {
                break
            }
            generated.append(nextToken)

            if enableNgramGuard {
                history.append(nextToken)
                if Self.hasTrailingRepetitionLoop(history) {
                    // 截掉刚形成的重复段，避免尾部吐出死循环废话
                    let drop = min(generated.count, 3)
                    generated.removeLast(drop)
                    break
                }
            }

            if let arr = nextTokenArrN1, let c = cacheN1 {
                nextTokenArr = arr
                cache = c
            }
        }
        return generated
    }

    /// 检测尾部是否出现长度为 1–4 的连续 3 次以上重复循环
    static func hasTrailingRepetitionLoop(_ tokens: [Int32]) -> Bool {
        let count = tokens.count
        for unit in 1 ... 4 {
            let need = unit * 3
            guard count >= need else { continue }
            let start = count - need
            var repeated = true
            for i in 0 ..< unit {
                let a = tokens[start + i]
                if tokens[start + unit + i] != a || tokens[start + 2 * unit + i] != a {
                    repeated = false
                    break
                }
            }
            if repeated { return true }
        }
        return false
    }
}
