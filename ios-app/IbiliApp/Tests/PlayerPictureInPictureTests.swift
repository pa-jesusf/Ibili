import XCTest
@testable import Ibili

final class PlayerPictureInPictureTests: XCTestCase {
    func testSlowSourceMountAndLateOldPageDisappearanceKeepCorrectAppearanceOwner() {
        let first = UUID(), replacement = UUID()
        var inline = PlayerInlinePresentationState()
        inline.appear(ownerID: first)
        XCTAssertFalse(inline.isReady)
        inline.attach(ownerID: first)
        XCTAssertTrue(inline.isReady)
        inline.attach(ownerID: replacement)
        XCTAssertFalse(inline.isReady)
        inline.appear(ownerID: replacement)
        inline.disappear(ownerID: first)
        XCTAssertTrue(inline.isReady)
        inline.disappear(ownerID: replacement)
        XCTAssertFalse(inline.isReady)
        inline.appear(ownerID: replacement)
        XCTAssertTrue(inline.isReady)
    }
    func testAutomaticReturnAndExplicitPiPHaveDifferentForegroundBehavior() {
        var automatic = PlayerPictureInPictureState()
        automatic.begin(.automatic)
        XCTAssertTrue(automatic.shouldRestoreOnForeground)
        automatic.restored(true)
        automatic.willStop()
        XCTAssertFalse(automatic.shouldRestoreOnForeground)
        XCTAssertEqual(automatic.finish(), .restored)
        XCTAssertFalse(automatic.isRetainingSession)

        var manual = PlayerPictureInPictureState()
        manual.begin(.manual)
        manual.begin(.automatic) // AVKit's willStart cannot replace explicit intent.
        XCTAssertFalse(manual.shouldRestoreOnForeground)
        XCTAssertTrue(manual.isRetainingSession)
        XCTAssertEqual(manual.finish(), .closed)
    }

    func testFailedRestoreKeepsCloseSemanticsAndReplacementCannotPauseNewSource() {
        var pip = PlayerPictureInPictureState()
        pip.begin(.manual)
        pip.restored(false)
        XCTAssertEqual(pip.finish(), .closed)
        pip.begin(.automatic)
        XCTAssertEqual(pip.finish(failed: true), .failedToStart)

        var playback = PlayerSessionBehaviorState()
        playback.apply(.interfaceActivated)
        playback.apply(.interfaceDidAppear)
        playback.apply(.pictureInPictureTransition(.started))
        playback.apply(.prepareAutoplayForMediaReplacement)
        pip.begin(.manual)
        playback.apply(.pictureInPictureTransition(.stopped(pip.finish(replaced: true))))
        XCTAssertEqual(playback.desiredPlaybackCommand(rate: 1), .play(rate: 1))
    }

    func testReplacingPiPRejectsRestoreCallbackAndKeepsReplacementReason() {
        var pip = PlayerPictureInPictureState()
        let inactiveSession = pip.sessionID
        pip.begin(.manual)
        let activeSession = pip.sessionID
        XCTAssertNotEqual(activeSession, inactiveSession)
        pip.willStop(replacing: true)
        XCTAssertFalse(pip.shouldRestoreInterface)
        // AVKit may ask the old controller to restore its interface during a stop.
        XCTAssertEqual(pip.finish(), .replaced)
        XCTAssertNotEqual(pip.sessionID, activeSession)
    }

    func testManualPiPAcrossNavigationRestoresLatestPlayOrPauseIntent() {
        for paused in [false, true] {
            var state = PlayerSessionBehaviorState()
            state.apply(.interfaceActivated)
            state.apply(.interfaceDidAppear)
            state.apply(.pictureInPictureTransition(.started))
            state.apply(.interfaceDeactivated)
            XCTAssertEqual(state.desiredPlaybackCommand(rate: 1), .play(rate: 1))
            if paused { state.apply(.observedTimeControlStatus(.paused)) }
            state.apply(.pictureInPictureWillStop)
            state.apply(.interfaceActivated)
            state.apply(.interfaceDidAppear)
            state.apply(.pictureInPictureTransition(.stopped(.restored)))
            XCTAssertEqual(state.desiredPlaybackCommand(rate: 1), paused ? .pause : .play(rate: 1))
        }
    }
}
