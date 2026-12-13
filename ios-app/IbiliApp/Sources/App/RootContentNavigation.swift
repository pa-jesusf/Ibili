import SwiftUI

/// Profile sub-list pages (history / watch-later / …) pushed from the
/// Profile tab. Route-based (instead of plain `NavigationLink`) so the
/// stack stays homogeneous with the value-based `.player` pushes —
/// mixing view-destination links with path pushes in the same
/// `NavigationStack` breaks the native push transition (no toolbar
/// morph) when a video is opened from inside these lists.
enum ProfileListKind: Hashable {
    case history
    case watchLater
    case favorites(mid: Int64)
    case favoriteResources(folderId: Int64, title: String)
    case subscriptions(mid: Int64)
    case subscriptionResources(SubscriptionFolderDTO)
    case followedPgc
    case offlineCache

    var traceName: String {
        switch self {
        case .history:
            return "history"
        case .watchLater:
            return "watchLater"
        case .favorites(let mid):
            return "favorites:\(mid)"
        case .favoriteResources(let folderId, let title):
            return "favoriteResources:\(folderId):\(title)"
        case .subscriptions(let mid):
            return "subscriptions:\(mid)"
        case .subscriptionResources(let folder):
            return "subscriptionResources:\(folder.folderID):\(folder.title)"
        case .followedPgc:
            return "followedPgc"
        case .offlineCache:
            return "offlineCache"
        }
    }
}

enum MessageFeedKind: String, CaseIterable, Hashable, Identifiable {
    case reply
    case at
    case like
    case system

    var id: String { rawValue }

    var title: String {
        switch self {
        case .reply:
            return "回复我的"
        case .at:
            return "@我"
        case .like:
            return "收到的赞"
        case .system:
            return "系统通知"
        }
    }

    var symbol: String {
        switch self {
        case .reply:
            return "bubble.left.and.bubble.right"
        case .at:
            return "at"
        case .like:
            return "hand.thumbsup"
        case .system:
            return "bell.badge"
        }
    }
}

enum RootContentRoute: Hashable {
    case player(DeepLinkRouter.PlayerRoute)
    case live(DeepLinkRouter.LiveRoute)
    case userSpace(mid: Int64)
    case dynamicDetail(DynamicItemDTO)
    case article(id: String, kind: String)
    case search(keyword: String)
    case profileList(ProfileListKind)
    case messageCenter
    case messageFeed(MessageFeedKind)
    case messageConversation(MessageSessionDTO)

    var playerRoute: DeepLinkRouter.PlayerRoute? {
        guard case .player(let route) = self else { return nil }
        return route
    }

    var liveRoute: DeepLinkRouter.LiveRoute? {
        guard case .live(let route) = self else { return nil }
        return route
    }

    /// Session-world representation used by the presentation guard and
    /// PiP snapshots. Profile list pages have no session equivalent
    /// (they never appear in the media host worlds), so they map to
    /// `nil` and are dropped from snapshots via `compactMap`.
    var sessionRoute: DeepLinkRouter.SessionRoute? {
        switch self {
        case .player(let route):
            return .player(route)
        case .live(let route):
            return .live(route)
        case .userSpace(let mid):
            return .userSpace(DeepLinkRouter.UserSpaceRoute(mid: mid))
        case .dynamicDetail(let item):
            return .dynamicDetail(DeepLinkRouter.DynamicDetailRoute(item: item))
        case .article(let id, let kind):
            return .article(DeepLinkRouter.ArticleRoute(articleID: id, kind: kind))
        case .search(let keyword):
            return .search(DeepLinkRouter.SearchRoute(keyword: keyword))
        case .profileList, .messageCenter, .messageFeed, .messageConversation:
            return nil
        }
    }

    init(sessionRoute: DeepLinkRouter.SessionRoute) {
        switch sessionRoute {
        case .player(let route):
            self = .player(route)
        case .live(let route):
            self = .live(route)
        case .userSpace(let route):
            self = .userSpace(mid: route.mid)
        case .dynamicDetail(let route):
            self = .dynamicDetail(route.item)
        case .article(let route):
            self = .article(id: route.articleID, kind: route.kind)
        case .search(let route):
            self = .search(keyword: route.keyword)
        }
    }
}

struct RootContentNavigationActions {
    var open: (RootContentRoute) -> Void = { _ in }
    var replaceCurrent: (RootContentRoute) -> Void = { _ in }
    var minimizePlayer: () -> Void = {}

    @MainActor
    func openPlayer(_ item: FeedItemDTO,
                    offlineOnly: Bool = false,
                    commentTarget: PlayerCommentTarget? = nil,
                    mode: DeepLinkRouter.OpenMode = .push) {
        NavigationTrace.log("根内容导航请求", metadata: [
            "request": "openPlayer",
            "aid": String(item.aid),
            "cid": String(item.cid),
            "bvid": item.bvid,
            "title": item.title,
            "offlineOnly": String(offlineOnly),
            "mode": "\(mode)",
            "transitionWorld": "root-content",
            "transitionMode": "intent",
        ], includeStack: true)
        let route = RootContentRoute.player(DeepLinkRouter.PlayerRoute(
            item: item,
            offlineOnly: offlineOnly,
            commentTarget: commentTarget
        ))
        switch mode {
        case .push:
            open(route)
        case .replaceCurrent:
            replaceCurrent(route)
        }
    }

    @MainActor
    func openMessageConversation(_ session: MessageSessionDTO) {
        guard session.talkerID > 0 else { return }
        open(.messageConversation(session))
    }

    @MainActor
    func openLive(roomID: Int64, title: String = "", cover: String = "", anchorName: String = "") {
        guard roomID > 0 else { return }
        NavigationTrace.log("根内容导航请求", metadata: [
            "request": "openLive",
            "roomID": String(roomID),
            "title": title,
            "anchorName": anchorName,
            "transitionWorld": "root-content",
            "transitionMode": "intent",
        ], includeStack: true)
        open(.live(DeepLinkRouter.LiveRoute(
            roomID: roomID,
            title: title,
            cover: cover,
            anchorName: anchorName
        )))
    }

    @MainActor
    func openUserSpace(mid: Int64) {
        guard mid > 0 else { return }
        NavigationTrace.log("根内容导航请求", metadata: [
            "request": "openUserSpace",
            "mid": String(mid),
            "transitionWorld": "root-content",
            "transitionMode": "intent",
        ], includeStack: true)
        open(.userSpace(mid: mid))
    }

    @MainActor
    func openDynamicDetail(_ item: DynamicItemDTO) {
        NavigationTrace.log("根内容导航请求", metadata: [
            "request": "openDynamicDetail",
            "dynamicID": item.id,
            "dynamicKind": "\(item.kind)",
            "transitionWorld": "root-content",
            "transitionMode": "intent",
        ], includeStack: true)
        open(.dynamicDetail(item))
    }

    @MainActor
    func openArticle(id: String, kind: String = "read") {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        NavigationTrace.log("根内容导航请求", metadata: [
            "request": "openArticle",
            "articleID": trimmed,
            "kind": kind,
            "transitionWorld": "root-content",
            "transitionMode": "intent",
        ], includeStack: true)
        open(.article(id: trimmed, kind: kind == "opus" ? "opus" : "read"))
    }

    @MainActor
    func openSearch(keyword: String) {
        let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        NavigationTrace.log("根内容导航请求", metadata: [
            "request": "openSearch",
            "keyword": trimmed,
            "transitionWorld": "root-content",
            "transitionMode": "intent",
        ], includeStack: true)
        open(.search(keyword: trimmed))
    }

    @MainActor
    func openPgc(seasonID: Int64 = 0, epID: Int64 = 0, resumePositionMs: Int64? = nil) {
        guard seasonID > 0 || epID > 0 else { return }
        Task { @MainActor in
            do {
                let season = try await CoreClient.shared.perform(priority: .userInitiated) { core in
                    try core.pgcSeason(seasonID: seasonID, epID: epID)
                }
                let episode = DeepLinkRouter.selectEpisode(from: season, epID: epID)
                guard let episode else { return }
                openPlayer(DeepLinkRouter.makePgcFeedItem(season: season, episode: episode, resumePositionMs: resumePositionMs))
            } catch {
                AppLog.error("navigation", "根内容 PGC 路由解析失败", error: error, metadata: [
                    "seasonID": String(seasonID),
                    "epID": String(epID),
                ])
            }
        }
    }

    @MainActor
    func openProfileList(_ kind: ProfileListKind) {
        NavigationTrace.log("根内容导航请求", metadata: [
            "request": "openProfileList",
            "kind": kind.traceName,
            "transitionWorld": "root-content",
            "transitionMode": "intent",
        ], includeStack: true)
        open(.profileList(kind))
    }

    @MainActor
    func openMessageCenter() {
        NavigationTrace.log("根内容导航请求", metadata: [
            "request": "openMessageCenter",
            "transitionWorld": "root-content",
            "transitionMode": "intent",
        ], includeStack: true)
        open(.messageCenter)
    }

    @MainActor
    func openMessageFeed(_ kind: MessageFeedKind) {
        NavigationTrace.log("根内容导航请求", metadata: [
            "request": "openMessageFeed",
            "kind": kind.rawValue,
            "transitionWorld": "root-content",
            "transitionMode": "intent",
        ], includeStack: true)
        open(.messageFeed(kind))
    }

    @MainActor
    func handle(_ url: URL, router: DeepLinkRouter) -> OpenURLAction.Result {
        guard url.scheme?.lowercased() == "ibili" else { return .systemAction }
        NavigationTrace.log("根内容 openURL", metadata: [
            "url": url.absoluteString,
            "transitionWorld": "root-content",
            "transitionMode": "open-url",
        ], includeStack: true)
        let host = (url.host ?? "").lowercased()
        let path = url.lastPathComponent
        switch host {
        case "bv", "av":
            guard let item = VideoLinkRequest.feedItem(from: url) else { return .discarded }
            openPlayer(item)
            return .handled
        case "live":
            if let roomID = Int64(path) {
                openLive(roomID: roomID)
            }
            return .handled
        case "pgc", "bangumi":
            let resume = URLComponents(url: url, resolvingAgainstBaseURL: false).flatMap(VideoLinkRequest.progressMilliseconds)
            let components = url.pathComponents.filter { $0 != "/" }
            if components.count >= 2 {
                switch components[0] {
                case "ep":
                    if let epID = VideoLinkRequest.positiveID(components[1]) { openPgc(epID: epID, resumePositionMs: resume) }
                case "ss", "season":
                    if let seasonID = VideoLinkRequest.positiveID(components[1]) { openPgc(seasonID: seasonID, resumePositionMs: resume) }
                default:
                    break
                }
            } else if let epID = DeepLinkRouter.extractFirstNumber(from: path), host == "pgc" {
                openPgc(epID: Int64(epID) ?? 0, resumePositionMs: resume)
            }
            return .handled
        case "space", "user":
            if let mid = Int64(path) {
                openUserSpace(mid: mid)
            }
            return .handled
        case "article":
            let components = url.pathComponents.filter { $0 != "/" }
            if components.count >= 2 {
                openArticle(id: components[1], kind: components[0])
            }
            return .handled
        case "cv", "read":
            if let cvid = DeepLinkRouter.extractFirstNumber(from: path) {
                openArticle(id: cvid, kind: "read")
            }
            return .handled
        case "opus":
            if let opusID = DeepLinkRouter.extractFirstNumber(from: path) {
                openArticle(id: opusID, kind: "opus")
            }
            return .handled
        case "search":
            let keyword = url.queryParameters["keyword"]?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if let keyword, !keyword.isEmpty {
                openSearch(keyword: keyword)
            }
            return .handled
        default:
            return router.handle(url)
        }
    }
}

private struct RootContentNavigationActionsKey: EnvironmentKey {
    static let defaultValue = RootContentNavigationActions()
}

extension EnvironmentValues {
    var rootContentNavigation: RootContentNavigationActions {
        get { self[RootContentNavigationActionsKey.self] }
        set { self[RootContentNavigationActionsKey.self] = newValue }
    }
}

struct RootContentNavigationStack<Root: View>: View {
    @EnvironmentObject private var router: DeepLinkRouter
    @EnvironmentObject private var presentationGuard: PlayerPresentationNavigationGuard
    @Binding private var path: [RootContentRoute]
    private let name: String
    private let onMediaRoutesChanged: () -> Void
    private let activateForRestoration: () -> Void
    private let root: () -> Root

    init(
        name: String = "unknown",
        path: Binding<[RootContentRoute]>,
        onMediaRoutesChanged: @escaping () -> Void = {},
        activateForRestoration: @escaping () -> Void = {},
        @ViewBuilder root: @escaping () -> Root
    ) {
        self.name = name
        _path = path
        self.onMediaRoutesChanged = onMediaRoutesChanged
        self.activateForRestoration = activateForRestoration
        self.root = root
    }

    var body: some View {
        let navigation = actions
        NavigationStack(path: controlledPath) {
            root()
                .navigationTracePage("RootContent:\(name)", metadata: rootTraceMetadata)
                .navigationDestination(for: RootContentRoute.self) { route in
                    destinationView(for: route)
                        .navigationTracePage("RootContentRoute", metadata: route.navigationTraceMetadata.merging([
                            "stack": name,
                            "route": route.navigationTraceSummary,
                        ]) { current, _ in current })
                }
        }
        // Injected on the stack (not just `root()`) so views pushed via
        // plain `NavigationLink` (history / watch-later / favorites lists
        // under Profile) also resolve the real actions instead of the
        // no-op `EnvironmentKey` default, which silently swallowed taps.
        .environment(\.rootContentNavigation, navigation)
        .environment(\.openURL, OpenURLAction { url in
            navigation.handle(url, router: router)
        })
        .environment(\.beginNativePlayerFullscreenExit, presentationGuard.beginNativeFullscreenExitProtection)
        .environment(\.endNativePlayerFullscreenExit, presentationGuard.endNativeFullscreenExitProtection)
        .onAppear {
            syncMediaSessions()
        }
        .onChange(of: path.map(\.navigationContentIdentity)) { _ in
            syncMediaSessions()
        }
    }

    private var actions: RootContentNavigationActions {
        RootContentNavigationActions(
            open: { route in
                NavigationTrace.log("根内容导航 append", metadata: [
                    "stack": name,
                    "route": route.navigationTraceSummary,
                    "oldDepth": String(path.count),
                    "transitionWorld": "root-content-stack",
                    "transitionMode": "native-navigation-stack-push",
                    "transitionBoundary": "same-world",
                    "expectedToolbarMorph": "true",
                ].merging(route.navigationTraceMetadata) { current, _ in current }, includeStack: true)
                PlayerRuntimeCoordinator.shared.prepareForNavigationPush(leavingForMedia: route.playerRoute != nil || route.liveRoute != nil)
                path.append(route)
                syncMediaSessions()
            },
            replaceCurrent: { route in
                replaceCurrentRoute(with: route)
            },
            minimizePlayer: {
                // Revealing an older player here would immediately replace the
                // floating session. Return to the nearest non-media page.
                let oldPath = path
                var next = oldPath
                while next.last?.playerRoute != nil || next.last?.liveRoute != nil { next.removeLast() }
                path = next
                prepareRemovedMediaRoutes(from: oldPath, to: next)
                syncMediaSessions()
            }
        )
    }

    private var controlledPath: Binding<[RootContentRoute]> {
        Binding(
            get: { path },
            set: { newPath in
                let oldPath = path
                let accepted = presentationGuard.shouldAcceptPathChange(
                    from: oldPath.compactMap(\.sessionRoute),
                    to: newPath.compactMap(\.sessionRoute)
                )
                NavigationTrace.log(accepted ? "根内容 NavigationStack path 写回" : "根内容 NavigationStack path 写回被拒绝", metadata: [
                    "stack": name,
                    "oldDepth": String(path.count),
                    "newDepth": String(newPath.count),
                    "oldPath": NavigationTrace.rootContentPathSummary(path),
                    "newPath": NavigationTrace.rootContentPathSummary(newPath),
                ], includeStack: true)
                guard accepted else { return }
                if newPath.count < oldPath.count, newPath.last?.playerRoute == nil, newPath.last?.liveRoute == nil {
                    PlayerRuntimeCoordinator.shared.prepareForNavigationAway(from: oldPath.last?.playerRoute?.id)
                }
                path = newPath
                prepareRemovedMediaRoutes(from: oldPath, to: newPath)
                syncMediaSessions()
            }
        )
    }

    @ViewBuilder
    private func destinationView(for route: RootContentRoute) -> some View {
        switch route {
        case .player(let playerRoute):
            DeepLinkRouteContent.playerDestination(
                for: playerRoute,
                onPictureInPictureTransition: { transition, routeID in
                    handlePictureInPictureTransition(transition, routeID: routeID)
                },
                onPictureInPictureRestore: { routeID, completion in
                    restorePictureInPicture(routeID: routeID, completion: completion)
                }
            )
            .id(playerRoute.navigationContentIdentity)
            .toolbar(.hidden, for: .tabBar)
        case .live(let liveRoute):
            DeepLinkRouteContent.liveDestination(for: liveRoute)
                .id(liveRoute.navigationContentIdentity)
                .toolbar(.hidden, for: .tabBar)
        case .userSpace(let mid):
            UserSpaceView(mid: mid)
        case .dynamicDetail(let item):
            DynamicDetailView(item: item)
        case .article(let id, let kind):
            ArticleView(articleID: id, kind: kind)
        case .search(let keyword):
            SearchRouteView(keyword: keyword)
        case .profileList(let kind):
            profileListView(for: kind)
        case .messageCenter:
            MessageCenterView()
        case .messageFeed(let kind):
            MessageFeedListView(kind: kind)
        case .messageConversation(let session):
            MessageConversationView(session: session)
                .toolbar(.hidden, for: .tabBar)
        }
    }

    @ViewBuilder
    private func profileListView(for kind: ProfileListKind) -> some View {
        switch kind {
        case .history:
            HistoryListView()
        case .watchLater:
            WatchLaterListView()
        case .favorites(let mid):
            FavoritesFolderListView(mid: mid)
        case .favoriteResources(let folderId, let title):
            FavoriteResourcesView(folderId: folderId, title: title)
        case .subscriptions(let mid):
            SubscriptionFolderListView(mid: mid)
        case .subscriptionResources(let folder):
            SubscriptionResourcesView(folder: folder)
        case .followedPgc:
            FollowedPgcListView()
        case .offlineCache:
            OfflineCacheListView()
        }
    }

    private func handlePictureInPictureTransition(
        _ transition: PlayerPictureInPictureTransition,
        routeID: UUID
    ) {
        PlayerRuntimeCoordinator.shared.handlePictureInPictureTransition(
            transition,
            for: routeID,
            snapshot: transition.isActive ? DeepLinkRouter.SessionSnapshot(
                pending: path.first?.sessionRoute?.rootRoute,
                path: path.compactMap(\.sessionRoute)
            ) : nil
        )
        syncMediaSessions()
    }

    private func restorePictureInPicture(routeID: UUID, completion: @escaping (Bool) -> Void) {
        if let index = path.firstIndex(where: { $0.playerRoute?.id == routeID }) {
            // Restoring means showing this player, not merely retaining it
            // underneath another destination in the navigation stack.
            path = Array(path.prefix(through: index))
            activateForRestoration()
            syncMediaSessions()
            completion(true)
            return
        }

        if let snapshot = PlayerRuntimeCoordinator.shared.pictureInPictureSnapshot(for: routeID) {
            path = snapshot.path.map(RootContentRoute.init(sessionRoute:))
            activateForRestoration()
            syncMediaSessions()
            completion(path.contains(where: { $0.playerRoute?.id == routeID }))
            return
        }

        completion(false)
    }

    private func syncMediaSessions() {
        onMediaRoutesChanged()
    }

    private func prepareRemovedMediaRoutes(from oldPath: [RootContentRoute], to newPath: [RootContentRoute]) {
        let newIDs = Set(newPath.map(\.navigationIdentity))
        for route in oldPath where !newIDs.contains(route.navigationIdentity) {
            prepareMediaRouteForDismissal(route)
        }
    }

    private func prepareMediaRouteForDismissal(_ route: RootContentRoute) {
        switch route {
        case .player(let playerRoute):
            PlayerRuntimeCoordinator.shared.prepareForDismissal(routeID: playerRoute.id)
        case .live(let liveRoute):
            LiveRuntimeCoordinator.shared.prepareForDismissal(routeID: liveRoute.id)
        case .userSpace, .dynamicDetail, .article, .search, .profileList,
             .messageCenter, .messageFeed, .messageConversation:
            break
        }
    }

    private func replaceCurrentRoute(with route: RootContentRoute) {
        let oldPath = path
        let replacement = preservingCurrentMediaSessionIfPossible(for: route)
        NavigationTrace.log("根内容导航 replace current", metadata: [
            "stack": name,
            "route": replacement.navigationTraceSummary,
            "oldDepth": String(path.count),
            "transitionWorld": "root-content-stack",
            "transitionMode": "replace-current-root-content-route",
            "transitionBoundary": "same-world",
            "expectedToolbarMorph": "false",
        ].merging(replacement.navigationTraceMetadata) { current, _ in current }, includeStack: true)
        if path.isEmpty {
            path.append(replacement)
        } else {
            path[path.index(before: path.endIndex)] = replacement
        }
        prepareRemovedMediaRoutes(from: oldPath, to: path)
        syncMediaSessions()
    }

    private func preservingCurrentMediaSessionIfPossible(for route: RootContentRoute) -> RootContentRoute {
        switch (path.last, route) {
        case (.player(let oldRoute), .player(let newRoute)):
            return .player(
                oldRoute
                    .replacingItem(newRoute.item)
                    .replacingOfflineOnly(newRoute.offlineOnly)
                    .replacingCommentTarget(newRoute.commentTarget)
            )
        case (.live(let oldRoute), .live(let newRoute)):
            return .live(oldRoute.replacingMetadata(
                title: newRoute.title,
                cover: newRoute.cover,
                anchorName: newRoute.anchorName
            ))
        default:
            return route
        }
    }

    private var rootTraceMetadata: [String: String] {
        [
            "stack": name,
            "pathDepth": String(path.count),
            "path": NavigationTrace.rootContentPathSummary(path),
        ]
    }
}

extension RootContentRoute {
    var navigationIdentity: String {
        switch self {
        case .player(let route):
            return "player:\(route.id.uuidString)"
        case .live(let route):
            return "live:\(route.id.uuidString)"
        case .userSpace(let mid):
            return "user:\(mid)"
        case .dynamicDetail(let item):
            return "dynamic:\(item.id)"
        case .article(let id, let kind):
            return "article:\(kind):\(id)"
        case .search(let keyword):
            return "search:\(keyword)"
        case .profileList(let kind):
            return "profileList:\(kind.traceName)"
        case .messageCenter:
            return "messageCenter"
        case .messageFeed(let kind):
            return "messageFeed:\(kind.rawValue)"
        case .messageConversation(let session):
            return "messageConversation:\(session.talkerID)"
        }
    }
}
