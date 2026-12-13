import SwiftUI
import AVFoundation

/// Lightweight danmaku controller that owns a `DanmakuCanvasView` and
/// connects it to the active player's media timeline.
///
/// Not an `ObservableObject` — the canvas materializes reusable Core
/// Animation layers inside an `AVSynchronizedLayer`, so danmaku movement
/// does not require SwiftUI body updates.
@MainActor
final class DanmakuController {
    private(set) var canvasView: DanmakuCanvasView?

    @discardableResult
    func prepareCanvas() -> DanmakuCanvasView {
        ensureCanvas()
        return canvasView!
    }

    func setItems(_ items: [DanmakuItemDTO]) {
        prepareCanvas().setItems(items)
    }

    func mergeItems(_ items: [DanmakuItemDTO]) {
        prepareCanvas().mergeItems(items)
    }

    func clear() {
        canvasView?.setItems([])
    }

    /// Inject a single danmaku item live, *without* refetching the
    /// track. Used by the local-echo path after a successful send so
    /// the user immediately sees their own bullet on screen — also
    /// flagged with `isSelf=true` so the renderer can frame it.
    func appendLocalEcho(_ item: DanmakuItemDTO) {
        prepareCanvas().appendLocalEcho(item)
    }

    func displayLive(_ items: some Sequence<DanmakuItemDTO>) {
        canvasView?.displayLive(items)
    }

    func attach(_ player: AVPlayer) {
        prepareCanvas().attach(player)
    }

    func detach() {
        canvasView?.detach()
    }

    private func ensureCanvas() {
        if canvasView == nil {
            canvasView = DanmakuCanvasView()
        }
    }
}

// MARK: - SwiftUI bridge

/// Hosts the `DanmakuCanvasView` inside the player's content overlay.
/// The opacity binding lets the player hide/show danmaku without
/// tearing down the canvas.
struct DanmakuOverlay: View {
    let controller: DanmakuController
    let opacity: Double

    var body: some View {
        DanmakuCanvasRepresentable(controller: controller)
            .opacity(opacity)
            .allowsHitTesting(false)
    }
}

private struct DanmakuCanvasRepresentable: UIViewRepresentable {
    let controller: DanmakuController

    func makeUIView(context: Context) -> UIView {
        let container = UIView()
        container.backgroundColor = .clear
        container.isUserInteractionEnabled = false
        if let canvas = controller.canvasView {
            canvas.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(canvas)
            NSLayoutConstraint.activate([
                canvas.leadingAnchor.constraint(equalTo: container.leadingAnchor),
                canvas.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                canvas.topAnchor.constraint(equalTo: container.topAnchor),
                canvas.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            ])
        }
        return container
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        guard let canvas = controller.canvasView else { return }
        if canvas.superview !== uiView {
            canvas.translatesAutoresizingMaskIntoConstraints = false
            uiView.addSubview(canvas)
            NSLayoutConstraint.activate([
                canvas.leadingAnchor.constraint(equalTo: uiView.leadingAnchor),
                canvas.trailingAnchor.constraint(equalTo: uiView.trailingAnchor),
                canvas.topAnchor.constraint(equalTo: uiView.topAnchor),
                canvas.bottomAnchor.constraint(equalTo: uiView.bottomAnchor),
            ])
        }
    }
}
