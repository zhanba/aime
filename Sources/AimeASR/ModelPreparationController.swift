import Foundation

/// Model readiness is independent from the lifetime of a recording gesture.
@MainActor
public final class ModelPreparationController {
    public enum State: Equatable { case idle, preparing, ready, failed(String) }
    public private(set) var state = State.idle { didSet { onChange?(state) } }
    public var onChange: ((State) -> Void)?
    public var onProgress: ((String?) -> Void)?
    private var generation = UUID()
    private var task: Task<Void, Never>?
    public init() {}

    @discardableResult
    public func begin(config: ASRSessionConfig,
                      resolve: @escaping @MainActor () async -> ASRBackend) -> Task<Void, Never> {
        task?.cancel()
        let id = UUID()
        generation = id
        state = .preparing
        let work = Task { [weak self] in
            let backend = await resolve()
            guard let self, !Task.isCancelled, self.generation == id else { return }
            backend.onProgress = { [weak self] text in
                Task { @MainActor in
                    guard let self, self.generation == id, self.state == .preparing else { return }
                    self.onProgress?(text)
                }
            }
            do {
                try await backend.prepareModel(config: config)
                guard !Task.isCancelled, self.generation == id else { return }
                self.state = .ready
            } catch {
                guard !Task.isCancelled, self.generation == id else { return }
                self.state = .failed(error.localizedDescription)
            }
        }
        task = work
        return work
    }
}
