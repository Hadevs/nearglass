import Testing
@testable import Nearglass

@Suite(.timeLimit(.minutes(1)))
struct RelayTests {
    @Test func whatCameBeforeTheReaderIsNotLost() async {
        let relay = Relay<Int>(limit: 10)
        for number in 1...3 { relay.yield(number) }
        relay.finish()
        relay.yield(4)
        #expect(await relay.stream().reduce(into: []) { $0.append($1) } == [1, 2, 3])
    }

    @Test func onlyTheNewestAreKept() async {
        let relay = Relay<Int>(limit: 2)
        for number in 1...5 { relay.yield(number) }
        relay.finish()
        #expect(await relay.stream().reduce(into: []) { $0.append($1) } == [4, 5])
    }

    /// What a SwiftUI view does that disappears and comes back.
    @Test func nextReaderGoesOnWhereACancelledOneStopped() async throws {
        let relay = Relay<Int>(limit: 100), first = Recorder<Int>(), second = Recorder<Int>()
        let reading = Task { for await number in relay.stream() { first.add(number) } }
        for number in 0..<10 { relay.yield(number) }
        try await eventually("the first reader has them") { first.count == 10 }
        reading.cancel()
        await reading.value

        for number in 10..<20 { relay.yield(number) }
        let again = Task { for await number in relay.stream() { second.add(number) } }
        try await eventually("the second one has the rest") { second.count == 10 }
        #expect(first.all + second.all == Array(0..<20))
        relay.finish()
        await again.value
    }

    @Test func nothingIsLostOrStuckWhenReadersComeAndGo() async throws {
        let relay = Relay<Int>(limit: 100_000), seen = Recorder<Int>()
        let writing = Task.detached {
            for number in 0..<20_000 {
                relay.yield(number)
                if number % 50 == 0 { await Task.yield() }
            }
            relay.finish()
        }
        while seen.count < 20_000 {
            let reading = Task.detached { for await number in relay.stream() { seen.add(number) } }
            try await Task.sleep(for: .microseconds(200))
            reading.cancel()
            await reading.value
        }
        await writing.value
        #expect(seen.all == Array(0..<20_000))
    }
}
