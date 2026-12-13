import Foundation
import IbiliCore

/// Errors surfaced from the Rust core.
public struct CoreError: Error, LocalizedError {
    public let category: String
    public let message: String
    public let code: Int64?
    public var errorDescription: String? { "[\(category)] \(message)" }

    public var isLoginExpired: Bool {
        code == -101 || category == "login_expired" || category == "auth_required"
    }
}

extension Notification.Name {
    static let coreLoginExpired = Notification.Name("IbiliCoreLoginExpired")
}

/// Thin Swift wrapper around the C ABI. Single shared instance.
public final class CoreClient: @unchecked Sendable {
    public static let shared = CoreClient()

    private final class Context: @unchecked Sendable {
        private static let configuration: String = {
            let defaults = UserDefaults.standard
            let key = "ibili.appDeviceSeed"
            let seed = defaults.string(forKey: key) ?? UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
            defaults.set(seed, forKey: key)
            return String(decoding: (try? JSONEncoder().encode(["device_seed": seed])) ?? Data(), as: UTF8.self)
        }()
        let handle: OpaquePointer?
        let transport: (@Sendable (String, String) throws -> String)?
        let generation = UUID()
        init(transport: (@Sendable (String, String) throws -> String)? = nil) {
            self.transport = transport
            if transport != nil { handle = nil; return }
            guard let handle = Self.configuration.withCString({ ibili_core_new($0) }) else {
                fatalError("ibili_core_new returned null")
            }
            self.handle = handle
        }
        deinit { if let handle { ibili_core_free(handle) } }
    }

    private var context: Context
    private let lock = NSLock()
    private let mutationLock = NSLock()
    private let owner: CoreClient?
    private static let requestSlots = DispatchSemaphore(value: 4)

    init(transport: (@Sendable (String, String) throws -> String)? = nil) {
        context = Context(transport: transport)
        owner = nil
    }

    private init(context: Context, owner: CoreClient) {
        self.context = context
        self.owner = owner
    }

    private func captureContext() -> Context {
        lock.lock()
        defer { lock.unlock() }
        return context
    }

    var sessionGeneration: UUID { captureContext().generation }

    /// Fix credentials before queueing, not when a worker eventually starts.
    /// Replacing credentials never mutates an old request's cookie jar.
    func perform<T>(priority: TaskPriority = .userInitiated,
                    _ work: @escaping @Sendable (CoreClient) throws -> T) async throws -> T {
        let captured = captureContext()
        let client = CoreClient(context: captured, owner: owner ?? self)
        return try await BlockingWorkQueue.core.run(priority: priority) {
            try client.checkCurrent(captured)
            let value = try work(client)
            try client.checkCurrent(captured)
            return value
        }
    }

    private func checkCurrent(_ captured: Context) throws {
        guard (owner ?? self).captureContext() === captured else { throw CancellationError() }
    }

    // MARK: - Dispatch

    func fetchSponsorAnnotations(_ key: SponsorVideoKey, server: String = SponsorServer.community, priority: TaskPriority) async throws -> SponsorAnnotations {
        struct Request: Encodable { let bvid: String; let cid: Int64; let server: String }
        return try await BlockingWorkQueue.community.run(priority: priority) {
            try self.call("sponsor_block.annotations", args: Request(bvid: key.bvid, cid: key.cid, server: server))
        }
    }

    func fetchSponsorLabels(prefix: String, server: String) async throws -> SponsorLabelBucket {
        try await BlockingWorkQueue.community.run(priority: .utility) {
            try self.call("sponsor_block.labels", args: ["server": server, "prefix": prefix])
        }
    }

    private func call<T: Decodable>(_ method: String, args: Encodable? = nil, decoding: T.Type = T.self) throws -> T {
        let startedAt = CFAbsoluteTimeGetCurrent()
        let raw: String
        let captured = captureContext()
        do {
            raw = try callRaw(method, args: args, context: captured)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            AppLog.error("core", "Core 调用失败", error: error, metadata: [
                "method": method,
                "stage": "callRaw",
                "ms": elapsedMilliseconds(since: startedAt),
            ])
            throw error
        }

        guard let data = raw.data(using: .utf8) else {
            let error = CoreError(category: "decode", message: "non-utf8", code: nil)
            AppLog.error("core", "Core 返回了非 UTF-8 响应", error: error, metadata: [
                "method": method,
                "ms": elapsedMilliseconds(since: startedAt),
            ])
            throw error
        }

        let env: Envelope<T>
        do {
            env = try JSONDecoder().decode(Envelope<T>.self, from: data)
        } catch {
            AppLog.error("core", "Core 响应解码失败", error: error, metadata: [
                "method": method,
                "stage": "decode",
                "ms": elapsedMilliseconds(since: startedAt),
            ])
            throw error
        }
        try checkCurrent(captured)

        if env.ok, let d = env.data {
            // Promoted from .debug to .info so every API hit is
            // visible in the in-app log viewer without re-enabling
            // verbose mode — makes diagnosing failed requests much
            // easier in the field.
            AppLog.info("core", "API 调用成功", metadata: [
                "method": method,
                "ms": elapsedMilliseconds(since: startedAt),
            ])
            return d
        }

        let resolvedError = env.error.map { CoreError(category: $0.category, message: $0.message, code: $0.code) }
            ?? CoreError(category: "internal", message: "missing data", code: nil)
        AppLog.error("core", "Core 返回错误", error: method.hasPrefix("auth.") ? nil : resolvedError, metadata: [
            "method": method,
            "category": resolvedError.category,
            "code": resolvedError.code.map(String.init) ?? "-",
            "ms": elapsedMilliseconds(since: startedAt),
        ])
        if resolvedError.isLoginExpired, !method.hasPrefix("auth."), resolvedError.category != "auth_required" {
            NotificationCenter.default.post(name: .coreLoginExpired,
                                            object: nil,
                                            userInfo: ["method": method, "generation": captured.generation])
        }
        throw resolvedError
    }

    private func callVoid(_ method: String, args: Encodable? = nil) throws {
        let startedAt = CFAbsoluteTimeGetCurrent()
        do {
            _ = try callRaw(method, args: args)
            AppLog.info("core", "API 调用完成", metadata: [
                "method": method,
                "ms": elapsedMilliseconds(since: startedAt),
            ])
        } catch {
            AppLog.error("core", "Core void 调用失败", error: error, metadata: [
                "method": method,
                "ms": elapsedMilliseconds(since: startedAt),
            ])
            throw error
        }
    }

    private func callRaw(_ method: String, args: Encodable?, context suppliedContext: Context? = nil) throws -> String {
        let captured = suppliedContext ?? captureContext()
        var argsJson = "{}"
        if let a = args {
            let data = try JSONEncoder().encode(AnyEncodable(a))
            argsJson = String(data: data, encoding: .utf8) ?? "{}"
        }
        let localSnapshot = method == "session.snapshot"
        // Optional third-party annotations must not occupy Bilibili request
        // slots or block login/mutation ordering while their service is slow.
        let communityQuery = method.hasPrefix("sponsor_block.")
        let serialized = !localSnapshot && !Self.concurrentSafeMethods.contains(method)
        let mutationLock = (owner ?? self).mutationLock
        if serialized { mutationLock.lock() }
        defer { if serialized { mutationLock.unlock() } }
        if !localSnapshot && !communityQuery { Self.requestSlots.wait() }
        defer { if !localSnapshot && !communityQuery { Self.requestSlots.signal() } }
        try checkCurrent(captured)
        let result = try Self.invoke(captured, method: method, argsJson: argsJson)
        try checkCurrent(captured)
        return result
    }

    private static func invoke(_ context: Context, method: String, argsJson: String) throws -> String {
        if let transport = context.transport { return try transport(method, argsJson) }
        let resultPtr: UnsafeMutablePointer<CChar>? = method.withCString { mPtr in
            argsJson.withCString { aPtr in
                ibili_call(context.handle, mPtr, aPtr)
            }
        }
        guard let ptr = resultPtr else {
            throw CoreError(category: "internal", message: "null response", code: nil)
        }
        defer { ibili_string_free(ptr) }
        let s = String(cString: ptr)
        // Inspect ok flag eagerly so non-decoded errors surface.
        if s.contains("\"ok\":false") {
            // still return raw; decoder will parse error
        }
        return s
    }

    // Only operations that do not replace credentials or submit remote mutations.
    // HttpClient/Jar and the internal session are thread-safe; auth's anonymous
    // cookie sequence and remote mutations retain their own serial boundary.
    private static let concurrentSafeMethods: Set<String> = [
        "sponsor_block.annotations", "sponsor_block.labels",
        "session.check", "feed.home", "feed.popular", "live.feed", "live.room_info",
        "live.playurl", "live.danmaku_info", "live.danmaku_history", "video.playurl",
        "video.offline_playurl", "pgc.playurl", "pgc.offline_playurl", "pgc.season",
        "video.playurl.tv", "danmaku.list", "danmaku.segment", "video.view_cid",
        "video.view_full", "video.interactive_info", "video.related", "reply.main", "reply.detail", "reply.detail_target",
        "interaction.archive_relation", "interaction.fav_folders", "interaction.watchlater_aids",
        "interaction.emote_panel", "search.video", "search.live", "search.pgc", "search.user",
        "search.article", "article.read", "article.opus", "user.card", "user.live", "user.history",
        "user.history_search", "user.fav_resources", "user.subscriptions", "user.subscription_resources",
        "user.followed_pgc", "message.unread", "message.feed", "message.sessions", "message.conversation",
        "user.watchlater_list", "user.followings", "user.followers", "dynamic.feed",
        "dynamic.space_feed", "user.space_arc_search", "packaging.offline_build",
    ]

    // MARK: - High-level methods

    public func sessionSnapshot() -> SessionSnapshotDTO {
        (try? call("session.snapshot", decoding: SessionSnapshotDTO.self)) ?? SessionSnapshotDTO(loggedIn: false, mid: 0, expiresAtSecs: 0)
    }

    public func checkSession() throws -> SessionSnapshotDTO {
        try call("session.check", decoding: SessionSnapshotDTO.self)
    }

    public func restoreSession(_ p: PersistedSessionDTO) {
        do {
            let next = Context(transport: captureContext().transport)
            let data = try JSONEncoder().encode(p)
            _ = try Self.invoke(next, method: "session.restore", argsJson: String(decoding: data, as: UTF8.self))
            lock.lock()
            context = next
            lock.unlock()
        } catch {
            AppLog.error("session", "恢复核心会话失败", error: error)
        }
    }

    public func logout() {
        let next = Context(transport: captureContext().transport)
        lock.lock()
        context = next
        lock.unlock()
    }

    public func tvQrStart() throws -> TvQrStartDTO {
        try call("auth.tv_qr.start", decoding: TvQrStartDTO.self)
    }

    public func tvQrPoll(authCode: String) throws -> TvQrPollDTO {
        try call("auth.tv_qr.poll", args: ["auth_code": authCode], decoding: TvQrPollDTO.self)
    }

    func login(_ action: LoginAction, request: LoginRequestDTO) throws -> LoginResultDTO {
        try call(action.rawValue, args: request, decoding: LoginResultDTO.self)
    }

    public func feedHome(idx: Int64 = 0, ps: Int64 = 20, source: String = "auto", refresh: Bool = false) throws -> FeedPageDTO {
        struct A: Encodable { let idx: Int64; let ps: Int64; let source: String; let refresh: Bool }
        return try call("feed.home", args: A(idx: idx, ps: ps, source: source, refresh: refresh), decoding: FeedPageDTO.self)
    }

    public func feedPopular(pn: Int64 = 1, ps: Int64 = 20) throws -> FeedPageDTO {
        struct A: Encodable { let pn: Int64; let ps: Int64 }
        return try call("feed.popular", args: A(pn: pn, ps: ps), decoding: FeedPageDTO.self)
    }

    public func liveFeed(page: Int64 = 1) throws -> LiveFeedPageDTO {
        struct A: Encodable { let page: Int64 }
        return try call("live.feed", args: A(page: page), decoding: LiveFeedPageDTO.self)
    }

    public func liveRoomInfo(roomID: Int64) throws -> LiveRoomInfoDTO {
        struct A: Encodable { let room_id: Int64 }
        return try call("live.room_info", args: A(room_id: roomID), decoding: LiveRoomInfoDTO.self)
    }

    public func livePlayUrl(roomID: Int64, qn: Int64 = 0, cdn: String = "auto") throws -> LivePlayUrlDTO {
        struct A: Encodable { let room_id: Int64; let qn: Int64; let cdn: String }
        return try call(
            "live.playurl",
            args: A(room_id: roomID, qn: qn, cdn: cdn),
            decoding: LivePlayUrlDTO.self
        )
    }

    public func liveDanmakuInfo(roomID: Int64) throws -> LiveDanmakuInfoDTO {
        struct A: Encodable { let room_id: Int64 }
        return try call("live.danmaku_info", args: A(room_id: roomID), decoding: LiveDanmakuInfoDTO.self)
    }

    public func liveDanmakuHistory(roomID: Int64) throws -> LiveDanmakuHistoryDTO {
        struct A: Encodable { let room_id: Int64 }
        return try call("live.danmaku_history", args: A(room_id: roomID), decoding: LiveDanmakuHistoryDTO.self)
    }

    public func sendLiveDanmaku(
        roomID: Int64,
        msg: String,
        mode: Int32 = 1,
        color: Int32 = 16_777_215,
        fontsize: Int32 = 25
    ) throws {
        struct A: Encodable {
            let room_id: Int64
            let msg: String
            let mode: Int32
            let color: Int32
            let fontsize: Int32
        }
        try callVoid("live.send_danmaku", args: A(
            room_id: roomID,
            msg: msg,
            mode: mode,
            color: color,
            fontsize: fontsize
        ))
    }

    public func playUrl(
        aid: Int64,
        bvid: String = "",
        cid: Int64,
        qn: Int64 = 0,
        audioQn: Int64 = 0,
        cdn: String = "auto",
        codecPreference: String = "auto"
    ) throws -> PlayUrlDTO {
        struct A: Encodable {
            let aid: Int64
            let bvid: String
            let cid: Int64
            let qn: Int64
            let audio_qn: Int64
            let cdn: String
            let codec_preference: String
        }
        return try call(
            "video.playurl",
            args: A(
                aid: aid,
                bvid: bvid,
                cid: cid,
                qn: qn,
                audio_qn: audioQn,
                cdn: cdn,
                codec_preference: codecPreference
            ),
            decoding: PlayUrlDTO.self
        )
    }

    public func offlinePlayUrl(
        aid: Int64,
        bvid: String = "",
        cid: Int64,
        qn: Int64 = 0,
        audioQn: Int64 = 0,
        cdn: String = "auto"
    ) throws -> OfflinePlayUrlDTO {
        struct A: Encodable {
            let aid: Int64
            let bvid: String
            let cid: Int64
            let qn: Int64
            let audio_qn: Int64
            let cdn: String
        }
        return try call(
            "video.offline_playurl",
            args: A(aid: aid, bvid: bvid, cid: cid, qn: qn, audio_qn: audioQn, cdn: cdn),
            decoding: OfflinePlayUrlDTO.self
        )
    }

    public func pgcPlayUrl(
        aid: Int64,
        cid: Int64,
        epID: Int64,
        seasonID: Int64 = 0,
        qn: Int64 = 0,
        audioQn: Int64 = 0,
        cdn: String = "auto",
        codecPreference: String = "auto"
    ) throws -> PlayUrlDTO {
        struct A: Encodable {
            let aid: Int64
            let cid: Int64
            let ep_id: Int64
            let season_id: Int64
            let qn: Int64
            let audio_qn: Int64
            let cdn: String
            let codec_preference: String
        }
        return try call(
            "pgc.playurl",
            args: A(
                aid: aid,
                cid: cid,
                ep_id: epID,
                season_id: seasonID,
                qn: qn,
                audio_qn: audioQn,
                cdn: cdn,
                codec_preference: codecPreference
            ),
            decoding: PlayUrlDTO.self
        )
    }

    public func pgcOfflinePlayUrl(
        aid: Int64,
        cid: Int64,
        epID: Int64,
        seasonID: Int64 = 0,
        qn: Int64 = 0,
        audioQn: Int64 = 0,
        cdn: String = "auto"
    ) throws -> OfflinePlayUrlDTO {
        struct A: Encodable {
            let aid: Int64
            let cid: Int64
            let ep_id: Int64
            let season_id: Int64
            let qn: Int64
            let audio_qn: Int64
            let cdn: String
        }
        return try call(
            "pgc.offline_playurl",
            args: A(aid: aid, cid: cid, ep_id: epID, season_id: seasonID, qn: qn, audio_qn: audioQn, cdn: cdn),
            decoding: OfflinePlayUrlDTO.self
        )
    }

    public func pgcSeason(seasonID: Int64 = 0, epID: Int64 = 0) throws -> PgcSeasonDTO {
        struct A: Encodable {
            let season_id: Int64
            let ep_id: Int64
        }
        return try call(
            "pgc.season",
            args: A(season_id: seasonID, ep_id: epID),
            decoding: PgcSeasonDTO.self
        )
    }

    public func playUrlTV(aid: Int64, cid: Int64, qn: Int64 = 0) throws -> PlayUrlDTO {
        struct A: Encodable { let aid: Int64; let cid: Int64; let qn: Int64 }
        return try call("video.playurl.tv", args: A(aid: aid, cid: cid, qn: qn), decoding: PlayUrlDTO.self)
    }

    public func packagingOfflineBuild(
        diagnosticsDirectory: String,
        outputRootDirectory: String = ""
    ) throws -> PackagingOfflineBuildDTO {
        struct A: Encodable {
            let diagnostics_dir: String
            let output_root_dir: String
        }
        return try call(
            "packaging.offline_build",
            args: A(
                diagnostics_dir: diagnosticsDirectory,
                output_root_dir: outputRootDirectory
            ),
            decoding: PackagingOfflineBuildDTO.self
        )
    }

    public func danmakuList(cid: Int64, durationSec: Int64) throws -> DanmakuTrackDTO {
        struct A: Encodable { let cid: Int64; let duration_sec: Int64 }
        return try call("danmaku.list", args: A(cid: cid, duration_sec: durationSec), decoding: DanmakuTrackDTO.self)
    }

    public func danmakuSegment(cid: Int64, segmentIndex: Int64) throws -> DanmakuTrackDTO {
        struct A: Encodable { let cid: Int64; let segment_index: Int64 }
        return try call("danmaku.segment", args: A(cid: cid, segment_index: segmentIndex), decoding: DanmakuTrackDTO.self)
    }

    public func subtitleTrack(from urlString: String, timeout: TimeInterval = 60) async throws -> SubtitleTrackDTO {
        var resolved = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        if resolved.hasPrefix("//") {
            resolved = "https:" + resolved
        } else if resolved.hasPrefix("http://") {
            resolved = "https://" + resolved.dropFirst("http://".count)
        }
        guard let url = URL(string: resolved), !resolved.isEmpty else {
            return SubtitleTrackDTO(items: [])
        }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        for (key, value) in BiliHTTP.headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        request.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw URLError(.badServerResponse)
        }
        let decoded = try JSONDecoder().decode(SubtitleResponseDTO.self, from: data)
        let items = decoded.body.compactMap { cue -> SubtitleCueDTO? in
            let text = cue.content.trimmingCharacters(in: .whitespacesAndNewlines)
            guard cue.to > cue.from, !text.isEmpty else { return nil }
            return SubtitleCueDTO(fromSec: cue.from, toSec: cue.to, content: text)
        }
        return SubtitleTrackDTO(items: items)
    }

    /// Resolve the canonical playback `cid` from whichever UGC identity the
    /// entry point provides. Search usually has a bvid; notifications may
    /// carry only an aid.
    public func videoViewCid(aid: Int64 = 0, bvid: String = "") throws -> Int64 {
        struct A: Encodable { let aid: Int64; let bvid: String }
        struct R: Decodable { let cid: Int64 }
        return try call("video.view_cid", args: A(aid: aid, bvid: bvid), decoding: R.self).cid
    }

    /// Keyword search for videos. `page` is 1-based; `order`, `duration` and
    /// `tids` mirror upstream PiliPlus search parameters.
    public func searchVideo(
        keyword: String,
        page: Int64 = 1,
        order: String? = nil,
        duration: Int64? = nil,
        tids: Int64? = nil
    ) throws -> SearchVideoPageDTO {
        struct A: Encodable {
            let keyword: String
            let page: Int64
            let order: String?
            let duration: Int64?
            let tids: Int64?
        }
        return try call(
            "search.video",
            args: A(
                keyword: keyword,
                page: page,
                order: order,
                duration: duration,
                tids: tids
            ),
            decoding: SearchVideoPageDTO.self
        )
    }

    public func searchLive(
        keyword: String,
        page: Int64 = 1
    ) throws -> SearchLivePageDTO {
        struct A: Encodable {
            let keyword: String
            let page: Int64
        }
        return try call(
            "search.live",
            args: A(keyword: keyword, page: page),
            decoding: SearchLivePageDTO.self
        )
    }

    public func searchUser(
        keyword: String,
        page: Int64 = 1,
        order: String? = nil,
        orderSort: Int64? = nil,
        userType: Int64? = nil
    ) throws -> SearchUserPageDTO {
        struct A: Encodable {
            let keyword: String
            let page: Int64
            let order: String?
            let order_sort: Int64?
            let user_type: Int64?
        }
        return try call(
            "search.user",
            args: A(keyword: keyword, page: page, order: order, order_sort: orderSort, user_type: userType),
            decoding: SearchUserPageDTO.self
        )
    }

    public func searchArticle(
        keyword: String,
        page: Int64 = 1,
        order: String? = nil,
        categoryID: Int64? = nil
    ) throws -> SearchArticlePageDTO {
        struct A: Encodable {
            let keyword: String
            let page: Int64
            let order: String?
            let category_id: Int64?
        }
        return try call(
            "search.article",
            args: A(keyword: keyword, page: page, order: order, category_id: categoryID),
            decoding: SearchArticlePageDTO.self
        )
    }

    public func searchPgc(
        keyword: String,
        page: Int64 = 1,
        searchType: String
    ) throws -> SearchPgcPageDTO {
        struct A: Encodable {
            let keyword: String
            let page: Int64
            let search_type: String
        }
        return try call(
            "search.pgc",
            args: A(keyword: keyword, page: page, search_type: searchType),
            decoding: SearchPgcPageDTO.self
        )
    }

    // MARK: - Video detail

    /// Fetch the full video detail (title, owner, stat, pages, ugc_season,
    /// tags, descV2). Backed by `/x/web-interface/wbi/view`.
    public func videoViewFull(aid: Int64 = 0, bvid: String = "") throws -> VideoViewDTO {
        struct A: Encodable { let aid: Int64; let bvid: String }
        return try call("video.view_full", args: A(aid: aid, bvid: bvid), decoding: VideoViewDTO.self)
    }

    func videoOverview(aid: Int64, bvid: String) throws -> VideoViewDTO {
        struct Args: Encodable { let aid: Int64; let bvid: String }
        return try call("video.overview", args: Args(aid: aid, bvid: bvid), decoding: VideoViewDTO.self)
    }

    func videoTags(aid: Int64) throws -> [String] {
        struct Args: Encodable { let aid: Int64 }
        return try call("video.tags", args: Args(aid: aid), decoding: [String].self)
    }

    public func interactiveVideoNode(bvid: String, graphVersion: Int64, edgeID: Int64 = 0,
                                     choices: [Int64] = [], portal: Int = 0) throws -> InteractiveNodeDTO {
        struct A: Encodable {
            let bvid: String; let graph_version: Int64; let edge_id: Int64
            let choices: [Int64]; let portal: Int
        }
        return try call("video.interactive_node",
                        args: A(bvid: bvid, graph_version: graphVersion, edge_id: edgeID, choices: choices, portal: portal),
                        decoding: InteractiveNodeDTO.self)
    }

    public func interactiveVideoInfo(aid: Int64, bvid: String, cid: Int64) throws -> InteractiveVideoInfoDTO? {
        struct A: Encodable { let aid: Int64; let bvid: String; let cid: Int64 }
        struct Result: Decodable { let interaction: InteractiveVideoInfoDTO? }
        return try call("video.interactive_info", args: A(aid: aid, bvid: bvid, cid: cid),
                        decoding: Result.self).interaction
    }

    /// List of related videos (`/x/web-interface/archive/related`).
    public func videoRelated(aid: Int64 = 0, bvid: String = "") throws -> [RelatedVideoItemDTO] {
        struct A: Encodable { let aid: Int64; let bvid: String }
        return try call("video.related", args: A(aid: aid, bvid: bvid), decoding: [RelatedVideoItemDTO].self)
    }

    // MARK: - Comments

    /// Top-level comments. `kind` is upstream's `type` (1=视频, 11=动态…).
    /// `sort` is 1 (热门) or 2 (时间). `nextOffset` is the cursor returned
    /// by the previous call (`""` for the first page).
    public func replyMain(
        oid: Int64,
        kind: Int32 = 1,
        sort: Int32 = 1,
        nextOffset: String = ""
    ) throws -> ReplyPageDTO {
        struct A: Encodable {
            let oid: Int64
            let kind: Int32
            let sort: Int32
            let next_offset: String
        }
        return try call(
            "reply.main",
            args: A(oid: oid, kind: kind, sort: sort, next_offset: nextOffset),
            decoding: ReplyPageDTO.self
        )
    }

    /// Replies to a single root comment. Page-based.
    public func replyDetail(
        oid: Int64,
        kind: Int32 = 1,
        root: Int64,
        page: Int64 = 1
    ) throws -> ReplyPageDTO {
        struct A: Encodable {
            let oid: Int64
            let kind: Int32
            let root: Int64
            let page: Int64
        }
        return try call(
            "reply.detail",
            args: A(oid: oid, kind: kind, root: root, page: page),
            decoding: ReplyPageDTO.self
        )
    }

    /// Server-positioned reply window containing `targetRpid`. Pagination
    /// continues with the opaque offset returned by the preceding gRPC call.
    public func replyDetailTarget(
        oid: Int64,
        kind: Int32 = 1,
        root: Int64,
        targetRpid: Int64,
        nextOffset: String = ""
    ) throws -> ReplyPageDTO {
        struct A: Encodable {
            let oid: Int64
            let kind: Int32
            let root: Int64
            let target_rpid: Int64
            let next_offset: String
        }
        return try call(
            "reply.detail_target",
            args: A(
                oid: oid,
                kind: kind,
                root: root,
                target_rpid: targetRpid,
                next_offset: nextOffset
            ),
            decoding: ReplyPageDTO.self
        )
    }

    // MARK: - Write actions

    /// Toggle like. `action` is 1 (点赞) or 2 (取消点赞).
    public func archiveLike(aid: Int64, action: Int32 = 1) throws -> LikeResultDTO {
        struct A: Encodable { let aid: Int64; let action: Int32 }
        return try call("interaction.like", args: A(aid: aid, action: action), decoding: LikeResultDTO.self)
    }

    public func archiveDislike(aid: Int64, dislike: Bool = true) throws {
        struct A: Encodable { let aid: Int64; let dislike: Bool }
        try callVoid("interaction.dislike", args: A(aid: aid, dislike: dislike))
    }

    public func feedDislike(goto: String, id: Int64, reasonID: Int64? = nil, feedbackID: Int64? = nil) throws {
        struct A: Encodable {
            let goto: String
            let id: Int64
            let reason_id: Int64?
            let feedback_id: Int64?
        }
        try callVoid(
            "interaction.feed_dislike",
            args: A(goto: goto, id: id, reason_id: reasonID, feedback_id: feedbackID)
        )
    }

    public func feedDislikeCancel(goto: String, id: Int64) throws {
        struct A: Encodable { let goto: String; let id: Int64 }
        try callVoid("interaction.feed_dislike_cancel", args: A(goto: goto, id: id))
    }

    public func archiveCoin(aid: Int64, multiply: Int32 = 1, alsoLike: Bool = false) throws -> CoinResultDTO {
        struct A: Encodable { let aid: Int64; let multiply: Int32; let also_like: Bool }
        return try call(
            "interaction.coin",
            args: A(aid: aid, multiply: multiply, also_like: alsoLike),
            decoding: CoinResultDTO.self
        )
    }

    public func archiveTriple(aid: Int64) throws -> TripleResultDTO {
        struct A: Encodable { let aid: Int64 }
        return try call("interaction.triple", args: A(aid: aid), decoding: TripleResultDTO.self)
    }

    public func archiveFavorite(aid: Int64, addIds: [Int64], delIds: [Int64]) throws -> FavoriteResultDTO {
        struct A: Encodable { let aid: Int64; let add_ids: [Int64]; let del_ids: [Int64] }
        return try call(
            "interaction.favorite",
            args: A(aid: aid, add_ids: addIds, del_ids: delIds),
            decoding: FavoriteResultDTO.self
        )
    }

    /// Follow / unfollow a user. `act` is 1 (关注) or 2 (取消关注).
    public func relationModify(fid: Int64, act: Int32) throws {
        struct A: Encodable { let fid: Int64; let act: Int32 }
        try callVoid("interaction.relation", args: A(fid: fid, act: act))
    }

    public func watchLaterAdd(aid: Int64) throws {
        struct A: Encodable { let aid: Int64 }
        try callVoid("interaction.watchlater_add", args: A(aid: aid))
    }

    public func watchLaterDel(aid: Int64) throws {
        struct A: Encodable { let aid: Int64 }
        try callVoid("interaction.watchlater_del", args: A(aid: aid))
    }

    /// Read like/coin/favorite/follow state for a video (server-side).
    public func archiveRelation(aid: Int64 = 0, bvid: String = "") throws -> ArchiveRelationDTO {
        struct A: Encodable { let aid: Int64; let bvid: String }
        return try call("interaction.archive_relation", args: A(aid: aid, bvid: bvid), decoding: ArchiveRelationDTO.self)
    }

    /// List favourite folders owned by `upMid`. Pass `rid` (an aid) to
    /// have the server populate `fav_state` for each folder relative
    /// to that video.
    public func favFolders(rid: Int64 = 0, upMid: Int64) throws -> [FavFolderInfoDTO] {
        struct A: Encodable { let rid: Int64; let up_mid: Int64 }
        return try call("interaction.fav_folders", args: A(rid: rid, up_mid: upMid), decoding: [FavFolderInfoDTO].self)
    }

    /// Report a UGC playback heartbeat so Bilibili records the
    /// position into the user's history. `playedSeconds` is the
    /// current playhead in whole seconds. No-op for anonymous
    /// sessions.
    public func archiveHeartbeat(aid: Int64, bvid: String, cid: Int64, playedSeconds: Int64) throws {
        struct A: Encodable { let aid: Int64; let bvid: String; let cid: Int64; let played_seconds: Int64 }
        try callVoid("interaction.heartbeat", args: A(aid: aid, bvid: bvid, cid: cid, played_seconds: playedSeconds))
    }

    /// Aids currently in the active account's 稍后再看 list.
    public func watchLaterAids() throws -> [Int64] {
        return try call("interaction.watchlater_aids", decoding: [Int64].self)
    }

    /// Like / un-like a single comment. `action` is 1 (like) or 0 (un-like).
    public func replyLike(oid: Int64, kind: Int32 = 1, rpid: Int64, action: Int32) throws {
        struct A: Encodable { let oid: Int64; let kind: Int32; let rpid: Int64; let action: Int32 }
        try callVoid("interaction.reply_like", args: A(oid: oid, kind: kind, rpid: rpid, action: action))
    }

    /// Post a danmaku to the given cid. `progressMs` is the playhead in
    /// milliseconds, `mode` 1 = roll, 4 = bottom, 5 = top, `color` is
    /// packed RGB (white = 16777215).
    public func sendDanmaku(
        aid: Int64,
        cid: Int64,
        msg: String,
        progressMs: Int64,
        mode: Int32 = 1,
        color: Int32 = 16_777_215,
        fontsize: Int32 = 25
    ) throws {
        struct A: Encodable {
            let aid: Int64
            let cid: Int64
            let msg: String
            let progress_ms: Int64
            let mode: Int32
            let color: Int32
            let fontsize: Int32
        }
        try callVoid("interaction.send_danmaku", args: A(
            aid: aid, cid: cid, msg: msg,
            progress_ms: progressMs, mode: mode, color: color, fontsize: fontsize
        ))
    }

    /// Submit a top-level / nested comment. `pictures` carry image
    /// attachments returned from `uploadBfs`. Passing an empty array
    /// posts a text-only comment.
    public func replyAdd(
        oid: Int64,
        kind: Int32 = 1,
        message: String,
        root: Int64 = 0,
        parent: Int64 = 0,
        pictures: [ReplyPictureDTO] = []
    ) throws -> ReplyAddResultDTO {
        struct A: Encodable {
            let oid: Int64
            let kind: Int32
            let message: String
            let root: Int64
            let parent: Int64
            let pictures: [ReplyPictureDTO]
        }
        return try call("interaction.reply_add", args: A(
            oid: oid, kind: kind, message: message,
            root: root, parent: parent, pictures: pictures
        ), decoding: ReplyAddResultDTO.self)
    }

    /// Upload an image attachment. `bytes` is the raw image data
    /// (jpeg/png recommended); the iOS layer base64-encodes it once
    /// for the FFI hop.
    public func uploadBfs(
        bytes: Data,
        fileName: String = "image.jpg"
    ) throws -> UploadedImageDTO {
        struct A: Encodable {
            let bytes_b64: String
            let file_name: String
            let biz: String
            let category: String
        }
        let b64 = bytes.base64EncodedString()
        return try call("interaction.upload_bfs", args: A(
            bytes_b64: b64, file_name: fileName,
            biz: "new_dyn", category: "daily"
        ), decoding: UploadedImageDTO.self)
    }

    /// Fetch the current account's emote panel for the given business
    /// (`reply` for the comment composer).
    public func emotePanel(business: String = "reply") throws -> [EmotePackageDTO] {
        struct A: Encodable { let business: String }
        return try call("interaction.emote_panel", args: A(business: business),
                        decoding: [EmotePackageDTO].self)
    }

    // MARK: - User space

    /// `/x/web-interface/card`. Public profile card with fan/following counts.
    public func userCard(mid: Int64) throws -> UserCardDTO {
        struct A: Encodable { let mid: Int64 }
        return try call("user.card", args: A(mid: mid), decoding: UserCardDTO.self)
    }

    public func userLive(mid: Int64) throws -> UserLiveRoomDTO {
        struct A: Encodable { let mid: Int64 }
        return try call("user.live", args: A(mid: mid), decoding: UserLiveRoomDTO.self)
    }

    /// Watch history. `max` and `viewAt` are the cursor returned by
    /// the previous page; pass 0 for both on the first call.
    public func userHistory(max: Int64 = 0, viewAt: Int64 = 0) throws -> HistoryPageDTO {
        struct A: Encodable { let max: Int64; let view_at: Int64 }
        return try call("user.history", args: A(max: max, view_at: viewAt), decoding: HistoryPageDTO.self)
    }

    public func userHistorySearch(keyword: String, page: Int64 = 1) throws -> HistoryPageDTO {
        struct A: Encodable { let keyword: String; let pn: Int64 }
        return try call("user.history_search", args: A(keyword: keyword, pn: page), decoding: HistoryPageDTO.self)
    }

    /// Videos inside a favourite folder. `pn` is 1-based.
    public func userFavResources(
        mediaId: Int64,
        page: Int64 = 1,
        keyword: String = "",
        allFolders: Bool = false
    ) throws -> FavResourcePageDTO {
        struct A: Encodable {
            let media_id: Int64
            let pn: Int64
            let keyword: String
            let all_folders: Bool
        }
        return try call(
            "user.fav_resources",
            args: A(media_id: mediaId, pn: page, keyword: keyword, all_folders: allFolders),
            decoding: FavResourcePageDTO.self
        )
    }

    public func userSubscriptions(mid: Int64, page: Int64 = 1, pageSize: Int64 = 20) throws -> SubscriptionFolderPageDTO {
        struct A: Encodable { let mid: Int64; let page: Int64; let page_size: Int64 }
        return try call("user.subscriptions", args: A(mid: mid, page: page, page_size: pageSize), decoding: SubscriptionFolderPageDTO.self)
    }

    public func userSubscriptionResources(id: Int64, page: Int64 = 1, pageSize: Int64 = 20) throws -> SubscriptionResourcePageDTO {
        struct A: Encodable { let id: Int64; let page: Int64; let page_size: Int64 }
        return try call("user.subscription_resources", args: A(id: id, page: page, page_size: pageSize), decoding: SubscriptionResourcePageDTO.self)
    }

    public func userSubscriptionCancel(id: Int64, type: Int64) throws {
        struct A: Encodable { let id: Int64; let kind: Int64 }
        try callVoid("user.subscription_cancel", args: A(id: id, kind: type))
    }

    public func userFollowedPgc(kind: Int64 = 1, page: Int64 = 1, pageSize: Int64 = 20) throws -> FollowedPgcPageDTO {
        struct A: Encodable { let kind: Int64; let page: Int64; let page_size: Int64 }
        return try call("user.followed_pgc", args: A(kind: kind, page: page, page_size: pageSize), decoding: FollowedPgcPageDTO.self)
    }

    public func messageUnreadSummary() throws -> MessageUnreadSummaryDTO {
        try call("message.unread", decoding: MessageUnreadSummaryDTO.self)
    }

    public func messageFeed(kind: String, cursorID: Int64 = 0, cursorTime: Int64 = 0) throws -> MessagePageDTO {
        struct A: Encodable {
            let kind: String
            let cursor_id: Int64
            let cursor_time: Int64
        }
        return try call("message.feed", args: A(kind: kind, cursor_id: cursorID, cursor_time: cursorTime), decoding: MessagePageDTO.self)
    }

    public func messageSessions() throws -> MessageSessionPageDTO {
        try call("message.sessions", decoding: MessageSessionPageDTO.self)
    }

    public func messageConversation(talkerID: Int64, endSequence: Int64 = 0) throws -> MessageConversationPageDTO {
        struct A: Encodable {
            let talker_id: Int64
            let end_sequence: Int64
        }
        return try call(
            "message.conversation",
            args: A(talker_id: talkerID, end_sequence: endSequence),
            decoding: MessageConversationPageDTO.self
        )
    }

    public func acknowledgeMessageConversation(talkerID: Int64, sequence: Int64) throws {
        struct A: Encodable {
            let talker_id: Int64
            let ack_sequence: Int64
        }
        try callVoid(
            "message.conversation_ack",
            args: A(talker_id: talkerID, ack_sequence: sequence)
        )
    }

    public func sendMessageText(talkerID: Int64, message: String) throws -> MessageChatItemDTO {
        struct A: Encodable {
            let talker_id: Int64
            let message: String
        }
        return try call(
            "message.send_text",
            args: A(talker_id: talkerID, message: message),
            decoding: MessageChatItemDTO.self
        )
    }

    /// Rich watch-later list (title / cover / progress).
    public func userWatchLaterList(page: Int64 = 1, keyword: String = "") throws -> [WatchLaterItemDTO] {
        struct A: Encodable { let pn: Int64; let keyword: String }
        return try call("user.watchlater_list", args: A(pn: page, keyword: keyword), decoding: [WatchLaterItemDTO].self)
    }

    public func userFollowings(vmid: Int64, page: Int64 = 1) throws -> RelationPageDTO {
        struct A: Encodable { let vmid: Int64; let pn: Int64 }
        return try call("user.followings", args: A(vmid: vmid, pn: page), decoding: RelationPageDTO.self)
    }

    public func userFollowers(vmid: Int64, page: Int64 = 1) throws -> RelationPageDTO {
        struct A: Encodable { let vmid: Int64; let pn: Int64 }
        return try call("user.followers", args: A(vmid: vmid, pn: page), decoding: RelationPageDTO.self)
    }

    // MARK: - Dynamic feed

    /// One page of the unified dynamic feed.
    /// `feedType` mirrors PiliPlus: "all" | "video" | "pgc" | "article".
    /// `offset` is empty on the first call; subsequent calls pass the
    /// `offset` returned in the previous page.
    public func dynamicFeed(feedType: String = "all", page: Int64 = 1, offset: String = "") throws -> DynamicFeedPageDTO {
        struct A: Encodable { let feed_type: String; let page: Int64; let offset: String }
        return try call("dynamic.feed", args: A(feed_type: feedType, page: page, offset: offset), decoding: DynamicFeedPageDTO.self)
    }

    /// Per-uploader dynamic feed used by the user space page.
    public func spaceDynamicFeed(hostMid: Int64, offset: String = "") throws -> DynamicFeedPageDTO {
        struct A: Encodable { let host_mid: Int64; let offset: String }
        return try call("dynamic.space_feed", args: A(host_mid: hostMid, offset: offset), decoding: DynamicFeedPageDTO.self)
    }

    /// Like / unlike a dynamic. `action` is 1 (点赞) or 2 (取消点赞).
    public func dynamicLike(dynamicId: String, action: Int32 = 1) throws {
        struct A: Encodable { let dynamic_id: String; let action: Int32 }
        try callVoid("dynamic.like", args: A(dynamic_id: dynamicId, action: action))
    }

    // MARK: - Article / opus

    public func articleRead(cvid: Int64) throws -> ArticleDetailDTO {
        struct A: Encodable { let cvid: Int64 }
        return try call("article.read", args: A(cvid: cvid), decoding: ArticleDetailDTO.self)
    }

    public func articleOpus(id: String) throws -> ArticleDetailDTO {
        struct A: Encodable { let id: String }
        return try call("article.opus", args: A(id: id), decoding: ArticleDetailDTO.self)
    }

    // MARK: - User space (per-uploader page)

    /// `/x/space/wbi/arc/search`. Used by the user-space "投稿" tab.
    /// `keyword` may be empty to list everything paginated. `order` is
    /// "pubdate" (default) | "click" (播放) | "stow" (收藏).
    public func spaceArcSearch(mid: Int64, keyword: String = "",
                               order: String = "pubdate", page: Int64 = 1) throws -> SpaceArcSearchPageDTO {
        struct A: Encodable { let mid: Int64; let keyword: String; let order: String; let page: Int64 }
        return try call("user.space_arc_search",
                        args: A(mid: mid, keyword: keyword, order: order, page: page),
                        decoding: SpaceArcSearchPageDTO.self)
    }
}

private func elapsedMilliseconds(since start: CFAbsoluteTime) -> String {
    String(format: "%.1f", (CFAbsoluteTimeGetCurrent() - start) * 1000)
}

// MARK: - Envelope decoding

private struct Envelope<T: Decodable>: Decodable {
    let ok: Bool
    let data: T?
    let error: ErrPayload?
    struct ErrPayload: Decodable {
        let category: String
        let message: String
        let code: Int64?
    }
}

/// Erases an `Encodable` through a stored encoder closure.
private struct AnyEncodable: Encodable {
    private let _encode: (Encoder) throws -> Void
    init(_ wrapped: Encodable) {
        self._encode = { enc in try wrapped.encode(to: enc) }
    }
    func encode(to encoder: Encoder) throws { try _encode(encoder) }
}
