import AimeASR
import AimeLocalLLM
import AimePinyin
import AimeXPC
import Foundation
import MLX

/// aime-daemon：模型常驻 + 麦克风采集的推理服务。
/// launchd（SMAppService LaunchAgent）按需拉起，经 MachService XPC 供 aime.app / 未来的 IME 进程使用。
///
/// 单会话模型：同一时刻至多一个活动会话；模型注册表进程级共享（跨连接常驻）。
final class DaemonService: NSObject, AimeDaemonXPC {
    weak var connection: NSXPCConnection?
    let owner = UUID().uuidString
    private let connectionLifetime = RequestCancellation()

    private func client() -> AimeDaemonClientXPC? {
        connection?.remoteObjectProxy as? AimeDaemonClientXPC
    }

    func ping(reply: @escaping (String) -> Void) {
        reply("aime-daemon \(daemonVersion) protocol=\(aimeDaemonProtocolVersion) pid=\(ProcessInfo.processInfo.processIdentifier)")
    }

    func prepare(configJSON: Data, reply: @escaping (String?) -> Void) {
        Task {
            do {
                let config = try JSONDecoder().decode(ASRSessionConfig.self, from: configJSON)
                let backend = ASRBackendRegistry.shared.backend(for: config.backend)
                backend.onProgress = { [weak self] status in
                    self?.client()?.modelProgress(status ?? "")
                }
                try await backend.prepareModel(config: config)
                reply(nil)
            } catch {
                reply(error.localizedDescription)
            }
        }
    }

    func disconnect() {
        connectionLifetime.cancel()
        PinyinLLMService.shared.scheduler.cancel(owner: owner)
        Task { await RecordingCoordinator.shared.cancel(owner: owner) }
    }

    func startSession(configJSON: Data, sessionID: String, reply: @escaping (String?) -> Void) {
        Task {
            guard !connectionLifetime.isCancelled else { reply("连接已关闭"); return }
            do {
                let config = try JSONDecoder().decode(ASRSessionConfig.self, from: configJSON)
                let error = await RecordingCoordinator.shared.start(owner: owner, id: sessionID, config: config,
                    isValid: { !self.connectionLifetime.isCancelled }) {
                    let session = ASRBackendRegistry.shared.backend(for: config.backend).makeSession()
                    session.onUpdate = { [weak self] text in self?.client()?.transcriptUpdate(text, sessionID: sessionID) }
                    session.onLevel = { [weak self] level in self?.client()?.audioLevel(level, sessionID: sessionID) }
                    session.onCaptureReady = { [weak self] bluetooth in self?.client()?.captureReady(bluetooth, sessionID: sessionID) }
                    return session
                }
                if connectionLifetime.isCancelled {
                    await RecordingCoordinator.shared.cancel(owner: owner, id: sessionID)
                    reply("连接已关闭")
                } else { reply(error) }
            } catch { reply(error.localizedDescription) }
        }
    }

    func updateSessionContext(sessionID: String, contextJSON: Data) {
        Task {
            guard !connectionLifetime.isCancelled,
                  let context = try? JSONDecoder().decode(ASRSessionContext.self, from: contextJSON) else { return }
            await RecordingCoordinator.shared.updateContext(
                owner: owner, id: sessionID, contextHint: context.contextHint, hotwords: context.hotwords)
        }
    }

    func finishSession(sessionID: String, reply: @escaping (Data?, String?) -> Void) {
        Task {
            do {
                let result = try await RecordingCoordinator.shared.finish(owner: owner, id: sessionID)
                reply(try JSONEncoder().encode(result), nil)
            } catch { reply(nil, error.localizedDescription) }
        }
    }

    func cancelSession(sessionID: String) {
        Task { await RecordingCoordinator.shared.cancel(owner: owner, id: sessionID) }
    }

    func cancelPinyin(requestID: String) {
        PinyinLLMService.shared.scheduler.cancel(owner: owner, id: requestID)
    }

    func convertPinyin(requestJSON: Data, reply: @escaping (String?, String?) -> Void) {
        guard let request = try? JSONDecoder().decode(PinyinConvertRequest.self, from: requestJSON) else {
            reply(nil, "请求解析失败")
            return
        }
        PinyinLLMService.shared.convert(request, owner: owner, reply: reply)
    }

    func convertPinyinTopK(requestJSON: Data, reply: @escaping (Data?, String?) -> Void) {
        guard let request = try? JSONDecoder().decode(PinyinConvertRequest.self, from: requestJSON) else {
            reply(nil, "请求解析失败")
            return
        }
        PinyinLLMService.shared.convertTopK(request, owner: owner) { sentences, topMargin, error in
            guard let sentences else {
                reply(nil, error)
                return
            }
            reply(try? JSONEncoder().encode(PinyinConvertResponse(sentences: sentences, topMargin: topMargin)), nil)
        }
    }
}

