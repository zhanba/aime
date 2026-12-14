import AppKit
import AimePinyin
import AimeUI

/// 文本宿主边界。生产环境适配 IMKTextInput，测试使用内存文本框回放真实按键。
public protocol InputClient: AnyObject {
    func insertText(_ text: Any, replacementRange: NSRange)
    func setMarkedText(_ text: Any, selectionRange: NSRange, replacementRange: NSRange)
    /// nil means unavailable; a zero-length range means no active preedit.
    func markedRange() -> NSRange?
    func selectedRange() -> NSRange
    func attributedSubstring(from range: NSRange) -> NSAttributedString?
    func bundleIdentifier() -> String?
    func caretRect() -> NSRect
}

public extension InputClient {
    func markedRange() -> NSRange? { nil }
}

public struct InputPreferences {
    public var pinyinAIEnabled = true
    public var localLLMEnabled = false
    public var chinesePunctuation = true
    public var compositionShowsPinyin = true
    public var predictionEnabled = false
    public var pureLocalMode = false
    public var fuzzyRuleIDs = FuzzyRule.defaultEnabled
    public var voiceHotkey: ModifierKeyTracker.Key = .rightOption
    public var debugLogContent = true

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
        switch SharedConfig.voiceHotkeyRaw {
        case "rightCommand": value.voiceHotkey = .rightCommand
        case "fn": value.voiceHotkey = .fn
        default: value.voiceHotkey = .rightOption
        }
        value.debugLogContent = SharedConfig.debugLogContent
        return value
    }
}
