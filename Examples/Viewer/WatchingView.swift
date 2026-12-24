import Nearglass
import SwiftUI

struct WatchingView: View {
    let viewer: ScreenViewer
    let close: () -> Void

    var body: some View {
        GeometryReader { geometry in
            ScreenView(viewer)
                .gesture(DragGesture(minimumDistance: 0).onChanged { touch($0.location, in: geometry.size) })
        }
        .background(.black)
        .ignoresSafeArea()
        .overlay { message }
        .overlay(alignment: .topTrailing) { closeButton }
        .overlay(alignment: .bottomTrailing) { statistics }
        .persistentSystemOverlays(.hidden)
        .task { await stayConnected() }
    }

    /// The Mac on this network, or the one from the arguments `-host ... -port ...`. In the
    /// simulator, `-host 127.0.0.1` gets around the firewall of the Mac.
    private static var address: HostAddress {
        let arguments = UserDefaults.standard
        guard let host = arguments.string(forKey: "host"), let port = UInt16(exactly: arguments.integer(forKey: "port")) else { return .nearby() }
        return .host(host, port: port)
    }

    /// Tries again after a pause, for as long as the view is there.
    private func stayConnected() async {
        while !Task.isCancelled {
            try? await viewer.stream(from: Self.address)
            try? await Task.sleep(for: .seconds(2))
        }
    }

    private func touch(_ location: CGPoint, in size: CGSize) {
        guard case .streaming(let screen) = viewer.state,
              let point = screen.screenPoint(at: location, in: size),
              let message = try? Touch(location: point).message else { return }
        try? viewer.send(message)
    }

    @ViewBuilder private var message: some View {
        switch viewer.state {
        case .streaming:
            EmptyView()
        case .idle, .connecting:
            ProgressView("Looking for the Mac")
        case .failed(let reason):
            Label(reason, systemImage: "exclamationmark.triangle")
                .padding()
                .background(.regularMaterial, in: .rect(cornerRadius: 12))
        }
    }

    private var closeButton: some View {
        Button("Close", systemImage: "xmark", action: close)
            .labelStyle(.iconOnly)
            .buttonStyle(.bordered)
            .buttonBorderShape(.circle)
            .padding()
    }

    @ViewBuilder private var statistics: some View {
        if case .streaming = viewer.state {
            let statistics = viewer.statistics
            HStack(spacing: 12) {
                Text("\(Int(statistics.framesPerSecond.rounded())) fps")
                Text("\(Double(statistics.bitsPerSecond) / 1_000_000, format: .number.precision(.fractionLength(1))) Mbit/s")
            }
            .font(.footnote.monospacedDigit())
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(.regularMaterial, in: .capsule)
            .padding()
        }
    }
}
