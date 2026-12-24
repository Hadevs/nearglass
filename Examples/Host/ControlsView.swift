import SwiftUI

struct ControlsView: View {
    @Bindable var sharing: Sharing
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Type this code in the viewer")
                    .foregroundStyle(.secondary)
                Text(sharing.code)
                    .font(.system(size: 34, weight: .semibold, design: .monospaced))
                    .textSelection(.enabled)
            }

            Picker("Share", selection: $sharing.subject) {
                ForEach(Sharing.Subject.allCases) { Text($0.rawValue) }
            }

            Divider()

            if let problem = sharing.problem {
                Label(problem, systemImage: "exclamationmark.triangle")
                    .fixedSize(horizontal: false, vertical: true)
            }
            if sharing.viewers.isEmpty {
                Label("Nobody is watching", systemImage: "eye.slash")
                    .foregroundStyle(.secondary)
            }
            ForEach(sharing.viewers) { viewer in
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    LabeledContent {
                        Text("\(Int(viewer.statistics.framesPerSecond.rounded())) fps")
                            .monospacedDigit()
                    } label: {
                        Label(viewer.name, systemImage: "eye")
                    }
                }
            }
        }
        .padding(24)
        .frame(width: 380)
        .onAppear { openWindow(id: "water") }
        // Starts again when another subject is chosen, or once the pond has a window.
        .task(id: [sharing.subject.rawValue, String(sharing.pondWindow ?? 0)]) { await sharing.run() }
    }
}
