import UIKit

/// AVKit's content overlay can report zero top inset while its fullscreen
/// window still has a camera cutout. Use the actual window's safe-area boundary
/// in local coordinates; inline players below that boundary keep their height.
@MainActor
final class PlayerDanmakuOverlayView: UIView {
    private let canvas: DanmakuCanvasView

    init(canvas: DanmakuCanvasView) {
        self.canvas = canvas
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        translatesAutoresizingMaskIntoConstraints = false
        canvas.translatesAutoresizingMaskIntoConstraints = true
        addSubview(canvas)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        setNeedsLayout()
    }

    override func safeAreaInsetsDidChange() {
        super.safeAreaInsetsDidChange()
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // AVKit may reserve space for transport controls in the overlay's
        // own safe area. Only the window boundary protects a physical cutout.
        let top = window.map { window -> CGFloat in
            let band = CGRect(x: window.bounds.minX, y: window.bounds.minY,
                              width: window.bounds.width, height: window.safeAreaInsets.top)
            let overlap = convert(bounds, to: window).intersection(band)
            guard !overlap.isEmpty else { return 0 }
            return min(bounds.height, overlap.height)
        } ?? 0
        let target = CGRect(x: bounds.minX, y: bounds.minY + top, width: bounds.width, height: max(0, bounds.height - top))
        if canvas.frame != target { canvas.frame = target }
    }
}
