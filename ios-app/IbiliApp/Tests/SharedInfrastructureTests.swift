import SwiftUI
import XCTest
@testable import Ibili

final class SharedInfrastructureTests: XCTestCase {
    @MainActor
    func testReselectOnlyScrollsTheActiveTabAndNeverRewritesSelection() async {
        enum Tab { case home, dynamic }
        var current = Tab.home
        var writes = 0
        let selection = Binding(get: { current }, set: {
            current = $0
            writes += 1
        })
        let signals = TabReselectSignals()
        let tabBar = selection.onReselect {
            switch current {
            case .home: signals.triggerHome()
            case .dynamic: signals.triggerDynamic()
            }
        }

        tabBar.wrappedValue = .dynamic
        XCTAssertEqual(current, .dynamic)
        XCTAssertEqual(signals.dynamic, 0)
        tabBar.wrappedValue = .dynamic
        tabBar.wrappedValue = .dynamic
        XCTAssertEqual(signals.dynamic, 2)
        XCTAssertEqual(signals.home, 0)
        XCTAssertEqual(writes, 1)

        // Programmatic restoration uses the original binding.
        selection.wrappedValue = .home
        selection.wrappedValue = .home
        XCTAssertEqual(signals.home, 0)
        tabBar.wrappedValue = .home
        XCTAssertEqual(signals.home, 1)
        XCTAssertEqual(signals.dynamic, 2)
    }

    func testDanmakuMergeKeepsFirstOccurrenceAndSeparatesTimestampsAndFields() {
        func item(_ time: Float, _ text: String, hash: String = "u", echo: Bool = false) -> DanmakuItemDTO {
            DanmakuItemDTO(timeSec: time, mode: 1, color: 0, fontSize: 25,
                           text: text, midHash: hash, isSelf: echo)
        }
        var original = DanmakuTimeline.ordered([item(2, "c"), item(1, "b|c", echo: true)])
        XCTAssertEqual(DanmakuTimeline.insertEcho(item(1, "mine"), into: &original), 1)
        let merged = DanmakuTimeline.merge(original, with: [
            item(0, "first"), item(1, "b|c"), item(1, "c", hash: "u|b"),
            item(1, "mine"), item(2, "c"), item(2, "mine"),
        ])
        XCTAssertEqual(merged.map(\.text), ["first", "b|c", "mine", "c", "c", "mine"])
        XCTAssertTrue(merged[1].isSelf)
        XCTAssertEqual(merged.map(\.timeSec), [0, 1, 1, 1, 2, 2])
    }

    private struct Row: Identifiable, Hashable { let id: Int; var text: String }

    func testCollectionEvaluatesIdentityOncePerInputAndKeepsFirstDuplicate() {
        final class Counter { var reads = 0 }
        struct MeasuredRow: Identifiable, Hashable {
            let value: String
            let counter: Counter
            var id: String { counter.reads += 1; return String(value.prefix(1)) }
            static func == (lhs: Self, rhs: Self) -> Bool { lhs.value == rhs.value }
            func hash(into hasher: inout Hasher) { hasher.combine(value) }
        }
        let counter = Counter()
        let rows = ["a1", "b1", "a2"].map { MeasuredRow(value: $0, counter: counter) }
        var state = CollectionItemState<MeasuredRow>()
        XCTAssertTrue(state.update(rows).structure)
        XCTAssertEqual(counter.reads, rows.count)
        XCTAssertEqual(state.itemByID["a"]?.value, "a1")
    }

    func testCollectionVersionSkipsProducerAndReportsOnlyChangedRows() {
        var state = CollectionItemState<Row>()
        let rows = [Row(id: 1, text: "a"), Row(id: 2, text: "b")]
        XCTAssertTrue(state.update(rows, version: 1).structure)
        func forbidden() -> [Row] { XCTFail("unchanged revision evaluated all rows"); return [] }
        XCTAssertTrue(state.update(forbidden(), version: 1).changed.isEmpty)
        XCTAssertTrue(state.update(rows).changed.isEmpty)
        var changed = rows
        changed[1].text = "new"
        let delta = state.update(changed)
        XCTAssertFalse(delta.structure)
        XCTAssertEqual(delta.changed, [2])
        XCTAssertTrue(state.update([changed[1], changed[0]]).structure)
        XCTAssertFalse(state.update([changed[1], changed[0], changed[0]]).structure)
        XCTAssertEqual(state.orderedIDs, [2, 1])
    }

    func testCollectionOuterEdgesFollowDeduplicatedOrderAcrossPagingAndRemoval() {
        var state = CollectionItemState<Row>()
        let rows = (1...4).map { Row(id: $0, text: "row-\($0)") }
        _ = state.update(Array(rows.prefix(2)), reconfigureEdges: true)
        let duplicate = state.update([rows[0], rows[1], rows[0]], reconfigureEdges: true)
        XCTAssertFalse(duplicate.structure)
        XCTAssertTrue(duplicate.changed.isEmpty)
        XCTAssertEqual(state.orderedIDs, [1, 2])

        let appended = state.update([rows[0], rows[1], rows[2], rows[1]], reconfigureEdges: true)
        XCTAssertEqual(state.orderedIDs, [1, 2, 3])
        XCTAssertTrue(Set([2, 3]).isSubset(of: Set(appended.changed)), "old last row must lose bottom corners")
        let prepended = state.update([rows[3], rows[0], rows[1], rows[2]], reconfigureEdges: true)
        XCTAssertTrue(Set([1, 4]).isSubset(of: Set(prepended.changed)), "old first row must lose top corners")
        let trimmed = state.update(Array(rows.prefix(2)), reconfigureEdges: true)
        XCTAssertEqual(Set(trimmed.changed), [1, 2])
        let single = state.update([rows[1]], reconfigureEdges: true)
        XCTAssertEqual(state.orderedIDs, [2])
        XCTAssertEqual(single.changed, [2], "the surviving row must gain all four corners")
        let empty = state.update([], reconfigureEdges: true)
        XCTAssertTrue(state.orderedIDs.isEmpty)
        XCTAssertTrue(empty.changed.isEmpty)
    }

    func testCollectionEdgeStyleKeepsUnchangedVersionFastPath() {
        var state = CollectionItemState<Row>()
        _ = state.update([Row(id: 1, text: "a")], version: 1, reconfigureEdges: true)
        func forbidden() -> [Row] { XCTFail("unchanged revision evaluated rows"); return [] }
        let delta = state.update(forbidden(), version: 1, reconfigureEdges: true)
        XCTAssertFalse(delta.structure)
        XCTAssertTrue(delta.changed.isEmpty)
    }

    func testCoalescedCollectionUpdatesKeepPreviousEdgeInvalidations() {
        var state = CollectionItemState<Row>()
        let rows = (1...5).map { Row(id: $0, text: "row-\($0)") }
        _ = state.update(Array(rows.prefix(2)), reconfigureEdges: true)
        _ = state.update(Array(rows.prefix(3)), reconfigureEdges: true)
        _ = state.update(Array(rows.prefix(4)), reconfigureEdges: true)
        let latest = state.update(rows, reconfigureEdges: true)
        // If intermediate pending snapshots are replaced, former edge rows
        // still need to lose their corners in the final committed snapshot.
        XCTAssertTrue(Set([2, 3, 4]).isSubset(of: Set(latest.changed)))
    }

    func testPlayerArtworkSharesConcurrentWorkAndRetriesFailures() async {
        actor Remote {
            var count = 0
            func fetch() async -> Data? {
                count += 1
                if count == 1 { return nil }
                try? await Task.sleep(nanoseconds: 30_000_000)
                return Data([42])
            }
        }
        let remote = Remote()
        let store = PlayerArtworkStore { _ in await remote.fetch() }
        let url = "https://example.org/same.png"
        let failed = await store.load(from: url)
        XCTAssertNil(failed)
        await withTaskGroup(of: Data?.self) { group in
            for _ in 0..<8 { group.addTask { await store.load(from: url) } }
            for await data in group { XCTAssertEqual(data, Data([42])) }
        }
        let cached = await store.load(from: url)
        XCTAssertEqual(cached, Data([42]))
        let calls = await remote.count
        XCTAssertEqual(calls, 2)
    }

    func testLocalArtworkCanBeReplacedWithoutStaleRemoteCache() async throws {
        let store = PlayerArtworkStore { _ in XCTFail("remote request for offline image"); return nil }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        for value: UInt8 in [41, 42] {
            try Data([value]).write(to: url)
            let local = await store.load(from: url.absoluteString)
            XCTAssertEqual(local, Data([value]))
        }
    }

    func testImageCacheReadsExistingLowercaseSHA256Path() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("e8", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let key = "e8cda350a8fe2c2eec7053c629dbf6362315e293ea5b2ddf72d7e6185ad850d8"
        let bytes = Data([42, 128])
        try bytes.write(to: directory.appendingPathComponent(key))
        let url = try XCTUnwrap(URL(string: "https://example.org/cover.jpg"))
        XCTAssertEqual(ImageDiskCache(directory: root).read(url), bytes)
    }

    func testImageDiskIndexAccountsOverwriteClearAndRestartWithoutRescanning() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = ImageDiskCache(directory: root)
        let first = URL(string: "https://example.invalid/1")!
        let second = URL(string: "https://example.invalid/2")!
        cache.write(first, data: Data(repeating: 1, count: 20))
        cache.write(second, data: Data(repeating: 2, count: 30))
        XCTAssertEqual(cache.currentBytes(), 50)
        cache.write(first, data: Data(repeating: 3, count: 5))
        XCTAssertEqual(cache.currentBytes(), 35)
        XCTAssertEqual(cache.indexScanCount, 1)
        XCTAssertEqual(cache.read(first), Data(repeating: 3, count: 5))
        XCTAssertEqual(ImageDiskCache(directory: root).currentBytes(), 35)
        cache.clearAll()
        XCTAssertEqual(cache.currentBytes(), 0)
        cache.write(first, data: Data([7]))
        XCTAssertEqual(cache.currentBytes(), 1)
        XCTAssertEqual(cache.indexScanCount, 1)
    }

    func testLiveParserKeepsLatestBatchAndRejectsInvalidPacketSizes() throws {
        var parser = LiveDanmakuParser(roomID: 1, selfMID: 8)
        let json = (1...1001).map { #"{"cmd":"DANMU_MSG","info":[[],"message-\#($0)",[8,"user"]]}"# }.joined(separator: "\0")
        let batch = parser.decode(Data(json.utf8), json: true)
        XCTAssertEqual(batch.events.count, 1000)
        XCTAssertEqual(batch.events.first?.message.text, "message-2")
        XCTAssertEqual(batch.events.last?.message.text, "message-1001")
        XCTAssertTrue(batch.events.allSatisfy { $0.item.isSelf && $0.message.isSelf })
        XCTAssertTrue(parser.decode(Data(repeating: 0, count: 16)).events.isEmpty)
    }

    func testLiveRingEvictionDedupAndOverlappingHistoryOrder() {
        func message(_ id: String) -> LiveDanmakuMessageDTO {
            LiveDanmakuMessageDTO(id: id, uid: 1, name: "", text: id, isSelf: false)
        }
        var ring = LiveMessageBuffer(capacity: 3)
        ring.append(["a", "b", "c", "d"].map(message))
        XCTAssertEqual(ring.messages.map(\.id), ["b", "c", "d"])
        XCTAssertFalse(ring.append([message("c")]))
        XCTAssertTrue(ring.append([message("a")]))
        XCTAssertEqual(ring.messages.map(\.id), ["c", "d", "a"])
        var overlap = LiveMessageBuffer(capacity: 10)
        overlap.append(["b", "d"].map(message))
        overlap.prependHistory(["a", "b", "c"].map(message))
        XCTAssertEqual(overlap.messages.map(\.id), ["a", "b", "c", "d"])
    }

    func testOfflineIndexPreservesAllHistoricalDirectoriesAndUsesNewestMetadata() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        for (title, date) in [("old", "2026-01-01T00:00:00Z"), ("new", "2026-02-01T00:00:00Z")] {
            let directory = root.appendingPathComponent(title + "-same-id")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let json = #"{"id":"same-id","sourceType":"ugc","aid":1,"bvid":"BV1fk4y1E7r3","cid":10,"epID":0,"seasonID":0,"title":"\#(title)","author":"","cover":"","durationSec":10,"qn":80,"qnLabel":"","audioQn":0,"audioQnLabel":"","videoFileName":"video.mp4","danmakuFileName":"danmaku.json","createdAt":"\#(date)","updatedAt":"\#(date)","status":"completed","progress":1,"danmakuStatus":"completed"}"#
            try Data(json.utf8).write(to: directory.appendingPathComponent("metadata.json"))
            try Data([1]).write(to: directory.appendingPathComponent("video.mp4"))
        }
        let records = try OfflineLibraryIndex.scan(root)
        let record = try XCTUnwrap(records["same-id"])
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(record.metadata.title, "new")
        XCTAssertEqual(record.allDirectories.count, 2)
        XCTAssertNotNil(record.videoURL)
        let item = FeedItemDTO(aid: 1, bvid: "BV1fk4y1E7r3", cid: 10, title: "", cover: "",
                               author: "", durationSec: 0, play: 0, danmaku: 0)
        XCTAssertTrue(record.metadata.matches(item))
        var candidate = record
        candidate.metadata.cid = 11
        XCTAssertFalse(candidate.metadata.matches(item))
        candidate.metadata.cid = 10
        candidate.metadata.bvid = "BV1fk4y1E7r4"
        XCTAssertFalse(candidate.metadata.matches(item))
        candidate.metadata = record.metadata
        candidate.metadata.sourceType = "pgc"
        XCTAssertFalse(candidate.metadata.matches(item))
        candidate.metadata = record.metadata
        XCTAssertFalse(candidate.validFiles(), "Missing playback index")
        let json = #"{"url":"https://example.com/video","format":"mp4","stream_type":"mp4","quality":80,"duration_ms":10000}"#
        let play = try JSONDecoder().decode(PlayUrlDTO.self, from: Data(json.utf8))
        candidate.index = OfflineMediaIndex(schemaVersion: 1, storageMode: "bilibili_single",
            sourceType: "ugc", aid: 1, bvid: item.bvid, cid: item.cid, epID: 0, seasonID: 0,
            title: "", author: "", generatedAt: Date(), play: play, videoFileName: "video.mp4",
            audioFileName: nil, danmakuFileName: "danmaku.json")
        XCTAssertTrue(candidate.validFiles(), "Legacy entries have no expected byte count")
        candidate.metadata.videoBytes = 2
        XCTAssertFalse(candidate.validFiles(), "Truncated file")
        let videoURL = try XCTUnwrap(record.videoURL)
        try Data([1, 2]).write(to: videoURL)
        XCTAssertTrue(candidate.validFiles())
        try FileManager.default.removeItem(at: videoURL)
        XCTAssertFalse(candidate.validFiles())
        for directory in record.allDirectories { try FileManager.default.removeItem(at: directory) }
        XCTAssertTrue(try OfflineLibraryIndex.scan(root).isEmpty)
    }
}

@MainActor
final class VideoDetailRepositoryTests: XCTestCase {
    private func view(_ title: String, aid: Int64 = 1) throws -> VideoViewDTO {
        let json = #"{"aid":\#(aid),"bvid":"BV1fk4y1E7r3","cid":10,"title":"\#(title)","cover":"","desc":"","desc_v2":[],"duration_sec":10,"pubdate":0,"ctime":0,"videos":1,"stat":{"view":0,"danmaku":0,"reply":0,"favorite":0,"coin":0,"share":0,"like":0},"owner":{"mid":1,"name":"","face":""},"pages":[],"tags":[],"honor":[],"redirect_url":""}"#
        return try JSONDecoder().decode(VideoViewDTO.self, from: Data(json.utf8))
    }
    func testOfflineIntroDoesNotRequestRelatedUntilSelectedAndRetryIsExplicit() async throws {
        var calls = 0
        let model = VideoDetailViewModel { aid, _ in
            XCTAssertEqual(aid, 1)
            calls += 1
            if calls == 1 { throw URLError(.notConnectedToInternet) }
            return []
        }
        let item = FeedItemDTO(aid: 1, bvid: "BV1fk4y1E7r3", cid: 10, title: "", cover: "",
                               author: "", durationSec: 0, play: 0, danmaku: 0)
        model.prepareOffline(item)
        model.showSnapshot(try view("cached"))
        XCTAssertEqual(model.view?.title, "cached")
        await model.loadMoreRelated()
        XCTAssertEqual(calls, 0)
        await model.loadRelatedIfNeeded()
        XCTAssertNotNil(model.relatedError)
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(model.view?.title, "cached")
        await model.loadRelatedIfNeeded()
        XCTAssertNil(model.relatedError)
        await model.loadRelatedIfNeeded()
        XCTAssertEqual(calls, 2)
        model.prepareOffline(item)
        XCTAssertNil(model.view)
        XCTAssertEqual(calls, 2)
    }

    func testOfflineDetailRoundTripResolvesOnlyMatchingVideoAndPage() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertNil(OfflineDetailSnapshot.read(root))
        let snapshot = OfflineDetailSnapshot(video: try view("saved"), season: nil, cover: "cover", face: "face")
        try JSONEncoder().encode(snapshot).write(to: root.appendingPathComponent("detail.json"))
        let saved = try XCTUnwrap(OfflineDetailSnapshot.read(root))
        let video = try XCTUnwrap(saved.video)
        XCTAssertEqual(saved.images(in: root)["face"]?.lastPathComponent, "avatar.image")
        let link = try XCTUnwrap(VideoLinkRequest.feedItem(from: URL(string: "ibili://bv/BV1fk4y1E7r3?t=4")!))
        let resolved = try VideoLinkRequest.resolve(link, using: video)
        XCTAssertEqual(resolved.title, "saved")
        XCTAssertEqual(resolved.cid, 10)
        XCTAssertEqual(resolved.resumePositionMs, 4000)
        XCTAssertNil(resolved.offlineEntryID)
        for raw in ["ibili://av/2", "ibili://av/1?p=2", "ibili://av/1?cid=99"] {
            let other = try XCTUnwrap(VideoLinkRequest.feedItem(from: URL(string: raw)!))
            XCTAssertThrowsError(try VideoLinkRequest.resolve(other, using: video))
        }
    }

    private func settle(_ condition: () -> Bool) async {
        for _ in 0..<1000 { if condition() { return }; await Task.yield() }
        XCTFail("expected IO boundary not reached")
    }
    func testFirstScreenAndLinksDoNotWaitForTagsAndOfflineCaptureReusesRequest() async throws {
        let overview = try view("first screen")
        var loads = 0
        var tags: [CheckedContinuation<[String], Never>] = []
        var related = 0
        let repository = VideoDetailRepository(load: { _, _ in
            loads += 1
            return overview
        }, loadTags: { _ in await withCheckedContinuation { tags.append($0) } })
        let link = try await repository.overview(aid: 1, bvid: "")
        XCTAssertEqual(link.cid, 10)
        XCTAssertTrue(tags.isEmpty)
        let model = VideoDetailViewModel(repository: repository) { _, _ in related += 1; return [] }
        let loading = Task { await model.bootstrap(aid: 1, bvid: "") }
        await settle { tags.count == 1 && related == 1 }
        XCTAssertEqual(model.view?.title, "first screen")
        XCTAssertFalse(model.isLoading)
        let capture = Task { try await repository.detail(aid: 1, bvid: "") }
        tags.first?.resume(returning: ["test"])
        await loading.value
        let saved = try await capture.value
        XCTAssertEqual(saved.tags, ["test"])
        XCTAssertEqual(model.view?.tags, ["test"])
        XCTAssertEqual(tags.count, 1)
        XCTAssertEqual(loads, 1)
    }

    func testOfflineCaptureSurvivesOverviewCacheEvictionDuringTags() async throws {
        var pending: CheckedContinuation<[String], Never>?
        let repository = VideoDetailRepository(load: { aid, _ in
            try self.view("v\(aid)", aid: aid)
        }, loadTags: { _ in await withCheckedContinuation { pending = $0 } })
        let capture = Task { try await repository.detail(aid: 1, bvid: "") }
        await settle { pending != nil }
        for aid: Int64 in 2...14 {
            _ = try await repository.overview(aid: aid, bvid: "")
        }
        pending?.resume(returning: ["one"])
        let detail = try await capture.value
        XCTAssertEqual(detail.title, "v1")
        XCTAssertEqual(detail.tags, ["one"])
    }

    func testTagsCannotOverwriteARefreshedVideo() async throws {
        let old = try view("old"), new = try view("new")
        var loads = 0
        var pending: CheckedContinuation<[String], Never>?
        let repository = VideoDetailRepository(load: { _, _ in
            loads += 1
            return loads == 1 ? old : new
        }, loadTags: { _ in await withCheckedContinuation { pending = $0 } })
        let stale = Task { try await repository.detail(aid: 1, bvid: "") }
        await settle { pending != nil }
        _ = try await repository.overview(aid: 1, bvid: "", force: true)
        pending?.resume(returning: ["stale"])
        do { _ = try await stale.value; XCTFail("superseded tag response accepted") } catch is CancellationError {}
        let current = try await repository.overview(aid: 1, bvid: "")
        XCTAssertEqual(current.title, "new")
        XCTAssertTrue(current.tags.isEmpty)
    }

    func testAVLateResultCannotReplaceNewerBVRefreshAndAliasesReuseCache() async throws {
        var pending: [CheckedContinuation<VideoViewDTO, Error>] = []
        let repository = VideoDetailRepository(load: { _, _ in try await withCheckedThrowingContinuation { pending.append($0) } })
        let old = Task { try await repository.detail(aid: 1, bvid: "") }
        await settle { pending.count == 1 }
        let fresh = Task { try await repository.detail(aid: 1, bvid: "BV1fk4y1E7r3", force: true) }
        await settle { pending.count == 2 }
        pending[1].resume(returning: try view("new"))
        _ = try await fresh.value
        pending[0].resume(returning: try view("old"))
        do { _ = try await old.value; XCTFail("late alias accepted") } catch is CancellationError { }
        let cached = try await repository.detail(aid: 1, bvid: "")
        XCTAssertEqual(cached.title, "new")
        XCTAssertEqual(pending.count, 2)
        do { _ = try await repository.detail(aid: 0, bvid: ""); XCTFail("missing ID selected unrelated cached video") }
        catch let error as CoreError { XCTAssertEqual(error.category, "invalid_argument") }
    }

    func testSessionChangeRejectsLateResultAndFailureIsRetryable() async throws {
        var generation = UUID()
        var pending: [CheckedContinuation<VideoViewDTO, Error>] = []
        let repository = VideoDetailRepository(generation: { generation }, load: { _, _ in
            try await withCheckedThrowingContinuation { pending.append($0) }
        })
        let old = Task { try await repository.detail(aid: 1, bvid: "") }
        await settle { pending.count == 1 }
        generation = UUID()
        pending[0].resume(returning: try view("old"))
        do { _ = try await old.value; XCTFail("accepted old credentials") } catch is CancellationError { }
        let failed = Task { try await repository.detail(aid: 1, bvid: "") }
        await settle { pending.count == 2 }
        pending[1].resume(throwing: URLError(.notConnectedToInternet))
        do { _ = try await failed.value; XCTFail("failure swallowed") } catch { }
        let retry = Task { try await repository.detail(aid: 1, bvid: "") }
        await settle { pending.count == 3 }
        pending[2].resume(returning: try view("new"))
        let result = try await retry.value
        XCTAssertEqual(result.title, "new")
    }

    func testRefreshFailureDoesNotResurrectSupersededAliasResult() async throws {
        var pending: [CheckedContinuation<VideoViewDTO, Error>] = []
        let repository = VideoDetailRepository(load: { _, _ in try await withCheckedThrowingContinuation { pending.append($0) } })
        let old = Task { try await repository.detail(aid: 1, bvid: "") }
        await settle { pending.count == 1 }
        let fresh = Task { try await repository.detail(aid: 1, bvid: "BV1fk4y1E7r3", force: true) }
        await settle { pending.count == 2 }
        pending[1].resume(returning: try view("new"))
        _ = try await fresh.value
        let failed = Task { try await repository.detail(aid: 1, bvid: "BV1fk4y1E7r3", force: true) }
        await settle { pending.count == 3 }
        pending[0].resume(returning: try view("old"))
        do { _ = try await old.value; XCTFail("superseded alias resurrected") } catch is CancellationError { }
        pending[2].resume(throwing: URLError(.notConnectedToInternet))
        do { _ = try await failed.value; XCTFail("failure swallowed") } catch { }
        let retry = Task { try await repository.detail(aid: 1, bvid: "") }
        await settle { pending.count == 4 }
        pending[3].resume(returning: try view("retry"))
        let result = try await retry.value
        XCTAssertEqual(result.title, "retry")
    }
}
