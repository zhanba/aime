import Foundation

/// daemon 的 launchd MachService 名（LaunchAgent plist 与 NSXPCConnection 两侧共用）。
public let aimeDaemonMachServiceName = "com.zhanba.aime.daemon"

/// app → daemon。config 为 ASRSessionConfig 的 JSON。
/// 单会话模型：同一时刻至多一个活动会话（与按住说话的产品形态一致）。
@objc public protocol AimeDaemonXPC {
    func ping(reply: @escaping (String) -> Void)
    /// 预加载/下载模型。reply(nil) 成功，否则为错误描述。
    func prepare(configJSON: Data, reply: @escaping (String?) -> Void)
    /// 开始会话（daemon 侧启动麦克风采集）。reply(nil) 成功。
    func startSession(configJSON: Data, reply: @escaping (String?) -> Void)
    /// 结束会话并定稿。reply(ASRResult JSON, 错误描述)。
    func finishSession(reply: @escaping (Data?, String?) -> Void)
    func cancelSession()
    /// 本地拼音 LLM（形态 A 约束解码）。request 为 PinyinConvertRequest JSON。
    /// reply(整句, 错误描述)——两者都为 nil 表示被更新的请求挤掉（latest-wins）。
    func convertPinyin(requestJSON: Data, reply: @escaping (String?, String?) -> Void)
    /// 同上但返回前 K 条候选（K 见 PinyinConvertRequest.limit）。reply(响应 JSON, 错误描述)。
    /// 旧版 daemon 没有这个方法：调用会走 remoteObjectProxy 的 errorHandler，
    /// 客户端据此降级到 convertPinyin（见 DaemonClient.convertPinyinTopK）。
    func convertPinyinTopK(requestJSON: Data, reply: @escaping (Data?, String?) -> Void)
}

/// 本地拼音 LLM 请求（IME → daemon）。
public struct PinyinConvertRequest: Codable, Sendable {
    public var raw: String
    public var fuzzyRuleIDs: [String]
    /// 光标前文（可选）：注入本地解码做上下文条件。Optional 保证与旧版 daemon/客户端互通。
    public var context: String?
    /// 候选条数上限（仅 convertPinyinTopK 用）。缺省 1 = 与 convertPinyin 同行为。
    public var limit: Int?

    public init(raw: String, fuzzyRuleIDs: [String], context: String? = nil, limit: Int? = nil) {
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

    public init(sentences: [String]) {
        self.sentences = sentences
    }
}

/// daemon → app（NSXPCConnection 的 exportedObject 反向回调）。
@objc public protocol AimeDaemonClientXPC {
    func transcriptUpdate(_ text: String)
    func audioLevel(_ level: Float)
    /// 模型准备进度文案；空串表示进度清除。
    func modelProgress(_ status: String)
    /// 采集真正就绪（首帧音频到达），参数为输入设备是否蓝牙。
    func captureReady(_ inputIsBluetooth: Bool)
}
