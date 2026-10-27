import AVKit
import Combine
import SwiftUI

/// Owns the public AVKit PiP controller for the lifetime of a player session,
/// including when SwiftUI removes its original navigation destination.
@MainActor
final class PlayerPictureInPictureCoordinator: NSObject, ObservableObject, @preconcurrency AVPictureInPictureControllerDelegate {
    @Published private(set) var isPossible = false
    @Published private(set) var isActive = false
    var onTransition: ((PlayerPictureInPictureTransition) -> Void)?
    var onWillStop: (() -> Void)?
    var restoreInterface: ((@escaping (Bool) -> Void) -> Void)?
    var isRouteForeground: () -> Bool = { false }
    private let source = PictureInPictureSourceView()
    private let inlineCover = UIView()
    private var controller: AVPictureInPictureController?
    private var possibleObservation: NSKeyValueObservation?
    private var state = PlayerPictureInPictureState()
    private var pendingRestore: ((Bool) -> Void)?
    private var restoreID = UUID()
    private var restoreTimeout: Task<Void, Never>?
    private weak var scene: UIWindowScene?
    private var inlinePresentation = PlayerInlinePresentationState()
    private var isInlineCovered = false

    override init() {
        super.init()
        source.isUserInteractionEnabled = false
        source.playerLayer.videoGravity = .resizeAspect
        source.onWindowChanged = { [weak self] in self?.completeRestoreIfReady() }
        inlineCover.backgroundColor = .black
        inlineCover.isOpaque = true
        inlineCover.isUserInteractionEnabled = false
        inlineCover.isHidden = true
        NotificationCenter.default.addObserver(self, selector: #selector(sceneDidActivate),
                                               name: UIScene.didActivateNotification, object: nil)
    }
    deinit { NotificationCenter.default.removeObserver(self) }

    func attach(player: AVPlayer, to overlay: UIView, ownerID: UUID) {
        inlinePresentation.attach(ownerID: ownerID)
        if source.playerLayer.player !== player {
            reset(replaced: true)
            source.playerLayer.player = player
            if AVPictureInPictureController.isPictureInPictureSupported() {
                controller = AVPictureInPictureController(playerLayer: source.playerLayer)
                controller?.delegate = self
                controller?.canStartPictureInPictureAutomaticallyFromInline = true
                possibleObservation = controller?.observe(\.isPictureInPicturePossible, options: [.initial, .new]) { [weak self] controller, _ in
                    let possible = controller.isPictureInPicturePossible
                    Task { @MainActor [weak self] in
                        guard let self, self.controller === controller else { return }
                        self.isPossible = possible
                    }
                }
            }
        }
        if source.superview !== overlay {
            source.removeFromSuperview()
            source.translatesAutoresizingMaskIntoConstraints = false
            overlay.insertSubview(source, at: 0)
            NSLayoutConstraint.activate([
                source.leadingAnchor.constraint(equalTo: overlay.leadingAnchor),
                source.trailingAnchor.constraint(equalTo: overlay.trailingAnchor),
                source.topAnchor.constraint(equalTo: overlay.topAnchor),
                source.bottomAnchor.constraint(equalTo: overlay.bottomAnchor),
            ])
        }
        if inlineCover.superview !== overlay {
            inlineCover.removeFromSuperview()
            inlineCover.translatesAutoresizingMaskIntoConstraints = false
            overlay.addSubview(inlineCover)
            NSLayoutConstraint.activate([
                inlineCover.leadingAnchor.constraint(equalTo: overlay.leadingAnchor),
                inlineCover.trailingAnchor.constraint(equalTo: overlay.trailingAnchor),
                inlineCover.topAnchor.constraint(equalTo: overlay.topAnchor),
                inlineCover.bottomAnchor.constraint(equalTo: overlay.bottomAnchor),
            ])
        }
        inlineCover.isHidden = !isInlineCovered
        scene = overlay.window?.windowScene ?? scene
    }

    func detach(from overlay: UIView?) {
        guard source.superview === overlay else { return }
        source.removeFromSuperview()
        inlineCover.removeFromSuperview()
        // AVPictureInPictureController retains its real AVPlayerLayer source
        // across route removal. Do not invalidate it while PiP owns playback.
        if !state.isRetainingSession { reset() }
    }

    func toggle() {
        if state.isRetainingSession {
            restoreAndStop()
        } else if let controller, controller.isPictureInPicturePossible {
            begin(.manual)
            controller.startPictureInPicture()
        }
    }

    /// A new player's focus revokes the old PiP immediately; a late AVKit
    /// stop callback must never reclaim focus from the new session.
    func stopForReplacement() {
        guard state.isRetainingSession else { return }
        finishPendingRestore(false)
        state.willStop(replacing: true)
        onWillStop?()
        source.playerLayer.player?.pause()
        controller?.stopPictureInPicture()
    }

    func inlineDidAppear(ownerID: UUID) {
        inlinePresentation.appear(ownerID: ownerID)
        completeRestoreIfReady()
    }

    private func completeRestoreIfReady() {
        scene = source.window?.windowScene ?? scene
        guard pendingRestore != nil, inlinePresentation.isReady, isRouteForeground(), source.window != nil else { return }
        finishPendingRestore(true)
    }

    func inlineDidDisappear(ownerID: UUID? = nil) {
        inlinePresentation.disappear(ownerID: ownerID)
    }

    func reset(replaced: Bool = false) {
        finishPendingRestore(false)
        possibleObservation = nil
        controller?.delegate = nil
        controller?.stopPictureInPicture()
        controller = nil
        source.playerLayer.player = nil
        isInlineCovered = false
        inlineCover.isHidden = true
        isPossible = false
        if state.isRetainingSession {
            isActive = false
            onTransition?(.stopped(state.finish(replaced: replaced)))
        }
    }

    private func begin(_ mode: PlayerPictureInPictureState.Mode) {
        guard !state.isRetainingSession else { return }
        scene = source.window?.windowScene ?? scene
        state.begin(mode)
        isActive = true
        onTransition?(.started)
    }

    @objc private func sceneDidActivate(_ notification: Notification) {
        guard let activated = notification.object as? UIWindowScene,
              activated === scene, state.shouldRestoreOnForeground else { return }
        restoreAndStop()
    }

    private func restoreAndStop() {
        guard state.isRetainingSession, !state.isStopping else { return }
        let sessionID = state.sessionID
        requestRestore { [weak self] restored in
            guard let self, restored else { return }
            Task { @MainActor [weak self] in
                await Task.yield()
                guard let self, self.state.sessionID == sessionID,
                      self.state.isRetainingSession, !self.state.isStopping else { return }
                self.state.willStop()
                self.onWillStop?()
                self.controller?.stopPictureInPicture()
            }
        }
    }

    private func requestRestore(_ completion: @escaping (Bool) -> Void) {
        if let prior = pendingRestore {
            pendingRestore = { success in prior(success); completion(success) }
            return
        }
        guard let restoreInterface else { completion(false); return }
        let id = UUID()
        restoreID = id
        pendingRestore = completion
        restoreTimeout = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 3_000_000_000) } catch { return }
            self?.finishPendingRestore(false)
        }
        restoreInterface { [weak self] accepted in
            guard let self else { completion(false); return }
            guard self.restoreID == id, self.pendingRestore != nil else { return }
            if !accepted { self.finishPendingRestore(false); return }
            // Path acceptance is not UIKit appearance. Wait for the actual
            // player's completed appearance before acknowledging AVKit.
            self.completeRestoreIfReady()
        }
    }

    private func finishPendingRestore(_ success: Bool) {
        restoreTimeout?.cancel(); restoreTimeout = nil
        guard let completion = pendingRestore else { return }
        pendingRestore = nil
        restoreID = UUID()
        state.restored(success)
        completion(success)
    }

    func pictureInPictureControllerWillStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        guard pictureInPictureController === controller else { return }
        begin(.automatic)
    }
    func pictureInPictureControllerDidStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        guard pictureInPictureController === controller else { return }
        if state.isStopping {
            pictureInPictureController.stopPictureInPicture()
            return
        }
        isInlineCovered = true
        inlineCover.isHidden = false
    }
    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, failedToStartPictureInPictureWithError error: Error) {
        guard pictureInPictureController === controller else { return }
        isInlineCovered = false
        inlineCover.isHidden = true
        isActive = false
        onTransition?(.stopped(state.finish(failed: true)))
        AppLog.warning("player", "PiP 启动失败", metadata: ["error": error.localizedDescription])
    }
    func pictureInPictureControllerWillStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        guard pictureInPictureController === controller else { return }
        state.willStop()
        onWillStop?()
    }
    func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        guard pictureInPictureController === controller else { return }
        let reason = state.finish()
        isInlineCovered = false
        inlineCover.isHidden = true
        isActive = false
        onTransition?(.stopped(reason))
        if source.window == nil { reset() }
    }
    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController,
                                    restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
        guard pictureInPictureController === controller else { completionHandler(false); return }
        guard state.shouldRestoreInterface else { completionHandler(false); return }
        requestRestore(completionHandler)
    }
}

private final class PictureInPictureSourceView: UIView {
    var onWindowChanged: (() -> Void)?
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    override func didMoveToWindow() {
        super.didMoveToWindow()
        onWindowChanged?()
    }
}

struct PlayerToolbarPictureInPicture: View {
    @ObservedObject var coordinator: PlayerPictureInPictureCoordinator
    var body: some View {
        Button { coordinator.toggle() } label: {
            PlayerToolbarIcon(systemName: coordinator.isActive ? "pip.exit" : "pip.enter")
                .foregroundStyle(IbiliTheme.accent)
        }
        .tint(IbiliTheme.accent)
        .disabled(!coordinator.isPossible && !coordinator.isActive)
        .accessibilityLabel(coordinator.isActive ? "返回视频播放" : "开启小窗播放")
    }
}
