import SwiftUI

// MARK: - Favourites: folder list → resource list

struct FavoritesFolderListView: View {
    let mid: Int64
    @EnvironmentObject private var router: DeepLinkRouter
    @Environment(\.prefersSplitRootSelection) private var prefersSplitRootSelection
    @Environment(\.isInPlayerHostNavigation) private var isInPlayerHostNavigation
    @Environment(\.rootContentNavigation) private var rootNavigation
    @State private var folders: [FavFolderInfoDTO] = []
    @State private var isLoading = false
    @State private var searchText = ""
    @State private var searchTask: Task<Void, Never>?
    @StateObject private var searchVM = FavoriteResourcesViewModel()

    private var filteredFolders: [FavFolderInfoDTO] {
        let keyword = normalizedProfileSearchQuery(searchText)
        guard !keyword.isEmpty else { return folders }
        return folders.filter { profileFields([$0.title], match: keyword) }
    }

    private var isSearching: Bool {
        !normalizedProfileSearchQuery(searchText).isEmpty
    }

    private var defaultSearchFolderID: Int64 {
        folders.first?.id ?? 0
    }

    var body: some View {
        VStack(spacing: 0) {
            ProfileInlineSearchBar(placeholder: "搜索收藏内容", text: $searchText)
            Group {
                if isSearching {
                    FavoriteRootSearchResultsView(
                        vm: searchVM,
                        keyword: normalizedProfileSearchQuery(searchText),
                        folderId: defaultSearchFolderID,
                        isPreparing: defaultSearchFolderID == 0 && isLoading,
                        router: router,
                        rootNavigation: rootNavigation,
                        isInPlayerHostNavigation: isInPlayerHostNavigation,
                        prefersSplitRootSelection: prefersSplitRootSelection
                    )
                } else if folders.isEmpty && isLoading {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if filteredFolders.isEmpty {
                    ScrollView {
                        emptyState(title: "暂无收藏夹", symbol: "star")
                            .frame(maxWidth: .infinity, minHeight: 320)
                    }
                    .refreshable { await reloadFolders() }
                } else {
                    List {
                        ForEach(filteredFolders) { folder in
                            Button {
                                rootNavigation.openProfileList(.favoriteResources(folderId: folder.id, title: folder.title))
                            } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: "folder.fill")
                                        .foregroundStyle(IbiliTheme.accent)
                                        .frame(width: 28, height: 28)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(folder.title).font(.body)
                                        Text("\(folder.mediaCount) 个内容")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer(minLength: 0)
                                    Image(systemName: "chevron.right")
                                        .font(.footnote.weight(.semibold))
                                        .foregroundStyle(IbiliTheme.textSecondary.opacity(0.6))
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .listStyle(.insetGrouped)
                    .scrollContentBackground(.hidden)
                    .refreshable {
                        await reloadFolders()
                    }
                }
            }
        }
        .background(IbiliTheme.background)
        .navigationTitle("我的收藏")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            guard folders.isEmpty else { return }
            isLoading = true
            let result: [FavFolderInfoDTO] = (try? await CoreClient.shared.perform { [mid] core in
                try core.favFolders(rid: 0, upMid: mid)
            }) ?? []
            folders = result
            isLoading = false
            if isSearching {
                scheduleRootSearch(searchText)
            }
        }
        .onChange(of: searchText) { newValue in
            scheduleRootSearch(newValue)
        }
        .onDisappear {
            searchTask?.cancel()
        }
    }

    private func scheduleRootSearch(_ rawQuery: String) {
        searchTask?.cancel()
        let keyword = normalizedProfileSearchQuery(rawQuery)
        guard !keyword.isEmpty else {
            Task { await searchVM.clearSearch() }
            return
        }
        let defaultFolderID = defaultSearchFolderID
        guard defaultFolderID > 0 else { return }
        searchTask = Task {
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled else { return }
            await searchVM.search(folderId: defaultFolderID, keyword: keyword, allFolders: true)
        }
    }

    private func reloadFolders() async {
        guard !isLoading else { return }
        isLoading = true
        let result: [FavFolderInfoDTO] = (try? await CoreClient.shared.perform { [mid] core in
            try core.favFolders(rid: 0, upMid: mid)
        }) ?? []
        folders = result
        isLoading = false
        if isSearching, defaultSearchFolderID > 0 {
            await searchVM.search(folderId: defaultSearchFolderID, keyword: normalizedProfileSearchQuery(searchText), allFolders: true)
        }
    }
}

private struct FavoriteRootSearchResultsView: View {
    @ObservedObject var vm: FavoriteResourcesViewModel
    let keyword: String
    let folderId: Int64
    let isPreparing: Bool
    let router: DeepLinkRouter
    let rootNavigation: RootContentNavigationActions
    let isInPlayerHostNavigation: Bool
    let prefersSplitRootSelection: Bool

    var body: some View {
        Group {
            if isPreparing || (vm.items.isEmpty && vm.isLoading) {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if vm.items.isEmpty {
                emptyState(title: "没有搜索结果", symbol: "magnifyingglass")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ProfileVideoListSurface(
                    items: vm.items,
                    isLoading: vm.isLoading,
                    isEnd: vm.isEnd,
                    onReachEnd: {
                        Task { await vm.loadMore(folderId: folderId, keyword: keyword, allFolders: true) }
                    },
                    splitTransitionIdentity: {
                        FeedStableIdentity(aid: $0.aid, bvid: $0.bvid, cid: $0.cid)
                    }
                ) { item in
                    FavoriteResourceButton(item: item, router: router, rootNavigation: rootNavigation,
                                           isInPlayerHostNavigation: isInPlayerHostNavigation,
                                           prefersSplitRootSelection: prefersSplitRootSelection)
                }
            }
        }
    }

}

private struct FavoriteResourceButton: View {
    let item: FavResourceItemDTO
    let router: DeepLinkRouter
    let rootNavigation: RootContentNavigationActions
    let isInPlayerHostNavigation: Bool
    let prefersSplitRootSelection: Bool

    var body: some View {
        Button {
            openProfileVideo(router,
                      rootNavigation: rootNavigation,
                      isInPlayerHostNavigation: isInPlayerHostNavigation,
                      aid: item.aid, bvid: item.bvid, cid: item.cid,
                      title: item.title, cover: item.cover,
                      author: item.author, durationSec: item.durationSec,
                      play: item.play, danmaku: item.danmaku,
                      prefersSplitRootSelection: prefersSplitRootSelection)
        } label: {
            CompactVideoRow(
                model: MediaCardRenderModel(favorite: item)
            )
        }
        .buttonStyle(.plain)
    }
}

struct FavoriteResourcesView: View {
    let folderId: Int64
    let title: String
    @EnvironmentObject private var router: DeepLinkRouter
    @Environment(\.prefersSplitRootSelection) private var prefersSplitRootSelection
    @Environment(\.isInPlayerHostNavigation) private var isInPlayerHostNavigation
    @Environment(\.rootContentNavigation) private var rootNavigation
    @StateObject private var vm = FavoriteResourcesViewModel()
    @State private var searchText = ""
    @State private var searchTask: Task<Void, Never>?

    private var isSearching: Bool {
        !normalizedProfileSearchQuery(searchText).isEmpty
    }

    var body: some View {
        VStack(spacing: 0) {
            ProfileInlineSearchBar(placeholder: "搜索收藏夹内容", text: $searchText)
            Group {
                if vm.items.isEmpty && vm.isLoading {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if vm.items.isEmpty {
                    ScrollView {
                        emptyState(title: isSearching ? "没有搜索结果" : "收藏夹是空的", symbol: "star")
                            .frame(maxWidth: .infinity, minHeight: 320)
                    }
                    .refreshable {
                        await vm.reload(
                            folderId: folderId,
                            keyword: normalizedProfileSearchQuery(searchText)
                        )
                    }
                } else {
                    ProfileVideoListSurface(
                        items: vm.items,
                        isLoading: vm.isLoading,
                        isEnd: vm.isEnd,
                        onReachEnd: {
                            Task {
                                await vm.loadMore(
                                    folderId: folderId,
                                    keyword: normalizedProfileSearchQuery(searchText)
                                )
                            }
                        },
                        onRefresh: {
                            Task {
                                await vm.reload(
                                    folderId: folderId,
                                    keyword: normalizedProfileSearchQuery(searchText)
                                )
                            }
                        },
                        splitTransitionIdentity: {
                            FeedStableIdentity(aid: $0.aid, bvid: $0.bvid, cid: $0.cid)
                        }
                    ) { item in
                        FavoriteResourceButton(item: item, router: router, rootNavigation: rootNavigation,
                                           isInPlayerHostNavigation: isInPlayerHostNavigation,
                                           prefersSplitRootSelection: prefersSplitRootSelection)
                    }
                }
            }
        }
        .background(IbiliTheme.background)
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .task { await vm.loadInitial(folderId: folderId) }
        .onChange(of: searchText) { newValue in
            scheduleSearch(newValue)
        }
        .onDisappear {
            searchTask?.cancel()
        }
    }

    private func scheduleSearch(_ rawQuery: String) {
        searchTask?.cancel()
        let keyword = normalizedProfileSearchQuery(rawQuery)
        searchTask = Task {
            try? await Task.sleep(nanoseconds: keyword.isEmpty ? 0 : 300_000_000)
            guard !Task.isCancelled else { return }
            await vm.search(folderId: folderId, keyword: keyword)
        }
    }

}

@MainActor
final class FavoriteResourcesViewModel: ObservableObject {
    @Published var items: [FavResourceItemDTO] = []
    @Published var isLoading = false
    @Published var isEnd = false
    private var page: Int64 = 1
    private var keyword = ""

    func loadInitial(folderId: Int64) async {
        guard items.isEmpty else { return }
        page = 1
        isEnd = false
        await fetch(folderId: folderId, keyword: "")
    }

    func loadMore(folderId: Int64, keyword rawKeyword: String = "") async {
        guard !isLoading, !isEnd else { return }
        await fetch(folderId: folderId, keyword: normalizedProfileSearchQuery(rawKeyword))
    }

    func reload(folderId: Int64, keyword rawKeyword: String = "") async {
        guard !isLoading else { return }
        keyword = normalizedProfileSearchQuery(rawKeyword)
        page = 1
        isEnd = false
        items.removeAll()
        await fetch(folderId: folderId, keyword: keyword)
    }

    func loadMore(folderId: Int64, keyword rawKeyword: String = "", allFolders: Bool) async {
        guard !isLoading, !isEnd else { return }
        await fetch(folderId: folderId, keyword: normalizedProfileSearchQuery(rawKeyword), allFolders: allFolders)
    }

    func search(folderId: Int64, keyword rawKeyword: String, allFolders: Bool = false) async {
        let nextKeyword = normalizedProfileSearchQuery(rawKeyword)
        guard nextKeyword != keyword || page != 1 || !items.isEmpty else { return }
        keyword = nextKeyword
        page = 1
        isEnd = false
        items.removeAll()
        await fetch(folderId: folderId, keyword: nextKeyword, allFolders: allFolders)
    }

    func clearSearch() async {
        keyword = ""
        page = 1
        isEnd = false
        isLoading = false
        items.removeAll()
    }

    private func fetch(folderId: Int64, keyword query: String, allFolders: Bool = false) async {
        isLoading = true
        let p = page
        let expectedKeyword = query
        let result: FavResourcePageDTO? = try? await CoreClient.shared.perform { core in
            try core.userFavResources(
                mediaId: folderId,
                page: p,
                keyword: expectedKeyword,
                allFolders: allFolders
            )
        }
        guard expectedKeyword == keyword else { return }
        isLoading = false
        guard let result else { isEnd = true; return }
        items.append(contentsOf: result.items)
        if result.hasMore { page += 1 } else { isEnd = true }
    }
}
