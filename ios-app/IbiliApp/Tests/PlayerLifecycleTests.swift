import AVKit
import SwiftUI
import XCTest
@testable import Ibili

@MainActor
final class PlayerLifecycleTests: XCTestCase {
    func testPictureInPictureSourceSitsBehindNativePlayerAcrossReattachment() throws {
        let pip = PlayerPictureInPictureCoordinator()
        let player = AVPlayer()
        let first = PlayerInlineHostController()
        let next = PlayerInlineHostController()
        for host in [first, next] {
            host.loadViewIfNeeded()
            let overlay = try XCTUnwrap(host.playback.contentOverlayView)
            pip.attach(player: player, in: host, overlay: overlay, ownerID: UUID())
            let source = try XCTUnwrap(host.view.subviews.first)
            XCTAssertTrue((source.layer as? AVPlayerLayer)?.player === player)
            XCTAssertFalse(source.isDescendant(of: overlay))
            XCTAssertTrue(host.view.subviews.last === host.playback.view)
        }
        pip.detach(from: first)
        XCTAssertTrue((next.view.subviews.first?.layer as? AVPlayerLayer)?.player === player)
        pip.detach(from: next)
        XCTAssertEqual(next.view.subviews.count, 1)
    }

    func testNativeAirPlayRemainsAvailableWithoutOverridingScreenMirroring() {
        let player = LifecyclePlayer()
        player.usesExternalPlaybackWhileExternalScreenIsActive = true
        player.defaultRate = 1.5
        let model = PlayerViewModel(initialPlayer: player)
        defer { model.teardown() }
        XCTAssertTrue(player.allowsExternalPlayback)
        XCTAssertFalse(player.usesExternalPlaybackWhileExternalScreenIsActive)
        XCTAssertEqual(player.rate, 0)
        XCTAssertEqual(player.defaultRate, 1.5)
    }

    func testCastingMinimizesEvenWhenSystemPiPIsUnavailableAndAutoIsOff() throws {
        let player = LifecyclePlayer()
        player.casting = true
        let vm = PlayerViewModel(initialPlayer: player)
        defer { vm.teardown() }
        let pip = vm.pictureInPicture
        let host = PlayerInlineHostController()
        host.loadViewIfNeeded()
        let overlay = try XCTUnwrap(host.playback.contentOverlayView)
        pip.attach(player: player, in: host, overlay: overlay, ownerID: UUID())
        pip.onTransition = { [weak vm] in vm?.handle(.pictureInPictureTransition($0)) }
        vm.handle(.interfaceActivated)
        vm.handle(.interfaceDidAppear)
        pip.updateAutomaticStart(.init(normal: true, casting: false))
        pip.startFloatingIfEnabled()
        XCTAssertFalse(pip.isActive)
        var minimized = false
        pip.toggle {
            minimized = true
            vm.prepareForDismissal()
        }
        pip.detach(from: host)
        XCTAssertTrue(minimized)
        XCTAssertTrue(vm.isPictureInPictureActive)
        XCTAssertTrue(pip.isFloating)
        XCTAssertGreaterThan(player.rate, 0)
        pip.closeFloating()
        XCTAssertFalse(vm.isPictureInPictureActive)
        XCTAssertEqual(player.rate, 0)
    }

    func testAutomaticCastWindowSurvivesDetachAndRestoresTheSamePlayer() throws {
        let player = LifecyclePlayer()
        player.casting = true
        let pip = PlayerPictureInPictureCoordinator()
        let host = PlayerInlineHostController(), next = PlayerInlineHostController()
        let firstID = UUID(), nextID = UUID()
        var transitions: [PlayerPictureInPictureTransition] = []
        pip.onTransition = { transitions.append($0) }
        for controller in [host, next] { controller.loadViewIfNeeded() }
        pip.attach(player: player, in: host, overlay: try XCTUnwrap(host.playback.contentOverlayView), ownerID: firstID)
        pip.inlineDidAppear(ownerID: firstID)
        pip.startFloatingIfEnabled()
        pip.startFloatingIfEnabled()
        pip.inlineDidDisappear(ownerID: firstID)
        pip.detach(from: host)
        XCTAssertTrue(pip.isFloating)
        pip.isRouteForeground = { true }
        pip.attach(player: player, in: next, overlay: try XCTUnwrap(next.playback.contentOverlayView), ownerID: nextID)
        pip.inlineDidAppear(ownerID: nextID)
        XCTAssertFalse(pip.isActive)
        XCTAssertTrue(pip.isCasting)
        XCTAssertNil(try XCTUnwrap(next.view.subviews.first?.layer as? AVPlayerLayer).player)
        XCTAssertEqual(transitions, [.started, .stopped(.restored)])
    }

    func testCastingControlsAndDismissalDoNotPollAirPlayOrBindAnotherVideoTarget() throws {
        let player = LifecyclePlayer()
        player.casting = true
        let model = PlayerViewModel(initialPlayer: player)
        defer { model.teardown() }
        let pip = model.pictureInPicture
        let host = PlayerInlineHostController()
        host.loadViewIfNeeded()
        let overlay = try XCTUnwrap(host.playback.contentOverlayView)
        let owner = UUID()
        pip.attach(player: player, in: host, overlay: overlay, ownerID: owner)
        let layer = try XCTUnwrap(host.view.subviews.first?.layer as? AVPlayerLayer)
        XCTAssertNil(layer.player)
        XCTAssertTrue(pip.isCasting)
        let reads = player.routeReads
        for automatic in [false, true, false, true] {
            pip.attach(player: player, in: host, overlay: overlay, ownerID: owner)
            pip.updateAutomaticStart(.init(normal: false, casting: automatic))
        }
        pip.startFloatingIfEnabled()
        pip.detach(from: host)
        XCTAssertTrue(pip.isFloating)
        pip.closeFloating()
        XCTAssertNil(layer.player)
        XCTAssertEqual(player.routeReads, reads)
    }

    func testRouteChangesRebindOnlyTheCurrentInlinePlayer() async throws {
        let pip = PlayerPictureInPictureCoordinator()
        let host = PlayerInlineHostController()
        host.loadViewIfNeeded()
        let overlay = try XCTUnwrap(host.playback.contentOverlayView)
        let first = LifecyclePlayer(), next = LifecyclePlayer()
        let owner = UUID()
        pip.attach(player: first, in: host, overlay: overlay, ownerID: owner)
        let layer = try XCTUnwrap(host.view.subviews.first?.layer as? AVPlayerLayer)
        XCTAssertTrue(layer.player === first)
        first.notifyCasting(true)
        await Task.yield()
        XCTAssertTrue(pip.isCasting)
        XCTAssertNil(layer.player)
        first.notifyCasting(false)
        await Task.yield()
        XCTAssertFalse(pip.isCasting)
        XCTAssertTrue(layer.player === first)
        first.notifyCasting(true)
        pip.attach(player: next, in: host, overlay: overlay, ownerID: owner)
        await Task.yield()
        XCTAssertFalse(pip.isCasting)
        XCTAssertTrue(layer.player === next)
        pip.detach(from: host)
    }

    func testMinimizingAStackOfPlayersDoesNotRevealAnotherPlayer() {
        let router = DeepLinkRouter()
        router.open(DeepLinkRouter.makeShell(aid: 35, bvid: "BV35"))
        router.openUserSpace(mid: 2)
        router.open(DeepLinkRouter.makeShell(aid: 36, bvid: "BV36"))
        router.open(DeepLinkRouter.makeShell(aid: 37, bvid: "BV37"))
        router.minimizePlayer()
        XCTAssertEqual(router.path.count, 2)
        XCTAssertNil(router.foregroundPlayerRouteID)
        XCTAssertEqual(router.currentItem?.aid, 35)
    }

    func testOpeningUnloadedDestinationKeepsExistingPictureInPicturePlaying() {
        let player = LifecyclePlayer()
        let existing = PlayerViewModel(initialPlayer: player)
        let destination = PlayerViewModel()
        defer { destination.teardown(); existing.teardown() }
        existing.handle(.interfaceActivated)
        existing.handle(.interfaceDidAppear)
        existing.handle(.pictureInPictureTransition(.started))
        existing.handle(.interfaceDeactivated)
        destination.handle(.interfaceActivated)
        XCTAssertTrue(existing.isPictureInPictureActive)
        XCTAssertGreaterThan(player.rate, 0)
    }
    func testRetiredItemEndNotificationDoesNotCompleteReplacementItem() {
        let original = AVPlayerItem(asset: AVMutableComposition())
        let player = LifecyclePlayer(playerItem: original)
        let model = PlayerViewModel(initialPlayer: player)
        defer { model.teardown() }
        player.replaceCurrentItem(with: AVPlayerItem(asset: AVMutableComposition()))
        NotificationCenter.default.post(name: .AVPlayerItemDidPlayToEndTime, object: original)
        XCTAssertEqual(model.playbackCompletionSignal, 0)
    }

    func testInteractiveArchiveIdentitySurvivesDetailArrivingBeforePlayer() {
        let model = PlayerViewModel()
        defer { model.teardown() }
        model.requireInteractiveVideo()
        XCTAssertTrue(model.isInteractiveVideo)
        XCTAssertNil(model.player)
    }

    func testEndDuringBoostDoesNotSeekOrRestartWhenFingerLifts() async {
        for pauseFirst in [true, false] {
            let item = AVPlayerItem(asset: AVMutableComposition())
            let player = LifecyclePlayer(playerItem: item)
            let vm = PlayerViewModel(initialPlayer: player)
            defer { vm.teardown() }
            vm.handle(.interfaceActivated)
            vm.handle(.interfaceDidAppear)
            player.rate = 1.5
            XCTAssertTrue(vm.beginTemporarySpeedBoost())
            var seeks = 0
            player.seekSubmitted = { seeks += 1 }
            if pauseFirst { player.pause() }
            NotificationCenter.default.post(name: .AVPlayerItemDidPlayToEndTime, object: item)
            vm.endTemporarySpeedBoost()
            vm.completeNativeFullscreenExit(shouldResumePlayback: true)
            await Task.yield()
            XCTAssertEqual(vm.playbackCompletionSignal, 1)
            XCTAssertEqual(player.defaultRate, 1.5)
            XCTAssertEqual(player.rate, 0)
            XCTAssertFalse(vm.isTemporarySpeedBoostActive)
            XCTAssertEqual(seeks, 0)
            let replay = expectation(description: "Native play restarts")
            player.seekSubmitted = { replay.fulfill() }
            player.rate = 1.5
            await fulfillment(of: [replay], timeout: 2)
            player.finishSeek()
        }
    }

    func testPauseDuringSlowReplayRemainsAuthoritativeForPlayingAndCompletedPlayers() async {
        for initialIntent in [PlayerIntent.play, .pause] {
            let player = LifecyclePlayer(playerItem: AVPlayerItem(asset: AVMutableComposition()))
            let viewModel = PlayerViewModel(initialPlayer: player)
            defer { viewModel.teardown() }
            viewModel.handle(.interfaceActivated)
            viewModel.handle(.interfaceDidAppear)
            viewModel.handle(.playbackIntentChanged(initialIntent))
            let submitted = expectation(description: "Replay seek submitted")
            player.seekSubmitted = { submitted.fulfill() }
            viewModel.restartCurrentItem()
            await fulfillment(of: [submitted], timeout: 2)
            viewModel.handle(.playbackIntentChanged(.pause))
            player.finishSeek()
            for _ in 0..<40 { await Task.yield() }
            XCTAssertEqual(player.rate, 0)
        }
    }

    func testNativePageAppearanceResumesPlayingButNotManuallyPausedPlayer() {
        for wasPlaying in [true, false] {
            let player = LifecyclePlayer()
            let viewModel = PlayerViewModel(initialPlayer: player)
            defer { viewModel.teardown() }
            viewModel.handle(.interfaceActivated)
            let appearance = PlayerPageAppearanceObserver.Controller()
            appearance.didAppear = { viewModel.handle(.interfaceDidAppear) }
            appearance.viewDidAppear(false)
            if !wasPlaying { player.pause() }
            viewModel.prepareForStackBackground()
            XCTAssertEqual(player.rate, 0)
            viewModel.handle(.interfaceActivated)
            // Simulate AVKit pausing during the pop transition, after path
            // reconciliation but before the native page finishes appearing.
            player.pause()
            appearance.viewDidAppear(false)
            XCTAssertEqual(player.rate > 0, wasPlaying)
            // A subsequent manual pause is not swallowed by restoration.
            player.pause()
            viewModel.prepareForStackBackground()
            viewModel.handle(.interfaceActivated)
            appearance.viewDidAppear(false)
            XCTAssertEqual(player.rate, 0)
        }
    }

    func testPiPAutomaticInlineReturnReappliesIntentAfterNativeTransitionPause() {
        let player = LifecyclePlayer()
        let viewModel = PlayerViewModel(initialPlayer: player)
        defer { viewModel.teardown() }
        viewModel.handle(.interfaceActivated)
        viewModel.handle(.interfaceDidAppear)
        viewModel.handle(.pictureInPictureTransition(.started))
        viewModel.beginSystemTransition()
        viewModel.handle(.pictureInPictureWillStop)
        player.pause()
        viewModel.completeSystemTransition()
        var pip = PlayerPictureInPictureState()
        pip.begin(.automatic)
        pip.restored(true)
        let reason = pip.finish()
        viewModel.handle(.pictureInPictureTransition(.stopped(reason)))
        XCTAssertGreaterThan(player.rate, 0)
    }

    func testSystemPanelDoesNotDetachAVKitOrScheduleSourceRecovery() {
        let viewModel = PlayerViewModel()
        let box = PlayerVCBox()
        let controller = AVPlayerViewController()
        let player = AVPlayer()
        controller.player = player
        box.vc = controller
        PlayerViewLifecycleController.handleScenePhaseChange(
            .inactive, didBootstrap: true, viewModel: viewModel, playerBox: box
        )
        PlayerViewLifecycleController.handleScenePhaseChange(
            .active, didBootstrap: true, viewModel: viewModel, playerBox: box
        )
        XCTAssertTrue(controller.player === player)
        XCTAssertNil(box.backgroundStartedAt)
    }

    func testLockAndUnlockDoNotDetachPausedPlayer() {
        let viewModel = PlayerViewModel()
        viewModel.handle(.playbackIntentChanged(.pause))
        let box = PlayerVCBox()
        let controller = AVPlayerViewController()
        let player = AVPlayer()
        controller.player = player
        box.vc = controller
        for phase in [SwiftUI.ScenePhase.inactive, .background, .inactive, .active] {
            PlayerViewLifecycleController.handleScenePhaseChange(
                phase, didBootstrap: true, viewModel: viewModel, playerBox: box
            )
            XCTAssertTrue(controller.player === player)
            XCTAssertEqual(player.rate, 0)
        }
    }

    func testRoutePopReactivatesRetainedPlayerWithoutDependingOnAppear() {
        let coordinator = PlayerRuntimeCoordinator.shared
        let a = DeepLinkRouter.PlayerRoute(item: DeepLinkRouter.makeShell(aid: 1, bvid: "BV1"))
        let b = DeepLinkRouter.PlayerRoute(item: DeepLinkRouter.makeShell(aid: 2, bvid: "BV2"))
        let modelA = coordinator.viewModel(for: a.id)
        let modelB = coordinator.viewModel(for: b.id)
        defer {
            modelA.teardown()
            modelB.teardown()
            coordinator.retainSessions(root: nil, stack: [], foregroundRouteID: nil)
        }
        for foreground in [a.id, b.id, nil, b.id, a.id] {
            coordinator.retainSessions(root: nil, stack: [a, b], foregroundRouteID: foreground)
            XCTAssertEqual(modelA.isOverlayPresentationActive, foreground == a.id)
            XCTAssertEqual(modelB.isOverlayPresentationActive, foreground == b.id)
        }
    }
}

private final class LifecyclePlayer: AVPlayer {
    var casting = false
    private(set) var routeReads = 0
    override var isExternalPlaybackActive: Bool {
        routeReads += 1
        return casting
    }
    func notifyCasting(_ active: Bool) {
        let key = #keyPath(AVPlayer.isExternalPlaybackActive)
        willChangeValue(forKey: key)
        casting = active
        didChangeValue(forKey: key)
    }
    var seekSubmitted: (() -> Void)?
    private var seekCompletion: ((Bool) -> Void)?
    private var storedRate: Float = 0
    private var storedStatus: AVPlayer.TimeControlStatus = .paused
    override var rate: Float {
        get { storedRate }
        set { setPlaybackRate(newValue) }
    }
    override var timeControlStatus: AVPlayer.TimeControlStatus { storedStatus }
    override func playImmediately(atRate rate: Float) { setPlaybackRate(rate) }
    override func pause() { setPlaybackRate(0) }
    override func seek(to time: CMTime, toleranceBefore: CMTime, toleranceAfter: CMTime,
                       completionHandler: @escaping (Bool) -> Void) {
        seekCompletion = completionHandler
        seekSubmitted?()
    }

    func finishSeek() {
        let completion = seekCompletion
        seekCompletion = nil
        completion?(true)
    }

    private func setPlaybackRate(_ rate: Float) {
        willChangeValue(forKey: "timeControlStatus")
        storedRate = rate
        storedStatus = rate > 0 ? .playing : .paused
        didChangeValue(forKey: "timeControlStatus")
    }
}
