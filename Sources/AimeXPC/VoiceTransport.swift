import Foundation

/// Immutable callbacks travel with the recording identity, never with the connection.
public struct VoiceCallbacks {
    public let onUpdate: ((String) -> Void)?
    public let onLevel: ((Float) -> Void)?
    public let onCaptureReady: ((Bool) -> Void)?
    public init(onUpdate: ((String) -> Void)? = nil, onLevel: ((Float) -> Void)? = nil,
                onCaptureReady: ((Bool) -> Void)? = nil) {
        self.onUpdate = onUpdate
        self.onLevel = onLevel
        self.onCaptureReady = onCaptureReady
    }
}

public protocol VoiceTransport: AnyObject {
    func startSession(configJSON: Data, sessionID: String, callbacks: VoiceCallbacks) async -> String?
    func updateSessionContext(sessionID: String, contextJSON: Data)
    func finishSession(sessionID: String) async -> Result<ASRResult, AimeError>
    func cancelSession(sessionID: String)
}
public extension VoiceTransport {
    func updateSessionContext(sessionID: String, contextJSON: Data) {}
}
extension DaemonClient: VoiceTransport {}
