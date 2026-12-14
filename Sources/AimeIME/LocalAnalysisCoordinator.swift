import Foundation
import AimePinyin
import AimeXPC

/// Main thread renders raw keystrokes immediately; this serial worker owns decoding and resource I/O.
final class LocalAnalysisCoordinator {
    struct Output {
        let result: PinyinEngine.Result
        let engine: PinyinEngine
    }
    final class Job {
        let token = RequestCancellation()
        fileprivate let done = DispatchGroup()
        fileprivate var output: Output?
        init() { done.enter() }
        func resolve() -> Output? { done.wait(); return output }
    }
    private struct Key: Hashable {
        let raw: String
        let context: String
        let fuzzy: Set<String>
    }
    private let queue = DispatchQueue(label: "aime.local-analysis", qos: .userInteractive)
    private var engine: PinyinEngine
    private var cache: [Key: PinyinEngine.Result] = [:]
    private var dictionaryRevision: UInt64?
    init(engine: PinyinEngine) { self.engine = engine.snapshot() }

    func submit(raw: String, context: String, fuzzy: Set<String>, dictionary: UserDictionary,
                completion: @escaping @MainActor (Job, Output) -> Void) -> Job {
        let job = Job()
        let snapshot = dictionary.snapshot()
        queue.async {
            defer { job.done.leave() }
            guard !job.token.isCancelled else { return }
            let oldLexicon = self.engine.lexicon
            let oldGram = self.engine.gram
            self.engine.reloadIfChanged()
            if oldLexicon !== self.engine.lexicon || oldGram !== self.engine.gram || self.dictionaryRevision != snapshot.revision {
                self.cache = [:]
                self.dictionaryRevision = snapshot.revision
            }
            self.engine.userDictionary = snapshot
            let key = Key(raw: raw, context: context, fuzzy: fuzzy)
            let result = self.cache[key] ?? self.engine.analyze(raw, fuzzyRuleIDs: fuzzy, context: context,
                                                               isCancelled: { job.token.isCancelled })
            guard !job.token.isCancelled else { return }
            if self.cache.count >= 32 { self.cache = [:] }
            self.cache[key] = result
            let output = Output(result: result, engine: self.engine.snapshot())
            job.output = output
            DispatchQueue.main.async { if !job.token.isCancelled { completion(job, output) } }
        }
        return job
    }
}
