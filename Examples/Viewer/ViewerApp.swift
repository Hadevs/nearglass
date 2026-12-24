import Nearglass
import SwiftUI

@main
struct ViewerApp: App {
    @AppStorage("code") private var code = ""
    @State private var viewer: ScreenViewer?

    var body: some Scene {
        WindowGroup {
            Group {
                if let viewer {
                    WatchingView(viewer: viewer) { self.viewer = nil }
                } else {
                    CodeView(code: $code) { viewer = ScreenViewer(security: .code(code)) }
                }
            }
            .preferredColorScheme(.dark)
        }
    }
}

private struct CodeView: View {
    @Binding var code: String
    let connect: () -> Void

    var body: some View {
        VStack(spacing: 20) {
            Text("Code from the Mac")
                .font(.headline)
            TextField("ABCDE-FGHJK", text: $code)
                .font(.system(.largeTitle, design: .monospaced))
                .multilineTextAlignment(.center)
                .textInputAutocapitalization(.characters)
                .autocorrectionDisabled()
                .onSubmit(connect)
            Button("Connect", action: connect)
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
        }
        .padding()
    }
}
