import AVKit
import Combine
import SwiftUI

/// Owns the public AVKit PiP controller for the lifetime of a player session,
/// including when SwiftUI removes its original navigation destination.
@MainActor
final class PlayerPictureInPictureCoordinator: NSObject, ObservableObject, @preconcurrency AVPictureInPictureControllerDelegate {
    @Published private(set) var isPossible = false
    @Published private(set) var isActive = false
    @Published private(set) var isCasting = false
    @Published private(set) var isMirroring = false
    var isFloating: Bool { state.mode == .floating }
    private var automatic = PlayerAutoPiPSettings()
    private var routeObservation: NSKeyValueObservation?
    private var screenObservation: AnyCancellable?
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

    func attach(player: AVPlayer, in host: PlayerInlineHostController, overlay: UIView, ownerID: UUID) {
        inlinePresentation.attach(ownerID: ownerID)
        if source.playerLayer.player !== player {
            reset(replaced: true)
            source.playerLayer.player = player
            if AVPictureInPictureController.isPictureInPictureSupported() {
                controller = AVPictureInPictureController(playerLayer: source.playerLayer)
                controller?.delegate = self
                possibleObservation = controller?.observe(\.isPictureInPicturePossible, options: [.initial, .new]) { [weak self] controller, _ in
                    let possible = controller.isPictureInPicturePossible
                    Task { @MainActor [weak self] in
                        guard let self, self.controller === controller else { return }
                        self.isPossible = possible
                    }
                }
            }
            routeObservation = player.observe(\.isExternalPlaybackActive, options: [.initial, .new]) { [weak self] player, _ in
                Task { @MainActor [weak self] in
                    guard let self, self.source.playerLayer.player === player else { return }
                    self.refreshRoute()
                }
            }
            screenObservation = NotificationCenter.default.publisher(for: UIScreen.capturedDidChangeNotification)
                .merge(with: NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification))
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.refreshRoute() }
            applyAutomaticStart()
        }
        if source.superview !== host.view {
            source.removeFromSuperview()
            source.frame = host.view.bounds
            source.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            host.view.insertSubview(source, at: 0)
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

    func detach(from host: PlayerInlineHostController) {
        guard source.superview === host.view else { return }
        source.removeFromSuperview()
        inlineCover.removeFromSuperview()
        // AVPictureInPictureController retains its real AVPlayerLayer source
        // across route removal. Do not invalidate it while PiP owns playback.
        if !state.isRetainingSession { reset() }
    }

    func updateAutomaticStart(_ settings: PlayerAutoPiPSettings) {
        automatic = settings
        applyAutomaticStart()
    }

    private var hasMirroredScreen: Bool {
        // A mirroring display has no app-owned UIWindowScene. isCaptured
        // alone would also turn screen recording into a casting session.
        let screen = source.window?.windowScene?.screen ?? scene?.screen ?? UIScreen.main
        return UIScreen.screens.contains { $0.mirrored === screen }
    }

    private func refreshRoute() {
        let external = source.playerLayer.player?.isExternalPlaybackActive == true
        if isCasting != external { isCasting = external }
        let mirrored = hasMirroredScreen
        if isMirroring != mirrored { isMirroring = mirrored }
        applyAutomaticStart()
    }

    private func applyAutomaticStart() {
        let enabled = automatic.enabled(externalPlayback: source.playerLayer.player?.isExternalPlaybackActive == true,
                                        mirrored: hasMirroredScreen)
        controller?.canStartPictureInPictureAutomaticallyFromInline = enabled && !isFloating
    }

    func startFloatingIfEnabled() {
        guard !state.isRetainingSession, let player = source.playerLayer.player,
              automatic.enabled(externalPlayback: player.isExternalPlaybackActive, mirrored: hasMirroredScreen) else { return }
        begin(.floating)
    }

    func toggle(onMinimize: () -> Void) {
        if state.isRetainingSession {
            restoreAndStop()
        } else if source.playerLayer.player?.isExternalPlaybackActive == true || hasMirroredScreen {
            // A video receiver may own decoding. Keep that exact player and
            // proxy session alive even when AVKit cannot start a local PiP.
            begin(.floating)
            onMinimize()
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
        if isFloating { finishFloating() } else { controller?.stopPictureInPicture() }
    }

    func closeFloating() {
        guard isFloating else { return }
        finishPendingRestore(false)
        state.willStop()
        onWillStop?()
        finishFloating()
    }

    private func finishFloating(restored: Bool = false) {
        guard isFloating else { return }
        if restored { state.restored(true) }
        let reason = state.finish()
        isActive = false
        applyAutomaticStart()
        onTransition?(.stopped(reason))
        if source.superview == nil { reset() }
    }

    func inlineDidAppear(ownerID: UUID) {
        inlinePresentation.appear(ownerID: ownerID)
        completeRestoreIfReady()
    }

    private func completeRestoreIfReady() {
        scene = source.window?.windowScene ?? scene
        guard inlinePresentation.isReady, isRouteForeground() else { return }
        // UIKit appearance can precede attachment when a page is rebuilt.
        if isFloating, !state.isStopping, source.superview != nil {
            finishPendingRestore(true)
            finishFloating(restored: true)
        } else if pendingRestore != nil, source.window != nil {
            finishPendingRestore(true)
        }
    }

    func inlineDidDisappear(ownerID: UUID? = nil) {
        inlinePresentation.disappear(ownerID: ownerID)
    }

    func reset(replaced: Bool = false) {
        finishPendingRestore(false)
        possibleObservation = nil
        routeObservation = nil
        screenObservation = nil
        isCasting = false
        isMirroring = false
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
        applyAutomaticStart()
        isActive = true
        onTransition?(.started)
    }

    @objc private func sceneDidActivate(_ notification: Notification) {
        guard let activated = notification.object as? UIWindowScene,
              activated === scene, state.shouldRestoreOnForeground else { return }
        restoreAndStop()
    }

    func restoreAndStop() {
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
                if self.isFloating { self.finishFloating(restored: true) }
                else { self.controller?.stopPictureInPicture() }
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
        guard pictureInPictureController === controller, !isFloating else { return }
        begin(.automatic)
    }
    func pictureInPictureControllerDidStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        guard pictureInPictureController === controller, !isFloating else { return }
        if state.isStopping {
            pictureInPictureController.stopPictureInPicture()
            return
        }
        isInlineCovered = true
        inlineCover.isHidden = false
    }
    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, failedToStartPictureInPictureWithError error: Error) {
        guard pictureInPictureController === controller, !isFloating else { return }
        isInlineCovered = false
        inlineCover.isHidden = true
        isActive = false
        onTransition?(.stopped(state.finish(failed: true)))
        AppLog.warning("player", "PiP 启动失败", metadata: ["error": error.localizedDescription])
    }
    func pictureInPictureControllerWillStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        guard pictureInPictureController === controller, !isFloating else { return }
        state.willStop()
        onWillStop?()
    }
    func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        guard pictureInPictureController === controller, !isFloating else { return }
        let reason = state.finish()
        isInlineCovered = false
        inlineCover.isHidden = true
        isActive = false
        onTransition?(.stopped(reason))
        if source.window == nil { reset() }
    }
    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController,
                                    restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
        guard pictureInPictureController === controller, !isFloating else { completionHandler(false); return }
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
    var onMinimize: () -> Void
    var body: some View {
        Button { coordinator.toggle(onMinimize: onMinimize) } label: {
            PlayerToolbarIcon(systemName: coordinator.isActive ? "pip.exit" : "pip.enter")
                .foregroundStyle(IbiliTheme.accent)
        }
        .tint(IbiliTheme.accent)
        .disabled(!coordinator.isPossible && !coordinator.isActive && !coordinator.isCasting && !coordinator.isMirroring)
        .accessibilityLabel(coordinator.isActive ? "返回视频播放" : "开启小窗播放")
    }
}
