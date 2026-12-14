import Foundation
import AimePinyin

@MainActor
final class TranslationController {
    enum State {
        case idle
        case pending(id: UUID, source: String)
        case shown(source: String, result: TranslationResult)
    }
    private(set) var state = State.idle
    private var task: Task<Void, Never>?
    var convert: (String, String?, PinyinLLMConfig) async throws -> TranslationResult = {
        try await Translator().translate($0, context: $1, config: $2)
    }
    var source: String {
        switch state { case .idle: return ""; case .pending(_, let source), .shown(let source, _): return source }
    }
    var result: TranslationResult? { if case .shown(_, let result) = state { return result }; return nil }
    func start(source: String, context: String?, config: PinyinLLMConfig, changed: @escaping (Bool) -> Void) {
        cancel()
        let id = UUID()
        state = .pending(id: id, source: source)
        task = Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await convert(source, context, config)
                guard !Task.isCancelled, case .pending(let current, _) = state, current == id else { return }
                state = .shown(source: source, result: result)
                changed(true)
            } catch {
                guard !Task.isCancelled, case .pending(let current, _) = state, current == id else { return }
                state = .idle
                changed(false)
            }
        }
    }
    func cancel() { state = .idle; task?.cancel(); task = nil }
}
