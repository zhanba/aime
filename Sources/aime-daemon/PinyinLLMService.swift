import AimeASR
import AimeLocalLLM
import AimePinyin
import AimeXPC
import Foundation
import MLX

/// 本地拼音 LLM（形态 A 约束解码）：模型进程级常驻（跨连接共享），
/// 串行队列消费 + latest-wins——打字场景旧 code 串的结果没人要，排队时被
/// 更新请求挤掉的直接回 (nil, nil)，客户端静默降级。
final class PinyinLLMService {
    static let shared = PinyinLLMService()

    private let queue = DispatchQueue(label: "com.zhanba.aime.pinyin-llm", qos: .userInitiated)
    private var decoder: PinyinLocalDecoder?
    private var loadAttempted = false
    private var loadError: String?
    /// 上次失败是资源缺失（模型/词元表/词库文件不在）——用户在 app 里下载补齐后要能
    /// 不重启 daemon 就恢复，所以这类失败允许重试（守卫只是文件存在性检查，很便宜）；
    /// 真加载异常（权重损坏等）仍一次性锁死，避免每次按键重复大加载。
    private var resourcesMissing = false
    let scheduler = RequestScheduler()
    private var lastUsed = Date()
    private var idleWatchdogStarted = false

    /// 闲置超过该时长卸载模型释放显存（1.7B-4bit 约 1GB wired）。
    /// loadAttempted 一并复位，下次拼音请求走原有懒加载路径重载。
    private static let idleUnloadTimeout: TimeInterval = 30 * 60

    func convert(_ request: PinyinConvertRequest, owner: String, reply: @escaping (String?, String?) -> Void) {
        run(request, owner: owner, limit: 1) { sentences, _, error in reply(sentences?.first, error) }
    }

    func convertTopK(
        _ request: PinyinConvertRequest, owner: String,
        reply: @escaping ([String]?, Double?, String?) -> Void
    ) {
        run(request, owner: owner, limit: min(8, max(1, request.limit ?? 1)), reply: reply)
    }

    /// sentences = nil 表示被挤掉或出错；空数组表示解出但无合法路径。
    private func run(
        _ request: PinyinConvertRequest, owner: String, limit: Int,
        reply: @escaping ([String]?, Double?, String?) -> Void
    ) {
        guard request.raw.count <= 512, (request.context?.count ?? 0) <= 1024 else {
            reply(nil, nil, "请求过长"); return
        }
        let id = request.requestID ?? UUID().uuidString
        let token = scheduler.begin(owner: owner, id: id, deadline: request.deadline ?? Date().addingTimeInterval(5))
        queue.async {
            defer { self.scheduler.finish(owner: owner, id: id) }
            guard !token.isCancelled else { reply(nil, nil, nil); return }
            if !self.loadAttempted || (self.decoder == nil && self.resourcesMissing) {
                self.loadAttempted = true
                self.loadDecoder()
            }
            guard let decoder = self.decoder else {
                reply(nil, nil, self.loadError ?? "本地拼音模型未加载")
                return
            }
            guard !token.isCancelled else { reply(nil, nil, nil); return }
            self.lastUsed = Date()
            UserDictionary.shared.reloadIfChanged()
            let results = decoder.convertTopKScored(
                raw: request.raw, fuzzyRuleIDs: Set(request.fuzzyRuleIDs),
                context: request.context, limit: max(limit, 2),
                userDictionary: UserDictionary.shared.snapshot(),
                isCancelled: { token.isCancelled })
            if token.isCancelled {
                reply(nil, nil, nil)
            } else {
                let margin = results.count >= 2 ? (results[0].total - results[1].total) : nil
                reply(Array(results.prefix(limit).map(\.sentence)), margin, nil)
            }
        }
    }

    private func loadDecoder() {
        guard let modelDir = PinyinLocalDecoder.defaultModelDir() else {
            loadError = "本地拼音模型未下载（设置 → 拼音 → 本地整句模型）"
            resourcesMissing = true
            return
        }
        guard let tokenTable = PinyinLocalDecoder.defaultTokenTableURL() else {
            loadError = "词元表缺失（App Support/aime/cjk_tokens.json）"
            resourcesMissing = true
            return
        }
        guard let lexicon = Lexicon(url: Lexicon.defaultURL) else {
            loadError = "词库未安装"
            resourcesMissing = true
            return
        }
        resourcesMissing = false
        do {
            let began = Date()
            let decoder = try PinyinLocalDecoder(
                modelDir: modelDir, tokenTableURL: tokenTable, lexicon: lexicon)
            decoder.warmup()
            self.decoder = decoder
            // 必须在加载完成当下刷新 lastUsed：若加载期间首请求被新按键取消提前返回，
            // 60s 闲置看门狗不得按上一次（可能超 30 分钟前）的时间戳把刚加载的模型立刻卸载。
            self.lastUsed = Date()
            NSLog("aime-daemon: 本地拼音 LLM 就绪 %.1fs（%@）", Date().timeIntervalSince(began), modelDir.path)
            startIdleWatchdogIfNeeded()
        } catch {
            loadError = error.localizedDescription
            NSLog("aime-daemon: 本地拼音 LLM 加载失败: %@", loadError!)
            ErrorLog.log("本地拼音 LLM 加载失败: \(loadError!)")
        }
    }

    /// 每分钟在模型队列上查一次闲置；卸载与推理同队列串行，天然无竞态。
    private func startIdleWatchdogIfNeeded() {
        guard !idleWatchdogStarted else { return }
        idleWatchdogStarted = true
        scheduleIdleCheck()
    }

    private func scheduleIdleCheck() {
        queue.asyncAfter(deadline: .now() + 60) {
            self.unloadIfIdle()
            self.scheduleIdleCheck()
        }
    }

    private func unloadIfIdle() {
        guard decoder != nil, Date().timeIntervalSince(lastUsed) >= Self.idleUnloadTimeout else { return }
        decoder = nil
        loadAttempted = false
        loadError = nil
        Memory.clearCache()
        NSLog("aime-daemon: 本地拼音 LLM 闲置超 %d 分钟已卸载，下次请求重载", Int(Self.idleUnloadTimeout / 60))
    }
}

