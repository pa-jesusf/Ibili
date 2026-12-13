import SwiftUI

@MainActor
private func pushPgc(
    _ router: DeepLinkRouter,
    rootNavigation: RootContentNavigationActions,
    isInPlayerHostNavigation: Bool = false,
    seasonID: Int64,
    prefersSplitRootSelection: Bool = false
) {
    guard seasonID > 0 else { return }
    if prefersSplitRootSelection && !isInPlayerHostNavigation {
        router.selectPgc(seasonID: seasonID)
    } else if isInPlayerHostNavigation {
        router.openPgc(seasonID: seasonID)
    } else {
        rootNavigation.openPgc(seasonID: seasonID)
    }
}

private struct ProfilePagedCardListSurface<Item: Identifiable & Hashable, RowContent: View>: View where Item.ID: Hashable {
    let items: [Item]
    let isLoading: Bool
    let isEnd: Bool
    let estimatedHeight: CGFloat
    let onReachEnd: () -> Void
    let onRefresh: () -> Void
    var onPrefetch: ([Item], CGFloat) -> Void = { _, _ in }
    @ViewBuilder let rowContent: (Item) -> RowContent

    var body: some View {
        VirtualizedCollectionSurface(
            items: items,
            layout: .list(
                horizontalInset: 12,
                topInset: 12,
                bottomInset: 20,
                spacing: 10,
                estimatedHeight: estimatedHeight
            ),
            footer: footer,
            showsRefresh: true,
            isRefreshing: isLoading,
            prefetchThreshold: 4,
            onRefresh: onRefresh,
            onLoadMore: onReachEnd,
            onPrefetch: onPrefetch
        ) { item, _ in
            AnyView(rowContent(item))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .ignoresSafeArea(.container, edges: [.top, .bottom])
        .modifier(ProMotionScrollHint())
    }

    private var footer: (() -> AnyView)? {
        guard !items.isEmpty else { return nil }
        if isLoading {
            return {
                AnyView(
                    ProgressView()
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                )
            }
        }
        if isEnd {
            return {
                AnyView(
                    Text("已经到底了")
                        .font(.caption)
                        .foregroundStyle(IbiliTheme.textSecondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                )
            }
        }
        return nil
    }
}

// MARK: - Subscriptions

struct SubscriptionFolderListView: View {
    let mid: Int64
    @Environment(\.rootContentNavigation) private var rootNavigation
    @StateObject private var vm = SubscriptionFolderListViewModel()
    @State private var searchText = ""

    private var displayedItems: [SubscriptionFolderDTO] {
        let keyword = normalizedProfileSearchQuery(searchText)
        guard !keyword.isEmpty else { return vm.items }
        return vm.items.filter {
            profileFields([$0.title, $0.intro, $0.upperName], match: keyword)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            ProfileInlineSearchBar(placeholder: "搜索我的订阅", text: $searchText)
            Group {
                if vm.items.isEmpty && vm.isLoading {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if displayedItems.isEmpty {
                    emptyState(title: normalizedProfileSearchQuery(searchText).isEmpty ? "暂无订阅" : "没有搜索结果",
                               symbol: "rectangle.stack")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ProfilePagedCardListSurface(
                        items: displayedItems,
                        isLoading: vm.isLoading,
                        isEnd: vm.isEnd,
                        estimatedHeight: 88,
                        onReachEnd: {
                            guard normalizedProfileSearchQuery(searchText).isEmpty else { return }
                            Task { await vm.loadMore(mid: mid) }
                        },
                        onRefresh: {
                            Task { await vm.reload(mid: mid) }
                        },
                        onPrefetch: { items, _ in
                            CoverImagePrefetcher.shared.prefetch(
                                items.map(\.cover),
                                targetPointSize: CGSize(width: 104, height: 66),
                                quality: 76
                            )
                        }
                    ) { item in
                        SubscriptionFolderRow(
                            item: item,
                            onOpen: {
                                rootNavigation.openProfileList(.subscriptionResources(item))
                            },
                            onCancel: { Task { await vm.cancel(item) } }
                        )
                    }
                }
            }
        }
        .background(IbiliTheme.background)
        .navigationTitle("我的订阅")
        .navigationBarTitleDisplayMode(.inline)
        .task { await vm.loadInitial(mid: mid) }
    }
}

private struct SubscriptionFolderRow: View {
    let item: SubscriptionFolderDTO
    let onOpen: () -> Void
    let onCancel: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Button(action: onOpen) {
                HStack(alignment: .top, spacing: 12) {
                    RemoteImage(url: item.cover,
                                contentMode: .fill,
                                targetPointSize: CGSize(width: 220, height: 140),
                                quality: 76)
                        .frame(width: 104, height: 66)
                        .clipped()
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    VStack(alignment: .leading, spacing: 6) {
                        Text(item.title)
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(IbiliTheme.textPrimary)
                            .lineLimit(2)
                        if !item.upperName.isEmpty {
                            Label(item.upperName, systemImage: "person.crop.circle")
                                .font(.caption2)
                                .foregroundStyle(IbiliTheme.textSecondary)
                                .lineLimit(1)
                        }
                        Text("\(item.mediaCount) 个视频")
                            .font(.caption2)
                            .foregroundStyle(IbiliTheme.textSecondary)
                    }
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.plain)
            Spacer(minLength: 0)
            Button(role: .destructive, action: onCancel) {
                Image(systemName: "trash")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.red)
            }
            .buttonStyle(.plain)
        }
        .padding(10)
        .background(IbiliTheme.surface)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

@MainActor
final class SubscriptionFolderListViewModel: ObservableObject {
    @Published var items: [SubscriptionFolderDTO] = []
    @Published var isLoading = false
    @Published var isEnd = false
    private var page: Int64 = 1

    func loadInitial(mid: Int64) async {
        guard items.isEmpty else { return }
        await fetch(mid: mid, reset: true)
    }

    func reload(mid: Int64) async {
        await fetch(mid: mid, reset: true)
    }

    func loadMore(mid: Int64) async {
        guard !isLoading, !isEnd else { return }
        await fetch(mid: mid, reset: false)
    }

    func cancel(_ item: SubscriptionFolderDTO) async {
        let old = items
        items.removeAll { $0.id == item.id }
        do {
            try await CoreClient.shared.perform { core in
                try core.userSubscriptionCancel(id: item.folderID, type: item.type)
            }
        } catch {
            items = old
        }
    }

    private func fetch(mid: Int64, reset: Bool) async {
        guard !isLoading else { return }
        if reset {
            page = 1
            isEnd = false
            items.removeAll()
        }
        isLoading = true
        let p = page
        let result: SubscriptionFolderPageDTO? = try? await CoreClient.shared.perform { core in
            try core.userSubscriptions(mid: mid, page: p)
        }
        isLoading = false
        guard let result else { isEnd = true; return }
        items.append(contentsOf: result.items)
        if result.hasMore { page += 1 } else { isEnd = true }
    }
}

struct SubscriptionResourcesView: View {
    let folder: SubscriptionFolderDTO
    @EnvironmentObject private var router: DeepLinkRouter
    @Environment(\.prefersSplitRootSelection) private var prefersSplitRootSelection
    @Environment(\.isInPlayerHostNavigation) private var isInPlayerHostNavigation
    @Environment(\.rootContentNavigation) private var rootNavigation
    @StateObject private var vm = SubscriptionResourcesViewModel()

    var body: some View {
        Group {
            if vm.items.isEmpty && vm.isLoading {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if vm.items.isEmpty {
                emptyState(title: "订阅内容为空", symbol: "rectangle.stack")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ProfileVideoListSurface(
                    items: vm.items,
                    isLoading: vm.isLoading,
                    isEnd: vm.isEnd,
                    onReachEnd: {
                        Task { await vm.loadMore(id: folder.folderID) }
                    },
                    onRefresh: {
                        Task { await vm.reload(id: folder.folderID) }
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
                                  author: folder.upperName,
                                  durationSec: item.durationSec,
                                  play: item.play, danmaku: item.danmaku,
                                  prefersSplitRootSelection: prefersSplitRootSelection)
                    } label: {
                        CompactVideoRow(
                            model: MediaCardRenderModel(subscription: item, author: folder.upperName)
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .background(IbiliTheme.background)
        .navigationTitle(folder.title)
        .navigationBarTitleDisplayMode(.inline)
        .task { await vm.loadInitial(id: folder.folderID) }
    }
}

@MainActor
final class SubscriptionResourcesViewModel: ObservableObject {
    @Published var items: [SubscriptionResourceDTO] = []
    @Published var isLoading = false
    @Published var isEnd = false
    private var page: Int64 = 1

    func loadInitial(id: Int64) async {
        guard items.isEmpty else { return }
        await fetch(id: id, reset: true)
    }

    func reload(id: Int64) async {
        await fetch(id: id, reset: true)
    }

    func loadMore(id: Int64) async {
        guard !isLoading, !isEnd else { return }
        await fetch(id: id, reset: false)
    }

    private func fetch(id: Int64, reset: Bool) async {
        guard !isLoading else { return }
        if reset {
            page = 1
            isEnd = false
            items.removeAll()
        }
        isLoading = true
        let p = page
        let result: SubscriptionResourcePageDTO? = try? await CoreClient.shared.perform { core in
            try core.userSubscriptionResources(id: id, page: p)
        }
        isLoading = false
        guard let result else { isEnd = true; return }
        items.append(contentsOf: result.items)
        if result.hasMore { page += 1 } else { isEnd = true }
    }
}

// MARK: - Followed PGC

struct FollowedPgcListView: View {
    @EnvironmentObject private var router: DeepLinkRouter
    @Environment(\.prefersSplitRootSelection) private var prefersSplitRootSelection
    @Environment(\.isInPlayerHostNavigation) private var isInPlayerHostNavigation
    @Environment(\.rootContentNavigation) private var rootNavigation
    @StateObject private var vm = FollowedPgcListViewModel()
    @State private var searchText = ""

    private var displayedItems: [FollowedPgcItemDTO] {
        let keyword = normalizedProfileSearchQuery(searchText)
        guard !keyword.isEmpty else { return vm.items }
        return vm.items.filter {
            profileFields([$0.title, $0.newEpIndex, $0.newEpTitle, $0.progress], match: keyword)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            ProfileInlineSearchBar(placeholder: "搜索我的追番", text: $searchText)
            Group {
                if vm.items.isEmpty && vm.isLoading {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if displayedItems.isEmpty {
                    emptyState(
                        title: emptyTitle,
                        symbol: "play.tv",
                        message: vm.errorText
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ProfilePagedCardListSurface(
                        items: displayedItems,
                        isLoading: vm.isLoading,
                        isEnd: vm.isEnd,
                        estimatedHeight: 132,
                        onReachEnd: {
                            guard normalizedProfileSearchQuery(searchText).isEmpty else { return }
                            Task { await vm.loadMore() }
                        },
                        onRefresh: {
                            Task { await vm.reload() }
                        },
                        onPrefetch: { items, _ in
                            CoverImagePrefetcher.shared.prefetch(
                                items.map(\.cover),
                                targetPointSize: CGSize(width: 84, height: 112),
                                quality: 76
                            )
                        }
                    ) { item in
                        Button {
                            pushPgc(
                                router,
                                rootNavigation: rootNavigation,
                                isInPlayerHostNavigation: isInPlayerHostNavigation,
                                seasonID: item.seasonID,
                                prefersSplitRootSelection: prefersSplitRootSelection
                            )
                        } label: {
                            FollowedPgcRow(item: item)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .background(IbiliTheme.background)
        .navigationTitle("我的追番")
        .navigationBarTitleDisplayMode(.inline)
        .task { await vm.loadInitial() }
    }

    private var emptyTitle: String {
        if vm.errorText != nil { return "追番加载失败" }
        return normalizedProfileSearchQuery(searchText).isEmpty ? "暂无追番" : "没有搜索结果"
    }
}

private struct FollowedPgcRow: View {
    let item: FollowedPgcItemDTO

    private var episodeLine: String {
        guard !item.newEpIndex.isEmpty else { return "" }
        if item.isFinish == 0 && !item.renewalTime.isEmpty {
            return "\(item.newEpIndex)，\(item.renewalTime)"
        }
        return item.newEpIndex
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            ZStack(alignment: .topTrailing) {
                RemoteImage(
                    url: item.cover,
                    contentMode: .fill,
                    targetPointSize: CGSize(width: 210, height: 280),
                    quality: 76
                )
                .frame(width: 84, height: 112)
                .clipped()
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

                if !item.badge.isEmpty {
                    Text(item.badge)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(IbiliTheme.accent, in: Capsule())
                        .padding(5)
                }
            }

            VStack(alignment: .leading, spacing: 7) {
                Text(item.title)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(IbiliTheme.textPrimary)
                    .lineLimit(2)

                if !episodeLine.isEmpty {
                    Text(episodeLine)
                        .font(.caption)
                        .foregroundStyle(IbiliTheme.textSecondary)
                        .lineLimit(1)
                }

                if !item.progress.isEmpty {
                    Text(item.progress)
                        .font(.caption)
                        .foregroundStyle(IbiliTheme.textSecondary)
                        .lineLimit(1)
                }

                if !item.newEpTitle.isEmpty {
                    Text(item.newEpTitle)
                        .font(.caption2)
                        .foregroundStyle(IbiliTheme.textSecondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(IbiliTheme.textSecondary)
                .padding(.top, 4)
        }
        .padding(10)
        .background(IbiliTheme.surface)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

@MainActor
final class FollowedPgcListViewModel: ObservableObject {
    @Published var items: [FollowedPgcItemDTO] = []
    @Published var isLoading = false
    @Published var isEnd = false
    @Published var errorText: String?
    private var page: Int64 = 1

    func loadInitial() async {
        guard items.isEmpty else { return }
        await fetch(reset: true)
    }

    func reload() async {
        await fetch(reset: true)
    }

    func loadMore() async {
        guard !isLoading, !isEnd else { return }
        await fetch(reset: false)
    }

    private func fetch(reset: Bool) async {
        guard !isLoading else { return }
        if reset {
            page = 1
            isEnd = false
            errorText = nil
            items.removeAll()
        }
        isLoading = true
        let p = page
        do {
            let result = try await CoreClient.shared.perform(priority: .userInitiated) { core in
                try core.userFollowedPgc(kind: 1, page: p)
            }
            isLoading = false
            items.append(contentsOf: result.items)
            if result.hasMore { page += 1 } else { isEnd = true }
        } catch {
            isLoading = false
            errorText = error.localizedDescription
            isEnd = true
        }
    }
}

// MARK: - Relation (关注 / 粉丝)

struct RelationListView: View {
    enum Scope { case followings, followers }
    let vmid: Int64
    let scope: Scope
    let title: String
    @StateObject private var vm = RelationListViewModel()
    @EnvironmentObject private var router: DeepLinkRouter
    @Environment(\.isInPlayerHostNavigation) private var isInPlayerHostNavigation
    @Environment(\.prefersSplitRootSelection) private var prefersSplitRootSelection
    @Environment(\.rootContentNavigation) private var rootNavigation

    var body: some View {
        Group {
            if vm.items.isEmpty && vm.isLoading {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if vm.items.isEmpty {
                emptyState(title: scope == .followings ? "暂未关注任何人" : "暂无粉丝",
                           symbol: "person.2",
                           message: "若对方设置了隐私保护，列表也会显示为空")
            } else {
                List {
                    ForEach(vm.items) { user in
                        Button {
                            if isInPlayerHostNavigation {
                                router.openUserSpace(mid: user.mid)
                            } else if prefersSplitRootSelection {
                                router.selectUserSpace(mid: user.mid)
                            } else {
                                rootNavigation.openUserSpace(mid: user.mid)
                            }
                        } label: {
                            RelationRow(user: user)
                        }
                        .buttonStyle(.plain)
                        .listRowBackground(IbiliTheme.surface)
                    }
                    if !vm.isEnd {
                        HStack { Spacer(); ProgressView(); Spacer() }
                            .listRowBackground(Color.clear)
                            .onAppear { Task { await vm.loadMore(vmid: vmid, scope: scope) } }
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
            }
        }
        .background(IbiliTheme.background)
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .task { await vm.loadInitial(vmid: vmid, scope: scope) }
    }
}

private struct RelationRow: View {
    let user: RelationUserDTO

    var body: some View {
        HStack(spacing: 12) {
            RemoteImage(url: user.face,
                        contentMode: .fill,
                        targetPointSize: CGSize(width: 80, height: 80),
                        quality: 75)
                .frame(width: 44, height: 44)
                .clipShape(Circle())
                .overlay(Circle().stroke(.white.opacity(0.2), lineWidth: 0.5))
            VStack(alignment: .leading, spacing: 2) {
                Text(user.name).font(.callout.weight(.medium))
                if !user.sign.isEmpty {
                    Text(user.sign)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 4)
    }
}

@MainActor
final class RelationListViewModel: ObservableObject {
    @Published var items: [RelationUserDTO] = []
    @Published var isLoading = false
    @Published var isEnd = false
    private var page: Int64 = 1

    func loadInitial(vmid: Int64, scope: RelationListView.Scope) async {
        guard items.isEmpty else { return }
        page = 1
        await fetch(vmid: vmid, scope: scope)
    }

    func loadMore(vmid: Int64, scope: RelationListView.Scope) async {
        guard !isLoading, !isEnd else { return }
        await fetch(vmid: vmid, scope: scope)
    }

    private func fetch(vmid: Int64, scope: RelationListView.Scope) async {
        isLoading = true
        let p = page
        let result: RelationPageDTO? = try? await CoreClient.shared.perform { core in
            switch scope {
            case .followings: return try core.userFollowings(vmid: vmid, page: p)
            case .followers: return try core.userFollowers(vmid: vmid, page: p)
            }
        }
        isLoading = false
        guard let result else { isEnd = true; return }
        items.append(contentsOf: result.items)
        if result.items.isEmpty || Int64(items.count) >= result.total {
            isEnd = true
        } else {
            page += 1
        }
    }
}
