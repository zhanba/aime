import Foundation

/// Buffering, initial draining and live delivery share one queue and one terminal state.
final class OrderedInputBuffer<Element>: @unchecked Sendable {
    private let queue = DispatchQueue(label: "aime.speech-input", qos: .userInitiated)
    private var pending: [Element] = []
    private var consume: ((Element) -> Void)?
    private var closed = false
    func append(_ element: Element) {
        queue.async {
            guard !self.closed else { return }
            if let consume = self.consume { consume(element) }
            else { self.pending.append(element) }
        }
    }
    func activate(_ consume: @escaping (Element) -> Void) {
        queue.async {
            guard !self.closed, self.consume == nil else { return }
            self.consume = consume
            let buffered = self.pending
            self.pending = []
            buffered.forEach(consume)
        }
    }
    /// Joins all previously enqueued input before closing the stream.
    func finish(_ close: () -> Void) {
        queue.sync {
            guard !closed else { return }
            closed = true
            pending = []
            consume = nil
            close()
        }
    }
}
