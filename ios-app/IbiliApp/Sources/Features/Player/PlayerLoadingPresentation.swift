import AVFoundation
import AVKit
import CoreImage
import os
import SwiftUI
import UIKit

/// Counts upstream audio and video bytes for one player session. Disk and
/// memory hits bypass the network receiver and do not contribute.
final class PlayerTransferMeter: Sendable {
    private let total = OSAllocatedUnfairLock(initialState: Int64(0))

    func record(_ count: Int) {
        total.withLock { $0 += Int64(count) }
    }

    var receivedBytes: Int64 { total.withLock { $0 } }
}

/// Only the loading indicator observes these updates, keeping the rest of
/// the page and its AVKit bridge out of the sampling loop.
@MainActor
final class PlayerLoadingPresentation: ObservableObject {
    @Published private(set) var isBuffering = false
    @Published private(set) var statusText = ""

    private var sampleTask: Task<Void, Never>?
    private var isSamplingOffline = false
    private var sourceKey: String?

    func begin(meter: PlayerTransferMeter, isOffline: Bool, sourceKey: String) {
        guard !isBuffering || isSamplingOffline != isOffline || self.sourceKey != sourceKey else { return }
        stop()
        isBuffering = true
        isSamplingOffline = isOffline
        self.sourceKey = sourceKey
        statusText = isOffline ? "读取本地缓存…" : "正在加载视频…"
        guard !isOffline else { return }
        sampleTask = Task { [weak self, start = meter.receivedBytes] in
            var previousBytes = start
            var previousTime = ContinuousClock.now
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) }
                catch { return }
                guard let self else { return }
                let now = ContinuousClock.now
                let received = meter.receivedBytes
                let elapsed = (now - previousTime).components
                let seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
                let speed = Double(received - previousBytes) / max(0.1, seconds)
                previousTime = now
                previousBytes = received
                let label = speed > 0 ? Self.formatSpeed(speed) : "正在加载视频…"
                if self.statusText != label { self.statusText = label }
            }
        }
    }

    func stop() {
        sampleTask?.cancel()
        sampleTask = nil
        sourceKey = nil
        if isBuffering { isBuffering = false }
    }

    private static func formatSpeed(_ value: Double) -> String {
        if value >= 1_000_000 { return String(format: "%.1f MB/s", value / 1_000_000) }
        if value >= 1_000 { return String(format: "%.0f KB/s", value / 1_000) }
        return String(format: "%.0f B/s", value)
    }
}

/// Retains the most recent AVKit image while a replacement item is being
/// prepared. AVPlayerViewController remains the live playback surface.
@MainActor
final class PlayerFrameDisplayState: ObservableObject {
    @Published private(set) var snapshot: UIView?
    @Published private(set) var retainedFrame: UIImage?
    @Published private(set) var hasRenderedFrame = false
    weak var playerViewController: AVPlayerViewController?
    private var visibleController: AVPlayerViewController? {
        guard let controller = playerViewController, controller.viewIfLoaded?.window != nil else { return nil }
        return controller
    }

    func isDisplaying(_ player: AVPlayer) -> Bool {
        guard let controller = visibleController else { return false }
        return controller.player === player && controller.isReadyForDisplay
    }

    func needsFrame(for player: AVPlayer) -> Bool {
        guard let controller = visibleController, controller.player == nil || controller.player === player else {
            return false
        }
        return !isDisplaying(player)
    }

    func reconnectIfNeeded(_ player: AVPlayer) {
        guard needsFrame(for: player), let controller = visibleController else { return }
        controller.player = nil
        controller.player = player
    }

    func attach(_ viewController: AVPlayerViewController) {
        playerViewController = viewController
    }

    func retainLastFrame(_ buffer: CVPixelBuffer?) {
        guard let buffer else { return }
        // Wrap the decoder's image only when recovery needs it. AVKit
        // continues to render the original video at its original quality.
        retainedFrame = UIImage(ciImage: CIImage(cvPixelBuffer: buffer))
    }

    func prepareForReplacement() {
        if retainedFrame == nil, hasRenderedFrame, playerViewController?.isReadyForDisplay == true,
           let view = playerViewController?.viewIfLoaded, view.window != nil,
           view.bounds.width > 1,
           view.bounds.height > 1 {
            snapshot?.removeFromSuperview()
            snapshot = view.snapshotView(afterScreenUpdates: false)
        }
        if hasRenderedFrame { hasRenderedFrame = false }
    }

    func didRenderFrame() {
        if !hasRenderedFrame { hasRenderedFrame = true }
        removeRetainedFrame()
    }

    func clear() {
        if hasRenderedFrame { hasRenderedFrame = false }
        removeRetainedFrame()
    }

    private func removeRetainedFrame() {
        if retainedFrame != nil { retainedFrame = nil }
        if snapshot != nil {
            snapshot?.removeFromSuperview()
            snapshot = nil
        }
    }
}

private struct PlayerFrameSnapshotSurface: UIViewRepresentable {
    let snapshot: UIView

    func makeUIView(context: Context) -> UIView {
        let container = UIView()
        container.clipsToBounds = true
        snapshot.frame = container.bounds
        snapshot.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        container.addSubview(snapshot)
        return container
    }

    func updateUIView(_ container: UIView, context: Context) {
        if snapshot.superview !== container {
            container.subviews.forEach { $0.removeFromSuperview() }
            snapshot.frame = container.bounds
            snapshot.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            container.addSubview(snapshot)
        }
    }

    static func dismantleUIView(_ container: UIView, coordinator: ()) {
        container.subviews.forEach { $0.removeFromSuperview() }
    }
}

struct PlayerLoadingOverlay: View {
    let isCasting: Bool
    let hasError: Bool
    let cover: String
    let isLoading: Bool
    let isItemReady: Bool
    let isPreparingItem: Bool
    @ObservedObject var presentation: PlayerLoadingPresentation
    @ObservedObject var displayState: PlayerFrameDisplayState

    private var isVisible: Bool {
        !hasError && !isCasting && (isLoading || isPreparingItem || !isItemReady || presentation.isBuffering)
    }

    var body: some View {
        Group {
            if isVisible {
                ZStack {
                    if let frame = displayState.retainedFrame {
                        Image(uiImage: frame)
                            .resizable()
                            .scaledToFit()
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else if let snapshot = displayState.snapshot {
                        PlayerFrameSnapshotSurface(snapshot: snapshot)
                    } else if !displayState.hasRenderedFrame, !cover.isEmpty {
                        GeometryReader { geometry in
                            RemoteImage(url: cover, contentMode: .fit,
                                        targetPointSize: CGSize(width: 320, height: 180), quality: 85)
                                .frame(width: geometry.size.width, height: geometry.size.height)
                        }
                    }
                    Color.black.opacity(0.58)
                    VStack(spacing: 8) {
                        ProgressView().tint(.white)
                        Text(presentation.isBuffering ? presentation.statusText : "正在加载视频…")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.white.opacity(0.9))
                    }
                }
                .transition(.opacity)
                .accessibilityElement(children: .combine)
                .accessibilityLabel("视频加载中")
            }
        }
        .allowsHitTesting(false)
        .animation(.easeOut(duration: 0.18), value: isVisible)
    }
}
