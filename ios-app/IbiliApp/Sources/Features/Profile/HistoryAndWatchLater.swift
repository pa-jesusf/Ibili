import SwiftUI

// MARK: - History

/// 历史记录: cursor-paged list backed by `/x/web-interface/history/cursor`.
/// Each row uses `CompactVideoRow` with a resume-progress bar overlaid
/// on the cover, mirroring Apple TV's "Up Next" pattern.
struct HistoryListView: View {
    @EnvironmentObject private var router: DeepLinkRouter
    @Environment(\.prefersSplitRootSelection) private var prefersSplitRootSelection
    @Environment(\.isInPlayerHostNavigation) private var isInPlayerHostNavigation
    @Environment(\.rootContentNavigation) private var rootNavigation
    @StateObject private var vm = HistoryListViewModel()
    @State private var searchText = ""
    @State private var searchTask: Task<Void, Never>?

    private var isSearching: Bool {
        !normalizedProfileSearchQuery(searchText).isEmpty
    }

    private var displayedItems: [HistoryItemDTO] {
        isSearching ? vm.searchItems : vm.items
    }

    private var displayedIsLoading: Bool {
        isSearching ? vm.searchIsLoading : vm.isLoading
    }

    private var displayedIsEnd: Bool {
        isSearching ? vm.searchIsEnd : vm.isEnd
    }

    var body: some View {
        VStack(spacing: 0) {
            ProfileInlineSearchBar(placeholder: "搜索历史记录", text: $searchText)
            Group {
                if displayedItems.isEmpty && displayedIsLoading {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if displayedItems.isEmpty {
                    ScrollView {
                        emptyState(title: isSearching ? "没有搜索结果" : "暂无观看记录", symbol: "clock")
                            .frame(maxWidth: .infinity, minHeight: 320)
                    }
                    .refreshable {
                        if isSearching {
                            await vm.search(keyword: normalizedProfileSearchQuery(searchText))
                        } else {
                            await vm.reload()
                        }
                    }
                } else {
                    ProfileVideoListSurface(
                        items: displayedItems,
                        isLoading: displayedIsLoading,
                        isEnd: displayedIsEnd,
                        onReachEnd: {
                            Task {
                                if isSearching {
                                    await vm.loadMoreSearch(keyword: normalizedProfileSearchQuery(searchText))
                                } else {
                                    await vm.loadMore()
                                }
                            }
                        },
                        onRefresh: {
                            Task {
                                if isSearching {
                                    await vm.search(keyword: normalizedProfileSearchQuery(searchText))
                                } else {
                                    await vm.reload()
                                }
                            }
                        },
                        splitTransitionIdentity: {
                            FeedStableIdentity(aid: $0.aid, bvid: $0.bvid, cid: $0.cid)
                        }
                    ) { item in
                        Button {
                            openProfileVideo(router,
                                      rootNavigation: rootNavigation,
                                      isInPlayerHostNavigation: isInPlayerHostNavigation,
                                      aid: item.aid, bvid: item.bvid, cid: item.cid,
                                      title: item.title, cover: item.cover,
                                      author: item.author, durationSec: item.durationSec,
                                      resumePositionMs: item.resumePositionMs,
                                      prefersSplitRootSelection: prefersSplitRootSelection)
                        } label: {
                            CompactVideoRow(
                                model: MediaCardRenderModel(history: item),
                                progress: progressFraction(item),
                                durationOverride: progressLabel(item)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .background(IbiliTheme.background)
        .navigationTitle("历史记录")
        .navigationBarTitleDisplayMode(.inline)
        .task { await vm.loadInitial() }
        .onChange(of: searchText) { newValue in
            scheduleSearch(newValue)
        }
        .onDisappear {
            searchTask?.cancel()
        }
    }

    private func progressFraction(_ item: HistoryItemDTO) -> Double {
        guard item.durationSec > 0 else { return 0 }
        if item.progressSec < 0 { return 1 } // -1 = 已看完
        guard item.progressSec > 0 else { return 0 }
        return min(1, Double(item.progressSec) / Double(item.durationSec))
    }

    private func progressLabel(_ item: HistoryItemDTO) -> String? {
        if item.progressSec < 0 { return "已看完" }
        if item.progressSec > 0 {
            return "看到 \(BiliFormat.duration(item.progressSec))"
        }
        return nil
    }

    private func scheduleSearch(_ rawQuery: String) {
        searchTask?.cancel()
        let keyword = normalizedProfileSearchQuery(rawQuery)
        guard !keyword.isEmpty else {
            vm.clearSearch()
            return
        }
        searchTask = Task {
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled else { return }
            await vm.search(keyword: keyword)
        }
    }
}

@MainActor
final class HistoryListViewModel: ObservableObject {
    @Published var items: [HistoryItemDTO] = []
    @Published var isLoading = false
    @Published var isEnd = false
    @Published var searchItems: [HistoryItemDTO] = []
    @Published var searchIsLoading = false
    @Published var searchIsEnd = false
    private var nextMax: Int64 = 0
    private var nextViewAt: Int64 = 0
    private var searchKeyword = ""
    private var searchPage: Int64 = 1

    func loadInitial() async {
        guard items.isEmpty else { return }
        await fetch(reset: true)
    }

    func loadMore() async {
        guard !isLoading, !isEnd else { return }
        await fetch(reset: false)
    }

    func reload() async {
        guard !isLoading else { return }
        await fetch(reset: true)
    }

    private func fetch(reset: Bool) async {
        if reset { nextMax = 0; nextViewAt = 0; isEnd = false }
        isLoading = true
        let max = nextMax, viewAt = nextViewAt
        let page: HistoryPageDTO? = try? await CoreClient.shared.perform { core in
            try core.userHistory(max: max, viewAt: viewAt)
        }
        isLoading = false
        guard let page else { isEnd = true; return }
        if reset { items = page.items } else { items.append(contentsOf: page.items) }
        nextMax = page.nextMax
        nextViewAt = page.nextViewAt
        // Bilibili signals "no more" by returning nextMax == 0 *and*
        // an empty / short page. Either condition alone happens
        // mid-stream on busy accounts.
        if (page.nextMax == 0 && page.nextViewAt == 0) || page.items.isEmpty {
            isEnd = true
        }
    }

    func clearSearch() {
        searchKeyword = ""
        searchPage = 1
        searchItems.removeAll()
        searchIsLoading = false
        searchIsEnd = false
    }

    func search(keyword: String) async {
        guard !keyword.isEmpty else {
            clearSearch()
            return
        }
        if keyword != searchKeyword {
            searchKeyword = keyword
            searchPage = 1
            searchItems.removeAll()
            searchIsEnd = false
        }
        await fetchSearch(reset: true)
    }

    func loadMoreSearch(keyword: String) async {
        guard keyword == searchKeyword, !keyword.isEmpty, !searchIsLoading, !searchIsEnd else { return }
        await fetchSearch(reset: false)
    }

    private func fetchSearch(reset: Bool) async {
        guard !searchKeyword.isEmpty, !searchIsLoading else { return }
        if reset {
            searchPage = 1
            searchIsEnd = false
        }
        searchIsLoading = true
        let keyword = searchKeyword
        let pageNumber = searchPage
        let page: HistoryPageDTO? = try? await CoreClient.shared.perform { core in
            try core.userHistorySearch(keyword: keyword, page: pageNumber)
        }
        guard keyword == searchKeyword else { return }
        searchIsLoading = false
        guard let page else { searchIsEnd = true; return }
        if reset { searchItems = page.items } else { searchItems.append(contentsOf: page.items) }
        if page.nextMax > 0 {
            searchPage = page.nextMax
        } else {
            searchIsEnd = true
        }
    }
}

// MARK: - Watch later

struct WatchLaterListView: View {
    @EnvironmentObject private var router: DeepLinkRouter
    @Environment(\.prefersSplitRootSelection) private var prefersSplitRootSelection
    @Environment(\.isInPlayerHostNavigation) private var isInPlayerHostNavigation
    @Environment(\.rootContentNavigation) private var rootNavigation
    @StateObject private var vm = WatchLaterListViewModel()
    @State private var searchText = ""
    @State private var searchTask: Task<Void, Never>?

    private var isSearching: Bool {
        !normalizedProfileSearchQuery(searchText).isEmpty
    }

    var body: some View {
        VStack(spacing: 0) {
            ProfileInlineSearchBar(placeholder: "搜索稍后再看", text: $searchText)
            Group {
                if vm.items.isEmpty && vm.isLoading {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if vm.items.isEmpty {
                    emptyState(
                        title: isSearching ? "没有搜索结果" : "稍后再看是空的",
                        symbol: "list.bullet.rectangle.portrait",
                        message: isSearching ? nil : "在视频详情页点击「稍后再看」后即可在这里看到"
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ProfileVideoListSurface(
                        items: vm.items,
                        isLoading: vm.isLoading,
                        isEnd: true,
                        showsEndText: false,
                        onReachEnd: {},
                        onRefresh: {
                            Task { await vm.load(keyword: normalizedProfileSearchQuery(searchText), force: true) }
                        },
                        splitTransitionIdentity: {
                            FeedStableIdentity(aid: $0.aid, bvid: $0.bvid, cid: $0.cid)
                        }
                    ) { item in
                        Button {
                            openProfileVideo(router,
                                      rootNavigation: rootNavigation,
                                      isInPlayerHostNavigation: isInPlayerHostNavigation,
                                      aid: item.aid, bvid: item.bvid, cid: item.cid,
                                      title: item.title, cover: item.cover,
                                      author: item.author, durationSec: item.durationSec,
                                      prefersSplitRootSelection: prefersSplitRootSelection)
                        } label: {
                            CompactVideoRow(
                                model: MediaCardRenderModel(watchLater: item),
                                progress: fraction(item)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .background(IbiliTheme.background)
        .navigationTitle("稍后再看")
        .navigationBarTitleDisplayMode(.inline)
        .task { await vm.load() }
        .onChange(of: searchText) { newValue in
            scheduleSearch(newValue)
        }
        .onDisappear {
            searchTask?.cancel()
        }
    }

    private func fraction(_ item: WatchLaterItemDTO) -> Double {
        guard item.durationSec > 0 else { return 0 }
        if item.progressSec < 0 { return 1 }
        guard item.progressSec > 0 else { return 0 }
        return min(1, Double(item.progressSec) / Double(item.durationSec))
    }

    private func scheduleSearch(_ rawQuery: String) {
        searchTask?.cancel()
        let keyword = normalizedProfileSearchQuery(rawQuery)
        searchTask = Task {
            try? await Task.sleep(nanoseconds: keyword.isEmpty ? 0 : 300_000_000)
            guard !Task.isCancelled else { return }
            await vm.load(keyword: keyword, force: true)
        }
    }
}

@MainActor
final class WatchLaterListViewModel: ObservableObject {
    @Published var items: [WatchLaterItemDTO] = []
    @Published var isLoading = false
    private var loaded = false
    private var keyword = ""

    func load(keyword rawKeyword: String = "", force: Bool = false) async {
        let nextKeyword = normalizedProfileSearchQuery(rawKeyword)
        if loaded && !force && nextKeyword == keyword { return }
        keyword = nextKeyword
        isLoading = true
        let query = keyword
        let result: [WatchLaterItemDTO] = (try? await CoreClient.shared.perform { core in
            try core.userWatchLaterList(keyword: query)
        }) ?? []
        guard query == keyword else { return }
        items = result
        isLoading = false
        loaded = true
    }
}
