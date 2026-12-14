import Foundation

/// 词候选（供候选栏与部分上屏）。
public struct WordCandidate: Equatable, Sendable {
    public var word: String
    /// 消耗的音节数（相对活动段起点）
    public var syllableCount: Int
    /// 消耗的实际按键数（音节 typed 长度之和）。部分上屏必须用它：
    /// 边界变体的音节数与主切分可以不同（chuan vs chu|an），按键数才是稳定量。
    public var typedLength: Int
    /// 排序得分（log 词频 + 变换可信度）
    public var score: Double
    /// 来自简拼索引（nh→你好）而非全拼解析
    public var isAbbreviation = false
    /// 路径上用过模糊音变体（zhong→zong）：展示排序降权用
    public var usedFuzzy = false
    /// 第一个拼音段之前的字面文本。逐词确认时必须原样保留并计入消耗。
    public var literalPrefix = ""
}

/// 本地造句：在音节假设序列上跑 beam Viterbi（词频 unigram + 语法搭配转移 + 每词惩罚 λ）。
/// 得分 = Σ [ log(权重+1) + Σlog(音节可信度) − λ + gram(上文,词) ]，兜底边保证任何输入都有完整路径。
/// gram 未安装时转移项为 0，退化为纯 unigram（与 M4 行为一致）。
public struct SentenceComposer {
    let lexicon: Lexicon
    /// 语法模型（万象 LMDG 剪枝版）；nil = 未安装
    public var gram: GramModel?
    /// 语法转移分权重（评测扫参）
    public var gramWeight: Double
    /// 已上屏上下文种子转移（beam 位置 0）的独立权重：句内 0.3 是与 λ 联调的结果不适用，
    /// 种子转移每条路径恰好一次、nonCollocation 基线常数排序可消，量纲与 log 词频同源。
    /// 40 例短输入+上下文微集扫参：0→1.5 单调升（45%→60%），1.5 后平台（LMDG 缺
    /// 睡觉/吃饭 类词内串，数据天花板）→ 取 1.5。
    public var contextGramWeight: Double
    /// 每词固定惩罚：偏向长词。评测调参（docs/algorithm.md §4.3）。
    public var lambda: Double
    /// 单字额外惩罚：抑制"高频单字串"打败整词（8105 字频与词频量纲不同）。
    public var singleCharDamp: Double
    /// 模糊音路径的整句转移惩罚（2026-07-27 chuang→穿）：hypotheses 的 0.9 可信度折扣
    /// （log≈−0.1）对词频差近乎无感，开了 uan/uang 后 穿(11449) 靠 2.8 倍词频轻松压过
    /// 精确匹配的 床(4117)。展示排序（−2.5）与 LLM 侧（fuzzyPenalty=3）早已各自拉开，
    /// 唯独整句 Viterbi 漏了。按边计（一词一罚），不动 hypotheses 可信度——那份分数
    /// 也进词候选展示，动了会与展示层的 −2.5 双重惩罚。
    public var fuzzyEdgePenalty: Double
    /// beam 宽度：每个音节位置保留的（按句面尾部去重后的）最优路径数
    public var beamWidth = 8
    /// 个性化：用户词库衰减评分（词 → 原始分），加成 2·log(1+分) 乘进词边。
    /// nil = 关（评测/单测确定性）；IME 进程注入 UserDictionary 评分。
    public var userScore: ((String) -> Double)?
    public var userDictionary: UserDictionary?
    var cancellationCheck: () -> Bool = { false }

    public init(
        lexicon: Lexicon, gram: GramModel? = nil, gramWeight: Double = 0.3,
        lambda: Double = 16.0, singleCharDamp: Double = 3.0, contextGramWeight: Double = 1.5,
        fuzzyEdgePenalty: Double = 3.0
    ) {
        self.lexicon = lexicon
        self.gram = gram
        self.gramWeight = gramWeight
        self.lambda = lambda
        self.singleCharDamp = singleCharDamp
        self.contextGramWeight = contextGramWeight
        self.fuzzyEdgePenalty = fuzzyEdgePenalty
    }

    /// 每个音节位置的读音假设（正解 + 模糊音 + 漏敲多敲备选，带可信度）
    static func hypotheses(for syllable: Syllable) -> [(text: String, credibility: Double, isFuzzy: Bool)] {
        var list: [(String, Double, Bool)] = []
        if syllable.source == .partial {
            // 未打完的音节：用补全候选参与组词（可信度低）
            for completion in syllable.completions {
                list.append((completion, 0.5, false))
            }
            return list
        }
        list.append((syllable.text, syllable.source.credibility, false))
        for alternate in syllable.fuzzyAlternates.prefix(3) {
            list.append((alternate, syllable.source.credibility * 0.9, true))
        }
        return list
    }

    /// 从音节位置 start 出发的全部词匹配（BFS 前缀下潜，假设分支 ×每步剪枝）。
    func wordMatches(syllables: [Syllable], from start: Int, maxLength: Int = 8) -> [WordCandidate] {
        var results: [WordCandidate] = []
        // (当前 key, 累计可信度 log, 路径含模糊音)
        var frontier: [(key: String, credibilityLog: Double, usedFuzzy: Bool)] = [("", 0, false)]
        var length = 0
        var typedLength = 0
        while !frontier.isEmpty, start + length < syllables.count, length < maxLength {
            guard !cancellationCheck() else { return [] }
            let syllable = syllables[start + length]
            typedLength += syllable.typed.count
            var next: [(String, Double, Bool)] = []
            for (key, credibilityLog, usedFuzzy) in frontier {
                for (text, credibility, isFuzzy) in Self.hypotheses(for: syllable) {
                    let newKey = key.isEmpty ? text : key + " " + text
                    guard lexicon.hasPrefix(key: newKey) || userDictionary?.hasPinyinPrefix(newKey) == true else { continue }
                    let newLog = credibilityLog + log(credibility)
                    let newFuzzy = usedFuzzy || isFuzzy
                    next.append((newKey, newLog, newFuzzy))
                    let entries = lexicon.exactMatches(key: newKey)
                    let known = Set(entries.map(\.word))
                    let personal = (userDictionary?.pinyinMatches(newKey) ?? []).filter { !known.contains($0.word) }
                    for entry in entries + personal {
                        // 用户词库加成：整句 Viterbi 词边与词候选共用（学习闭环进本地层）
                        let boost = userScore.map { 2 * log(1 + $0(entry.word)) } ?? 0
                        results.append(WordCandidate(
                            word: entry.word,
                            syllableCount: length + 1,
                            typedLength: typedLength,
                            score: log(entry.weight + 1) + newLog + boost,
                            usedFuzzy: newFuzzy
                        ))
                    }
                }
            }
            // 剪枝：每层最多 8 条路径
            frontier = Array(next.sorted { $0.1 > $1.1 }.prefix(8))
            length += 1
        }
        return results.sorted { $0.score > $1.score }
    }

    /// Viterbi：整段音节 → 最优词序列（本地整句）。
    public func compose(syllables: [Syllable], context: String = "") -> String {
        composeScored(syllables: syllables, context: context).sentence
    }

    /// 带总分版本：边界歧义多路径间择优用。
    /// gram 存在时是 beam Viterbi：转移分取决于句面尾部，每个位置按尾部去重保留 beamWidth 条路径。
    public func composeScored(syllables: [Syllable], context: String = "") -> (sentence: String, score: Double) {
        composeNBest(syllables: syllables, limit: 1, context: context).first ?? ("", -.infinity)
    }

    /// n-best：回溯 dp[count] 的全部 beam 终态。尾部互异保证句面互异，无需去重。
    /// gram 缺失时单路径 Viterbi，最多 1 条。
    /// context = 已上屏前文（纯汉字尾段，调用方过滤）：作 beam 初始尾部参与语法查询，
    /// 「提」+jiao 时「提交」搭配能把 交 顶上来；空 = 句首（"#" 标记）。
    public func composeNBest(
        syllables: [Syllable], limit: Int, context: String = ""
    ) -> [(sentence: String, score: Double)] {
        let count = syllables.count
        guard count > 0 else { return [] }
        struct Cell {
            var score: Double
            var previous: Int
            var previousBeam: Int
            var word: String
            /// 句面尾部（≤ collocationMaxLength−1 字）：语法查询上下文 + beam 去重键。
            /// 句首为 "#"（LMDG 的句首标记）。
            var tail: String
        }
        let tailLimit = (gram?.penalties.collocationMaxLength ?? 6) - 1
        // gram 缺失时转移分恒 0，多路径无意义：退化为经典单路径 Viterbi
        let effectiveBeam = gram == nil ? 1 : beamWidth
        // gram 给每个非搭配词加 gramWeight×nonCollocation 的常数偏置，等效削弱每词惩罚；
        // λ 自动补回，保持"词多词少"的偏好与无 gram 时一致（λ16 + 0.3×6 ≈ 评测最优的 18）
        let effectiveLambda = lambda + (gram.map { gramWeight * -$0.penalties.nonCollocation } ?? 0)
        var dp = [[Cell]](repeating: [], count: count + 1)
        let seedTail = context.isEmpty ? "#" : String(context.suffix(tailLimit))
        dp[0] = [Cell(score: 0, previous: 0, previousBeam: 0, word: "", tail: seedTail)]

        for position in 0 ..< count where !dp[position].isEmpty {
            guard !cancellationCheck() else { return [] }
            var edges = wordMatches(syllables: syllables, from: position)
            // 兜底：该位置无任何词（如 partial 尾巴）→ 音节原文透传
            if !edges.contains(where: { $0.syllableCount == 1 }) {
                edges.append(WordCandidate(
                    word: syllables[position].typed, syllableCount: 1,
                    typedLength: syllables[position].typed.count, score: -30
                ))
            }
            // beam > 1 时边数直接乘进转移查询量：每个词长档只留 unigram 前几名。
            // （不同词长的 edge.score 不可比——长词省 λ——所以按档剪而不是全局剪。）
            if effectiveBeam > 1 {
                var byLength = [Int: Int]()
                edges = edges.filter { edge in
                    byLength[edge.syllableCount, default: 0] += 1
                    return byLength[edge.syllableCount]! <= 6
                }
            }
            for edge in edges {
                let target = position + edge.syllableCount
                guard target <= count else { continue }
                let damp = edge.syllableCount == 1 ? singleCharDamp : 0
                let fuzz = edge.usedFuzzy ? fuzzyEdgePenalty : 0
                for (beamIndex, cell) in dp[position].enumerated() {
                    var transition = 0.0
                    if let gram {
                        // 种子转移（位置 0 且有上下文）：单音节输入无拆词风险，吃满 contextGramWeight；
                        // 多音节输入（≥2 音节）封顶到 0.5，既保留同长度整词消歧（如 养了+yizhi→一只），
                        // 又防止首字偶然命中搭配（如「一些+与」「这样+一」「不需要+行」）击穿 λ / fuzzyEdgePenalty 撕碎整词。
                        let seedWeight = count == 1 ? contextGramWeight : min(contextGramWeight, 0.5)
                        let weight = (position == 0 && seedTail != "#") ? seedWeight : gramWeight
                        transition = weight * gram.score(
                            context: cell.tail, word: edge.word, isRear: target == count
                        )
                    }
                    let score = cell.score + edge.score - effectiveLambda - damp - fuzz + transition
                    let tail = String((cell.tail + edge.word).suffix(tailLimit))
                    // 按尾部去重：同尾部只留最高分（后续转移分只看尾部，低分同尾必然被支配）
                    if let existing = dp[target].firstIndex(where: { $0.tail == tail }) {
                        if dp[target][existing].score < score {
                            dp[target][existing] = Cell(
                                score: score, previous: position, previousBeam: beamIndex,
                                word: edge.word, tail: tail
                            )
                        }
                    } else {
                        dp[target].append(Cell(
                            score: score, previous: position, previousBeam: beamIndex,
                            word: edge.word, tail: tail
                        ))
                    }
                }
            }
            // 每个目标位置的 beam 截断推迟到该位置被展开前：这里只截当前已满的
            for target in (position + 1) ... count where dp[target].count > effectiveBeam {
                dp[target].sort { $0.score > $1.score }
                dp[target].removeLast(dp[target].count - effectiveBeam)
            }
        }

        let finals = dp[count].indices.sorted { dp[count][$0].score > dp[count][$1].score }
        return finals.prefix(limit).map { finalIndex in
            var words: [String] = []
            var cursor = count
            var beam = finalIndex
            while cursor > 0 {
                let cell = dp[cursor][beam]
                words.append(cell.word)
                beam = cell.previousBeam
                cursor = cell.previous
            }
            return (words.reversed().joined(), dp[count][finalIndex].score)
        }
    }
}

/// 引擎门面：切分 + 词库 + 本地造句，一次同步调用。
/// IME / Playground / CLI 共用。lexicon 未安装时 localSentence/wordCandidates 为空，
/// 流程退化为 M3 的纯 LLM 模式。
public final class PinyinEngine {
    public static let shared = PinyinEngine()

    public private(set) var lexicon: Lexicon?
    public private(set) var gram: GramModel?
    private var composer: SentenceComposer?

    public init(lexiconURL: URL = Lexicon.defaultURL, gramURL: URL = GramModel.defaultURL,
                loadResources: Bool = true) {
        self.lexiconURL = lexiconURL
        self.gramURL = gramURL
        if loadResources { reloadLexicon(from: lexiconURL, gramURL: gramURL) }
    }

    /// Resource mappings are immutable; only the receiving worker mutates this engine.
    public func snapshot() -> PinyinEngine {
        let copy = PinyinEngine(lexiconURL: lexiconURL, gramURL: gramURL, loadResources: false)
        copy.lexicon = lexicon
        copy.gram = gram
        copy.lambda = lambda
        copy.singleCharDamp = singleCharDamp
        copy.fuzzyEdgePenalty = fuzzyEdgePenalty
        copy.gramWeight = gramWeight
        copy.contextGramWeight = contextGramWeight
        copy.beamWidth = beamWidth
        copy.composer = composer
        copy.loadedMTime = loadedMTime
        copy.loadedGramMTime = loadedGramMTime
        copy.userScoreProvider = userScoreProvider
        if let userDictionary { copy.userDictionary = userDictionary.snapshot() }
        return copy
    }

    /// 调参入口（CLI 扫参用）。默认 λ=16/damp=3 来自 560 句测试集扫参
    /// （无 gram 39.5%；gram 时 λ 由 composer 按 gramWeight 自动补偿）
    public var lambda: Double = 16.0 {
        didSet { composer?.lambda = lambda }
    }
    public var singleCharDamp: Double = 3.0 {
        didSet { composer?.singleCharDamp = singleCharDamp }
    }
    /// 模糊音路径的整句转移惩罚（见 SentenceComposer.fuzzyEdgePenalty）
    public var fuzzyEdgePenalty: Double = 3.0 {
        didSet { composer?.fuzzyEdgePenalty = fuzzyEdgePenalty }
    }
    /// 语法转移分权重（gram 未安装时无效果）
    public var gramWeight: Double = 0.3 {
        didSet { composer?.gramWeight = gramWeight }
    }
    /// 已上屏上下文种子转移权重（见 SentenceComposer.contextGramWeight）
    public var contextGramWeight: Double = 1.5 {
        didSet { composer?.contextGramWeight = contextGramWeight }
    }
    /// beam 宽度（gram 未安装时恒为 1）
    public var beamWidth: Int = 8 {
        didSet { composer?.beamWidth = beamWidth }
    }
    /// 个性化评分注入（词 → 用户词库衰减评分）。默认 nil：评测与单测确定，
    /// 结果不随机器上的 userdict 漂移；IME 进程用 personalized 开关接 UserDictionary。
    public var userScoreProvider: ((String) -> Double)? {
        didSet { composer?.userScore = userScoreProvider }
    }
    /// userScoreProvider 的 UserDictionary 便捷形式（IME/App 用）
    public var personalized: Bool = false {
        didSet {
            userDictionary = personalized ? .shared : nil
        }
    }

    /// 可注入独立词库，供 IME 会话与回归测试使用。
    public var userDictionary: UserDictionary? {
        didSet {
            composer?.userDictionary = userDictionary
            userScoreProvider = userDictionary.map { dictionary in { dictionary.score(of: $0) } }
        }
    }

    private var lexiconURL = Lexicon.defaultURL
    private var gramURL = GramModel.defaultURL
    private var loadedMTime: Date?
    private var loadedGramMTime: Date?

    public func reloadLexicon(from url: URL = Lexicon.defaultURL, gramURL: URL = GramModel.defaultURL) {
        lexiconURL = url
        self.gramURL = gramURL
        var newLexicon = Lexicon(url: url)
        var newGram = GramModel(url: gramURL)
        if newLexicon == nil, FileManager.default.fileExists(atPath: url.path) {
            newLexicon = lexicon ?? Lexicon(url: url.appendingPathExtension("previous"))
        }
        if newGram == nil, FileManager.default.fileExists(atPath: gramURL.path) {
            newGram = gram ?? GramModel(url: gramURL.appendingPathExtension("previous"))
        }
        // Recover independently: optional gram corruption must not disable a valid lexicon.
        // Missing files intentionally stay nil, even when a rollback copy exists.
        lexicon = newLexicon
        gram = newGram
        loadedMTime = (try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate]) as? Date
        loadedGramMTime = (try? FileManager.default.attributesOfItem(atPath: gramURL.path)[.modificationDate]) as? Date
        composer = lexicon.map {
            SentenceComposer(
                lexicon: $0, gram: gram, gramWeight: gramWeight,
                lambda: lambda, singleCharDamp: singleCharDamp,
                contextGramWeight: contextGramWeight, fuzzyEdgePenalty: fuzzyEdgePenalty
            )
        }
        composer?.userScore = userScoreProvider
        composer?.userDictionary = userDictionary
    }

    /// 词库/语法模型文件被（另一进程）更新或删除后热重载。IME 在 activateServer 时调用，stat 开销可忽略。
    public func reloadIfChanged() {
        let mtime = (try? FileManager.default.attributesOfItem(atPath: lexiconURL.path)[.modificationDate]) as? Date
        let gramMTime = (try? FileManager.default.attributesOfItem(atPath: gramURL.path)[.modificationDate]) as? Date
        if mtime != loadedMTime || gramMTime != loadedGramMTime {
            reloadLexicon(from: lexiconURL, gramURL: gramURL)
        }
    }

    public struct Result: Sendable {
        public var segments: [PinyinSegment]
        /// 本地整句（词库+Viterbi；词库未装则 nil）
        public var localSentence: String?
        /// 活动段起点的词候选（部分上屏用），已按分排序去重
        public var wordCandidates: [WordCandidate]
        /// 边界歧义的替代切分（如 fangan 的 "fang an"），供 LLM prompt 提示
        public var boundaryAlternatives: [String] = []
        /// 句级备选：beam 次优路径整句（首选不对时一键换句）。
        /// 仅单拼音段时提供（多段组合爆炸）；gram 未装时来自边界变体。
        public var localAlternatives: [String] = []
        /// beam n-best 整句（含首选，按分排序）。LLM 候选置顶仲裁用：
        /// 真词纠错通常在 beam 内，单字碎片（丁不）被 λ+单字罚压出局。
        /// 仅单拼音段时提供。
        public var localNBest: [String] = []
    }

    /// context = 已上屏光标前文（可含任意文本）：取末尾连续汉字段作语法查询种子，
    /// 整句 beam 与词候选排序共用。空 = 句首行为，与旧版逐位一致。
    public func analyze(
        _ raw: String, fuzzyRuleIDs: Set<String> = FuzzyRule.defaultEnabled, context: String = "",
        isCancelled: @escaping () -> Bool = { false }
    ) -> Result {
        let segments = PinyinSegmenter.segment(raw, enabledFuzzyRuleIDs: fuzzyRuleIDs)
        let contextSeed = Self.trailingHan(context)
        guard var composer else {
            return Result(segments: segments, localSentence: nil, wordCandidates: [])
        }

        composer.cancellationCheck = isCancelled

        // 本地整句：拼音段（含边界歧义变体）多路 Viterbi 择优，literal 段透传。
        // 拼音段取 n-best（主切分+变体合并去重）：首名进整句，次优做句级备选。
        var parts: [String] = []
        var alternatives: [String] = []
        var pinyinSegmentCount = 0
        var pinyinPartIndex = 0
        var pinyinPartOptions: [String] = []
        var pinyinPartNBest: [String] = []
        for segment in segments {
            guard !isCancelled() else { return Result(segments: [], localSentence: nil, wordCandidates: []) }
            switch segment.kind {
            case .literal(let text):
                parts.append(text)
            case .pinyin(let syllables):
                pinyinSegmentCount += 1
                let variants = PinyinSegmenter.boundaryVariants(of: syllables, enabledFuzzyRuleIDs: fuzzyRuleIDs)
                alternatives += variants.map { $0.map(\.text).joined(separator: " ") }
                var merged = composer.composeNBest(syllables: syllables, limit: 8, context: contextSeed)
                for variant in variants {
                    merged += composer.composeNBest(syllables: variant, limit: 8, context: contextSeed)
                }
                merged.sort { $0.score > $1.score }
                var seen = Set<String>()
                let ranked = merged.filter { seen.insert($0.sentence).inserted }
                parts.append(ranked.first?.sentence ?? "")
                pinyinPartIndex = parts.count - 1
                pinyinPartOptions = ranked.dropFirst().prefix(2).map(\.sentence)
                pinyinPartNBest = ranked.map(\.sentence)
            }
        }
        let sentence = parts.joined()
        var localAlternatives: [String] = []
        var localNBest: [String] = []
        if pinyinSegmentCount == 1 {
            func substitute(_ option: String) -> String {
                parts.enumerated().map { $0.offset == pinyinPartIndex ? option : $0.element }.joined()
            }
            localAlternatives = pinyinPartOptions.map(substitute)
            localNBest = pinyinPartNBest.map(substitute)
        }

        // 简拼：整串是 2–8 个小写字母时试缩写索引（"nh"→你好）。
        // 全拼可解析的串（如 nihao）取的是"n i h a o"这类不存在的 key，天然空结果，无冲突。
        var abbrCandidates: [WordCandidate] = []
        if raw.count >= 2, raw.count <= 8, raw.allSatisfy({ $0.isLowercase && $0.isLetter }),
           let lexicon {
            var entries = lexicon.abbrMatches(key: raw, limit: .max)
            let known = Set(entries.map(\.word))
            entries += (userDictionary?.abbreviationMatches(raw) ?? []).filter { !known.contains($0.word) }
            abbrCandidates = entries.map { entry in
                // 词频 + 用户习惯：选过的简拼词排前（nh→你好 靠一次选择学会，
                // 白霜里"你会"频次反而更高——完整表达的偏好只能来自用户）
                let userBoost = userScoreProvider.map { 2 * log(1 + $0(entry.word)) } ?? 0
                return WordCandidate(
                    word: entry.word,
                    syllableCount: entry.key.split(separator: " ").count,
                    typedLength: raw.count,
                    score: log(entry.weight + 1) + userBoost,
                    isAbbreviation: true
                )
            }
            .sorted { $0.score > $1.score }
        }

        // 词候选：第一个拼音段的起点（活动段），主切分 + 边界变体合并
        var candidates: [WordCandidate] = []
        if let firstPinyin = segments.first(where: {
            if case .pinyin = $0.kind { return true }
            return false
        }), case .pinyin(let syllables) = firstPinyin.kind {
            var seen = Set<String>()
            var matches = composer.wordMatches(syllables: syllables, from: 0)
            for variant in PinyinSegmenter.boundaryVariants(of: syllables, enabledFuzzyRuleIDs: fuzzyRuleIDs) {
                matches += composer.wordMatches(syllables: variant, from: 0)
            }
            // 展示排序：长词加成 + 用原始分。两类降权（各 ≈ e^2.5 ≈ 12 倍词频当量）：
            // - 模糊音路径：用户敲的是 zhong 就该先出 zhong 的词——总计/踪迹 不能压过 中继；
            //   log(0.9) 的可信度折扣对词频差近乎无感，需要显式拉开
            // - 单字：多音节输入下高频单字（种/总）不该挤在整词中间；
            //   单音节输入全员同罚，顺序不变
            func displayRank(_ candidate: WordCandidate) -> Double {
                var rank = candidate.score + Double(candidate.syllableCount) * 4
                    - (candidate.usedFuzzy ? 2.5 : 0)
                    - (candidate.syllableCount == 1 ? 2.5 : 0)
                // 上下文搭配加成：单音节输入吃满 contextGramWeight（「提」+jiao → 交 顶上）；
                // 多音节输入封顶到 0.5，避免单字/模糊词靠首字搭配挤掉精确整词。
                if !contextSeed.isEmpty, let gram {
                    let seedWeight = syllables.count == 1 ? contextGramWeight : min(contextGramWeight, 0.5)
                    rank += seedWeight
                        * (gram.score(context: contextSeed, word: candidate.word, isRear: false)
                            - gram.penalties.nonCollocation)
                }
                return rank
            }
            let ranked = matches.sorted { displayRank($0) > displayRank($1) }
            // 简拼 vs 全拼的先后：全拼解析全程无需纠错修复 → 用户在打全拼，简拼靠后；
            // 解析里有修复出来的音节（如 "nh" 靠漏敲修出 nu）→ 简拼意图更可信，排前
            let parseIsExact = syllables.allSatisfy { $0.source == .exact }
            if !parseIsExact {
                for candidate in abbrCandidates {
                    seen.insert(candidate.word)
                    candidates.append(candidate)
                }
            }
            for candidate in ranked {
                let dedupeKey = candidate.word
                guard !seen.contains(dedupeKey) else { continue }
                seen.insert(dedupeKey)
                candidates.append(candidate)
            }
            if parseIsExact {
                for candidate in abbrCandidates where !seen.contains(candidate.word) {
                    seen.insert(candidate.word)
                    candidates.append(candidate)
                }
            }
        } else {
            candidates = abbrCandidates
        }
        let literalPrefix = segments.prefix { segment in
            if case .literal = segment.kind { return true }
            return false
        }.map(\.raw).joined()
        for index in candidates.indices { candidates[index].literalPrefix = literalPrefix }
        return Result(
            segments: segments,
            localSentence: sentence.isEmpty ? nil : sentence,
            wordCandidates: candidates,
            boundaryAlternatives: alternatives,
            localAlternatives: localAlternatives,
            localNBest: localNBest
        )
    }

    /// 已上屏前文 → 语法查询种子：末尾连续汉字段（gram key 纯汉字，标点/英文断开
    /// 即按句中新起处理），封顶 8 字（查询只用尾部 collocationMaxLength−1 字）。
    static func trailingHan(_ text: String) -> String {
        var chars: [Character] = []
        for char in text.reversed() {
            guard char.isChineseCharacter, chars.count < 8 else { break }
            chars.append(char)
        }
        return String(chars.reversed())
    }

    /// 本地整句 n-best（评测/重排实验用）：单一拼音段时回溯 beam 终态并合并边界变体；
    /// 混输等其他形态退化为 [localSentence]。分数跨变体可比（同一打分体系）。
    public func localNBest(
        _ raw: String, fuzzyRuleIDs: Set<String> = FuzzyRule.defaultEnabled, limit: Int = 8,
        context: String = ""
    ) -> [(sentence: String, score: Double)] {
        guard let composer else { return [] }
        let segments = PinyinSegmenter.segment(raw, enabledFuzzyRuleIDs: fuzzyRuleIDs)
        guard segments.count == 1, case .pinyin(let syllables) = segments[0].kind else {
            let fallback = analyze(raw, fuzzyRuleIDs: fuzzyRuleIDs, context: context).localSentence
            return fallback.map { [($0, 0)] } ?? []
        }
        let contextSeed = Self.trailingHan(context)
        var merged = composer.composeNBest(syllables: syllables, limit: limit, context: contextSeed)
        for variant in PinyinSegmenter.boundaryVariants(of: syllables, enabledFuzzyRuleIDs: fuzzyRuleIDs) {
            merged += composer.composeNBest(syllables: variant, limit: limit, context: contextSeed)
        }
        var seen = Set<String>()
        var results: [(sentence: String, score: Double)] = []
        for candidate in merged.sorted(by: { $0.score > $1.score }) where seen.insert(candidate.sentence).inserted {
            results.append(candidate)
            if results.count >= limit { break }
        }
        return results
    }

    /// 联想：语法模型后继候选 + 词库真词校验（搭配串无词边界，裸 remainder 可能拼错词）。
    /// 无干净命中时返回空（IME 不弹联想栏）。
    public func predictions(context: String, limit: Int = 5) -> [String] {
        guard let gram, let lexicon else { return [] }
        var results: [String] = []
        for word in gram.completions(context: context, limit: 16) {
            // 单字直接放行（都是真字）；多字必须能在词库里以整词存在
            if word.count > 1 {
                guard let syllables = PinyinVerifier.derivePinyinSyllables(from: word),
                      lexicon.exactMatches(key: syllables.joined(separator: " "))
                      .contains(where: { $0.word == word })
                else { continue }
            }
            results.append(word)
            if results.count >= limit { break }
        }
        return results
    }

    /// 词消耗的原始按键长度（含被跳过的分隔符），部分上屏用。
    /// typedLength 是候选自带的按键数（WordCandidate.typedLength）——
    /// 不能按主切分音节数换算：候选可能来自音节数不同的边界变体。
    public static func consumedKeyLength(raw: String, typedLength: Int) -> Int {
        guard typedLength > 0 else { return 0 }
        var remaining = typedLength
        var rawCount = 0
        for char in raw {
            // 已确认音节后面的分隔符也属于该边界，不能留下孤立撇号等待上屏。
            guard remaining > 0 || char == "'" || char == " " else { break }
            rawCount += 1
            if char == "'" || char == " " { continue }
            remaining -= 1
        }
        return rawCount
    }
}
