// The samples of the README, to be sure that they compile. Nothing here runs.
import Nearglass
import SwiftUI

#if os(macOS)
private func hostSample() async throws {
    let code = SharedKey.randomCode()      // show it to the user, for example "H7KQM-2XW9T"
    let host = ScreenHost(source: .mainDisplay, security: .code(code))
    try await host.run()                   // until the task is cancelled
}

private func messagesOnTheHost(_ host: ScreenHost) async {
    for await event in host.events {
        guard case .connected(let viewer) = event else { continue }
        Task {
            for await message in viewer.messages { print("\(viewer.name) sent \(message.count) bytes") }
        }
    }
}
#endif

private struct RemoteScreen: View {
    let code: String
    @State private var viewer: ScreenViewer?

    var body: some View {
        ZStack {
            if let viewer { ScreenView(viewer) }
        }
        .task(id: code) {
            let viewer = ScreenViewer(security: .code(code))
            self.viewer = viewer
            try? await viewer.stream(from: .nearby())
        }
    }
}

private struct TouchableScreen: View {
    let viewer: ScreenViewer

    var body: some View {
        GeometryReader { geometry in
            ScreenView(viewer)
                .onTapGesture { location in
                    guard case .streaming(let screen) = viewer.state,
                          let point = screen.screenPoint(at: location, in: geometry.size) else { return }
                    try? viewer.send(Data("tap \(Int(point.x)) \(Int(point.y))".utf8))
                }
        }
    }
}

private func flowSample(send: (EncodedFrame) -> Void) {
    var flow = FrameFlow(framesPerSecond: 60)

    // For every new picture:
    if flow.reserve() { /* encode it at flow.bitrate */ } else { /* skip it */ }

    // For every frame that leaves the encoder:
    func encoded(_ frame: EncodedFrame) {
        flow.sent(frame.id, byteCount: frame.data.count, isKeyframe: frame.isKeyframe)
        send(frame)
    }

    // For every confirmation from the other side:
    func confirmed(_ id: UInt32) {
        if let bitrate = flow.confirm(id).newBitrate { print("encode at \(bitrate) from now on") }
    }
}
