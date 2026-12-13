import Foundation

/// Owns the network state for the video detail page: full view info,
/// related list, and (separately) the comment list. Comments are
/// owned by their own VM (`CommentListViewModel`) so the detail VM
/// can stay tab-agnostic and not pay decode cost when the user never
/// opens that tab.
@MainActor
final class VideoDetailViewModel: ObservableObject {
    @Published private(set) var view: VideoViewDTO?
    @Published private(set) var related: [RelatedVideoItemDTO] = []
    @Published private(set) var isLoading = false
    @Published private(set) var isLoadingMoreRelated = false
    @Published private(set) var relatedIsEnd = false
    @Published private(set) var errorText: String?
    @Published private(set) var relatedError: String?
    @Published private(set) var loadingRelated = false
    private var relatedLoaded = false
    private var offline = false
    private let repository: VideoDetailRepository
    private let loadRelated: (Int64, String) async throws -> [RelatedVideoItemDTO]

    init(repository: VideoDetailRepository? = nil, loadRelated: @escaping (Int64, String) async throws -> [RelatedVideoItemDTO] = { aid, bvid in
        try await CoreClient.shared.perform(priority: .utility) {
            try $0.videoRelated(aid: aid, bvid: bvid)
        }
    }) {
        self.repository = repository ?? .shared
        self.loadRelated = loadRelated
    }

    func prepareOffline(_ item: FeedItemDTO) {
        detailGeneration &+= 1
        offline = true
        aid = item.aid
        bvid = item.bvid
        view = nil
        isLoading = false
        errorText = nil
        resetRelated()
    }

    func showSnapshot(_ detail: VideoViewDTO?) {
        guard offline, let detail, detail.aid == aid,
              bvid.isEmpty || detail.bvid == bvid else { return }
        view = detail
    }

    private func resetRelated() {
        _ = relatedStore.reset()
        related = []
        relatedIsEnd = false
        relatedLoaded = false
        loadingRelated = false
        isLoadingMoreRelated = false
        relatedError = nil
        feedFreshIdx = 1
    }

    func loadRelatedIfNeeded() async {
        guard !relatedLoaded, !loadingRelated, aid > 0 || !bvid.isEmpty else { return }
        let generation = relatedStore.generation
        let target = aid, bv = bvid
        loadingRelated = true
        relatedError = nil
        defer { if relatedStore.accepts(generation: generation) { loadingRelated = false } }
        do {
            let page = try await loadRelated(target, bv)
            guard relatedStore.accepts(generation: generation), !Task.isCancelled else { return }
            _ = relatedStore.replace(with: page.filter { $0.aid > 0 && $0.aid != target }, generation: generation)
            related = relatedStore.items
            relatedLoaded = true
        } catch {
            guard relatedStore.accepts(generation: generation), !Task.isCancelled else { return }
            relatedError = error.localizedDescription
        }
    }

    private(set) var aid: Int64 = 0
    private(set) var bvid: String = ""
    private var feedFreshIdx: Int64 = 1
    private var detailGeneration: UInt64 = 0
    private let relatedStore = StablePagedStore<FeedStableIdentity, RelatedVideoItemDTO> {
        let id = FeedStableIdentity($0)
        return id.isValid ? id : nil
    }

    /// Best-effort initial fill from the home/search list — lets us
    /// render title/cover before the network round-trip lands.
    func seed(from item: FeedItemDTO) {
        aid = item.aid
        bvid = item.bvid
    }

    func bootstrap(aid: Int64, bvid: String) async {
        await loadDetail(aid: aid, bvid: bvid, force: false)
    }

    func refresh(aid: Int64, bvid: String) async {
        await loadDetail(aid: aid, bvid: bvid, force: true)
    }

    func refreshStat() async {
        guard !offline, aid > 0 || !bvid.isEmpty else { return }
        let generation = detailGeneration
        if let updated = try? await repository.detail(aid: aid, bvid: bvid, force: true) {
            guard !Task.isCancelled, generation == detailGeneration else { return }
            self.aid = updated.aid
            self.bvid = updated.bvid.isEmpty ? bvid : updated.bvid
            self.view = updated
        }
    }

    func matchesLoadedDetail(aid: Int64, bvid: String) -> Bool {
        guard !offline, view != nil, self.aid == aid else { return false }
        return self.bvid.isEmpty || bvid.isEmpty || self.bvid == bvid
    }

    /// `archive/related` is one-shot (~30 items, no native pagination).
    /// Once the user reaches the end of that list we fall back to the
    /// home feed (`feed.home`) and keep appending fresh items so the
    /// related rail behaves like an infinite list.
    func loadMoreRelated() async {
        guard relatedLoaded, !isLoadingMoreRelated, !relatedIsEnd else { return }
        isLoadingMoreRelated = true
        var reachedEnd = false
        var nextIdx = feedFreshIdx
        let generation = relatedStore.generation
        defer { if relatedStore.accepts(generation: generation) { isLoadingMoreRelated = false } }
        var appendedAny = false

        // Home feed pages can contain duplicates of the current detail or
        // previously appended rows. Keep walking a few pages so pagination
        // never appears to stall just because one page was all duplicates.
        for _ in 0..<3 {
            let idx = nextIdx
            let page = try? await CoreClient.shared.perform(priority: .utility) { core in
                (try core.feedHome(idx: idx, ps: 12, source: "web"))
            }
            guard relatedStore.accepts(generation: generation), !Task.isCancelled else { return }
            guard let page else {
                reachedEnd = true
                break
            }
            nextIdx += 1
            if page.items.isEmpty {
                reachedEnd = true
                break
            }
            let incoming = page.items.compactMap(feedItemToFreshRelated(_:))
            let fresh = relatedStore.append(incoming, generation: generation)
            if !fresh.isEmpty {
                appendedAny = true
                break
            }
        }

        guard relatedStore.accepts(generation: generation) else { return }
        feedFreshIdx = nextIdx
        related = relatedStore.items
        if !appendedAny {
            relatedIsEnd = reachedEnd
        }
    }

    private func loadDetail(aid: Int64, bvid: String, force: Bool) async {
        guard offline || force || self.view == nil || self.aid != aid || self.bvid != bvid else { return }
        if offline { view = nil; resetRelated() }
        offline = false
        detailGeneration &+= 1
        let generation = detailGeneration
        let hadVisibleContent = view != nil || !related.isEmpty
        self.aid = aid
        self.bvid = bvid
        isLoading = true
        errorText = nil
        do {
            let v = try await repository.overview(aid: aid, bvid: bvid, force: force)
            guard generation == detailGeneration else { return }
            let resolvedBvid = v.bvid.isEmpty ? bvid : v.bvid
            self.aid = v.aid
            self.bvid = resolvedBvid
            self.view = v
            resetRelated()
            self.isLoading = false
            AppLog.info("video", force ? "视频详情首屏刷新成功" : "视频详情首屏加载成功", metadata: [
                "aid": String(v.aid),
                "bvid": resolvedBvid,
                "tags": String(v.tags.count),
                "pages": String(v.pages.count),
            ])

            async let relatedLoad: Void = loadRelatedIfNeeded()
            if let enriched = try? await repository.includingTags(v),
               generation == detailGeneration, self.view == v, enriched.tags != v.tags {
                self.view = enriched
            }
            await relatedLoad
        } catch {
            guard generation == detailGeneration else { return }
            self.errorText = (error as NSError).localizedDescription
            if !hadVisibleContent {
                self.related = []
            }
            self.isLoading = false
            AppLog.error("video", force ? "视频详情刷新失败" : "视频详情加载失败", error: error, metadata: [
                "aid": String(aid),
                "bvid": bvid,
            ])
        }
    }

    private func feedItemToFreshRelated(_ item: FeedItemDTO) -> RelatedVideoItemDTO? {
        guard item.aid > 0, item.aid != aid else { return nil }
        return RelatedVideoItemDTO(
            aid: item.aid,
            bvid: item.bvid,
            cid: item.cid,
            title: item.title,
            cover: item.cover,
            author: item.author,
            face: "",
            mid: item.ownerMID,
            durationSec: item.durationSec,
            play: item.play,
            danmaku: item.danmaku,
            pubdate: 0
        )
    }
}
