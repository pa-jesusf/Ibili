import SwiftUI
import UIKit

/// Both navigation stacks must agree on session ownership, PiP restore and
/// which native path writes the router can accept. Each host owns its @State.
@MainActor
private struct SessionHostNavigation {
    let router: DeepLinkRouter
    let presentationGuard: PlayerPresentationNavigationGuard
    @Binding var displayedPath: [DeepLinkRouter.SessionRoute]
    let isSplit: Bool

    private var hostName: String { isSplit ? "Split 宿主" : "播放器宿主" }
    private var transitionWorld: String { isSplit ? "split-session-host-stack" : "session-host-stack" }

    func syncPlayerSessions() {
        PlayerRuntimeCoordinator.shared.retainSessions(
            root: nil,
            stack: router.playerPath,
            foregroundRouteID: router.foregroundPlayerRouteID
        )
        LiveRuntimeCoordinator.shared.retainSessions(
            root: nil,
            stack: router.livePath,
            foregroundRouteID: router.foregroundLiveRouteID
        )
    }

    func handlePictureInPictureTransition(
        _ transition: PlayerPictureInPictureTransition,
        routeID: UUID
    ) {
        PlayerRuntimeCoordinator.shared.handlePictureInPictureTransition(
            transition,
            for: routeID,
            snapshot: transition.isActive ? router.snapshot : nil
        )
        syncPlayerSessions()
    }

    func restorePictureInPicture(routeID: UUID,
                                 completion: @escaping (Bool) -> Void) {
        if let snapshot = PlayerRuntimeCoordinator.shared.pictureInPictureSnapshot(for: routeID) {
            router.restore(snapshot)
            syncPlayerSessions()
            completion(true)
            return
        }
        completion(router.containsRoute(id: routeID))
    }

    var controlledNavigationPath: Binding<[DeepLinkRouter.SessionRoute]> {
        Binding(
            get: { displayedPath },
            set: { applyNavigationStackWrite($0) }
        )
    }

    var hostContentNavigation: RootContentNavigationActions {
        RootContentNavigationActions(open: { route in
            NavigationTrace.log("\(hostName)内容导航请求", metadata: [
                "route": route.navigationTraceSummary,
                "transitionWorld": transitionWorld,
                "transitionMode": "intent-native-navigation-stack-push",
                "transitionBoundary": "same-world",
                "expectedToolbarMorph": "true",
            ].merging(route.navigationTraceMetadata) { current, _ in current }, includeStack: true)
            switch route {
            case .player(let playerRoute):
                router.open(playerRoute.item)
            case .live(let liveRoute):
                router.openLive(
                    roomID: liveRoute.roomID,
                    title: liveRoute.title,
                    cover: liveRoute.cover,
                    anchorName: liveRoute.anchorName
                )
            case .userSpace(let mid):
                router.openUserSpace(mid: mid)
            case .dynamicDetail(let item):
                router.openDynamicDetail(item)
            case .article(let id, let kind):
                router.openArticle(id: id, kind: kind)
            case .search(let keyword):
                router.openSearch(keyword: keyword)
            case .profileList, .messageCenter, .messageFeed, .messageConversation:
                // Profile and message pages are only reachable from the Profile tab
                // (root-content world); the session host has no
                // representation for them.
                NavigationTrace.log("\(hostName)忽略非媒体 root-content 路由", metadata: [
                    "route": route.navigationTraceSummary,
                ])
            }
        })
    }

    private func applyNavigationStackWrite(_ newPath: [DeepLinkRouter.SessionRoute]) {
        let accepted = DeepLinkNavigationPathCoordinator.shouldApply(
            displayedPath: displayedPath,
            routerPath: router.path,
            newPath: newPath,
            navigationGuard: presentationGuard
        )
        NavigationTrace.log(accepted ? "\(hostName) NavigationStack path 写回" : "\(hostName) NavigationStack path 写回被拒绝", metadata: [
            "displayedDepth": String(displayedPath.count),
            "routerDepth": String(router.path.count),
            "newDepth": String(newPath.count),
            "displayedPath": NavigationTrace.sessionPathSummary(displayedPath),
            "routerPath": NavigationTrace.sessionPathSummary(router.path),
            "newPath": NavigationTrace.sessionPathSummary(newPath),
        ], includeStack: true)
        guard accepted else { return }
        displayedPath = newPath
        router.replacePathFromNavigation(newPath)
    }

    func syncDisplayedPathFromRouter(animated: Bool, deferToNextRunLoop: Bool = false) {
        let targetPath = router.path
        guard displayedPath.map(\.navigationContentIdentity) != targetPath.map(\.navigationContentIdentity) else { return }
        NavigationTrace.log("\(hostName)同步 router.path 到 displayedPath", metadata: [
            "animated": String(animated),
            "deferToNextRunLoop": String(deferToNextRunLoop),
            "oldDisplayedDepth": String(displayedPath.count),
            "targetDepth": String(targetPath.count),
            "oldDisplayedPath": NavigationTrace.sessionPathSummary(displayedPath),
            "targetPath": NavigationTrace.sessionPathSummary(targetPath),
            "transitionWorld": transitionWorld,
            "transitionMode": transitionMode(fromDepth: displayedPath.count, toDepth: targetPath.count),
            "transitionBoundary": "same-world",
            "expectedToolbarMorph": String(targetPath.count > displayedPath.count),
        ], includeStack: true)
        let apply = {
            if animated {
                withAnimation {
                    displayedPath = targetPath
                }
            } else {
                displayedPath = targetPath
            }
        }
        if deferToNextRunLoop {
            DispatchQueue.main.async(execute: apply)
        } else {
            apply()
        }
    }

    private func transitionMode(fromDepth oldDepth: Int, toDepth newDepth: Int) -> String {
        if newDepth > oldDepth {
            return "native-navigation-stack-push-sync"
        }
        if newDepth < oldDepth {
            return "native-navigation-stack-pop-sync"
        }
        return "navigation-stack-replace-sync"
    }
}

/// Wrapper that hosts the active media/content session above the tab UI.
/// The session itself is explicit (`router.pending`); SwiftUI's path binding
/// is allowed to mirror user pops inside the session, but not to create or
/// destroy the session by itself.
struct DeepLinkPlayerHost: View {
    @EnvironmentObject private var router: DeepLinkRouter
    @EnvironmentObject private var presentationGuard: PlayerPresentationNavigationGuard
    let onRootDismissed: (TimeInterval) -> Void
    /// Single source of truth for the host's horizontal position.
    /// Driven by:
    ///   - `onAppear`: animates from `screenWidth` → 0 (slide-in).
    ///   - swipe-back drag: tracks the user's finger directly.
    ///   - `dismiss()`: animates to `screenWidth` then clears
    ///     `router.pending`. Keeping a single state variable means
    ///     the only animation in flight is one CADisplayLink-driven
    ///     `.interactiveSpring`, which automatically opts into the
    ///     ProMotion 120 Hz path.
    @State private var offsetX: CGFloat = UIScreen.main.bounds.width
    @State private var pendingDismissWork: DispatchWorkItem?
    @State private var isRootDismissInFlight = false
    @State private var animatedInRouteID: UUID?
    @State private var displayedPath: [DeepLinkRouter.SessionRoute] = []
    /// Native UIKit-style spring. `interpolatingSpring` produces a
    /// physics curve that SwiftUI drives via the underlying
    /// `CADisplayLink`, which on ProMotion devices ticks at 120 Hz
    /// for the duration of the animation. Fixed-duration curves
    /// (`easeOut`, `linear`) clamp to the legacy 60 Hz path on some
    /// SwiftUI builds; springs do not.
    private static let slideSpring: Animation = .interactiveSpring(
        response: 0.34,
        dampingFraction: 0.86,
        blendDuration: 0
    )
    private static let hostReleaseGrace: TimeInterval = 0.85

    private var navigation: SessionHostNavigation {
        SessionHostNavigation(router: router, presentationGuard: presentationGuard,
                              displayedPath: $displayedPath, isSplit: false)
    }

    var body: some View {
        NavigationStack(path: navigation.controlledNavigationPath) {
            Color.clear
                .background(IbiliTheme.background)
                .navigationHistoryTitle("关闭")
            .navigationDestination(for: DeepLinkRouter.SessionRoute.self) { route in
                destinationView(for: route)
                    .id(route.navigationContentIdentity)
                    .environment(\.dismissPlayerHost, dismiss)
                    .navigationBarBackButtonHidden(router.path.count <= 1)
                    .toolbar { rootDismissToolbar(for: route) }
            }
        }
        .tint(IbiliTheme.textPrimary)
        .environment(\.isInPlayerHostNavigation, true)
        .environment(\.rootContentNavigation, navigation.hostContentNavigation)
        .environment(\.beginNativePlayerFullscreenExit, presentationGuard.beginNativeFullscreenExitProtection)
        .environment(\.endNativePlayerFullscreenExit, presentationGuard.endNativeFullscreenExitProtection)
        .environment(\.openURL, OpenURLAction { url in
            handleLocalDeepLink(url)
        })
        .background(IbiliTheme.background)
        .offset(x: offsetX)
        .allowsHitTesting(!isRootDismissInFlight)
        .onAppear {
            NavigationTrace.pageAppear("DeepLinkPlayerHost", metadata: hostTraceMetadata(reason: "appear"))
            cancelPendingDismiss(resetRouterDismissal: true)
            if router.pending != nil {
                isRootDismissInFlight = false
            }
            navigation.syncPlayerSessions()
            animateHostInIfNeeded(for: router.pending?.id)
            navigation.syncDisplayedPathFromRouter(animated: true, deferToNextRunLoop: true)
            revealHostIfNeeded(reason: "appear")
        }
        .onChange(of: router.pending?.id) { newRouteID in
            NavigationTrace.log("播放器宿主观察 pending 变化", metadata: hostTraceMetadata(reason: "pending").merging([
                "newPendingID": newRouteID?.uuidString ?? "nil",
            ]) { current, _ in current }, includeStack: true)
            cancelPendingDismiss(resetRouterDismissal: true)
            if newRouteID != nil {
                isRootDismissInFlight = false
                router.cancelRootSessionDismissal()
                animateHostInIfNeeded(for: newRouteID)
                navigation.syncDisplayedPathFromRouter(animated: true, deferToNextRunLoop: true)
                revealHostIfNeeded(reason: "pending")
            } else {
                animatedInRouteID = nil
                displayedPath = []
            }
            navigation.syncPlayerSessions()
        }
        .onChange(of: router.path.map(\.navigationContentIdentity)) { _ in
            NavigationTrace.log("播放器宿主观察 router.path 变化", metadata: hostTraceMetadata(reason: "routerPath"), includeStack: true)
            cancelPendingDismiss(resetRouterDismissal: true)
            if router.pending != nil {
                isRootDismissInFlight = false
                router.cancelRootSessionDismissal()
                navigation.syncDisplayedPathFromRouter(animated: true)
                revealHostIfNeeded(reason: "path")
            }
            navigation.syncPlayerSessions()
        }
        // The root player is a custom slide-over host rather than a
        // UIKit navigation controller, so the system only gives us
        // edge-pop for pushed children. Install a pass-through pan
        // recognizer on the host view: horizontal right swipes from
        // anywhere in a player page dismiss/pop, while vertical
        // scrolling and normal taps continue to hit the content below.
        .overlay {
            PlayerHostAnyAreaSwipeBackInstaller(
                isEnabled: isAnyAreaPlayerSwipeBackEnabled,
                onChanged: handleAnyAreaSwipeBackChanged,
                onEnded: handleAnyAreaSwipeBackEnded,
                onCancelled: handleAnyAreaSwipeBackCancelled
            )
            .allowsHitTesting(false)
        }
        .onDisappear {
            NavigationTrace.pageDisappear("DeepLinkPlayerHost", metadata: hostTraceMetadata(reason: "disappear"))
            cancelPendingDismiss(resetRouterDismissal: true)
            isRootDismissInFlight = false
        }
    }

    /// Pop one navigation layer. If the player session has pushed
    /// child routes (related video / season episode), pop the top
    /// of `router.path` and let `NavigationStack` animate the pop
    /// natively — the slide host stays put. Only when we're already
    /// at the root pending route do we slide the host off-screen
    /// and then clear the session.
    ///
    /// Order matters: we kick off the slide spring FIRST so the
    /// animation has a frame budget, and only AFTER the spring's
    /// settle time do we tear the AVPlayer / HLS proxy / danmaku
    /// canvas down. Tearing them on the same runloop tick would
    /// stall the spring's first frame and re-introduce the visible
    /// "frozen" lag the user complained about.
    private func dismiss() {
        NavigationTrace.log("播放器宿主 dismiss 请求", metadata: hostTraceMetadata(reason: "dismiss"), includeStack: true)
        if router.path.count > 1 {
            router.popLastRoute()
            return
        }
        let width = UIScreen.main.bounds.width
        isRootDismissInFlight = true
        router.beginRootSessionDismissal()
        withAnimation(Self.slideSpring) {
            offsetX = width
        }
        cancelPendingDismiss(resetRouterDismissal: false)
        let dismissingRouteID = router.pending?.id
        let work = DispatchWorkItem {
            guard router.pending?.id == dismissingRouteID,
                  router.path.count <= 1 else { return }
            NavigationTrace.log("播放器宿主 root dismiss 执行关闭", metadata: hostTraceMetadata(reason: "dismissWork"), includeStack: true)
            onRootDismissed(Self.hostReleaseGrace)
            router.closeSession()
        }
        pendingDismissWork = work
        // Defer the heavy session teardown to a later runloop tick so
        // SwiftUI commits the slide animation before AVPlayer / local-HLS /
        // synchronized-overlay teardown work reaches the main thread. By the
        // time the teardown runs, the host is already
        // off-screen, so the user never sees the freeze.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.34, execute: work)
    }

    @ToolbarContentBuilder
    private func rootDismissToolbar(for route: DeepLinkRouter.SessionRoute) -> some ToolbarContent {
        if router.path.count <= 1 {
            ToolbarItem(placement: .topBarLeading) {
                Button {
                    NavigationTrace.withUserAction("playerHost.backButton", metadata: route.navigationTraceMetadata) {
                        dismiss()
                    }
                } label: {
                    Image(systemName: "chevron.backward")
                        .fontWeight(.semibold)
                }
                .tint(IbiliTheme.textPrimary)
            }
        }
    }

    private func cancelPendingDismiss(resetRouterDismissal: Bool) {
        pendingDismissWork?.cancel()
        pendingDismissWork = nil
        if resetRouterDismissal, isRootDismissInFlight {
            router.cancelRootSessionDismissal()
        }
    }

    private func animateHostInIfNeeded(for routeID: UUID?) {
        guard let routeID else { return }
        guard animatedInRouteID != routeID else { return }
        NavigationTrace.log("播放器宿主执行自定义滑入转场", metadata: [
            "routeID": routeID.uuidString,
            "transitionWorld": "root-content-to-session-host",
            "transitionMode": "custom-host-slide-in",
            "transitionBoundary": "world-boundary",
            "expectedToolbarMorph": "false",
        ].merging(hostTraceMetadata(reason: "animateHostIn")) { current, _ in current }, includeStack: true)
        offsetX = UIScreen.main.bounds.width
        withAnimation(Self.slideSpring) {
            offsetX = 0
        }
        animatedInRouteID = routeID
    }

    private func revealHostIfNeeded(reason: String) {
        guard router.pending != nil, offsetX > 0.5 else { return }
        AppLog.debug("router", "恢复播放器宿主可见", metadata: [
            "reason": reason,
            "offsetX": String(format: "%.1f", offsetX),
            "pendingID": router.pending?.id.uuidString ?? "nil",
            "pathDepth": String(router.path.count),
        ])
        withAnimation(Self.slideSpring) {
            offsetX = 0
        }
    }

    private func handleLocalDeepLink(_ url: URL) -> OpenURLAction.Result {
        router.handle(url)
    }

    @ViewBuilder
    private func destinationView(for route: DeepLinkRouter.SessionRoute) -> some View {
        DeepLinkRouteContent.destinationView(
            for: route,
            onPictureInPictureTransition: navigation.handlePictureInPictureTransition,
            onPictureInPictureRestore: navigation.restorePictureInPicture
        )
    }

    private var isAnyAreaPlayerSwipeBackEnabled: Bool {
        guard router.pending != nil, !isRootDismissInFlight else { return false }
        return router.path.count <= 1
            && (router.path.last?.playerRoute != nil || router.path.last?.liveRoute != nil)
    }

    private func handleAnyAreaSwipeBackChanged(_ translationX: CGFloat) {
        guard isAnyAreaPlayerSwipeBackEnabled else { return }
        offsetX = min(max(translationX, 0), UIScreen.main.bounds.width)
    }

    private func handleAnyAreaSwipeBackEnded(translationX: CGFloat, velocityX: CGFloat) {
        guard isAnyAreaPlayerSwipeBackEnabled else {
            handleAnyAreaSwipeBackCancelled()
            return
        }
        if translationX > 80 || velocityX > 650 {
            NavigationTrace.log("播放器宿主任意区域滑动返回触发", metadata: [
                "translationX": String(format: "%.1f", translationX),
                "velocityX": String(format: "%.1f", velocityX),
            ].merging(hostTraceMetadata(reason: "swipeBack")) { current, _ in current }, includeStack: true)
            dismiss()
        } else {
            handleAnyAreaSwipeBackCancelled()
        }
    }

    private func handleAnyAreaSwipeBackCancelled() {
        guard router.path.count <= 1 else { return }
        withAnimation(Self.slideSpring) {
            offsetX = 0
        }
    }

    private func hostTraceMetadata(reason: String) -> [String: String] {
        [
            "reason": reason,
            "pending": router.pending?.navigationTraceSummary ?? "nil",
            "routerDepth": String(router.path.count),
            "displayedDepth": String(displayedPath.count),
            "routerPath": NavigationTrace.sessionPathSummary(router.path),
            "displayedPath": NavigationTrace.sessionPathSummary(displayedPath),
            "offsetX": String(format: "%.1f", offsetX),
            "isRootDismissInFlight": String(isRootDismissInFlight),
        ]
    }
}

struct DeepLinkSplitHost: View {
    @EnvironmentObject private var router: DeepLinkRouter
    @EnvironmentObject private var presentationGuard: PlayerPresentationNavigationGuard
    let onRootDismiss: () -> Void
    @State private var displayedPath: [DeepLinkRouter.SessionRoute] = []

    private var navigation: SessionHostNavigation {
        SessionHostNavigation(router: router, presentationGuard: presentationGuard,
                              displayedPath: $displayedPath, isSplit: true)
    }

    var body: some View {
        NavigationStack(path: navigation.controlledNavigationPath) {
            splitEmptyState
                .navigationHistoryTitle("选择内容")
            .navigationDestination(for: DeepLinkRouter.SessionRoute.self) { route in
                DeepLinkRouteContent.destinationView(
                    for: route,
                    onPictureInPictureTransition: navigation.handlePictureInPictureTransition,
                    onPictureInPictureRestore: navigation.restorePictureInPicture
                )
                .id(route.navigationContentIdentity)
                .environment(\.dismissPlayerHost, dismiss)
                .navigationBarBackButtonHidden(router.path.count <= 1)
                .toolbar { rootDismissToolbar(for: route) }
            }
        }
        .tint(IbiliTheme.textPrimary)
        .environment(\.isInPlayerHostNavigation, true)
        .environment(\.prefersSplitRootSelection, false)
        .environment(\.splitRootIsActive, true)
        .environment(\.rootContentNavigation, navigation.hostContentNavigation)
        .environment(\.beginNativePlayerFullscreenExit, presentationGuard.beginNativeFullscreenExitProtection)
        .environment(\.endNativePlayerFullscreenExit, presentationGuard.endNativeFullscreenExitProtection)
        .background(IbiliTheme.background)
        .onAppear {
            NavigationTrace.pageAppear("DeepLinkSplitHost", metadata: splitTraceMetadata(reason: "appear"))
            navigation.syncDisplayedPathFromRouter(animated: true, deferToNextRunLoop: true)
            navigation.syncPlayerSessions()
        }
        .onChange(of: router.pending?.id) { newRouteID in
            NavigationTrace.log("Split 宿主观察 pending 变化", metadata: splitTraceMetadata(reason: "pending").merging([
                "newPendingID": newRouteID?.uuidString ?? "nil",
            ]) { current, _ in current }, includeStack: true)
            router.cancelRootSessionDismissal()
            navigation.syncDisplayedPathFromRouter(animated: true, deferToNextRunLoop: true)
            navigation.syncPlayerSessions()
        }
        .onChange(of: router.path.map(\.navigationContentIdentity)) { _ in
            NavigationTrace.log("Split 宿主观察 router.path 变化", metadata: splitTraceMetadata(reason: "routerPath"), includeStack: true)
            router.cancelRootSessionDismissal()
            navigation.syncDisplayedPathFromRouter(animated: true)
            navigation.syncPlayerSessions()
        }
        .onDisappear {
            NavigationTrace.pageDisappear("DeepLinkSplitHost", metadata: splitTraceMetadata(reason: "disappear"))
            navigation.syncPlayerSessions()
        }
    }

    private var splitEmptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "play.rectangle")
                .font(.system(size: 34, weight: .semibold))
                .foregroundStyle(IbiliTheme.textSecondary)
            Text("选择一个内容开始播放")
                .font(.subheadline)
                .foregroundStyle(IbiliTheme.textSecondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(IbiliTheme.background)
    }

    private func dismiss() {
        NavigationTrace.log("Split 宿主 dismiss 请求", metadata: splitTraceMetadata(reason: "dismiss"), includeStack: true)
        if router.path.count > 1 {
            router.popLastRoute()
            return
        }
        onRootDismiss()
    }

    @ToolbarContentBuilder
    private func rootDismissToolbar(for route: DeepLinkRouter.SessionRoute) -> some ToolbarContent {
        if router.path.count <= 1 {
            ToolbarItem(placement: .topBarLeading) {
                Button {
                    NavigationTrace.withUserAction("splitHost.backButton", metadata: route.navigationTraceMetadata) {
                        dismiss()
                    }
                } label: {
                    Image(systemName: "xmark")
                        .fontWeight(.semibold)
                }
                .tint(IbiliTheme.textPrimary)
            }
        }
    }

    private func splitTraceMetadata(reason: String) -> [String: String] {
        [
            "reason": reason,
            "pending": router.pending?.navigationTraceSummary ?? "nil",
            "routerDepth": String(router.path.count),
            "displayedDepth": String(displayedPath.count),
            "routerPath": NavigationTrace.sessionPathSummary(router.path),
            "displayedPath": NavigationTrace.sessionPathSummary(displayedPath),
        ]
    }
}

struct DeepLinkRouteContent {
    @ViewBuilder
    @MainActor
    static func destinationView(
        for route: DeepLinkRouter.SessionRoute,
        onPictureInPictureTransition: @escaping (PlayerPictureInPictureTransition, UUID) -> Void,
        onPictureInPictureRestore: @escaping (UUID, @escaping (Bool) -> Void) -> Void
    ) -> some View {
        switch route {
        case .player(let playerRoute):
            playerDestination(
                for: playerRoute,
                onPictureInPictureTransition: onPictureInPictureTransition,
                onPictureInPictureRestore: onPictureInPictureRestore
            )
            .id(playerRoute.navigationContentIdentity)
            .navigationTracePage("HostRoute:player", metadata: playerRoute.navigationTraceMetadata)
        case .live(let liveRoute):
            liveDestination(for: liveRoute)
                .id(liveRoute.navigationContentIdentity)
                .navigationTracePage("HostRoute:live", metadata: liveRoute.navigationTraceMetadata)
        case .userSpace(let userSpaceRoute):
            UserSpaceView(mid: userSpaceRoute.mid)
                .navigationTracePage("HostRoute:user", metadata: [
                    "routeID": userSpaceRoute.id.uuidString,
                    "mid": String(userSpaceRoute.mid),
                ])
        case .dynamicDetail(let detailRoute):
            DynamicDetailView(item: detailRoute.item)
                .navigationTracePage("HostRoute:dynamic", metadata: [
                    "routeID": detailRoute.id.uuidString,
                    "dynamicID": detailRoute.item.id,
                    "dynamicKind": "\(detailRoute.item.kind)",
                ])
        case .article(let articleRoute):
            ArticleView(articleID: articleRoute.articleID, kind: articleRoute.kind)
                .navigationTracePage("HostRoute:article", metadata: [
                    "routeID": articleRoute.id.uuidString,
                    "articleID": articleRoute.articleID,
                    "kind": articleRoute.kind,
                ])
        case .search(let searchRoute):
            SearchRouteView(keyword: searchRoute.keyword)
                .navigationTracePage("HostRoute:search", metadata: [
                    "routeID": searchRoute.id.uuidString,
                    "keyword": searchRoute.keyword,
                ])
        }
    }

    @MainActor
    static func playerDestination(
        for route: DeepLinkRouter.PlayerRoute,
        onPictureInPictureTransition: @escaping (PlayerPictureInPictureTransition, UUID) -> Void,
        onPictureInPictureRestore: @escaping (UUID, @escaping (Bool) -> Void) -> Void
    ) -> some View {
        PlayerView(
            item: route.item,
            offlineOnly: route.offlineOnly,
            commentTarget: route.commentTarget,
            viewModel: PlayerRuntimeCoordinator.shared.viewModel(for: route.id),
            onPictureInPictureTransition: { transition in
                onPictureInPictureTransition(transition, route.id)
            },
            onPictureInPictureRestore: { completion in
                onPictureInPictureRestore(route.id, completion)
            }
        )
        .tint(IbiliTheme.textPrimary)
    }

    @MainActor
    static func liveDestination(for route: DeepLinkRouter.LiveRoute) -> some View {
        LiveRoomView(
            route: route,
            vm: LiveRuntimeCoordinator.shared.viewModel(for: route.id)
        )
        .tint(IbiliTheme.textPrimary)
    }

}

private struct PlayerHostAnyAreaSwipeBackInstaller: UIViewRepresentable {
    let isEnabled: Bool
    let onChanged: (CGFloat) -> Void
    let onEnded: (_ translationX: CGFloat, _ velocityX: CGFloat) -> Void
    let onCancelled: () -> Void

    func makeUIView(context: Context) -> UIView {
        let view = UIView(frame: .zero)
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        context.coordinator.install(from: view)
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.updateEnabled(isEnabled)
        context.coordinator.install(from: uiView)
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var parent: PlayerHostAnyAreaSwipeBackInstaller
        private weak var installedTarget: UIView?
        private weak var pan: UIPanGestureRecognizer?
        private var hasBegunSwipe = false

        init(parent: PlayerHostAnyAreaSwipeBackInstaller) {
            self.parent = parent
        }

        func install(from markerView: UIView) {
            DispatchQueue.main.async { [weak self, weak markerView] in
                guard let self, let markerView else { return }
                guard let target = markerView.window ?? markerView.superview?.window else { return }
                guard self.installedTarget !== target else { return }

                if let pan = self.pan, let oldTarget = self.installedTarget {
                    oldTarget.removeGestureRecognizer(pan)
                }

                let pan = UIPanGestureRecognizer(target: self, action: #selector(self.handlePan(_:)))
                pan.cancelsTouchesInView = false
                pan.delaysTouchesBegan = false
                pan.delaysTouchesEnded = false
                pan.delegate = self
                pan.isEnabled = self.parent.isEnabled
                target.addGestureRecognizer(pan)

                self.installedTarget = target
                self.pan = pan
            }
        }

        deinit {
            if let pan, let installedTarget {
                installedTarget.removeGestureRecognizer(pan)
            }
        }

        func updateEnabled(_ isEnabled: Bool) {
            pan?.isEnabled = isEnabled
            if !isEnabled || ModalGestureShield.isActive {
                hasBegunSwipe = false
            }
        }

        @objc private func handlePan(_ recognizer: UIPanGestureRecognizer) {
            switch recognizer.state {
            case .began:
                if PlayerSwipeBackGestureExclusions.contains(
                    point: recognizer.location(in: recognizer.view),
                    in: recognizer.view
                ) {
                    hasBegunSwipe = false
                    parent.onCancelled()
                    return
                }
                hasBegunSwipe = true
            case .changed:
                guard hasBegunSwipe else { return }
                parent.onChanged(recognizer.translation(in: recognizer.view).x)
            case .ended:
                guard hasBegunSwipe else { return }
                hasBegunSwipe = false
                let translation = recognizer.translation(in: recognizer.view)
                let velocity = recognizer.velocity(in: recognizer.view)
                parent.onEnded(translation.x, velocity.x)
            case .cancelled, .failed:
                hasBegunSwipe = false
                parent.onCancelled()
            default:
                break
            }
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard parent.isEnabled,
                  !ModalGestureShield.isActive,
                  let pan = gestureRecognizer as? UIPanGestureRecognizer else { return false }
            guard !hasActivePresentedController(from: pan.view) else { return false }
            guard !PlayerSwipeBackGestureExclusions.contains(
                point: pan.location(in: pan.view),
                in: pan.view
            ) else { return false }
            guard !beganInsideHorizontalScrollView(pan) else { return false }
            let velocity = pan.velocity(in: pan.view)
            guard velocity.x > 180 else { return false }
            return abs(velocity.x) > abs(velocity.y) * 1.35
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldReceive touch: UITouch) -> Bool {
            guard parent.isEnabled,
                  !ModalGestureShield.isActive else { return false }
            if PlayerSwipeBackGestureExclusions.contains(touch, in: gestureRecognizer.view) {
                return false
            }
            if touch.view?.isInsideHorizontalScrollView == true {
                return false
            }
            var view = touch.view
            while let current = view {
                if current is UIControl {
                    return false
                }
                view = current.superview
            }
            return true
        }

        private func beganInsideHorizontalScrollView(_ pan: UIPanGestureRecognizer) -> Bool {
            guard let host = pan.view else { return false }
            let location = pan.location(in: host)
            guard let hitView = host.hitTest(location, with: nil) else { return false }
            return hitView.isInsideHorizontalScrollView
        }

        private func hasActivePresentedController(from view: UIView?) -> Bool {
            guard let root = view?.window?.rootViewController else { return false }
            return root.presentedViewController != nil
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            if PlayerSwipeBackGestureExclusions.isRegisteredOrDescendant(otherGestureRecognizer.view) {
                return false
            }
            return true
        }
    }
}

private extension UIView {
    var isInsideHorizontalScrollView: Bool {
        var view: UIView? = self
        while let current = view {
            if let scrollView = current as? UIScrollView,
               scrollView.bounds.width > 0,
               scrollView.contentSize.width > scrollView.bounds.width + 1,
               scrollView.alwaysBounceVertical == false {
                return true
            }
            view = current.superview
        }
        return false
    }
}
