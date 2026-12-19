import AVKit
import Combine
import SwiftUI

/// Owns the public AVKit PiP controller for the lifetime of a player session,
/// including when SwiftUI removes its original navigation destination.
@MainActor
final class PlayerPictureInPictureCoordinator: NSObject, ObservableObject, @preconcurrency AVPictureInPictureControllerDelegate {
    @Published private(set) var isPossible = false
    @Published private(set) var isActive = false
    var onCastingChanged: (() -> Void)?
    @Published private(set) var isCasting = false {
        didSet { if isCasting != oldValue { onCastingChanged?() } }
    }
    @Published private(set) var isMirroring = false
    var isFloating: Bool { state.mode == .floating }
    var canHandOffCastPlayer: Bool {
        isCasting && (isFloating || (isActive && castSource != nil)) && !state.isStopping && pendingRestore == nil && source.superview == nil
    }
    private var automatic = PlayerAutoPiPSettings()
    // A receiver owns the video during AirPlay. Its controls need the player,
    // not a second render target or an idle AVKit PiP controller.
    private weak var observedPlayer: AVPlayer?
    private var routeObservation: NSKeyValueObservation?
    private var screenObservation: AnyCancellable?
    var onTransition: ((PlayerPictureInPictureTransition) -> Void)?
    var onWillStop: (() -> Void)?
    var restoreInterface: ((@escaping (Bool) -> Void) -> Void)?
    var isRouteForeground: () -> Bool = { false }
    private let source = PictureInPictureSourceView()
    private var allowsNativeSource = false
    private let inlineCover = UIView()
    private var controller: AVPictureInPictureController?
    private var castSource: CastPictureInPictureSource?
    var castTitle: () -> String = { "" }
    var onCastPlayback: ((Bool) -> Void)?
    var onCastSeek: ((CMTime) -> Void)?
    var onFloatingFallback: (() -> Void)?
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
        source.onWindowChanged = { [weak self] in
            guard let self else { return }
            if self.source.window != nil, self.isCasting { self.updateNativeSource() }
            self.completeRestoreIfReady()
        }
        source.onLayout = { [weak self] in
            guard let self else { return }
            self.castSource?.layer.frame = self.source.bounds
        }
        inlineCover.backgroundColor = .black
        inlineCover.isOpaque = true
        inlineCover.isUserInteractionEnabled = false
        inlineCover.isHidden = true
        NotificationCenter.default.addObserver(self, selector: #selector(sceneDidActivate),
                                               name: UIScene.didActivateNotification, object: nil)
    }
    deinit { NotificationCenter.default.removeObserver(self) }

    func attach(player: AVPlayer, in host: PlayerInlineHostController, overlay: UIView, ownerID: UUID,
                allowsNativeSource: Bool = true) {
        inlinePresentation.attach(ownerID: ownerID)
        observePlaybackRoute(of: player)
        let eligibilityChanged = self.allowsNativeSource != allowsNativeSource
        self.allowsNativeSource = allowsNativeSource
        if source.superview !== host.view {
            source.removeFromSuperview()
            source.frame = host.view.bounds
            source.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            host.view.insertSubview(source, at: 0)
            refreshMirroring()
            updateNativeSource()
        } else if eligibilityChanged {
            updateNativeSource()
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
        if !state.isRetainingSession { releaseNativeSource() }
    }

    func observePlaybackRoute(of player: AVPlayer, continuingCast: Bool = false) {
        guard observedPlayer !== player else { return }
        reset(replaced: true)
        observedPlayer = player
        routeObservation = player.observe(\.isExternalPlaybackActive, options: [.new]) { [weak self] player, change in
            guard let external = change.newValue else { return }
            Task { @MainActor [weak self, weak player] in
                guard let self, let player, self.observedPlayer === player, self.isCasting != external else { return }
                self.isCasting = external
                if !external, self.castSource != nil, self.isActive { self.restoreAndStop() }
                self.updateNativeSource()
                AppLog.debug("player", "外部视频播放状态变化", metadata: [
                    "externalPlayback": String(external), "floating": String(self.isFloating)
                ])
            }
        }
        // A fresh player cannot own a route during item inspection. Avoid
        // asking the media service synchronously while it prepares the item.
        let external = continuingCast || (player.allowsExternalPlayback && player.isExternalPlaybackActive)
        if isCasting != external { isCasting = external }
        screenObservation = NotificationCenter.default.publisher(for: UIScreen.capturedDidChangeNotification)
            .merge(with: NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshMirroring() }
        refreshMirroring()
        updateNativeSource()
    }

    func updateAutomaticStart(_ settings: PlayerAutoPiPSettings) {
        guard automatic != settings else { return }
        automatic = settings
        applyAutomaticStart()
    }

    private var hasMirroredScreen: Bool {
        // A mirroring display has no app-owned UIWindowScene. isCaptured
        // alone would also turn screen recording into a casting session.
        let screen = source.window?.windowScene?.screen ?? scene?.screen ?? UIScreen.main
        return UIScreen.screens.contains { $0.mirrored === screen }
    }

    private func refreshMirroring() {
        let mirrored = hasMirroredScreen
        guard isMirroring != mirrored else { return }
        isMirroring = mirrored
        applyAutomaticStart()
    }

    private func updateNativeSource() {
        // Never detach the layer while the system owns a PiP transition.
        guard !state.isRetainingSession || isFloating else { return }
        guard allowsNativeSource, !isFloating, source.superview != nil, let player = observedPlayer else {
            releaseNativeSource()
            return
        }
        if isCasting {
            guard castSource == nil else { return }
            releaseNativeSource()
            guard source.window != nil, onCastPlayback != nil,
                  AVPictureInPictureController.isPictureInPictureSupported() else { return }
            let cast = CastPictureInPictureSource(
                setPlaying: { [weak self, weak player] playing in
                    guard let self, let player, self.observedPlayer === player,
                          self.isActive, !self.state.isStopping else { return }
                    self.onCastPlayback?(playing)
                },
                skipByInterval: { [weak self, weak player] interval in
                    guard let self, let player, self.observedPlayer === player,
                          self.isActive, !self.state.isStopping else { return }
                    self.onCastSeek?(interval)
                }
            )
            guard let pip = cast.install(in: source, player: player, title: castTitle()) else { return }
            castSource = cast
            controller = pip
        } else {
            guard source.playerLayer.player !== player else { return }
            releaseNativeSource()
            source.playerLayer.player = player
            guard AVPictureInPictureController.isPictureInPictureSupported() else { return }
            controller = AVPictureInPictureController(playerLayer: source.playerLayer)
        }
        controller?.delegate = self
        possibleObservation = controller?.observe(\.isPictureInPicturePossible, options: [.initial, .new]) { [weak self] controller, change in
            guard let possible = change.newValue else { return }
            Task { @MainActor [weak self, weak controller] in
                guard let self, let controller, self.controller === controller, self.isPossible != possible else { return }
                self.isPossible = possible
            }
        }
        applyAutomaticStart()
    }

    private func releaseNativeSource() {
        possibleObservation = nil
        controller?.delegate = nil
        if state.isRetainingSession && !isFloating && !state.isStopping {
            controller?.stopPictureInPicture()
        }
        controller = nil
        castSource?.layer.removeFromSuperlayer()
        castSource = nil
        if source.playerLayer.player != nil { source.playerLayer.player = nil }
        if isPossible { isPossible = false }
    }

    private func applyAutomaticStart() {
        guard let controller else { return }
        let enabled = automatic.enabled(externalPlayback: isCasting, mirrored: isMirroring)
        if controller.canStartPictureInPictureAutomaticallyFromInline != enabled {
            controller.canStartPictureInPictureAutomaticallyFromInline = enabled
        }
    }

    func startFloatingIfEnabled() {
        guard !state.isRetainingSession, observedPlayer != nil, source.superview != nil,
              automatic.enabled(externalPlayback: isCasting, mirrored: isMirroring) else { return }
        minimize()
    }

    private func minimize() {
        if (isCasting || isMirroring), isPossible, let controller, source.window != nil {
            begin(.manual)
            controller.startPictureInPicture()
        } else {
            begin(.floating)
        }
    }

    func toggle(onMinimize: () -> Void) {
        if state.isRetainingSession {
            restoreAndStop()
        } else if observedPlayer != nil, isCasting || isMirroring {
            // A video receiver may own decoding. Keep that exact player and
            // proxy session alive even when AVKit cannot start a local PiP.
            minimize()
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
        if isFloating {
            finishFloating()
        } else if castSource != nil {
            // Retire the old session before the receiver is handed off. A
            // delayed AVKit callback must not target the replacement item.
            controller?.delegate = nil
            controller?.stopPictureInPicture()
            releaseNativeSource()
            isActive = false
            onTransition?(.stopped(state.finish(replaced: true)))
        } else {
            controller?.stopPictureInPicture()
        }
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
        if restored { updateNativeSource() }
        onTransition?(.stopped(reason))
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
        routeObservation = nil
        screenObservation = nil
        observedPlayer = nil
        allowsNativeSource = false
        releaseNativeSource()
        if isCasting { isCasting = false }
        if isMirroring { isMirroring = false }
        isInlineCovered = false
        inlineCover.isHidden = true
        if state.isRetainingSession {
            isActive = false
            onTransition?(.stopped(state.finish(replaced: replaced)))
        }
    }

    private func begin(_ mode: PlayerPictureInPictureState.Mode) {
        guard !state.isRetainingSession else { return }
        scene = source.window?.windowScene ?? scene
        state.begin(mode)
        if isFloating { releaseNativeSource() }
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
        if state.mode == .manual, !state.isStopping, isCasting || isMirroring {
            state.fallBackToFloating()
            releaseNativeSource()
            onFloatingFallback?()
            AppLog.warning("player", "投屏画中画启动失败，保留应用内小窗", metadata: ["error": error.localizedDescription])
            return
        }
        isActive = false
        let reason = state.finish(failed: true)
        updateNativeSource()
        onTransition?(.stopped(reason))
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
        updateNativeSource()
        onTransition?(.stopped(reason))
    }
    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController,
                                    restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
        guard pictureInPictureController === controller, !isFloating else { completionHandler(false); return }
        guard state.shouldRestoreInterface else { completionHandler(false); return }
        requestRestore(completionHandler)
    }
}

private final class PictureInPictureSourceView: UIView {
    var onLayout: (() -> Void)?
    override func layoutSubviews() {
        super.layoutSubviews()
        onLayout?()
    }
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
