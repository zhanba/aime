import AimePinyin
import Foundation
import MLX
import MLXCommon
import Qwen3ASR

// 本地拼音 LLM（形态 A）：Qwen3-1.7B-4bit 拼音约束 beam 解码的可复用封装。
// daemon（XPC 服务）与 aime-llm（评测 CLI）共用，保证评测数字就是线上行为。
// 模型由 0.6B 升到 1.7B（2026-07-21）：0.6B 把常用口语拆成人名/动补（kan xia→砍下、
// mei dong→梅东），根因是容量不足——1.7B 无上下文即选对；频率 prior 已证伪（净回归，故仍归零）。
// 1.7B 默认超参（prior=0/fuzzyPenalty=3/rareReadingPenalty=3/beam32）：调参 92.9%、
// 开发 90.8%、模糊 86.1%、盲测 87.8%、上下文 94.4%、短词 holdout 100% / p50 ~520-650ms。
// rareReadingPenalty（2026-07-27）：五套集零"对→错"、四套 +1（moxing→无形、shuiguo→说过、
// chaodi→炒的 同根治），代价是 南无/什锦 类词内专用读音在 AI 槽位后置（词库候选仍可出）。
// 这组是 2026-07-26 修掉提前退出 bug（见 decode 里的可证安全截断）+ beam 16→32 之后的数字。
// 修之前是 84.1/68.1/67.6/66.0/72.2——同一二进制开关 A/B，长句集 +8~21pp、零回归。
// 搜索错误比调参重要一个量级：此前所有超参都是在被截断的搜索上调出来的，动任何一个都要重扫。
// beam 重扫（开发集，截断修复后）：16→86.6% | 32→90.8% | 48/64→91.2% 但 p50 553→925ms、
// p90 682→1187ms。32 是拐点：相对 16 几乎不涨 p50（可证安全截断吸收了开销）、p90 +50~90ms。
// prior 是调参集过拟合产物（holdout 上负收益）故归零；fuzzyPenalty 每 +1 约拿 1 分干净换 2 分
// 模糊容错，3.0 是均衡点。非线程安全——调用方负责串行。
// 跨格子择优用整句 sum（2026-07-20 修正，原为逐字 avg，导致 xuanzhong→徐安忠 等常用整音节被
// 3 音人名劫持）：盲测 61.2%→62.6%、调参 81.2%→81.4%，其余集持平、零回归（逐句 diff 无对→错）。
// convertTopK（2026-07-25）：beam 本就攒着完整路径，多取几条不额外解码，top-1 逐句零变化。
// 评测见 aime-llm 头注——第 2 条 +4.7~6.7pp，第 3 条起边际趋零，故线上只多展示 1 条。

/// 设 AIME_LLM_DUMP=1 时把每条格子的候选与 sum/avg 分打到 stderr（切分歧义排障用）。
private let dumpLatticesFlag = ProcessInfo.processInfo.environment["AIME_LLM_DUMP"] != nil
/// 设 AIME_LLM_BEAM=1 时逐步打印存活 beam（排查"正解从没进过 beam"这类剪枝失效）。
private let dumpBeamFlag = ProcessInfo.processInfo.environment["AIME_LLM_BEAM"] != nil

public struct CJKToken: Sendable {
    public let id: Int32
    public let chars: [Character]
}

public final class PinyinLocalDecoder {
    public var beamWidth = 32
    public var priorWeight = 0.0
    public var fuzzyPenalty = 3.0
    /// 罕见读音惩罚（2026-07-27 moxing→无形）：LLM 只看字不看音，「无(mó)」这类
    /// 只在「南无」里出现的读音与正常读音同台竞技，0.06 nat 的分差就够「无形」压过
    /// 「模型」。判据取双条件——该读音下权重 < 10 **且** 相对该字最常读音份额 < 1%
    /// ——单靠份额会误伤词内常用的次读音（了(liao)=51 份额≈0 → 了解、觉(jiao)=18
    /// 份额 1.3% → 睡觉），双条件下 了/觉/寞/和(huo) 全部豁免，只圈住 无(mo)=1、
    /// 万(mo)=8、脉(mo)=1 这类基本不可能被用户敲出的读音。软惩罚不删格子：
    /// 无死路风险，≤0 保持提前退出的上界证明。0 = 关闭。
    /// 双判据漏网的机械配权条目（见 xian=34609）由 init 里 literaryReadings 黑名单补收。
    public var rareReadingPenalty = 3.0
    /// 无上下文时输出接在"句子："后＝句首条件解码，系统性压制非句首词（shihou→事后、
    /// yiding→一顶、yebuzhun→夜不准）。≤ 此音节数且无上下文时注入口语中性前缀「嗯」把
    /// 位置挪到句中（短词 dev 46/50→50/50、短词 holdout 43/45→44/45）；整段注入在整句
    /// holdout 上互有胜负（净 −1/238），故只对短输入启用。阈值 6 过三套整句集零回归、
    /// 调参集还 +1（滴滴油窗火热→弟弟又闯祸了）。0 = 关闭。
    public var neutralPrefixMaxSyllables = 6

    public let model: PinyinTextModel
    let byFirst: [Character: [CJKToken]]
    let promptIds: [Int32]
    let syllableChars: [String: [Character: Double]]
    /// 音节 → 该音节下属于"罕见读音"的字集（判据见 rareReadingPenalty 注释）。
    let rareReadings: [String: Set<Character>]
    let promptCache: [(MLXArray, MLXArray)]
    let promptLogits: MLXArray
    let neutralCache: [(MLXArray, MLXArray)]
    let neutralLogits: MLXArray

    struct TokenTable: Decodable {
        let promptIds: [Int]
        let tokens: [String: String]
    }

    public init(modelDir: URL, tokenTableURL: URL, lexicon: Lexicon,
                textConfig: TextDecoderConfig = .large) throws {
        let table = try JSONDecoder().decode(
            TokenTable.self, from: Data(contentsOf: tokenTableURL))
        var byFirst: [Character: [CJKToken]] = [:]
        for (idString, text) in table.tokens {
            let chars = Array(text)
            guard let first = chars.first, let id = Int32(idString) else { continue }
            byFirst[first, default: []].append(CJKToken(id: id, chars: chars))
        }
        self.byFirst = byFirst
        self.promptIds = table.promptIds.map { Int32($0) }

        // 字表：词库单字条目（纯简体+校对注音+词频）。pypinyin 类全字表会混入
        // 繁体与生僻读音——spike 实证垃圾字挤掉正确字（贪心 15%）
        var rawWeights: [String: [Character: Double]] = [:]
        var charMaxWeight: [Character: Double] = [:]
        for syllable in PinyinTable.syllables {
            for entry in lexicon.exactMatches(key: syllable) where entry.word.count == 1 {
                let char = entry.word.first!
                let weight = max(rawWeights[syllable]?[char] ?? 0, entry.weight)
                rawWeights[syllable, default: [:]][char] = weight
                charMaxWeight[char] = max(charMaxWeight[char] ?? 0, weight)
            }
        }
        var syllableChars: [String: [Character: Double]] = [:]
        var rareReadings: [String: Set<Character>] = [:]
        for (syllable, chars) in rawWeights {
            for (char, weight) in chars {
                syllableChars[syllable, default: [:]][char] = log(weight + 1)
                if weight < 10, (weight + 1) / (charMaxWeight[char]! + 1) < 0.01 {
                    rareReadings[syllable, default: []].insert(char)
                }
            }
        }
        // 双判据的漏网名单（2026-08-03 shixian→是见）：8105 给部分多音字机械配
        // 主读音 1/100 的权重（见 jian=346万 → xian=34609），权重远超 10、份额恰
        // 卡 1% 线外，双判据永远圈不住。但也不能按"份额≈1%"指纹自动圈——同一批
        // 里躺着 给(ji 给予)/觉(jiao 睡觉) 这类词内常用读音，罚了就伤真词。只好
        // 手写：仅收输入场景基本敲不出的文言/专用读音，且必须有实错或明确同类。
        let literaryReadings: [(syllable: String, char: Character)] = [
            ("xian", "见"),  // 图穷匕见
            ("dan", "石"),   // 一石粮（14278，份额 1.6%）
            ("ju", "车"),    // 象棋车（60000，份额 4.5%）
        ]
        for entry in literaryReadings where syllableChars[entry.syllable]?[entry.char] != nil {
            rareReadings[entry.syllable, default: []].insert(entry.char)
        }
        self.syllableChars = syllableChars
        self.rareReadings = rareReadings

        // MLX 默认不设 buffer 缓存上限，释放的中间张量全部滞留缓存池只增不减；
        // 256MB 足够 beam 解码步间复用（与 Qwen3Inference 同口径）。
        Memory.cacheLimit = 256 * 1024 * 1024
        self.model = PinyinTextModel(config: textConfig)
        try PinyinDecoderLoader.load(into: model, from: modelDir)

        // prompt（"句子："）KV 只算一次，所有请求复用
        let promptArray = MLXArray(promptIds).expandedDimensions(axis: 0)
        let (promptHidden, promptCache) = model(inputIds: promptArray)
        self.promptCache = promptCache
        self.promptLogits = model.embedTokens.asLinear(
            promptHidden[0..., promptHidden.dim(1) - 1, 0...])
        eval(self.promptLogits)

        // 中性前缀「嗯」的 KV 同样只算一次（短输入无上下文时用，见 neutralPrefixMaxSyllables）
        let neutralIds = Self.encodeContext("嗯", byFirst: byFirst).map(\.id)
        if neutralIds.isEmpty {
            self.neutralCache = promptCache
            self.neutralLogits = self.promptLogits
        } else {
            let neutralInput = MLXArray(neutralIds).expandedDimensions(axis: 0)
            let (neutralHidden, neutralCache) = model(inputIds: neutralInput, cache: promptCache)
            self.neutralCache = neutralCache
            self.neutralLogits = model.embedTokens.asLinear(
                neutralHidden[0..., neutralHidden.dim(1) - 1, 0...])
            eval(self.neutralLogits)
        }
    }

    /// 首次前向含 Metal JIT（可达秒级），加载后调用一次把它排除在请求路径外。
    public func warmup() {
        _ = convert(raw: "nihao", fuzzyRuleIDs: [], context: "你好")
    }

    // MARK: - 上下文（光标前文）注入

    /// 上下文只取末尾这么多字：更早的内容对下一句的约束弱，还拖长 prefill。
    /// 2026-08-03 由 24 放宽到 48：词元表补进 ASCII 词元后英文原样保留，
    /// 24 字符会被几个英文单词吃满、把真正管用的汉字锚点挤出窗口。
    static let maxContextChars = 48

    /// 无 BPE tokenizer，用词元表贪心最长匹配编码（CJK + ASCII，2026-08-03 起
    /// 英文/数字/空格原样保留——线上 43% 带上下文解码含英文混排，丢英文让模型在
    /// 断章上下文上条件解码，「看下 claude code 的」曾解出「是见」）。表外字符
    /// （全角标点等）跳过。贪心匹配非 canonical BPE，但上下文只做前缀先验不进
    /// 输出，近似分词足够。
    static func encodeContext(_ text: String, byFirst: [Character: [CJKToken]]) -> [CJKToken] {
        let chars = Array(text.suffix(maxContextChars))
        var tokens: [CJKToken] = []
        var i = 0
        while i < chars.count {
            var best: CJKToken?
            for token in byFirst[chars[i]] ?? [] {
                guard token.chars.count > (best?.chars.count ?? 0),
                      i + token.chars.count <= chars.count else { continue }
                if zip(token.chars, chars[i ..< i + token.chars.count]).allSatisfy(==) {
                    best = token
                }
            }
            if let best {
                tokens.append(best)
                i += best.chars.count
            } else {
                i += 1
            }
        }
        return tokens
    }

    /// 上下文 prefill：接在固定 prompt 的 KV 后（batch=1、带 offset，vendored RoPE/mask 已支持）。
    /// 每请求一次前向，~20 token 量级，开销远小于 beam 解码本身。
    func contextState(ids: [Int32]) -> (cache: [(MLXArray, MLXArray)], logits: MLXArray) {
        let input = MLXArray(ids).expandedDimensions(axis: 0)
        let (hidden, cache) = model(inputIds: input, cache: promptCache)
        let logits = lmHead(hidden[0..., hidden.dim(1) - 1, 0...])
        eval(logits)
        return (cache, logits)
    }

    public func lmHead(_ hidden: MLXArray) -> MLXArray {
        model.embedTokens.asLinear(hidden)
    }

    // MARK: - 格子（与 aime-pinyin --nbest 导出一致）

    static func hypotheses(_ syllables: [Syllable]) -> [[String]] {
        syllables.map { syllable in
            syllable.source == .partial
                ? syllable.completions
                : [syllable.text] + Array(syllable.fuzzyAlternates.prefix(3))
        }
    }

    static func lattices(for raw: String, fuzzyRuleIDs: Set<String>) -> [[Syllable]] {
        let segments = PinyinSegmenter.segment(raw, enabledFuzzyRuleIDs: fuzzyRuleIDs)
        guard segments.count == 1, case .pinyin(let syllables) = segments[0].kind else { return [] }
        var result = [syllables]
        for variant in PinyinSegmenter.boundaryVariants(of: syllables, enabledFuzzyRuleIDs: fuzzyRuleIDs).prefix(2) {
            result.append(variant)
        }
        return result
    }

    /// 逐位置 {字: (log词频, 惩罚)}。hyps[0] 是正解读音（惩罚 0），其余备选 −fuzzyPenalty
    /// （对齐本地层"可信度乘进得分"——不罚的话"把门关上"会解成"蒙古鞍山"）。
    func buildCharMaps(_ lattice: [Syllable]) -> [[Character: (prior: Double, penalty: Double)]]? {
        var maps: [[Character: (prior: Double, penalty: Double)]] = []
        for (inputSyllable, hyps) in zip(lattice, Self.hypotheses(lattice)) {
            var merged: [Character: (prior: Double, penalty: Double)] = [:]
            for (rank, syllable) in hyps.enumerated() {
                let basePenalty = rank == 0 || inputSyllable.source == .partial ? 0.0 : -fuzzyPenalty
                let rare = rareReadings[syllable] ?? []
                for (char, logWeight) in syllableChars[syllable] ?? [:] {
                    let penalty = basePenalty - (rare.contains(char) ? rareReadingPenalty : 0)
                    if let existing = merged[char],
                       existing.penalty > penalty || (existing.penalty == penalty && existing.prior >= logWeight) {
                        continue
                    }
                    merged[char] = (logWeight, penalty)
                }
            }
            if merged.isEmpty { return nil }
            maps.append(merged)
        }
        return maps
    }

    // MARK: - 约束 beam 解码（批量 KV cache：每步全部路径一次前向，分叉按父索引 gather）

    struct Path {
        var text: String
        var pos: Int
        var score: Double
    }

    /// 首选整句（= convertTopK 的第一条）。无合法路径返回 nil。
    public func convert(
        raw: String, fuzzyRuleIDs: Set<String>, context: String? = nil
    ) -> (sentence: String, avgScore: Double)? {
        convertTopK(raw: raw, fuzzyRuleIDs: fuzzyRuleIDs, context: context).first
    }

    /// 多条格子（主切分+边界变体）各解一次，按整句 log 概率（sum）择优——不是逐字均分。
    /// 均分会让"拆更碎但每字更顺"的路径不当胜出（xuanzhong→徐安忠：3 音人名 avg 压过
    /// 2 音「选中」）。整句 sum 下每多一个音节要多付一项负 log-prob，切分先验从 LM 自然
    /// 掉出：常用整音节不会被劈开，而真词更多的拆分（shanchuan→删除按钮）靠词凝聚力仍能
    /// 赢回该多付的那一项。context = 光标前文（注入为前缀，不进输出）。
    /// 跨格子合并后按 sum 降序返回前 limit 条（同句取各格子最高分）；无合法路径返回空。
    public func convertTopK(
        raw: String, fuzzyRuleIDs: Set<String>, context: String? = nil, limit: Int = 1
    ) -> [(sentence: String, avgScore: Double)] {
        let lattices = Self.lattices(for: raw, fuzzyRuleIDs: fuzzyRuleIDs)
        guard let primary = lattices.first else { return [] }
        // 上下文含表外字符（全角标点等）会被跳过；只剩表外字符时编码为空＝无上下文
        let contextTokens = context.map { Self.encodeContext($0, byFirst: byFirst) } ?? []
        // Token healing：末词元退回解码格子作固定前缀。BPE 合并词元会抽空跨界单字的
        // 概率——「提交」是整词元，语料里「提」词元后几乎不单跟「交」词元，上下文
        // 「…提」+ jiao 解成「脚」。退回「提」让「提交」参与打分即按正确分词计概率。
        // 末词元含 ASCII（英文/数字结尾的前文）时不 heal：ASCII 字符不在拼音格子
        // 字集里，退回去只会造出无解的固定位，整个前文原样进 prefill 即可。
        let healedChars: [Character]
        let prefixTokens: [CJKToken]
        if let last = contextTokens.last, last.chars.allSatisfy({ !$0.isASCII }) {
            healedChars = last.chars
            prefixTokens = Array(contextTokens.dropLast())
        } else {
            healedChars = []
            prefixTokens = contextTokens
        }
        let start: (cache: [(MLXArray, MLXArray)], logits: MLXArray)
        if !contextTokens.isEmpty {
            let prefixIds = prefixTokens.map(\.id)
            start = prefixIds.isEmpty ? (promptCache, promptLogits) : contextState(ids: prefixIds)
        } else if primary.count <= neutralPrefixMaxSyllables {
            start = (neutralCache, neutralLogits)
        } else {
            start = (promptCache, promptLogits)
        }
        let healedMaps: [[Character: (prior: Double, penalty: Double)]] =
            healedChars.map { [$0: (prior: 0.0, penalty: 0.0)] }
        var merged: [String: (avgScore: Double, total: Double)] = [:]
        for lattice in lattices {
            guard let maps = buildCharMaps(lattice) else { continue }
            for result in decode(
                charMaps: healedMaps + maps, healedCount: healedChars.count,
                limit: limit, start: start) {
                if dumpLatticesFlag {
                    FileHandle.standardError.write(Data(
                        "  格子[\(maps.count)音]→\(result.sentence)  sum=\(String(format: "%.3f", result.total)) avg=\(String(format: "%.3f", result.avgScore))\n".utf8))
                }
                if let existing = merged[result.sentence], existing.total >= result.total { continue }
                merged[result.sentence] = (result.avgScore, result.total)
            }
        }
        // 同分按文本排序，保证多次运行与不同格子顺序下结果稳定
        return merged
            .sorted { $0.value.total != $1.value.total ? $0.value.total > $1.value.total : $0.key < $1.key }
            .prefix(limit)
            .map { (sentence: $0.key, avgScore: $0.value.avgScore) }
    }

    /// healedCount = charMaps 头部属于上下文末词元的固定位数：进打分、不进输出。
    /// 按整句 log 概率降序返回前 limit 条完整路径（beam 本就攒着这些，多取不额外解码）。
    func decode(
        charMaps: [[Character: (prior: Double, penalty: Double)]],
        healedCount: Int = 0,
        limit: Int = 1,
        start: (cache: [(MLXArray, MLXArray)], logits: MLXArray)
    ) -> [(sentence: String, avgScore: Double, total: Double)] {
        let n = charMaps.count
        var allowed: [[(token: CJKToken, prior: Double, penalty: Double)]] = []
        for pos in 0 ..< n {
            var list: [(CJKToken, Double, Double)] = []
            for first in charMaps[pos].keys {
                for token in byFirst[first] ?? [] {
                    guard pos + token.chars.count <= n else { continue }
                    var prior = 0.0
                    var penalty = 0.0
                    var ok = true
                    for (i, char) in token.chars.enumerated() {
                        guard let entry = charMaps[pos + i][char] else {
                            ok = false
                            break
                        }
                        prior += entry.prior
                        penalty += entry.penalty
                    }
                    if ok { list.append((token, prior, penalty)) }
                }
            }
            allowed.append(list)
        }

        var paths = [Path(text: "", pos: 0, score: 0)]
        var cache = start.cache
        var logits = start.logits
        var finished: [Path] = []

        while !paths.isEmpty {
            let logits32 = logits.asType(.float32)
            let lse = logSumExp(logits32, axis: -1)  // [B]

            var rows: [Int32] = []
            var cols: [Int32] = []
            var meta: [(parent: Int, token: CJKToken, bonus: Double)] = []
            for (b, path) in paths.enumerated() {
                for (token, prior, penalty) in allowed[path.pos] {
                    rows.append(Int32(b))
                    cols.append(Int32(token.id))
                    meta.append((b, token, priorWeight * prior + penalty))
                }
            }
            if meta.isEmpty { break }
            let flat = logits32[MLXArray(rows), MLXArray(cols)] - lse[MLXArray(rows)]
            let logProbs = flat.asArray(Float.self)

            var expansions: [(parent: Int, token: CJKToken, pos: Int, score: Double)] = []
            expansions.reserveCapacity(meta.count)
            for (i, m) in meta.enumerated() {
                let parent = paths[m.parent]
                expansions.append((
                    m.parent, m.token,
                    parent.pos + m.token.chars.count,
                    parent.score + Double(logProbs[i]) + m.bonus
                ))
            }
            // 剪枝：按每字均分比较不同进度的路径。这口径对多字词元偏心（一个词元吃两格，
            // 分母翻倍：「单调」原始分 −17.46 除以 2 得 −8.73，反超原始分 −12.67 的单字
            // 「山」）。2026-07-26 试过换成 score+(n−pos)·λ 的常数未来代价折算：开发集
            // beam16 86.6→87.8(λ=−6)，但 beam32 下与均分逐字相同（同为 216/238）——收益
            // 被 beam 宽度完全吸收，不值一个新旋钮，故保留均分。
            expansions.sort { $0.score / Double(max($0.pos, 1)) > $1.score / Double(max($1.pos, 1)) }

            var nextPaths: [Path] = []
            var parents: [Int32] = []
            var nextTokens: [Int32] = []
            for expansion in expansions {
                let text = paths[expansion.parent].text + String(expansion.token.chars)
                if expansion.pos == n {
                    finished.append(Path(text: text, pos: n, score: expansion.score))
                } else if nextPaths.count < beamWidth {
                    nextPaths.append(Path(text: text, pos: expansion.pos, score: expansion.score))
                    parents.append(Int32(expansion.parent))
                    nextTokens.append(expansion.token.id)
                }
            }
            if dumpBeamFlag {
                let survivors = nextPaths.prefix(12).map {
                    "\($0.text)(pos\($0.pos) avg\(String(format: "%.2f", $0.score / Double(max($0.pos, 1)))))"
                }.joined(separator: " ")
                FileHandle.standardError.write(Data(
                    "    beam[\(n)音] 扩展\(expansions.count) 完成\(finished.count) 存活\(nextPaths.count): \(survivors)\n".utf8))
            }
            if nextPaths.isEmpty { break }
            // 提前退出（可证安全）：路径分是负对数概率加上 ≤0 的惩罚，只会越扩越小，
            // 故存活路径的当前分就是它最终分的**上界**。上界都追不上已完成的第 limit
            // 名时，再跑下去不可能改变输出，直接停。
            // 旧实现是 finished.count >= beamWidth——按"完成条数"截断，不看分。多字词元
            // 让路径推进速度不齐（「历来」是单个词元，比两个词元的「你来」快一格），跑得
            // 快的那批先攒够 beamWidth 条完成路径就把整个 beam 掐死，连带分更高、只差一步
            // 的路径一起陪葬：nilaigaixia 里 你来改(avg−8.53) 还活着，历来该(avg−9.65) 已
            // 完成 115 条触发退出，结果前 25 名清一色「历来」。这是系统性偏袒长词元的
            // 搜索错误，不是模型偏好——加大 beam 到 128 也救不回来。
            // priorWeight > 0 时 bonus 可能为正，上界不再成立，那种配置下不做提前退出。
            if priorWeight <= 0, finished.count >= limit {
                let cutoff = finished.map(\.score).sorted(by: >)[limit - 1]
                if nextPaths.allSatisfy({ $0.score <= cutoff }) { break }
            }

            let parentIndex = MLXArray(parents)
            cache = cache.map { (take($0.0, parentIndex, axis: 0), take($0.1, parentIndex, axis: 0)) }
            let input = MLXArray(nextTokens).reshaped([nextPaths.count, 1])
            let (hidden, newCache) = model(inputIds: input, cache: cache)
            cache = newCache
            logits = lmHead(hidden[0..., 0, 0...])  // [B, V]
            paths = nextPaths
        }

        let outputCount = n - healedCount
        return finished
            .sorted { $0.score != $1.score ? $0.score > $1.score : $0.text < $1.text }
            .prefix(limit)
            .map { (String($0.text.dropFirst(healedCount)),
                    $0.score / Double(max(outputCount, 1)), $0.score) }
    }

    // MARK: - 默认资源路径

    static var appSupportDir: URL {
        FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("aime", isDirectory: true)
    }

    /// 模型目录：App Support/aime/models/Qwen3-1.7B-4bit 优先（下载分发的落点），
    /// 开发机回退 HF 缓存 snapshot。
    public static func defaultModelDir() -> URL? {
        let managed = appSupportDir
            .appendingPathComponent("models", isDirectory: true)
            .appendingPathComponent("Qwen3-1.7B-4bit", isDirectory: true)
        if FileManager.default.fileExists(atPath: managed.appendingPathComponent("model.safetensors").path) {
            return managed
        }
        let hub = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".cache/huggingface/hub/models--mlx-community--Qwen3-1.7B-4bit/snapshots")
        guard let snapshots = try? FileManager.default.contentsOfDirectory(
            at: hub, includingPropertiesForKeys: nil) else { return nil }
        return snapshots.first {
            FileManager.default.fileExists(atPath: $0.appendingPathComponent("model.safetensors").path)
        }
    }

    /// 词元表：App Support/aime/cjk_tokens.json 优先，回退 app bundle Resources。
    public static func defaultTokenTableURL() -> URL? {
        let managed = appSupportDir.appendingPathComponent("cjk_tokens.json")
        if FileManager.default.fileExists(atPath: managed.path) { return managed }
        return Bundle.main.url(forResource: "cjk_tokens", withExtension: "json")
    }
}
