import os

/// Keeps the newest elements until somebody reads them.
///
/// An `AsyncStream` is over once the task that reads it is cancelled, and a SwiftUI view
/// cancels its tasks whenever it disappears. A stream of a relay ends as well, but the
/// next one goes on where it stopped.
final class Relay<Element: Sendable>: Sendable {
    private struct State {
        var elements: [Element] = []
        var readers: [(id: Int, continuation: CheckedContinuation<Element?, Never>)] = []
        var lastReader = 0
        var isFinished = false
    }

    private let limit: Int
    private let state = OSAllocatedUnfairLock(uncheckedState: State())

    init(limit: Int) {
        self.limit = limit
    }

    func stream() -> AsyncStream<Element> {
        AsyncStream { await self.next() }
    }

    func yield(_ element: Element) {
        let reader: CheckedContinuation<Element?, Never>? = state.withLock { state in
            guard !state.isFinished else { return nil }
            guard state.readers.isEmpty else { return state.readers.removeFirst().continuation }
            if state.elements.count == limit { state.elements.removeFirst() }
            state.elements.append(element)
            return nil
        }
        reader?.resume(returning: element)
    }

    /// What is still waiting can be read, then the streams end.
    func finish() {
        let readers = state.withLock { state in
            state.isFinished = true
            defer { state.readers = [] }
            return state.readers.map(\.continuation)
        }
        for reader in readers { reader.resume(returning: nil) }
    }

    private func next() async -> Element? {
        let id = state.withLock { state in
            state.lastReader += 1
            return state.lastReader
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let answer: Element?? = state.withLock { state in
                    // The handler below runs after the flag is set. Either it finds the
                    // reader, or the flag is seen here.
                    if Task.isCancelled { return .some(nil) }
                    if !state.elements.isEmpty { return state.elements.removeFirst() }
                    if state.isFinished { return .some(nil) }
                    state.readers.append((id, continuation))
                    return .none
                }
                if let answer { continuation.resume(returning: answer) }
            }
        } onCancel: {
            let reader: CheckedContinuation<Element?, Never>? = state.withLock { state in
                guard let index = state.readers.firstIndex(where: { $0.id == id }) else { return nil }
                return state.readers.remove(at: index).continuation
            }
            reader?.resume(returning: nil)
        }
    }
}
