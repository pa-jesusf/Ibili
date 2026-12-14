import AVFoundation
import Foundation
import MediaPlayer
import UIKit

@MainActor
final class PlayerPlaybackCoordinator {
    static let shared = PlayerPlaybackCoordinator()

    private static let handoffGraceSeconds: TimeInterval = 2.0

    private weak var active: PlayerViewModel?

    func ownsPlayback(_ viewModel: PlayerViewModel) -> Bool {
        active === viewModel
    }

    func activate(_ viewModel: PlayerViewModel) {
        if active !== viewModel {
            // Opening a destination is not yet new playback. Keep the old
            // PiP alive if the new page is still resolving or fails to load.
            if active?.isPictureInPictureActive == true, viewModel.player == nil { return }
            let priorActive = active
            // A floating window can finish synchronously and re-enter route sync.
            active = viewModel
            if priorActive != nil {
                PlayerAudioSessionCoordinator.shared.beginPlayerHandoff()
            }
            if priorActive?.isPictureInPictureActive == true {
                priorActive?.handle(.playbackIntentChanged(.pause))
                priorActive?.pictureInPicture.stopForReplacement()
            }
            priorActive?.handle(.interfaceDeactivated)
            if priorActive != nil {
                PlayerAudioSessionCoordinator.shared.schedulePlayerHandoffEnd(
                    after: Self.handoffGraceSeconds
                )
            }
        }
    }

    /// Only transfer a receiver after the next source has been prepared.
    /// An ordinary stacked page must keep its player for back navigation.
    func takeDetachedCastPlayer(for destination: PlayerViewModel, replacingWith item: AVPlayerItem) -> AVPlayer? {
        guard let previous = active, previous !== destination, previous.canHandOffCastPlayer,
              destination.player == nil,
              PlayerRuntimeCoordinator.shared.isForeground(routeID: destination.currentSessionID) else { return nil }
        // stopForReplacement synchronously updates the navigation hierarchy.
        // Give focus to the destination before allowing that callback to run.
        active = destination
        return previous.handOffCastPlayer(to: destination, replacingWith: item)
    }

    func unregister(_ viewModel: PlayerViewModel) {
        if active === viewModel {
            active = nil
        }
    }

    func stopForExternalPlayback() {
        guard let active else { return }
        self.active = nil
        if active.isPictureInPictureActive {
            active.handle(.playbackIntentChanged(.pause))
            active.pictureInPicture.stopForReplacement()
        }
        active.handle(.interfaceDeactivated)
    }
}

@MainActor
final class PlayerAudioSessionCoordinator {
    static let shared = PlayerAudioSessionCoordinator()

    private static let releaseGraceSeconds: TimeInterval = 0.75

    private var activeOwners: Set<ObjectIdentifier> = []
    private var handoffPending = false
    private var sessionIsActive = false
    private let sessionQueue = DispatchQueue(label: "ibili.player.audio-session", qos: .userInitiated)
    private var pendingHandoffEndWorkItem: DispatchWorkItem?
    private var pendingDeactivationWorkItem: DispatchWorkItem?

    func beginPlayerHandoff() {
        pendingHandoffEndWorkItem?.cancel()
        pendingHandoffEndWorkItem = nil
        cancelPendingDeactivation()
        // All rapid transitions share one rescheduled end callback.
        handoffPending = true
        reconcileSessionState()
    }

    func schedulePlayerHandoffEnd(after delay: TimeInterval) {
        pendingHandoffEndWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingHandoffEndWorkItem = nil
            self.endPlayerHandoff()
        }
        pendingHandoffEndWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
    }

    func endPlayerHandoff() {
        handoffPending = false
        reconcileSessionState()
    }

    func setSessionNeeded(_ needed: Bool, by owner: AnyObject) {
        let ownerID = ObjectIdentifier(owner)
        if needed {
            cancelPendingDeactivation()
            _ = activeOwners.insert(ownerID).inserted
            if handoffPending {
                pendingHandoffEndWorkItem?.cancel()
                pendingHandoffEndWorkItem = nil
                handoffPending = false
            }
        } else {
            _ = activeOwners.remove(ownerID)
        }
        reconcileSessionState()
    }

    private func reconcileSessionState() {
        let shouldKeepSessionActive = !activeOwners.isEmpty || handoffPending
        if shouldKeepSessionActive {
            cancelPendingDeactivation()
            guard !sessionIsActive else { return }
            sessionIsActive = true
            activateAudioSession()
        } else {
            guard sessionIsActive else {
                cancelPendingDeactivation()
                return
            }
            scheduleAudioSessionDeactivation()
        }
    }

    private func scheduleAudioSessionDeactivation() {
        guard pendingDeactivationWorkItem == nil else { return }
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingDeactivationWorkItem = nil
            guard self.activeOwners.isEmpty,
                  !self.handoffPending,
                  self.sessionIsActive else {
                self.reconcileSessionState()
                return
            }
            self.sessionIsActive = false
            self.deactivateAudioSession()
        }
        pendingDeactivationWorkItem = workItem
        AppLog.debug("player", "延迟释放音频会话", metadata: [
            "delayMs": String(Int(Self.releaseGraceSeconds * 1000)),
        ])
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.releaseGraceSeconds, execute: workItem)
    }

    private func cancelPendingDeactivation() {
        pendingDeactivationWorkItem?.cancel()
        pendingDeactivationWorkItem = nil
    }

    private func activateAudioSession() {
        sessionQueue.async {
            let session = AVAudioSession.sharedInstance()
            do {
                try session.setCategory(.playback, mode: .moviePlayback, options: [])
                try session.setActive(true, options: [])
            } catch {
                AppLog.warning("player", "音频会话配置失败", metadata: [
                    "error": error.localizedDescription,
                ])
            }
        }
    }

    private func deactivateAudioSession() {
        sessionQueue.async {
            let session = AVAudioSession.sharedInstance()
            do {
                try session.setActive(false, options: [.notifyOthersOnDeactivation])
            } catch {
                AppLog.warning("player", "音频会话释放失败", metadata: [
                    "error": error.localizedDescription,
                ])
            }
        }
    }
}
