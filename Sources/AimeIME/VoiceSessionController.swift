import Foundation
import AimeXPC

/// Owns all voice tasks and rejects results after focus changes, edits or a new recording.
@MainActor
final class VoiceSessionController {
    enum Phase: Equatable {
        case idle, starting(UUID), recording(UUID), finishing(UUID)
        var id: UUID? {
            switch self { case .idle: return nil; case .starting(let id), .recording(let id), .finishing(let id): return id }
        }
    }
    private(set) var phase = Phase.idle
    private let transport: VoiceTransport
    private var startTask: Task<Void, Never>?
    private var finishTask: Task<Void, Never>?
    var onText: ((String) -> Void)?
    var onLevel: ((Float) -> Void)?
    var onReady: ((Bool) -> Void)?
    var onFailure: ((String) -> Void)?
    var onResult: ((ASRResult) -> Void)?
    init(transport: VoiceTransport) { self.transport = transport }
    var isRecording: Bool {
        switch phase { case .starting, .recording: return true; default: return false }
    }
    var isBusy: Bool { phase != .idle }

    @discardableResult
    func begin(config: ASRSessionConfig) -> UUID {
        cancel()
        let id = UUID()
        phase = .starting(id)
        let callbacks = VoiceCallbacks(
            onUpdate: { [weak self] text in
                Task { @MainActor in guard let self, self.phase.id == id, self.isRecording else { return }; self.onText?(text) }
            },
            onLevel: { [weak self] level in
                Task { @MainActor in guard let self, self.phase.id == id, self.isRecording else { return }; self.onLevel?(level) }
            },
            onCaptureReady: { [weak self] bluetooth in
                Task { @MainActor in guard let self, self.phase.id == id, self.isRecording else { return }; self.onReady?(bluetooth) }
            }
        )
        startTask = Task { [weak self, transport] in
            guard let self, !Task.isCancelled, self.phase.id == id,
                  let json = try? JSONEncoder().encode(config) else { return }
            let error = await transport.startSession(configJSON: json, sessionID: id.uuidString, callbacks: callbacks)
            guard !Task.isCancelled, self.phase.id == id else { return }
            if let error {
                self.phase = .idle
                self.onFailure?(error)
            } else if self.phase == .starting(id) { self.phase = .recording(id) }
        }
        return id
    }

    func updateContext(sessionID id: UUID, contextHint: String?, hotwords: [String]?) {
        guard phase.id == id, isRecording,
              let json = try? JSONEncoder().encode(ASRSessionContext(contextHint: contextHint, hotwords: hotwords)) else {
            return
        }
        transport.updateSessionContext(sessionID: id.uuidString, contextJSON: json)
    }

    func end() {
        guard isRecording, let id = phase.id else { return }
        phase = .finishing(id)
        let start = startTask
        finishTask = Task { [weak self, transport] in
            await start?.value
            guard let self, !Task.isCancelled, self.phase == .finishing(id) else { return }
            let result = await transport.finishSession(sessionID: id.uuidString)
            guard !Task.isCancelled, self.phase == .finishing(id) else { return }
            self.phase = .idle
            switch result {
            case .success(let result): self.onResult?(result)
            case .failure(let error): self.onFailure?(error.localizedDescription)
            }
        }
    }

    func cancel() {
        let id = phase.id
        phase = .idle
        startTask?.cancel(); startTask = nil
        finishTask?.cancel(); finishTask = nil
        if let id { transport.cancelSession(sessionID: id.uuidString) }
    }
}
