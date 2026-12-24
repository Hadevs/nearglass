import Nearglass
import SwiftUI

/// Runs the host and reacts to what the viewers send.
@MainActor
@Observable
final class Sharing {
    enum Subject: String, CaseIterable, Identifiable {
        case pond = "The pond window"
        case display = "The main display"

        var id: Self { self }
    }

    var subject = Subject.pond
    var pondWindow: CGWindowID?

    /// A new one for every start of the app. Pass `-code ...` as an argument to choose it.
    let code = UserDefaults.standard.string(forKey: "code") ?? SharedKey.randomCode()
    /// Any free one, or the one from the argument `-port ...`.
    private static let port = UInt16(exactly: UserDefaults.standard.integer(forKey: "port")).flatMap { $0 == 0 ? nil : $0 }
    private(set) var viewers: [HostedViewer] = []
    private(set) var problem: String?
    private(set) var ripples: [Ripple] = []

    private var running: Task<Void, Never>?

    /// Shares until the task is cancelled.
    func run() async {
        let earlier = running
        let current = Task {
            // Its port is free only once it has ended.
            await earlier?.value
            if !Task.isCancelled { await share() }
        }
        running = current
        await withTaskCancellationHandler { await current.value } onCancel: { current.cancel() }
    }

    private func share() async {
        problem = nil
        let source: ScreenSource
        switch subject {
        case .display:
            source = .mainDisplay
        case .pond:
            guard let pondWindow else { return }
            // Needs no Screen Recording permission, because it is a window of this app.
            source = .ownWindow(pondWindow)
        }

        var configuration = ScreenHost.Configuration()
        configuration.port = Self.port
        let host = ScreenHost(source: source, security: .code(code), configuration: configuration)
        let watching = Task { await watch(host.events) }
        defer {
            watching.cancel()
            viewers = []
        }
        do {
            try await host.run()
        } catch is CancellationError {
        } catch {
            problem = error.localizedDescription
        }
    }

    private func watch(_ events: AsyncStream<ScreenHost.Event>) async {
        for await event in events {
            switch event {
            case .listening:
                break
            case .connected(let viewer):
                problem = nil
                viewers.append(viewer)
                Task { await receiveTouches(from: viewer) }
            case .disconnected(let viewer, let error):
                viewers.removeAll { $0.id == viewer.id }
                problem = error?.localizedDescription
            }
        }
    }

    private func receiveTouches(from viewer: HostedViewer) async {
        for await message in viewer.messages {
            guard let touch = try? Touch(message: message), subject == .pond else { continue }
            addRipple(at: touch.location)
        }
    }

    func addRipple(at location: CGPoint) {
        let now = Date.now
        // A finger that moves makes a wave every now and then, not one per event.
        if let last = ripples.last, now.timeIntervalSince(last.start) < 0.12 { return }
        ripples.removeAll { now.timeIntervalSince($0.start) > Ripple.lifetime }
        ripples.append(Ripple(center: location, start: now))
    }
}
