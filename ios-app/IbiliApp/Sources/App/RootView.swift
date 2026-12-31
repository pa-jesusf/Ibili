import SwiftUI
import UIKit

extension EnvironmentValues {
    var isInPlayerHostNavigation: Bool {
        get { self[IsInPlayerHostNavigationKey.self] }
        set { self[IsInPlayerHostNavigationKey.self] = newValue }
    }

    var prefersSplitRootSelection: Bool {
        get { self[PrefersSplitRootSelectionKey.self] }
        set { self[PrefersSplitRootSelectionKey.self] = newValue }
    }

    var splitRootIsActive: Bool {
        get { self[SplitRootIsActiveKey.self] }
        set { self[SplitRootIsActiveKey.self] = newValue }
    }

    var splitFeedColumnLimit: Int? {
        get { self[SplitFeedColumnLimitKey.self] }
        set { self[SplitFeedColumnLimitKey.self] = newValue }
    }

    var splitPreviewLeftWidth: CGFloat? {
        get { self[SplitPreviewLeftWidthKey.self] }
        set { self[SplitPreviewLeftWidthKey.self] = newValue }
    }

    var rootBottomSafeAreaInset: CGFloat {
        get { self[RootBottomSafeAreaInsetKey.self] }
        set { self[RootBottomSafeAreaInsetKey.self] = newValue }
    }

    var dismissPlayerHost: () -> Void {
        get { self[DismissPlayerHostKey.self] }
        set { self[DismissPlayerHostKey.self] = newValue }
    }

    var beginNativePlayerFullscreenExit: () -> Void {
        get { self[BeginNativePlayerFullscreenExitKey.self] }
        set { self[BeginNativePlayerFullscreenExitKey.self] = newValue }
    }

    var endNativePlayerFullscreenExit: () -> Void {
        get { self[EndNativePlayerFullscreenExitKey.self] }
        set { self[EndNativePlayerFullscreenExitKey.self] = newValue }
    }

}

private struct IsInPlayerHostNavigationKey: EnvironmentKey {
    static let defaultValue = false
}

private struct PrefersSplitRootSelectionKey: EnvironmentKey {
    static let defaultValue = false
}

private struct SplitRootIsActiveKey: EnvironmentKey {
    static let defaultValue = false
}

private struct SplitFeedColumnLimitKey: EnvironmentKey {
    static let defaultValue: Int? = nil
}

private struct SplitPreviewLeftWidthKey: EnvironmentKey {
    static let defaultValue: CGFloat? = nil
}

private struct RootBottomSafeAreaInsetKey: EnvironmentKey {
    static let defaultValue: CGFloat = 0
}

private struct DismissPlayerHostKey: EnvironmentKey {
    static let defaultValue: () -> Void = {}
}

private struct BeginNativePlayerFullscreenExitKey: EnvironmentKey {
    static let defaultValue: () -> Void = {}
}

private struct EndNativePlayerFullscreenExitKey: EnvironmentKey {
    static let defaultValue: () -> Void = {}
}

private enum MainTab: Hashable, CustomStringConvertible {
    case home
    case dynamic
    case profile
    case search

    var title: String {
        switch self {
        case .home: return "首页"
        case .dynamic: return "动态"
        case .profile: return "我的"
        case .search: return "搜索"
        }
    }

    var description: String {
        switch self {
        case .home:
            return "home"
        case .dynamic:
            return "dynamic"
        case .profile:
            return "profile"
        case .search:
            return "search"
        }
    }
}

/// Top-level shell. Switches between login and main tab interface.
struct RootView: View {
    @EnvironmentObject private var settings: AppSettings
    @EnvironmentObject var session: AppSession
    @StateObject private var router = DeepLinkRouter()
    @State private var selectedMainTab: MainTab = .home
    @State private var retainsDismissedPlayerHost = false
    @State private var releaseDismissedPlayerHostWork: DispatchWorkItem?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var splitEntryWork: DispatchWorkItem?
    @State private var splitDetailProgress: CGFloat = 0
    @State private var splitRootDismissWork: DispatchWorkItem?
    @State private var splitLayoutBaseSize: CGSize?
    @State private var lastStableMainTab: MainTab = .home
    @State private var homeRootContentPath: [RootContentRoute] = []
    @State private var dynamicRootContentPath: [RootContentRoute] = []
    @State private var profileRootContentPath: [RootContentRoute] = []
    @State private var searchRootContentPath: [RootContentRoute] = []
    @StateObject private var presentationGuard = PlayerPresentationNavigationGuard()
    @StateObject private var splitFeedTransition = SplitFeedTransitionCoordinator()

    var body: some View {
        GeometryReader { proxy in
            let canSplit = isIPadLandscapeSplitCandidate(size: proxy.size, stableBaseSize: splitLayoutBaseSize)
            let usesSplit = canSplit && router.pending != nil && session.connectionState == .online

            ZStack {
                switch session.connectionState {
                case .online:
                    mainContent(size: proxy.size, safeArea: proxy.safeAreaInsets, canSplit: canSplit, usesSplit: usesSplit)
                        .transition(.opacity)
                case .offline(let message):
                    OfflineModeRootView(message: message)
                        .transition(.opacity)
                case .login:
                    LoginView()
                        .transition(.opacity)
                case .starting:
                    VStack(spacing: 18) {
                        Text("Ibili").font(.largeTitle.bold()).foregroundStyle(IbiliTheme.accent)
                        ProgressView("正在连接…")
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(IbiliTheme.background.ignoresSafeArea())
                }

                // Player is presented as a horizontal-slide overlay above
                // the tab interface — *not* a `.fullScreenCover` — so that
                // the user's right-edge swipe-back actually reveals the
                // previous screen (home / search) underneath instead of a
                // black backdrop. The host drives its own slide-in/out
                // animation off a single offset state so SwiftUI's render
                // loop can keep it on the ProMotion 120 Hz path; we
                // deliberately don't combine `.transition(.move)` with a
                // separate offset, because that doubles up the work and
                // tends to fall back to 60 Hz.
                if !usesSplit, router.pending != nil || retainsDismissedPlayerHost {
                    DeepLinkPlayerHost(onRootDismissed: retainDismissedPlayerHost)
                        .environmentObject(router)
                        .environmentObject(presentationGuard)
                        .tint(IbiliTheme.accent)
                        .zIndex(1)
                }
                PlayerFloatingOverlay()
                    .zIndex(2)
            }
            .onChange(of: usesSplit) { splitActive in
                if splitActive {
                    releaseDismissedPlayerHostWork?.cancel()
                    releaseDismissedPlayerHostWork = nil
                    retainsDismissedPlayerHost = false
                    splitLayoutBaseSize = proxy.size
                }
                updateSplitDetailProgress(isActive: splitActive)
            }
            .onChange(of: proxy.size) { newSize in
                handleRootSizeChange(newSize)
            }
            .onAppear {
                handleRootSizeChange(proxy.size)
                router.onWillSelectContent = { target in
                    guard router.pending == nil else { return }
                    _ = splitFeedTransition.prepareEntering(target: target)
                }
            }
        }
        .environmentObject(router)
        .task { session.start() }
        .environment(\.openURL, OpenURLAction { url in
            NavigationTrace.log("Root openURL", metadata: [
                "url": url.absoluteString,
            ], includeStack: true)
            return router.handle(url)
        })
        .navigationTracePage("RootView", metadata: [
            "selectedTab": "\(selectedMainTab)",
            "isLoggedIn": String(session.isLoggedIn),
            "pending": router.pending?.navigationTraceSummary ?? "nil",
            "pathDepth": String(router.path.count),
            "path": NavigationTrace.sessionPathSummary(router.path),
        ])
        .onChange(of: router.pending?.id) { newValue in
            NavigationTrace.log("Root 观察 pending 变化", metadata: [
                "pendingID": newValue?.uuidString ?? "nil",
                "pending": router.pending?.navigationTraceSummary ?? "nil",
                "pathDepth": String(router.path.count),
                "path": NavigationTrace.sessionPathSummary(router.path),
            ], includeStack: true)
            guard newValue != nil else { return }
            if splitRootDismissWork != nil {
                // A different selection won the race with the outgoing detail.
                cancelSplitWork()
                splitFeedTransition.cancel()
                splitDetailProgress = 1
            }
            releaseDismissedPlayerHostWork?.cancel()
            releaseDismissedPlayerHostWork = nil
            retainsDismissedPlayerHost = false
        }
        .onChange(of: selectedMainTab) { newValue in
            handleMainTabSelectionChanged(newValue)
        }
        .onChange(of: session.isLoggedIn) { _ in
            NavigationTrace.log("Root 登录态变化", metadata: [
                "isLoggedIn": String(session.isLoggedIn),
                "selectedTab": "\(selectedMainTab)",
            ], includeStack: true)
            splitDetailProgress = 0
            splitLayoutBaseSize = nil
            cancelSplitWork()
            splitFeedTransition.cancel()
        }
        .onDisappear {
            router.onWillSelectContent = nil
            cancelSplitWork()
            splitFeedTransition.cancel()
        }
    }

    @ViewBuilder
    private func mainContent(size: CGSize, safeArea: EdgeInsets, canSplit: Bool, usesSplit: Bool) -> some View {
        if canSplit {
            let splitMetrics = splitLayoutMetrics(size: size, usesSplit: usesSplit)
            let transitionConfiguration = SplitFeedTransitionConfiguration(
                containerSize: size,
                targetLeftWidth: splitMetrics.previewLeftWidth ?? splitMetrics.leftWidth,
                fullColumns: splitMetrics.fullColumns,
                splitColumns: splitMetrics.targetColumns,
                reduceMotion: reduceMotion
            )
            ZStack(alignment: .leading) {
                MainTabView(
                    selectedTab: $selectedMainTab,
                    homeRootContentPath: $homeRootContentPath,
                    dynamicRootContentPath: $dynamicRootContentPath,
                    profileRootContentPath: $profileRootContentPath,
                    searchRootContentPath: $searchRootContentPath,
                    onMediaRoutesChanged: syncRootContentMediaSessions
                )
                    .environmentObject(presentationGuard)
                    .environment(\.prefersSplitRootSelection, true)
                    .environment(\.splitRootIsActive, usesSplit)
                    .environment(\.splitFeedColumnLimit, splitMetrics.feedColumnLimit)
                    .environment(\.splitPreviewLeftWidth, splitMetrics.previewLeftWidth)
                    .environment(\.splitFeedTransitionCoordinator, splitFeedTransition)
                    .environment(\.splitFeedTransitionConfiguration, transitionConfiguration)
                    .frame(width: splitMetrics.leftWidth, height: size.height)
                    .clipShape(FeedColumnBounds(safeArea: safeArea))
                    .transaction { $0.animation = nil }

                Divider()
                    .ignoresSafeArea(edges: .vertical)
                    .opacity(usesSplit ? 1 : 0)
                    .frame(width: 1, height: size.height)
                    .offset(x: splitMetrics.leftWidth)

                DeepLinkSplitHost(onRootDismiss: dismissSplitRoot)
                    .environmentObject(router)
                    .environmentObject(presentationGuard)
                    .tint(IbiliTheme.textPrimary)
                    .frame(width: splitMetrics.rightWidth)
                    .frame(maxHeight: .infinity)
                    .clipped()
                    .ignoresSafeArea(.keyboard, edges: router.foregroundPlayerRouteID == nil ? [] : .bottom)
                    .offset(x: splitMetrics.leftWidth + 1 + splitMetrics.rightWidth * (1 - splitDetailProgress))
                    .opacity(usesSplit ? 1 : 0)
                    .allowsHitTesting(usesSplit)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .background(IbiliTheme.background.ignoresSafeArea())
        } else {
            MainTabView(
                selectedTab: $selectedMainTab,
                homeRootContentPath: $homeRootContentPath,
                dynamicRootContentPath: $dynamicRootContentPath,
                profileRootContentPath: $profileRootContentPath,
                searchRootContentPath: $searchRootContentPath,
                onMediaRoutesChanged: syncRootContentMediaSessions
            )
                .environmentObject(presentationGuard)
                .environment(\.prefersSplitRootSelection, false)
                .environment(\.splitRootIsActive, false)
                .environment(\.splitFeedColumnLimit, nil)
                .environment(\.splitPreviewLeftWidth, nil)
                .environment(\.splitFeedTransitionCoordinator, nil)
                .environment(\.splitFeedTransitionConfiguration, nil)
        }
    }

    private func cancelSplitWork() {
        splitEntryWork?.cancel()
        splitEntryWork = nil
        splitRootDismissWork?.cancel()
        splitRootDismissWork = nil
    }

    private func updateSplitDetailProgress(isActive: Bool) {
        cancelSplitWork()
        guard isActive, !reduceMotion else {
            splitDetailProgress = isActive ? 1 : 0
            return
        }
        splitDetailProgress = 0
        let work = DispatchWorkItem {
            splitEntryWork = nil
            guard router.pending != nil else { return }
            withAnimation(SplitFeedTransitionDirection.entering.detailAnimation) {
                splitDetailProgress = 1
            }
        }
        splitEntryWork = work
        DispatchQueue.main.async(execute: work)
    }

    private func dismissSplitRoot() {
        guard let dismissingRouteID = router.pending?.id, splitRootDismissWork == nil else { return }
        cancelSplitWork()
        if splitFeedTransition.isAnimating { splitFeedTransition.cancel() }
        _ = splitFeedTransition.prepareExiting()
        let direction = SplitFeedTransitionDirection.exiting
        withAnimation(reduceMotion ? nil : direction.detailAnimation) {
            splitDetailProgress = 0
        }
        let work = DispatchWorkItem {
            splitRootDismissWork = nil
            guard router.pending?.id == dismissingRouteID, router.path.count <= 1 else {
                if router.pending != nil {
                    splitFeedTransition.cancel()
                    splitDetailProgress = 1
                }
                return
            }
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                router.closeSession()
            }
            splitLayoutBaseSize = nil
        }
        if reduceMotion {
            work.perform()
        } else {
            splitRootDismissWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + direction.duration, execute: work)
        }
    }

    // The feed must not paint into the detail column during its transition.
    // Keep the vertical safe areas available for scrolling under system bars.
    private struct FeedColumnBounds: Shape {
        let safeArea: EdgeInsets

        func path(in rect: CGRect) -> Path {
            Path(CGRect(x: rect.minX, y: rect.minY - safeArea.top, width: rect.width,
                        height: rect.height + safeArea.top + safeArea.bottom))
        }
    }

    private struct SplitLayoutMetrics: Equatable {
        let leftWidth: CGFloat
        let rightWidth: CGFloat
        let feedColumnLimit: Int?
        let previewLeftWidth: CGFloat?
        let fullColumns: Int
        let targetColumns: Int
    }

    private func splitLayoutMetrics(size: CGSize, usesSplit: Bool) -> SplitLayoutMetrics {
        let fullColumns = min(max(settings.effectiveColumns(horizontal: .regular, width: size.width), 1), 4)
        let targetColumns = max(1, (fullColumns + 1) / 2)
        let horizontalPadding: CGFloat = 12
        let spacing: CGFloat = 12
        let fullCardWidth = max(
            1,
            floor((size.width - horizontalPadding * 2 - spacing * CGFloat(fullColumns - 1)) / CGFloat(fullColumns))
        )
        let idealLeftWidth = fullCardWidth * CGFloat(targetColumns)
            + spacing * CGFloat(max(0, targetColumns - 1))
            + horizontalPadding * 2
        let minRightWidth = min(max(size.width * 0.30, 360), 520)
        let maxLeftWidth = max(1, size.width - minRightWidth - 1)
        let targetLeftWidth = floor(min(max(idealLeftWidth, 360), maxLeftWidth))
        guard usesSplit else {
            return SplitLayoutMetrics(
                leftWidth: size.width,
                rightWidth: 0,
                feedColumnLimit: nil,
                previewLeftWidth: targetLeftWidth,
                fullColumns: fullColumns,
                targetColumns: targetColumns
            )
        }
        return SplitLayoutMetrics(
            leftWidth: targetLeftWidth,
            rightWidth: max(0, size.width - targetLeftWidth - 1),
            feedColumnLimit: targetColumns,
            previewLeftWidth: targetLeftWidth,
            fullColumns: fullColumns,
            targetColumns: targetColumns
        )
    }

    private func isIPadLandscapeSplitCandidate(size: CGSize, stableBaseSize: CGSize?) -> Bool {
        guard UIDevice.current.userInterfaceIdiom == .pad else { return false }
        let stableSize = stableRootLayoutSize(fallback: size)
        guard stableSize.width >= 900 else { return false }
        if let stableBaseSize {
            return stableBaseSize.width > stableBaseSize.height
                && stableBaseSize.width >= 900
                && stableBaseSize.height >= 600
        }
        return interfaceIsLandscape(size: stableSize) && stableSize.height >= 600
    }

    private func handleRootSizeChange(_ size: CGSize) {
        guard UIDevice.current.userInterfaceIdiom == .pad else {
            splitLayoutBaseSize = nil
            return
        }
        if router.pending == nil || !session.isLoggedIn {
            splitLayoutBaseSize = nil
            return
        }
        guard let base = splitLayoutBaseSize else { return }
        let stableSize = stableRootLayoutSize(fallback: size)
        if stableSize.width < 900 || !interfaceIsLandscape(size: stableSize) {
            splitLayoutBaseSize = nil
        } else if stableSize.width > base.width + 1 || stableSize.height > base.height + 1 {
            splitLayoutBaseSize = stableSize
        }
    }

    private func stableRootLayoutSize(fallback size: CGSize) -> CGSize {
        guard UIDevice.current.userInterfaceIdiom == .pad else { return size }
        guard let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive }) else {
            return size
        }
        let windowBounds = scene.windows.first(where: \.isKeyWindow)?.bounds ?? scene.screen.bounds
        guard windowBounds.width > 0, windowBounds.height > 0 else { return size }
        return windowBounds.size
    }

    private func interfaceIsLandscape(size: CGSize) -> Bool {
        if let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive }) {
            let orientation = scene.interfaceOrientation
            if orientation == .unknown {
                return size.width > size.height
            }
            return orientation.isLandscape
        }
        return size.width > size.height
    }

    private func retainDismissedPlayerHost(for interval: TimeInterval) {
        releaseDismissedPlayerHostWork?.cancel()
        retainsDismissedPlayerHost = true
        let work = DispatchWorkItem {
            guard router.pending == nil else { return }
            retainsDismissedPlayerHost = false
            releaseDismissedPlayerHostWork = nil
        }
        releaseDismissedPlayerHostWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + interval, execute: work)
    }

    private func handleMainTabSelectionChanged(_ newValue: MainTab) {
        NavigationTrace.log("主 tab selection 变化", metadata: [
            "selectedTab": "\(newValue)",
            "lastStableTab": "\(lastStableMainTab)",
            "isProtectingNativeFullscreenExit": String(presentationGuard.isProtectingNativeFullscreenExit),
            "rootContentDepth": String(activeRootContentPath.count),
            "rootContentPath": NavigationTrace.rootContentPathSummary(activeRootContentPath),
            "pending": router.pending?.navigationTraceSummary ?? "nil",
            "pathDepth": String(router.path.count),
            "path": NavigationTrace.sessionPathSummary(router.path),
        ], includeStack: true)

        if presentationGuard.isProtectingNativeFullscreenExit,
           newValue == .home,
           lastStableMainTab != .home {
            NavigationTrace.log("还原原生全屏退出期间的首页 tab 回写", metadata: [
                "restoredTab": "\(lastStableMainTab)",
                "pending": router.pending?.navigationTraceSummary ?? "nil",
                "pathDepth": String(router.path.count),
                "path": NavigationTrace.sessionPathSummary(router.path),
            ], includeStack: true)
            let restoreTab = lastStableMainTab
            DispatchQueue.main.async {
                selectedMainTab = restoreTab
            }
            return
        }

        if newValue != .search {
            lastStableMainTab = newValue
        }
        syncRootContentMediaSessions()
    }

    private var activeRootContentPath: [RootContentRoute] {
        switch selectedMainTab {
        case .home:
            return homeRootContentPath
        case .dynamic:
            return dynamicRootContentPath
        case .profile:
            return profileRootContentPath
        case .search:
            return searchRootContentPath
        }
    }

    private var allRootContentPaths: [[RootContentRoute]] {
        [
            homeRootContentPath,
            dynamicRootContentPath,
            profileRootContentPath,
            searchRootContentPath,
        ]
    }

    private var foregroundRootContentPlayerRouteID: UUID? {
        guard case .player(let route)? = activeRootContentPath.last else { return nil }
        return route.id
    }

    private var foregroundRootContentLiveRouteID: UUID? {
        guard case .live(let route)? = activeRootContentPath.last else { return nil }
        return route.id
    }

    private func syncRootContentMediaSessions() {
        let rootContentPlayerRoutes = allRootContentPaths.flatMap { $0.compactMap(\.playerRoute) }
        let rootContentLiveRoutes = allRootContentPaths.flatMap { $0.compactMap(\.liveRoute) }
        // Only one navigation world can own foreground media. When the
        // session host is presented, the tab-local path remains mounted
        // underneath and must not keep its player active.
        let foregroundPlayerRouteID = router.pending != nil
            ? router.foregroundPlayerRouteID
            : foregroundRootContentPlayerRouteID
        let foregroundLiveRouteID = router.pending != nil
            ? router.foregroundLiveRouteID
            : foregroundRootContentLiveRouteID
        PlayerRuntimeCoordinator.shared.retainSessions(
            root: nil,
            stack: router.playerPath + rootContentPlayerRoutes,
            foregroundRouteID: foregroundPlayerRouteID
        )
        LiveRuntimeCoordinator.shared.retainSessions(
            root: nil,
            stack: router.livePath + rootContentLiveRoutes,
            foregroundRouteID: foregroundLiveRouteID
        )
    }
}

private struct OfflineModeRootView: View {
    @EnvironmentObject private var session: AppSession
    let message: String

    var body: some View {
        NavigationStack {
            OfflineCacheListView()
                .safeAreaInset(edge: .bottom) {
                    VStack(spacing: 12) {
                        Label(message, systemImage: "wifi.slash")
                            .font(.footnote).foregroundStyle(.secondary)
                        Button(action: session.reconnect) {
                            if session.isCheckingConnection {
                                ProgressView("正在重新连接…")
                            } else {
                                Label("重新连接", systemImage: "arrow.clockwise")
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(session.isCheckingConnection)
                        if session.isLoggedIn {
                            Button("重新登录", action: session.requestLogin)
                                .font(.footnote)
                        }
                    }
                    .frame(maxWidth: .infinity).padding()
                    .background(.regularMaterial)
                }
        }
        .tint(IbiliTheme.accent)
        .background(IbiliTheme.background.ignoresSafeArea())
    }
}

@MainActor
final class PlayerPresentationNavigationGuard: ObservableObject {
    private static let transitionFailSafeWindow: TimeInterval = PlayerTransientPauseSuppressionContext.nativeFullscreenExit.window
    private static let postTransitionProtectionWindow: TimeInterval = 0.18

    private var fullscreenTransitionIsActive = false
    private var tabSelectionProtectionDeadline = Date.distantPast
    private var pathShrinkProtectionDeadline = Date.distantPast
    private var releaseWork: DispatchWorkItem?

    var isProtectingNativeFullscreenExit: Bool {
        fullscreenTransitionIsActive || Date() < tabSelectionProtectionDeadline
    }

    func beginNativeFullscreenExitProtection() {
        fullscreenTransitionIsActive = true
        armNativeFullscreenProtection(tabWindow: Self.transitionFailSafeWindow,
                                      pathWindow: Self.transitionFailSafeWindow)
    }

    func endNativeFullscreenExitProtection() {
        fullscreenTransitionIsActive = false
        armNativeFullscreenProtection(tabWindow: Self.transitionFailSafeWindow,
                                      pathWindow: Self.postTransitionProtectionWindow)
    }

    func shouldAcceptPathChange(from oldPath: [DeepLinkRouter.SessionRoute],
                                to newPath: [DeepLinkRouter.SessionRoute]) -> Bool {
        guard isProtectingPathShrink,
              newPath.count < oldPath.count,
              let oldForeground = oldPath.last,
              oldForeground.playerRoute != nil || oldForeground.liveRoute != nil else {
            return true
        }
        let newIDs = Set(newPath.map(\.id))
        let removedForeground = !newIDs.contains(oldForeground.id)
        if removedForeground {
            NavigationTrace.log("忽略原生全屏退出期间的导航栈收缩", metadata: [
                "oldDepth": String(oldPath.count),
                "newDepth": String(newPath.count),
                "foregroundRouteID": oldForeground.id.uuidString,
                "oldPath": NavigationTrace.sessionPathSummary(oldPath),
                "newPath": NavigationTrace.sessionPathSummary(newPath),
            ], includeStack: true)
        }
        return !removedForeground
    }

    private var isProtectingPathShrink: Bool {
        fullscreenTransitionIsActive || Date() < pathShrinkProtectionDeadline
    }

    private func armNativeFullscreenProtection(tabWindow: TimeInterval, pathWindow: TimeInterval) {
        tabSelectionProtectionDeadline = Date().addingTimeInterval(tabWindow)
        pathShrinkProtectionDeadline = Date().addingTimeInterval(pathWindow)
        releaseWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.fullscreenTransitionIsActive = false
            self?.releaseWork = nil
        }
        releaseWork = work
        DispatchQueue.main.asyncAfter(
            deadline: .now() + max(tabWindow, pathWindow),
            execute: work
        )
    }
}

private struct MainTabView: View {
    @Binding var selectedTab: MainTab
    @Binding var homeRootContentPath: [RootContentRoute]
    @Binding var dynamicRootContentPath: [RootContentRoute]
    @Binding var profileRootContentPath: [RootContentRoute]
    @Binding var searchRootContentPath: [RootContentRoute]
    let onMediaRoutesChanged: () -> Void
    @StateObject private var tabReselect = TabReselectSignals()
    @State private var homeSection: HomeFeedSection = .recommend
    @State private var dynamicScope: DynamicFeedScope = .all

    var body: some View {
        if #available(iOS 18.0, *) {
            TabView(selection: $selectedTab) {
                Tab("首页", systemImage: "house.fill", value: MainTab.home) {
                    rootContentStack(name: "root-home", tab: .home, path: $homeRootContentPath) {
                        HomeView(section: $homeSection)
                    }
                }
                Tab("动态", systemImage: "sparkles", value: MainTab.dynamic) {
                    rootContentStack(name: "root-dynamic", tab: .dynamic, path: $dynamicRootContentPath) {
                        DynamicFeedView(scope: $dynamicScope)
                    }
                }
                Tab("我的", systemImage: "person.crop.circle", value: MainTab.profile) {
                    rootContentStack(name: "root-profile", tab: .profile, path: $profileRootContentPath) {
                        ProfileView()
                    }
                }
                Tab(value: MainTab.search, role: .search) {
                    searchStack
                }
            }
            .tint(IbiliTheme.accent)
            .modifier(SearchTabActivationModifier())
            .toolbarBackground(.hidden, for: .tabBar)
            .environmentObject(tabReselect)
        } else {
            TabView(selection: $selectedTab) {
                rootContentStack(name: "root-home", tab: .home, path: $homeRootContentPath) {
                    HomeView(section: $homeSection)
                }
                    .tabItem { Label("首页", systemImage: "house.fill") }
                    .tag(MainTab.home)

                rootContentStack(name: "root-dynamic", tab: .dynamic, path: $dynamicRootContentPath) {
                    DynamicFeedView(scope: $dynamicScope)
                }
                    .tabItem { Label("动态", systemImage: "sparkles") }
                    .tag(MainTab.dynamic)

                searchStack
                    .tabItem { Label("搜索", systemImage: "magnifyingglass") }
                    .tag(MainTab.search)

                rootContentStack(name: "root-profile", tab: .profile, path: $profileRootContentPath) {
                    ProfileView()
                }
                    .tabItem { Label("我的", systemImage: "person.crop.circle") }
                    .tag(MainTab.profile)
            }
            .tint(IbiliTheme.accent)
            .toolbarBackground(.hidden, for: .tabBar)
            .environmentObject(tabReselect)
            .background(tabReselectObserver(order: [.home, .dynamic, .search, .profile]))
        }
    }

    private func rootContentStack<Content: View>(
        name: String,
        tab: MainTab,
        path: Binding<[RootContentRoute]>,
        @ViewBuilder content: @escaping () -> Content
    ) -> some View {
        RootContentNavigationStack(
            name: name,
            path: path,
            onMediaRoutesChanged: onMediaRoutesChanged,
            activateForRestoration: { selectedTab = tab }
        ) {
            content()
                .navigationHistoryTitle(tab.title)
        }
    }

    private var searchStack: some View {
        SearchTabStack(path: $searchRootContentPath, onMediaRoutesChanged: onMediaRoutesChanged,
                       activateForRestoration: { selectedTab = .search })
    }

    private func tabReselectObserver(order: [MainTab]) -> some View {
        TabBarReselectObserver(
            selectedTab: selectedTab,
            orderedTabs: order,
            onSelect: { tab in
                guard selectedTab != tab else { return }
                NavigationTrace.withUserAction("tab.select", metadata: [
                    "from": "\(selectedTab)",
                    "to": "\(tab)",
                ]) {
                    NavigationTrace.log("根 tab 选择同步", metadata: [
                        "from": "\(selectedTab)",
                        "to": "\(tab)",
                    ], includeStack: true)
                    selectedTab = tab
                }
            },
            onReselect: { tab in
                NavigationTrace.withUserAction("tab.reselect", metadata: [
                    "tab": "\(tab)",
                ]) {
                    NavigationTrace.log("根 tab 重复点击", metadata: [
                        "tab": "\(tab)",
                    ], includeStack: true)
                    switch tab {
                    case .home:
                        tabReselect.triggerHome()
                    case .dynamic:
                        tabReselect.triggerDynamic()
                    case .search:
                        tabReselect.triggerSearch()
                    case .profile:
                        tabReselect.triggerProfile()
                    }
                }
            }
        )
        .frame(width: 0, height: 0)
        .allowsHitTesting(false)
    }

}

private struct SearchTabStack: View {
    @Binding var path: [RootContentRoute]
    let onMediaRoutesChanged: () -> Void
    let activateForRestoration: () -> Void
    @StateObject private var searchViewModel = SearchViewModel()
    @StateObject private var searchHistory = SearchHistoryStore()
    // An expanded native search presentation can hide the results toolbar.
    // Release it on submission and let RootSearchState restore the query.
    @State private var searchState = RootSearchState(collapseOnSubmit: {
        if #available(iOS 26.0, *) { return true }
        return UIDevice.current.userInterfaceIdiom == .pad
    }())
    @FocusState private var searchFocused: Bool

    var body: some View {
        searchableStack
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .onSubmit(of: .search) { submit() }
            .onChange(of: searchViewModel.query, perform: queryChanged)
    }

    private func queryChanged(_ value: String) {
        if value.isEmpty, searchState.phase == .restoringQuery {
            // Wait until the native field finishes clearing itself on dismissal.
            // Reopening the field cancels restoration and gives the next edit priority.
            Task { @MainActor in
                guard searchState.phase == .restoringQuery, searchViewModel.query.isEmpty else { return }
                searchViewModel.query = searchViewModel.submittedQuery
                searchState.send(.queryRestored)
            }
            return
        }
        searchViewModel.handleQueryTextChanged(value)
        if value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            searchState.send(.queryCleared)
        }
    }

    @ViewBuilder
    private var searchableStack: some View {
        let stack = RootContentNavigationStack(
            name: "root-search", path: $path,
            onMediaRoutesChanged: onMediaRoutesChanged,
            activateForRestoration: activateForRestoration
        ) {
            SearchView(vm: searchViewModel, history: searchHistory) { query, category in
                submit(suggestion: query, category: category)
            }
        }
        let prompt = Text("搜索视频、UP 主、番剧")
        if #available(iOS 18.0, *) {
            stack.searchable(text: $searchViewModel.query, isPresented: searchPresentationBinding, prompt: prompt)
                .searchFocused($searchFocused)
        } else if #available(iOS 17.0, *) {
            stack.searchable(text: $searchViewModel.query, isPresented: searchPresentationBinding, prompt: prompt)
        } else {
            stack.searchable(text: $searchViewModel.query, prompt: prompt)
        }
    }

    private func submit(suggestion: String? = nil, category: SearchCategory? = nil) {
        NavigationTrace.withUserAction("search.submit", metadata: [
            "query": suggestion ?? searchViewModel.query,
            "category": category?.name ?? "nil",
        ]) {
            if let suggestion {
                guard searchViewModel.submit(query: suggestion, category: category) else { return }
            } else {
                guard searchViewModel.submit() else { return }
            }
            searchHistory.push(searchViewModel.submittedQuery)
            if #available(iOS 18.0, *) {
                searchFocused = false
            } else {
                SearchKeyboard.dismiss()
            }
            searchState.send(.submitted)
        }
    }

    private var searchPresentationBinding: Binding<Bool> {
        Binding(
            get: { searchState.isPresented },
            set: { isPresented in
                guard searchState.isPresented != isPresented else { return }
                NavigationTrace.log("系统搜索呈现变化", metadata: [
                    "isPresented": String(isPresented),
                    "phase": "\(searchState.phase)",
                ])
                searchState.send(.presentationChanged(isPresented))
            }
        )
    }
}

private struct SearchTabActivationModifier: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.tabViewSearchActivation(.searchTabSelection)
        } else {
            content
        }
    }
}

struct ProfileView: View {
    @EnvironmentObject var session: AppSession

    var body: some View {
        ProfileRoot()
    }
}
