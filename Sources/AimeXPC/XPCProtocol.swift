import Foundation

/// daemon 的 launchd MachService 名（LaunchAgent plist 与 NSXPCConnection 两侧共用）。
public let aimeDaemonProtocolVersion = 3
public let aimeDaemonMachServiceName = "com.zhanba.aime.daemon"

/// app → daemon。config 为 ASRSessionConfig 的 JSON。
/// 单会话模型：同一时刻至多一个活动会话（与按住说话的产品形态一致）。
@objc public protocol AimeDaemonXPC {
    func ping(reply: @escaping (String) -> Void)
    /// 预加载/下载模型。reply(nil) 成功，否则为错误描述。
    func prepare(configJSON: Data, reply: @escaping (String?) -> Void)
    /// 开始会话（daemon 侧启动麦克风采集）。reply(nil) 成功。
    func startSession(configJSON: Data, sessionID: String, reply: @escaping (String?) -> Void)
    /// 会话启动后异步补充上下文与热词（ASRSessionContext JSON），不阻塞开麦。
    func updateSessionContext(sessionID: String, contextJSON: Data)
    /// 结束会话并定稿。reply(ASRResult JSON, 错误描述)。
    func finishSession(sessionID: String, reply: @escaping (Data?, String?) -> Void)
    func cancelSession(sessionID: String)
    /// 本地拼音 LLM（形态 A 约束解码）。request 为 PinyinConvertRequest JSON。
    /// reply(整句, 错误描述)——两者都为 nil 表示被更新的请求挤掉（latest-wins）。
    func convertPinyin(requestJSON: Data, reply: @escaping (String?, String?) -> Void)
    /// 同上但返回前 K 条候选（K 见 PinyinConvertRequest.limit）。reply(响应 JSON, 错误描述)。
    /// 协议 v2：请求支持取消和截止时间，语音回调带会话 ID。升级时需一起重启 daemon。
    func cancelPinyin(requestID: String)
    func convertPinyinTopK(requestJSON: Data, reply: @escaping (Data?, String?) -> Void)
}

/// 本地拼音 LLM 请求（IME → daemon）。
public struct PinyinConvertRequest: Codable, Sendable {
    public var requestID: String?
    public var deadline: Date?
    public var raw: String
    public var fuzzyRuleIDs: [String]
    /// 光标前文（可选）：注入本地解码做上下文条件。Optional 保证与旧版 daemon/客户端互通。
    public var context: String?
    /// 候选条数上限（仅 convertPinyinTopK 用）。缺省 1 = 与 convertPinyin 同行为。
    public var limit: Int?

    public init(raw: String, fuzzyRuleIDs: [String], context: String? = nil, limit: Int? = nil,
                requestID: String? = nil, deadline: Date? = nil) {
        self.requestID = requestID
        self.deadline = deadline
        self.raw = raw
        self.fuzzyRuleIDs = fuzzyRuleIDs
        self.context = context
        self.limit = limit
    }
}

/// 本地拼音 LLM 的多候选响应（daemon → IME）。sentences 按整句 log 概率降序，
/// 首条即 convertPinyin 的结果；空数组表示无合法路径。
public struct PinyinConvertResponse: Codable, Sendable {
    public var sentences: [String]
    /// Top-1 与 Top-2 的整句 log 概率差（越大越笃定；仅 1 条候选时为 nil）。Optional 保持协议兼容。
    public var topMargin: Double?

    public init(sentences: [String], topMargin: Double? = nil) {
        self.sentences = sentences
        self.topMargin = topMargin
    }
}

/// daemon → app（NSXPCConnection 的 exportedObject 反向回调）。
@objc public protocol AimeDaemonClientXPC {
    func transcriptUpdate(_ text: String, sessionID: String)
    func audioLevel(_ level: Float, sessionID: String)
    /// 模型准备进度文案；空串表示进度清除。
    func modelProgress(_ status: String)
    /// 采集真正就绪（首帧音频到达），参数为输入设备是否蓝牙。
    func captureReady(_ inputIsBluetooth: Bool, sessionID: String)
}
