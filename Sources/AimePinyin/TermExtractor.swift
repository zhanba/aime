import Foundation
import NaturalLanguage

/// 从文本里自动挑「像专有名词」的词，供 ASR 热词与用户词库学习用——用户无需手动加词。
///
/// 只取两类高精度信号：
/// - 拉丁/数字术语：中文里夹的英文几乎都是术语（agent、PR、DeepSeek），纯英文文本里
///   只认 CamelCase/全大写/带数字或连接符的（SwiftUI、iOS、Qwen3-ASR）；
/// - NLTagger 识别的人名、地名、机构名（张一鸣、台北、Apple）。
/// 汉字未登录词靠分词猜很不可靠（实测多是「是啥和」「看才」这类残片），交给
/// `UserDictionary.hotwords` 结合基础词库与使用频次判断。
public enum TermExtractor {
    private static let latinPattern = try! NSRegularExpression(
        pattern: "[A-Za-z][A-Za-z0-9]*(?:[-_.+#][A-Za-z0-9]+)*")
    private static let urlPattern = try! NSRegularExpression(
        pattern: "(?:https?://|www\\.)\\S+|[\\w.+-]+@[\\w-]+\\.[\\w.]+")
    private static let hanRuns = try! NSRegularExpression(pattern: #"\p{Han}+"#)

    /// 识别器早已学透、塞进热词只会挤占名额的英文虚词/口头词。
    static let stopwords: Set<String> = [
        "a", "an", "the", "and", "or", "but", "if", "so", "to", "of", "in", "on", "at", "by", "for",
        "with", "from", "as", "is", "are", "was", "were", "be", "been", "it", "its", "this", "that",
        "i", "me", "my", "we", "you", "your", "he", "she", "they", "them", "do", "does", "did", "not",
        "no", "yes", "ok", "okay", "hi", "hello", "hey", "oh", "ah", "um", "uh", "lol", "www", "http",
        "https", "com",
    ]

    /// 汉字未登录词里出现这些字，基本是短语残片而非专有名词（「你看下」「是怎么」）。
    static let functionCharacters: Set<Character> = Set(
        "的了是和吗吧啥呢也就都在我你他她它这那么下个有没不才看说要会把被给让很还又再嘛哦啊呀过着地得咋")

    /// 文本中的术语，靠近末尾（光标）的优先，大小写不敏感去重。
    public static func terms(in text: String, limit: Int = 12, includeNames: Bool = true) -> [String] {
        guard !text.isEmpty, limit > 0 else { return [] }
        let cleaned = urlPattern.stringByReplacingMatches(
            in: text, range: NSRange(text.startIndex..., in: text), withTemplate: " ")
        let hasCJK = cleaned.contains(where: \.isChineseCharacter)
        var found: [(term: String, position: String.Index)] = []
        for match in latinPattern.matches(in: cleaned, range: NSRange(cleaned.startIndex..., in: cleaned)) {
            guard let range = Range(match.range, in: cleaned) else { continue }
            let token = String(cleaned[range])
            if isLatinTerm(token, inCJKText: hasCJK) { found.append((token, range.lowerBound)) }
        }
        if includeNames { found += namedEntities(in: cleaned) }
        return merge([found.sorted { $0.position > $1.position }.map(\.term)], limit: limit)
    }

    /// NLTagger 人名/地名/机构名（含中文），按出现顺序。
    public static func names(in text: String) -> [String] {
        namedEntities(in: text).map(\.term)
    }

    /// 持久词库采用比本次听写热词更严格的证据：有句内上下文的中文命名实体，
    /// 或有独特大小写的产品名。孤立中文短词容易被系统误标为专名。
    public static func learnableNames(in text: String) -> [String] {
        let cleaned = urlPattern.stringByReplacingMatches(
            in: text, range: NSRange(text.startIndex..., in: text), withTemplate: " ")
        let letters = cleaned.filter(\.isLetter).count
        var names: [String] = []
        if letters >= 4, cleaned.contains(where: \.isChineseCharacter) {
            names = namedEntities(in: cleaned).map(\.term).filter {
                $0.allSatisfy(\.isChineseCharacter) && letters >= $0.count + 2
            }
        }
        for match in latinPattern.matches(in: cleaned, range: NSRange(cleaned.startIndex..., in: cleaned)) {
            guard let range = Range(match.range, in: cleaned) else { continue }
            let word = cleaned[range]
            // 排除 getValue 这类普通变量名，同时保留 iPhone、iOS。
            let brandedCase = word.first?.isUppercase == true || word.dropFirst().first?.isUppercase == true
            if (3 ... 12).contains(word.count), brandedCase, word.contains(where: \.isLowercase),
               word.dropFirst().contains(where: \.isUppercase) {
                names.append(String(word))
            }
        }
        return merge([names], limit: 12)
    }

    static func isSingleChineseWord(_ text: String) -> Bool {
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.string = text
        tokenizer.setLanguage(.simplifiedChinese)
        return !text.isEmpty && tokenizer.tokenRange(at: text.startIndex) == text.startIndex..<text.endIndex
    }

    /// 多个来源按优先级合并：大小写不敏感去重、保序截断。
    public static func merge(_ lists: [[String]], limit: Int) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for term in lists.joined() where !term.isEmpty && seen.insert(term.lowercased()).inserted {
            result.append(term)
            if result.count >= limit { break }
        }
        return result
    }

    static func isStopword(_ text: String) -> Bool {
        stopwords.contains(text.lowercased())
    }

    static func isLatinTerm(_ token: String, inCJKText: Bool) -> Bool {
        guard (2 ... 32).contains(token.count), !isStopword(token) else { return false }
        if token.dropFirst().contains(where: \.isUppercase)
            || token.contains(where: \.isNumber)
            || token.contains(where: { "-_.+#".contains($0) }) {
            return true
        }
        return inCJKText
    }

    private static func namedEntities(in text: String) -> [(term: String, position: String.Index)] {
        let tagger = NLTagger(tagSchemes: [.nameType])
        tagger.string = text
        // 中英混写容易让系统按英文逐字切开中文姓名。只标记汉字片段的语言。
        for match in hanRuns.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            if let range = Range(match.range, in: text) {
                tagger.setLanguage(.simplifiedChinese, range: range)
            }
        }
        var result: [(term: String, position: String.Index)] = []
        let wanted: Set<NLTag> = [.personalName, .placeName, .organizationName]
        tagger.enumerateTags(
            in: text.startIndex ..< text.endIndex, unit: .word, scheme: .nameType,
            options: [.omitPunctuation, .omitWhitespace, .joinNames]
        ) { tag, range in
            if let tag, wanted.contains(tag) {
                let name = text[range].trimmingCharacters(in: .whitespacesAndNewlines)
                if (2 ... 24).contains(name.count), !isStopword(name) { result.append((name, range.lowerBound)) }
            }
            return true
        }
        return result
    }
}
