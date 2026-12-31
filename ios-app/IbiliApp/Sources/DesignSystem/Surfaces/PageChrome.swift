import SwiftUI
import UIKit

extension View {
    /// Populate the native long-press menu without occupying the toolbar.
    func navigationHistoryTitle(_ value: String, fallback: String = "返回") -> some View {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return background {
            NavigationHistoryTitleBridge(name: trimmed.isEmpty ? fallback : trimmed)
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

private struct NavigationHistoryTitleBridge: UIViewControllerRepresentable {
    let name: String

    func makeUIViewController(context: Context) -> NavigationHistoryTitleController {
        NavigationHistoryTitleController()
    }

    func updateUIViewController(_ controller: NavigationHistoryTitleController, context: Context) {
        controller.historyTitle = name
    }
}

final class NavigationHistoryTitleController: UIViewController {
    var historyTitle = "" {
        didSet { if historyTitle != oldValue { applyTitle() } }
    }

    override func didMove(toParent parent: UIViewController?) {
        super.didMove(toParent: parent)
        applyTitle()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        applyTitle()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        applyTitle()
    }

    private func applyTitle() {
        // A covered video can finish loading its metadata after the next
        // push. Only update the navigation item that owns this view.
        guard !historyTitle.isEmpty else { return }
        var owner = parent
        while let current = owner {
            if current.parent is UINavigationController {
                let item = current.navigationItem
                if item.backButtonDisplayMode != .minimal { item.backButtonDisplayMode = .minimal }
                if item.backButtonTitle != historyTitle { item.backButtonTitle = historyTitle }
                return
            }
            owner = current.parent
        }
    }
}

/// Keep the full fade anchored to the top edge, independent of toolbar height.
/// The overlay never reserves space in the scrollable content.
struct FeedNavigationBackgroundOverlay: View {
    let collapseProgress: CGFloat
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        let p = min(1, max(0, collapseProgress))
        ZStack(alignment: .top) {
            backdrop
                .mask {
                    LinearGradient(
                        colors: [.black.opacity(0.96), .black.opacity(0.62), .black.opacity(0.18), .clear],
                        startPoint: .top, endPoint: .bottom
                    )
                }
            LinearGradient(
                colors: [
                    IbiliTheme.background.opacity(0.18 + p * 0.12),
                    IbiliTheme.background.opacity(0.08 + p * 0.06),
                    IbiliTheme.background.opacity(0.02),
                    .clear
                ],
                startPoint: .top, endPoint: .bottom
            )
        }
        .frame(maxWidth: .infinity)
        .frame(height: FeedSegmentedHeaderMetrics.expandedHeight + 24, alignment: .top)
        .ignoresSafeArea(edges: .top)
        .opacity(0.64 + p * 0.26)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    @ViewBuilder private var backdrop: some View {
        if reduceTransparency {
            IbiliTheme.background
        } else {
            Rectangle().fill(.ultraThinMaterial)
        }
    }
}

struct FeedChrome<Tab: Hashable & Identifiable, Content: View>: View {
    let title: String
    let tabs: [Tab]
    let tabTitle: (Tab) -> String
    @Binding var selection: Tab
    @Binding var headerCollapseProgress: CGFloat
    let content: Content

    init(
        title: String,
        tabs: [Tab],
        tabTitle: @escaping (Tab) -> String,
        selection: Binding<Tab>,
        headerCollapseProgress: Binding<CGFloat>,
        @ViewBuilder content: () -> Content
    ) {
        self.title = title
        self.tabs = tabs
        self.tabTitle = tabTitle
        self._selection = selection
        self._headerCollapseProgress = headerCollapseProgress
        self.content = content()
    }

    var body: some View {
        content
            .environment(\.feedChromeShowsInlineSystemHeader, true)
            .background(IbiliTheme.background.ignoresSafeArea())
            .overlay(alignment: .top) {
                FeedNavigationBackgroundOverlay(collapseProgress: headerCollapseProgress)
            }
            .modifier(FeedChromeNavigationModifier(
                tabs: tabs,
                tabTitle: tabTitle,
                selection: $selection
            ))
    }
}

/// Reference-backed scroll state for feed surfaces whose scrolling is owned
/// by UIKit. Keeping this object in `@State` at the page root means live scroll
/// updates invalidate the chrome reader, not the entire feed hierarchy.
final class FeedChromeScrollState: ObservableObject {
    @Published private(set) var headerCollapseProgress: CGFloat = 0
    @Published private(set) var scrollOffset: CGFloat = 0

    private var collapseState = FeedScrollCollapseState()

    func update(rawOffset: CGFloat) {
        let next = collapseState.update(rawOffset: rawOffset)
        // The floating title is fully gone after 44pt. Clamping here avoids
        // publishing thousands of irrelevant updates during a long scroll.
        let visualOffset = min(next.offset, 44)
        if abs(scrollOffset - visualOffset) >= 0.25 {
            scrollOffset = visualOffset
        }
        if abs(headerCollapseProgress - next.headerProgress) >= 0.01 {
            headerCollapseProgress = next.headerProgress
        }
    }

    func reset() {
        collapseState.reset()
        scrollOffset = 0
        headerCollapseProgress = 0
    }
}

/// Feed chrome variant for UIKit-backed scrolling surfaces. Unlike
/// `FeedChrome` + `FeedScrollPage`, the scroll state never travels through a
/// binding owned by the page that builds the collection items.
struct FeedCollectionChrome<Tab: Hashable & Identifiable, Content: View>: View {
    let title: String
    let tabs: [Tab]
    let tabTitle: (Tab) -> String
    @Binding var selection: Tab
    let scrollState: FeedChromeScrollState
    let content: Content

    init(
        title: String,
        tabs: [Tab],
        tabTitle: @escaping (Tab) -> String,
        selection: Binding<Tab>,
        scrollState: FeedChromeScrollState,
        @ViewBuilder content: () -> Content
    ) {
        self.title = title
        self.tabs = tabs
        self.tabTitle = tabTitle
        self._selection = selection
        self.scrollState = scrollState
        self.content = content()
    }

    var body: some View {
        content
            .environment(\.feedChromeShowsInlineSystemHeader, true)
            .background(IbiliTheme.background.ignoresSafeArea())
            .overlay(alignment: .top) {
                FeedCollectionNavigationBackground(scrollState: scrollState)
            }
            .overlay(alignment: .topLeading) {
                FeedCollectionFloatingTitle(title: title, scrollState: scrollState)
            }
            .modifier(FeedChromeNavigationModifier(
                tabs: tabs,
                tabTitle: tabTitle,
                selection: $selection
            ))
    }
}

struct FeedCollectionNavigationBackground: View {
    @ObservedObject var scrollState: FeedChromeScrollState

    var body: some View {
        FeedNavigationBackgroundOverlay(
            collapseProgress: scrollState.headerCollapseProgress
        )
    }
}

private struct FeedCollectionFloatingTitle: View {
    let title: String
    @ObservedObject var scrollState: FeedChromeScrollState

    var body: some View {
        FeedChromeFloatingTitle(
            title: title,
            scrollOffset: scrollState.scrollOffset
        )
        .allowsHitTesting(false)
    }
}

private struct FeedChromeShowsInlineSystemHeaderKey: EnvironmentKey {
    static let defaultValue = false
}

private struct FeedChromeReservesInlineAccessoryFootprintKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var feedChromeShowsInlineSystemHeader: Bool {
        get { self[FeedChromeShowsInlineSystemHeaderKey.self] }
        set { self[FeedChromeShowsInlineSystemHeaderKey.self] = newValue }
    }

    var feedChromeReservesInlineAccessoryFootprint: Bool {
        get { self[FeedChromeReservesInlineAccessoryFootprintKey.self] }
        set { self[FeedChromeReservesInlineAccessoryFootprintKey.self] = newValue }
    }
}

struct TitlePageChrome<Content: View>: View {
    @Binding var headerCollapseProgress: CGFloat
    var hidesNavigationBar: Bool = true
    var usesInlineSystemHeader: Bool = false
    var reservesInlineAccessoryFootprint: Bool = false
    let content: Content

    init(
        headerCollapseProgress: Binding<CGFloat>,
        hidesNavigationBar: Bool = true,
        usesInlineSystemHeader: Bool = false,
        reservesInlineAccessoryFootprint: Bool = false,
        @ViewBuilder content: () -> Content
    ) {
        self._headerCollapseProgress = headerCollapseProgress
        self.hidesNavigationBar = hidesNavigationBar
        self.usesInlineSystemHeader = usesInlineSystemHeader
        self.reservesInlineAccessoryFootprint = reservesInlineAccessoryFootprint
        self.content = content()
    }

    var body: some View {
        content
            .environment(\.feedChromeShowsInlineSystemHeader, usesInlineSystemHeader)
            .environment(\.feedChromeReservesInlineAccessoryFootprint, reservesInlineAccessoryFootprint)
            .background(IbiliTheme.background.ignoresSafeArea())
            .overlay(alignment: .top) {
                FeedNavigationBackgroundOverlay(collapseProgress: headerCollapseProgress)
            }
            .pageChromeNavigationBarHidden(hidesNavigationBar)
    }
}

private struct PageChromeNavigationBarModifier: ViewModifier {
    let isHidden: Bool

    func body(content: Content) -> some View {
        if isHidden {
            content.toolbar(.hidden, for: .navigationBar)
        } else {
            content
                .navigationBarTitleDisplayMode(.inline)
                .toolbarBackground(.hidden, for: .navigationBar)
        }
    }
}

extension View {
    func pageChromeNavigationBarHidden(_ isHidden: Bool = true) -> some View {
        modifier(PageChromeNavigationBarModifier(isHidden: isHidden))
    }
}

private struct FeedChromeNavigationModifier<Tab: Hashable & Identifiable>: ViewModifier {
    let tabs: [Tab]
    let tabTitle: (Tab) -> String
    @Binding var selection: Tab

    func body(content: Content) -> some View {
        content
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.hidden, for: .navigationBar)
            .toolbar {
                FeedChromeToolbarContent(
                    tabs: tabs,
                    tabTitle: tabTitle,
                    selection: $selection
                )
            }
    }
}

struct FeedChromeToolbarContent<Tab: Hashable & Identifiable>: ToolbarContent {
    let tabs: [Tab]
    let tabTitle: (Tab) -> String
    @Binding var selection: Tab

    var body: some ToolbarContent {
        ToolbarItemGroup(placement: .topBarTrailing) {
            ForEach(tabs) { tab in
                FeedToolbarTabButton(
                    title: tabTitle(tab),
                    isSelected: tab == selection
                ) {
                    guard tab != selection else { return }
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                        selection = tab
                    }
                }
            }
        }
    }
}

struct FeedToolbarTabButton: View {
    let title: String
    let isSelected: Bool
    var minimumSize: CGSize? = nil
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.body.weight(isSelected ? .semibold : .regular))
                .foregroundStyle(isSelected ? IbiliTheme.accent : IbiliTheme.textPrimary)
                .lineLimit(1)
                .minimumScaleFactor(0.78)
                .frame(minWidth: minimumSize?.width, minHeight: minimumSize?.height)
                .contentShape(Rectangle())
        }
        .tint(isSelected ? IbiliTheme.accent : IbiliTheme.textPrimary)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

private enum FeedChromeInlineAccessoryMetrics {
    // Matches the system inline navigation row reserved by real toolbar items.
    static let rowHeight: CGFloat = 50
}

private struct FeedChromeAccessoryFootprint: View {
    private let titles = ["推荐", "热门", "直播"]

    var body: some View {
        HStack(spacing: 8) {
            ForEach(titles, id: \.self) { title in
                Text(title)
                    .font(.body.weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.78)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 7)
            }
        }
        .frame(height: FeedChromeInlineAccessoryMetrics.rowHeight, alignment: .center)
        .frame(maxWidth: .infinity, alignment: .trailing)
        .padding(.horizontal, 16)
    }
}

struct FeedScrollPage<Content: View>: View {
    let title: String
    let coordinateSpace: String
    let scrollToTopSignal: Int
    @Binding var headerCollapseProgress: CGFloat
    var showsRefresh: Bool = false
    var onRefresh: (() async -> Void)?
    let content: Content
    @Environment(\.feedChromeShowsInlineSystemHeader) private var showsInlineSystemHeader
    @Environment(\.feedChromeReservesInlineAccessoryFootprint) private var reservesInlineAccessoryFootprint
    @State private var scrollOffset: CGFloat = 0

    init(
        title: String,
        coordinateSpace: String,
        scrollToTopSignal: Int = 0,
        headerCollapseProgress: Binding<CGFloat>,
        showsRefresh: Bool = false,
        onRefresh: (() async -> Void)? = nil,
        @ViewBuilder content: () -> Content
    ) {
        self.title = title
        self.coordinateSpace = coordinateSpace
        self.scrollToTopSignal = scrollToTopSignal
        self._headerCollapseProgress = headerCollapseProgress
        self.showsRefresh = showsRefresh
        self.onRefresh = onRefresh
        self.content = content()
    }

    var body: some View {
        ScrollViewReader { scrollProxy in
            refreshableScroll {
                Color.clear.frame(height: 0).id(topAnchorID)
                if #unavailable(iOS 18.0) {
                    ScrollHeaderOffsetReader(coordinateSpace: coordinateSpace)
                }
                if showsInlineSystemHeader, reservesInlineAccessoryFootprint {
                    FeedChromeAccessoryFootprint()
                        .opacity(0)
                        .accessibilityHidden(true)
                        .allowsHitTesting(false)
                }
                if !showsInlineSystemHeader {
                    FeedTitleHeader(title: title, collapseProgress: headerCollapseProgress, showsBackground: false)
                }
                content
            }
            .overlay(alignment: .topLeading) {
                if showsInlineSystemHeader {
                    VStack(alignment: .leading, spacing: 0) {
                        if reservesInlineAccessoryFootprint {
                            FeedChromeAccessoryFootprint()
                                .opacity(0)
                                .accessibilityHidden(true)
                        }
                        FeedChromeFloatingTitle(
                            title: title,
                            scrollOffset: scrollOffset
                        )
                    }
                    .allowsHitTesting(false)
                }
            }
            .onChange(of: scrollToTopSignal) { _ in
                withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
                    scrollProxy.scrollTo(topAnchorID, anchor: .top)
                }
                headerCollapseProgress = 0
                scrollOffset = 0
            }
        }
    }

    private var topAnchorID: String {
        "\(coordinateSpace)-top"
    }

    @ViewBuilder
    private func refreshableScroll(@ViewBuilder content: () -> some View) -> some View {
        let scroll = ScrollView {
            content()
        }
        .coordinateSpace(name: coordinateSpace)
        .modifier(ScrollOffsetCollapseDriver(
            progress: $headerCollapseProgress,
            offset: $scrollOffset
        ))
        .modifier(ProMotionScrollHint())
        .scrollContentBackground(.hidden)

        if showsRefresh, let onRefresh {
            scroll.refreshable {
                await onRefresh()
            }
        } else {
            scroll
        }
    }
}

private struct FeedChromeFloatingTitle: View {
    let title: String
    let scrollOffset: CGFloat

    var body: some View {
        let progress = min(max(scrollOffset / 44, 0), 1)
        let baseYOffset: CGFloat = -50
        let yOffset = baseYOffset - scrollOffset
        let opacity = Double(1 - progress)

        Text(title)
            .font(.largeTitle.bold())
            .foregroundStyle(IbiliTheme.textPrimary)
            .lineLimit(1)
            .minimumScaleFactor(0.68)
            .padding(.leading, 16)
            .padding(.top, 0)
            .offset(y: yOffset)
            .opacity(opacity)
        .allowsHitTesting(false)
    }
}
