import Foundation
import Combine

@MainActor
final class PlayerRuntimeCoordinator: ObservableObject {
    static let shared = PlayerRuntimeCoordinator()
    private static let prepareGrace: TimeInterval = 0.28
    private static let teardownGrace: TimeInterval = 2.0

    private var viewModels: [PlayerSessionID: PlayerViewModel] = [:]
    private var pendingPreparationWork: [PlayerSessionID: DispatchWorkItem] = [:]
    private var pendingTeardownWork: [PlayerSessionID: DispatchWorkItem] = [:]
    private var pendingTeardownTokens: [PlayerSessionID: UUID] = [:]
    @Published private(set) var floatingPlayer: PlayerViewModel?
    private var pictureInPictureRouteID: PlayerSessionID?
    private var pictureInPictureSnapshot: DeepLinkRouter.SessionSnapshot?
    private var hasSynchronizedForegroundRoute = false
    private var foregroundRouteID: PlayerSessionID?

    func viewModel(for routeID: PlayerSessionID) -> PlayerViewModel {
        cancelPendingTeardown(for: routeID)
        if let existing = viewModels[routeID] {
            return existing
        }
        let viewModel = PlayerViewModel(sessionID: routeID)
        viewModel.pictureInPicture.onFloatingFallback = { [weak self] in
            guard let self, self.pictureInPictureRouteID == routeID else { return }
            self.floatingPlayer = self.viewModels[routeID]
        }
        viewModels[routeID] = viewModel
        return viewModel
    }

    func handlePictureInPictureTransition(
        _ transition: PlayerPictureInPictureTransition,
        for routeID: PlayerSessionID,
        snapshot: DeepLinkRouter.SessionSnapshot? = nil
    ) {
        viewModels[routeID]?.handle(.pictureInPictureTransition(transition))
        if transition.isActive {
            cancelPendingTeardown(for: routeID)
            pictureInPictureRouteID = routeID
            pictureInPictureSnapshot = snapshot
            if let vm = viewModels[routeID], vm.pictureInPicture.isFloating {
                floatingPlayer = vm
            }
        } else if pictureInPictureRouteID == routeID {
            pictureInPictureRouteID = nil
            pictureInPictureSnapshot = nil
            floatingPlayer = nil
        }
    }

    func pictureInPictureSnapshot(for routeID: PlayerSessionID) -> DeepLinkRouter.SessionSnapshot? {
        guard pictureInPictureRouteID == routeID else { return nil }
        return pictureInPictureSnapshot
    }

    func prepareForDismissal(routeID: PlayerSessionID) {
        guard let viewModel = viewModels[routeID] else { return }
        viewModel.prepareForDismissal()
    }

    // Capture the path while the outgoing player is still its last element.
    // Only committed navigation can retain playback, never onDisappear.
    func prepareForNavigationAway(from routeID: PlayerSessionID?) {
        guard let routeID, routeID == foregroundRouteID, pictureInPictureRouteID == nil else { return }
        viewModels[routeID]?.startAutomaticMiniPlayerIfNeeded()
    }

    func prepareForNavigationPush(leavingForMedia: Bool) {
        if !leavingForMedia { prepareForNavigationAway(from: foregroundRouteID) }
        guard let foregroundRouteID else { return }
        // Revoke focus before mutating the path: AVKit may pause while
        // SwiftUI is processing that mutation, before onChange synchronizes it.
        self.foregroundRouteID = nil
        viewModels[foregroundRouteID]?.prepareForStackBackground()
    }

    /// Returns whether a player route is currently allowed to claim playback
    /// focus. Before the first route synchronization we allow activation so
    /// initial presentation can bootstrap normally; after that, a retained
    /// player below another route must never reactivate from a late SwiftUI
    /// update.
    func isForeground(routeID: PlayerSessionID) -> Bool {
        guard hasSynchronizedForegroundRoute else { return true }
        return foregroundRouteID == routeID
    }

    func retainSessions(root: DeepLinkRouter.PlayerRoute?,
                        stack: [DeepLinkRouter.PlayerRoute],
                        foregroundRouteID: PlayerSessionID?) {
        hasSynchronizedForegroundRoute = true
        self.foregroundRouteID = foregroundRouteID
        var retainedIDs = Set(([root].compactMap { $0?.id }) + stack.map(\.id))
        if let pictureInPictureRouteID {
            retainedIDs.insert(pictureInPictureRouteID)
        }
        // `nil` is meaningful: media routes may still be retained below a
        // user/search/article route, but none of them is currently visible.
        let activeForegroundRouteID = foregroundRouteID
        for routeID in retainedIDs {
            cancelPendingTeardown(for: routeID)
        }
        for (routeID, viewModel) in viewModels
        where retainedIDs.contains(routeID) {
            if routeID == activeForegroundRouteID {
                // A player destination can remain mounted while another
                // route is pushed above it. When that route is popped,
                // SwiftUI may not deliver a fresh onAppear after the
                // navigation model has already changed. Reclaim focus here
                // so the session resumes its preserved play/pause intent.
                viewModel.activateInterfaceIfForeground()
            } else {
                viewModel.prepareForStackBackground()
            }
        }
        let staleSessions = viewModels.filter { !retainedIDs.contains($0.key) }
        for (routeID, viewModel) in staleSessions {
            // An item can become ready during the dismissal grace period.
            // Withdraw focus now so a popped page cannot start a new cast.
            if viewModel.isLoading || viewModel.isPreparingInitialItem {
                viewModel.prepareForStackBackground()
            }
            scheduleTeardown(for: routeID, viewModel: viewModel)
        }
    }

    private func cancelPendingTeardown(for routeID: PlayerSessionID) {
        pendingPreparationWork.removeValue(forKey: routeID)?.cancel()
        pendingTeardownWork.removeValue(forKey: routeID)?.cancel()
        pendingTeardownTokens.removeValue(forKey: routeID)
    }

    private func scheduleTeardown(for routeID: PlayerSessionID, viewModel: PlayerViewModel) {
        guard pendingTeardownWork[routeID] == nil else { return }
        let token = UUID()
        pendingTeardownTokens[routeID] = token
        let prepareWork = DispatchWorkItem { [weak self, weak viewModel] in
            Task { @MainActor [weak self, weak viewModel] in
                guard let self,
                      self.pendingTeardownTokens[routeID] == token else { return }
                self.pendingPreparationWork.removeValue(forKey: routeID)
                viewModel?.prepareForDismissal()
            }
        }
        pendingPreparationWork[routeID] = prepareWork
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.prepareGrace, execute: prepareWork)
        AppLog.debug("player", "延迟销毁播放器会话", metadata: [
            "routeID": routeID.uuidString,
            "prepareDelayMs": String(Int(Self.prepareGrace * 1000)),
            "delayMs": String(Int(Self.teardownGrace * 1000)),
        ])
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                guard let self,
                      self.pendingTeardownTokens[routeID] == token else { return }
                self.pendingPreparationWork.removeValue(forKey: routeID)?.cancel()
                self.pendingTeardownWork.removeValue(forKey: routeID)
                self.pendingTeardownTokens.removeValue(forKey: routeID)
                guard let viewModel = self.viewModels[routeID] else { return }
                viewModel.teardown()
                self.viewModels.removeValue(forKey: routeID)
            }
        }
        pendingTeardownWork[routeID] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.teardownGrace, execute: work)
    }
}
