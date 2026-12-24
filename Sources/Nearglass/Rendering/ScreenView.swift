import AVFoundation
import SwiftUI

/// Shows what a ``ScreenViewer`` receives, as large as fits.
///
/// Show a viewer in one `ScreenView` at a time: with two, the one that came last has the picture.
public struct ScreenView {
    private let viewer: ScreenViewer

    public init(_ viewer: ScreenViewer) {
        self.viewer = viewer
    }
}

#if os(macOS)
extension ScreenView: NSViewRepresentable {
    public func makeNSView(context: Context) -> LayerHostView { LayerHostView() }

    public func updateNSView(_ view: LayerHostView, context: Context) { view.show(viewer.displayLayer) }

    /// Keeps a layer at its own size.
    public final class LayerHostView: NSView {
        private var content: CALayer?

        func show(_ content: CALayer) {
            guard content !== self.content || content.superlayer !== layer else { return }
            // A layer that has moved on to another view stays there.
            if let old = self.content, old !== content, old.superlayer === layer { old.removeFromSuperlayer() }
            wantsLayer = true
            self.content = content
            layer?.addSublayer(content)
            needsLayout = true
        }

        public override func layout() {
            super.layout()
            // The picture may be in another view by now.
            if let content, content.superlayer === layer { content.setFrameWithoutAnimation(bounds) }
        }
    }
}
#else
extension ScreenView: UIViewRepresentable {
    public func makeUIView(context: Context) -> LayerHostView { LayerHostView() }

    public func updateUIView(_ view: LayerHostView, context: Context) { view.show(viewer.displayLayer) }

    /// Keeps a layer at its own size.
    public final class LayerHostView: UIView {
        private var content: CALayer?

        func show(_ content: CALayer) {
            guard content !== self.content || content.superlayer !== layer else { return }
            // A layer that has moved on to another view stays there.
            if let old = self.content, old !== content, old.superlayer === layer { old.removeFromSuperlayer() }
            self.content = content
            layer.addSublayer(content)
            setNeedsLayout()
        }

        public override func layoutSubviews() {
            super.layoutSubviews()
            // The picture may be in another view by now.
            if let content, content.superlayer === layer { content.setFrameWithoutAnimation(bounds) }
        }
    }
}
#endif

private extension CALayer {
    func setFrameWithoutAnimation(_ frame: CGRect) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        self.frame = frame
        CATransaction.commit()
    }
}
