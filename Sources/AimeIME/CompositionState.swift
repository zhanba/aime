import Foundation

/// 确认栈条目：拼音段带原始按键（可回退），语音段无按键（退格转拼音重解释或删除）。
struct ConfirmedSegment {
    enum Source { case pinyin, voice }

    var text: String
    var keys: String?
    var source: Source
    var explicitlySelected = false
}

/// All positions are grapheme indices in raw; confirmed segments retain their original keys.
struct CompositionState {
    var confirmed: [ConfirmedSegment] = []
    var raw = "" { didSet { cursor = raw.count } }
    var cursor = 0
    var editing = false
}
