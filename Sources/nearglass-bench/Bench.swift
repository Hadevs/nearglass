#if os(macOS)
import AppKit
import Nearglass
import QuartzCore

@main
enum Bench {
    private static let patience: Duration = .seconds(20)
    /// The first seconds go into finding the bitrate.
    private static let warmUp: Duration = .seconds(2)

    @MainActor
    static func main() async {
        do {
            let options = try Options(Array(CommandLine.arguments.dropFirst()))
            NSApplication.shared.setActivationPolicy(.accessory)
            try await run(options)
        } catch {
            FileHandle.standardError.write(Data("\(error)\n".utf8))
            exit(1)
        }
    }

    @MainActor
    private static func run(_ options: Options) async throws {
        let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .latencyCritical, .idleDisplaySleepDisabled], reason: "measuring")
        defer { ProcessInfo.processInfo.endActivity(activity) }
        let window = ClockWindow(size: options.size, isCalm: options.isCalm)
        defer { window.close() }

        var configuration = ScreenHost.Configuration(isAdvertised: false)
        configuration.capture.maximumDimension = options.maximumDimension
        if !options.hasFlow { configuration.flow = .init(bitrate: 20_000_000...20_000_000, framesInFlight: 10_000...10_000) }
        let key = SharedKey.random()
        let host = ScreenHost(source: .ownWindow(window.windowID), security: .key(key), configuration: configuration)
        let hosting = Task { try await host.run() }
        defer { hosting.cancel() }

        guard let port = await listeningPort(of: host) else { return try await hosting.value }
        let link = try SlowLink(to: port)
        let address = HostAddress.host("127.0.0.1", port: options.linkMegabits == nil ? port : try await link.start())

        let sink = MeasuringSink(pointSize: options.size)
        let viewer = ScreenViewer(security: .key(key), name: "bench", sink: sink)
        let viewing = Task { try await viewer.stream(from: address) }
        defer { viewing.cancel() }

        let connecting = ContinuousClock.now
        while sink.frames.isEmpty {
            guard connecting.duration(to: .now) < patience else { throw UsageError(description: "no picture after \(patience)") }
            if case .failed = viewer.state { return try await viewing.value }
            try await Task.sleep(for: .milliseconds(5))
        }
        print("start       first frame after \(Int(connecting.duration(to: .now) / .milliseconds(1))) ms")
        try await Task.sleep(for: warmUp)
        guard case .streaming(let screen) = viewer.state else { return try await viewing.value }
        let start = CACurrentMediaTime()
        if let megabits = options.linkMegabits {
            try await Task.sleep(for: .seconds(options.seconds / 3))
            link.limit(megabits: megabits)
            try await Task.sleep(for: .seconds(options.seconds / 3))
            link.limit(megabits: nil)
            try await Task.sleep(for: .seconds(options.seconds / 3))
        } else {
            try await Task.sleep(for: .seconds(options.seconds))
        }
        let end = CACurrentMediaTime()
        let report = Report(
            options: options, screen: screen, start: start, end: end,
            draws: window.draws.filter { $0 >= start && $0 <= end }, frames: sink.frames.filter { $0.time >= start && $0.time <= end })
        print(report.text)
        if let csv = options.csv { try report.csv.write(toFile: csv, atomically: true, encoding: .utf8) }
        guard report.longestPause < 0.1 else {
            throw UsageError(description: "The system did not draw the window all the time, so the clock stood still and the ages are wrong. Run it again.")
        }
    }

    private static func listeningPort(of host: ScreenHost) async -> UInt16? {
        for await case .listening(let port) in host.events { return port }
        return nil
    }
}
#else
@main
enum Bench {
    static func main() { print("nearglass-bench needs a Mac.") }
}
#endif
