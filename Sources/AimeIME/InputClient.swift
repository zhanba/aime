import AppKit
import AimePinyin

/// 文本宿主边界。生产环境适配 IMKTextInput，测试使用内存文本框回放真实按键。
public protocol InputClient: AnyObject {
    func insertText(_ text: Any, replacementRange: NSRange)
    func setMarkedText(_ text: Any, selectionRange: NSRange, replacementRange: NSRange)
    func selectedRange() -> NSRange
    func attributedSubstring(from range: NSRange) -> NSAttributedString?
    func bundleIdentifier() -> String?
    func caretRect() -> NSRect
}

public struct InputPreferences {
    public var pinyinAIEnabled = true
    public var localLLMEnabled = false
    public var chinesePunctuation = true
    public var compositionShowsPinyin = true
    public var predictionEnabled = false
    public var pureLocalMode = false
    public var fuzzyRuleIDs = FuzzyRule.defaultEnabled

    public init() {}

    public static func current() -> InputPreferences {
        var value = InputPreferences()
        value.pinyinAIEnabled = SharedConfig.pinyinAIEnabled
        value.localLLMEnabled = SharedConfig.localLLMEnabled
        value.chinesePunctuation = SharedConfig.chinesePunctuation
        value.compositionShowsPinyin = SharedConfig.compositionShowsPinyin
        value.predictionEnabled = SharedConfig.predictionEnabled
        value.pureLocalMode = SharedConfig.pureLocalMode
        value.fuzzyRuleIDs = SharedConfig.loadLLMConfig(includeAPIKey: false).enabledFuzzyRuleIDs
        return value
    }
}
