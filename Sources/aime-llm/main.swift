import AimeLocalLLM
import AimePinyin
import Foundation
import Qwen3ASR

// 本地拼音 LLM 评测 CLI（形态 A）：解码逻辑在 AimeLocalLLM（与 daemon 共用），
// 这里只做评测协议与延迟统计。
//
// 用法:
//   swift run -c release aime-llm --suite testdata/pinyin_testset_large.tsv \
//     [--model <目录>] [--tokens <cjk_tokens.json>] [--beam 32] [--prior 0.0] \
//     [--fuzzy-penalty 3.0] [--rare-penalty 3.0] [--neutral-max 4] [--limit N] \
//     [--topk 3] [--out <tsv>] [--probe]
//
// 模型/词元表缺省走 PinyinLocalDecoder 的默认路径（App Support → HF 缓存 / bundle）。
// testdata/cjk_tokens.json 由 tokenizer 一次性导出，换模型需重导。
// 评测集角色（holdout 纪律，2026-07-20）：
//   pinyin_testset_large.tsv (560) 调参集 | pinyin_holdout.tsv (238) 开发集（已用于选参）
//   pinyin_holdout_fuzzy.tsv (238) 模糊噪声集（holdout 同句注入六组模糊替换，测容错）
//   pinyin_blind.tsv (147) 盲测集——只做最终验收，不得用于任何调参
//   pinyin_context.tsv (36) 上下文消歧集（三列：拼音\t期望\t上下文；--ignore-context 做对照）
//   pinyin_short_dev.tsv (50) 常用短词调参集（无上下文裸解，调 --neutral-max 用）
//   pinyin_short_holdout.tsv (45) 常用短词验收集——不得用于调参
// 当前默认 = Qwen3-1.7B-4bit（2026-07-21 由 0.6B 升级，--model-size small 走 0.6B 对照）+ beam32：
// 调参 92.7% | 开发 90.8% | 模糊 85.7% | 盲测 87.8% | 上下文 91.7% / p50 ~520-650ms、p90 ~680-800ms
// （跨格子择优用整句 sum 而非逐字 avg，根治常用整音节被拆成人名/错词，如 xuanzhong→徐安忠）
// 上下文注入（2026-07-20）：消歧集 44.4% → 91.7%，无上下文路径零漂移，开销 ~6ms
// 提前退出 bug 修复（2026-07-26）：旧代码按"完成路径条数 >= beam"截断搜索，多字词元让路径
//   推进不齐，跑得快的那批先攒满就把分更高、只差一步的路径连同整个 beam 掐死
//   （nilaigaixia 前 25 名清一色「历来」，正解「你来改下」根本没机会完成）。换成可证安全的
//   上界截断后（beam 仍 16）：调参 84.1→92.0 | 开发 68.1→86.6 | 模糊 67.6→82.4 |
//   盲测 66.0→87.1 | 上下文 72.2→91.7，零回归，p50 +50~80ms、p90 几乎持平。
// beam 16→32（同日重扫，截断修复让超参基线全变）：调参 92.0→92.7 | 开发 86.6→90.8 |
//   模糊 82.4→85.7 | 盲测 87.1→87.8，p50 几乎不变、p90 +50~90ms。48/64 只到 91.2%（开发集）
//   却把 p50 推到 925ms、p90 1187ms，故 32 是拐点。剪枝口径换常数未来代价 λ 也试过：
//   beam16 下 86.6→87.8(λ=−6)，beam32 下与每字均分逐字相同，收益被 beam 宽度吸收，不采纳。
// top-K（2026-07-25，--topk 统计正确答案落在前 K 条）：候选来自同一次 beam，无额外延迟。
//   调参 92.7 → 98.2(K2) | 开发 90.8 → 95.8 | 模糊 85.7 → 92.4 | 盲测 87.8 → 92.5
// 第 2 条稳拿 +4.7~6.7pp，第 3 条起边际趋零——故候选栏只多展示 1 条
// （IME 侧 convertPinyinTopK(limit: 2) 填进 PinyinConversion.alternative）。
// 罕见读音惩罚（2026-07-27，--rare-penalty，默认 3）：无(mó)/说(shuì) 这类基本敲不出的
// 读音与正常读音同分竞技，靠 LLM 字面概率翻盘（moxing→无形 压过 模型）。判据=该读音下
// 单字权重<10 且 相对最常读音份额<1%（双条件豁免 了(liao)/觉(jiao)/寞 等词内常用次读音）。
// A/B（0 vs 3）：调参 92.7→92.9 | 开发 90.8= | 模糊 85.7→86.1 | 短词 holdout 97.8→100 |
// 上下文 91.7→94.4 | 盲测 87.8=（top-3 93.2→93.9），逐句 diff 七套集零"对→错"。

var modelDir: String?
var tokensPath: String?
var suitePath: String?
var beamWidth = 32
var priorW = 0.0
var fuzzyPenalty = 3.0
var rarePenalty = 3.0
var boundaryWeight = 0.5
var limit: Int?
var outPath: String?
var probeMode = false
var modelSize = "large"  // large=1.7B(.large config，线上默认) | small=0.6B(.small config，对照用)
var convertRaw: String?  // 单句模式（可配 --context），手工验证用
var contextText: String?
var ignoreContext = false  // 三列 suite 忽略上下文列（对照组）
var neutralMax: Int?  // 中性前缀「嗯」的音节数上限（0=关，缺省用解码器默认）
// 候选栏能展示多条，top-1 之外还统计"正确答案是否落在前 K 条"——这才是用户
// 按数字选词的体感上限。K 条来自同一次 beam，不额外解码，故延迟口径不变。
var topK = 3

var args = Array(CommandLine.arguments.dropFirst())
while !args.isEmpty {
    let arg = args.removeFirst()
    switch arg {
    case "--model": modelDir = args.removeFirst()
    case "--tokens": tokensPath = args.removeFirst()
    case "--suite": suitePath = args.removeFirst()
    case "--beam": beamWidth = Int(args.removeFirst()) ?? 32
    case "--prior": priorW = Double(args.removeFirst()) ?? 0.2
    case "--fuzzy-penalty": fuzzyPenalty = Double(args.removeFirst()) ?? 2.0
    case "--rare-penalty": rarePenalty = Double(args.removeFirst()) ?? 3.0
    case "--boundary-weight": boundaryWeight = Double(args.removeFirst()) ?? 0.0
    case "--limit": limit = Int(args.removeFirst())
    case "--out": outPath = args.removeFirst()
    case "--probe": probeMode = true
    case "--model-size": modelSize = args.removeFirst()
    case "--convert": convertRaw = args.removeFirst()
    case "--context": contextText = args.removeFirst()
    case "--ignore-context": ignoreContext = true
    case "--neutral-max": neutralMax = Int(args.removeFirst())
    case "--topk": topK = max(1, Int(args.removeFirst()) ?? 3)
    default:
        FileHandle.standardError.write(Data("未知参数: \(arg)\n".utf8))
        exit(2)
    }
}

let engine = PinyinEngine()
guard let lexicon = engine.lexicon else {
    FileHandle.standardError.write(Data("词库未安装（aime-pinyin --build-lexicon）\n".utf8))
    exit(1)
}
guard let resolvedModelDir = modelDir.map(URL.init(fileURLWithPath:)) ?? PinyinLocalDecoder.defaultModelDir() else {
    FileHandle.standardError.write(Data("找不到模型目录（--model 或 HF 缓存/App Support）\n".utf8))
    exit(1)
}
let repoTokens = URL(fileURLWithPath: "testdata/cjk_tokens.json")
let resolvedTokens = tokensPath.map(URL.init(fileURLWithPath:))
    ?? PinyinLocalDecoder.defaultTokenTableURL()
    ?? (FileManager.default.fileExists(atPath: repoTokens.path) ? repoTokens : nil)
guard let resolvedTokens else {
    FileHandle.standardError.write(Data("找不到词元表（--tokens / App Support / testdata）\n".utf8))
    exit(1)
}

let began = Date()
let textConfig: TextDecoderConfig = modelSize == "large" ? .large : .small
let decoder = try PinyinLocalDecoder(
    modelDir: resolvedModelDir, tokenTableURL: resolvedTokens, lexicon: lexicon,
    textConfig: textConfig)
decoder.beamWidth = beamWidth
decoder.priorWeight = priorW
decoder.fuzzyPenalty = fuzzyPenalty
decoder.rareReadingPenalty = rarePenalty
decoder.boundaryWeight = boundaryWeight
if let neutralMax { decoder.neutralPrefixMaxSyllables = neutralMax }
FileHandle.standardError.write(Data("模型加载 \(String(format: "%.1f", Date().timeIntervalSince(began)))s（\(resolvedModelDir.path)）\n".utf8))

if probeMode {
    decoder.runDiagnosticProbes()
    exit(0)
}

let fuzzyRuleIDs = SharedConfig.loadLLMConfig(includeAPIKey: false).enabledFuzzyRuleIDs

if let convertRaw {
    decoder.warmup()
    let start = Date()
    let results = decoder.convertTopK(
        raw: convertRaw, fuzzyRuleIDs: fuzzyRuleIDs, context: contextText, limit: topK)
    let ms = Date().timeIntervalSince(start) * 1000
    print("\(results.first?.sentence ?? "<无合法路径>")  (\(String(format: "%.0f", ms))ms\(contextText.map { "，上下文「\($0)」" } ?? "，无上下文"))")
    for (rank, result) in results.dropFirst().enumerated() {
        print("  \(rank + 2). \(result.sentence)  avg=\(String(format: "%.3f", result.avgScore))")
    }
    exit(0)
}

guard let suitePath else {
    print("usage: aime-llm --suite <tsv> | --convert <raw> [--context <text>] | --probe")
    exit(2)
}

func normalize(_ s: String) -> String {
    s.replacingOccurrences(of: " ", with: "")
        .trimmingCharacters(in: CharacterSet(charactersIn: "。，！？.,!?"))
}

// 两列 = 拼音\t期望；三列 = 拼音\t期望\t上下文（上下文条件评测，如 pinyin_context.tsv）
let tsv = try String(contentsOf: URL(fileURLWithPath: suitePath), encoding: .utf8)
var cases: [(pinyin: String, expected: String, context: String?)] = []
for line in tsv.split(separator: "\n") {
    let parts = line.split(separator: "\t", maxSplits: 2)
    guard parts.count >= 2 else { continue }
    let context = parts.count == 3 && !ignoreContext ? String(parts[2]) : nil
    cases.append((String(parts[0]), String(parts[1]), context))
}
if let limit { cases = Array(cases.prefix(limit)) }

decoder.warmup()  // Metal JIT 不计入延迟

var hit = 0
var hitTopK = 0
// 正确答案落在前 K 条的第几位（1 起；用于判断"多展示几条"值不值）
var rankHistogram = [Int: Int]()
var fallback = 0
var latencies: [Double] = []
var outLines: [String] = []
// 置顶仲裁评测：无上下文 且 音节数 ≤ maxN 的短输入，LLM 结果不在句引擎
// beam 前 2 名则回退 Viterbi 首选（全集数据表明不加长度条件会错杀 LLM 的
// 整句收益：84.1%→63.6%；短词集上前 2 名门禁零成本）。按 maxN 分别统计选参。
let arbitrateNs = [2, 3, 4]
var hitViterbi = 0
var hitArbitrated = [Int: Int](uniqueKeysWithValues: arbitrateNs.map { ($0, 0) })
var demoted = [Int: Int](uniqueKeysWithValues: arbitrateNs.map { ($0, 0) })
var demotedGain = [Int: Int](uniqueKeysWithValues: arbitrateNs.map { ($0, 0) })  // 降级救对
var demotedLoss = [Int: Int](uniqueKeysWithValues: arbitrateNs.map { ($0, 0) })  // 降级错杀
for (index, testCase) in cases.enumerated() {
    let start = Date()
    let results = decoder.convertTopK(
        raw: testCase.pinyin, fuzzyRuleIDs: fuzzyRuleIDs, context: testCase.context, limit: topK)
    latencies.append(Date().timeIntervalSince(start))
    var bestText = results.first?.sentence
    let analysis = engine.analyze(
        testCase.pinyin, fuzzyRuleIDs: fuzzyRuleIDs, context: testCase.context ?? "")
    if bestText == nil {
        fallback += 1
        bestText = analysis.localSentence
    }
    let expected = normalize(testCase.expected)
    let llmRight = bestText.map { normalize($0) == expected } ?? false
    if llmRight { hit += 1 }
    // 死路兜底时 results 为空，top-K 口径按 Viterbi 兜底结果算（与 top-1 一致）
    if let rank = results.firstIndex(where: { normalize($0.sentence) == expected }) {
        hitTopK += 1
        rankHistogram[rank + 1, default: 0] += 1
    } else if results.isEmpty, llmRight {
        hitTopK += 1
        rankHistogram[1, default: 0] += 1
    }
    let viterbiRight = analysis.localSentence.map { normalize($0) == expected } ?? false
    if viterbiRight { hitViterbi += 1 }
    let syllableCount = analysis.segments.reduce(0) { sum, segment in
        if case .pinyin(let syllables) = segment.kind { return sum + syllables.count }
        return sum
    }
    let top2 = Set(analysis.localNBest.prefix(2).map(normalize))
    for maxN in arbitrateNs {
        let shortNoContext = testCase.context == nil && syllableCount <= maxN
        let gated = shortNoContext && !top2.isEmpty
            && !(bestText.map { top2.contains(normalize($0)) } ?? true)
        if gated {
            demoted[maxN]! += 1
            if viterbiRight { hitArbitrated[maxN]! += 1 }
            if viterbiRight, !llmRight { demotedGain[maxN]! += 1 }
            if llmRight, !viterbiRight { demotedLoss[maxN]! += 1 }
        } else {
            if llmRight { hitArbitrated[maxN]! += 1 }
        }
    }
    outLines.append("\(testCase.pinyin)\t\(testCase.expected)\t\(bestText ?? "-")")
    if (index + 1) % 100 == 0 {
        FileHandle.standardError.write(Data("# \(index + 1)/\(cases.count) 当前句准 \(String(format: "%.1f%%", Double(hit) / Double(index + 1) * 100))\n".utf8))
    }
}

if let outPath {
    try outLines.joined(separator: "\n").write(toFile: outPath, atomically: true, encoding: .utf8)
}
latencies.sort()
let total = cases.count
print("Swift 约束beam\(beamWidth) prior=\(priorW) fuzzyPenalty=\(fuzzyPenalty): \(hit)/\(total) = \(String(format: "%.1f%%", Double(hit) / Double(total) * 100))  死路兜底 \(fallback)")
let rankBreakdown = (1 ... topK)
    .map { "\($0):\(rankHistogram[$0] ?? 0)" }
    .joined(separator: " ")
print("top-\(topK) 命中: \(hitTopK)/\(total) = \(String(format: "%.1f%%", Double(hitTopK) / Double(total) * 100))  名次分布 \(rankBreakdown)")
print("Viterbi 对照: \(hitViterbi)/\(total) = \(String(format: "%.1f%%", Double(hitViterbi) / Double(total) * 100))")
for maxN in arbitrateNs {
    print("仲裁 maxN=\(maxN): \(hitArbitrated[maxN]!)/\(total) = \(String(format: "%.1f%%", Double(hitArbitrated[maxN]!) / Double(total) * 100))  降级 \(demoted[maxN]!)（救对 \(demotedGain[maxN]!) 错杀 \(demotedLoss[maxN]!)）")
}
if !latencies.isEmpty {
    print(String(
        format: "延迟: p50=%.0fms p90=%.0fms",
        latencies[total / 2] * 1000,
        latencies[min(total - 1, total * 9 / 10)] * 1000
    ))
}
