import SwiftUI

@main
struct HostApp: App {
    @State private var sharing = Sharing()

    var body: some Scene {
        Window("Pond Host", id: "controls") {
            ControlsView(sharing: sharing)
        }
        .windowResizability(.contentSize)

        Window("Pond", id: "water") {
            PondView(ripples: sharing.ripples)
                .background(WindowReader { sharing.pondWindow = $0 })
                .onContinuousHover { phase in
                    if case .active(let location) = phase { sharing.addRipple(at: location) }
                }
        }
        .windowStyle(.hiddenTitleBar)
        // The shape of a phone.
        .defaultSize(width: 1040, height: 480)
    }
}

/// Finds out which window a view is in.
private struct WindowReader: NSViewRepresentable {
    let found: @MainActor (CGWindowID) -> Void

    func makeNSView(context: Context) -> ReaderView { ReaderView(found: found) }
    func updateNSView(_ view: ReaderView, context: Context) {}

    final class ReaderView: NSView {
        private let found: @MainActor (CGWindowID) -> Void

        init(found: @escaping @MainActor (CGWindowID) -> Void) {
            self.found = found
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("not used") }

        override func viewDidMoveToWindow() {
            if let window { found(CGWindowID(window.windowNumber)) }
        }
    }
}
