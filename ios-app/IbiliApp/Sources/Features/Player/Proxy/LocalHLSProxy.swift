import Foundation
import Network
import os
import Darwin

/// In-process HTTP server that serves a tiny HLS view of B 站 DASH streams.
/// Sized to one app instance — there is exactly one proxy and any number of
/// registered playback tokens.
///
/// Routes (`<token>` is registered via `register(...)`):
/// * GET/HEAD /play/<token>/{master,video,audio,danmaku}.m3u8
/// * GET/HEAD /play/<token>/danmaku/<index>.vtt
/// * GET/HEAD /play/<token>/{video,audio}/{init.mp4,<index>.m4s}
///
/// All upstream requests carry the right UA + Referer; failed segment
/// requests automatically retry the next CDN candidate, so playback
/// self-heals across host outages mid-stream.
final class LocalHLSProxy: @unchecked Sendable {
    static let shared = LocalHLSProxy()
    private static let maxDiagnosticsExports = 5

    struct Source {
        let startSeconds: Double
        let automatic: Bool
        let videoValidator: String?
        let audioValidator: String?
        let videoCandidates: [URL]
        let audioCandidates: [URL]
        let videoProbe: ISOBMFF.Probe
        let audioProbe: ISOBMFF.Probe?
        let videoHeadCache: Data?
        let audioHeadCache: Data?
        let videoTotalBytes: Int64?
        let audioTotalBytes: Int64?
        let videoBandwidthHint: Int?
        let videoCodec: String
        let audioCodec: String
        let videoWidthHint: Int?
        let videoHeightHint: Int?
        let videoFrameRateHint: String?
        let videoRangeHint: String?
        var danmaku: CastDanmakuTrack? = nil
        var onReceive: (@Sendable (Int) -> Void)? = nil

        var videoResolutionHint: (Int, Int)? {
            guard let videoWidthHint, let videoHeightHint else { return nil }
            return (videoWidthHint, videoHeightHint)
        }

        var authoringVideoCodec: String? {
            videoProbe.videoMetadata?.codecString?.trimmedNilIfEmpty
                ?? videoCodec.trimmedNilIfEmpty
        }

        var authoringSupplementalVideoCodec: String? {
            videoProbe.videoMetadata?.supplementalCodecString?.trimmedNilIfEmpty
        }

        var authoringVideoRange: String? {
            videoProbe.videoMetadata?.videoRange?.rawValue
                ?? videoRangeHint?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased().trimmedNilIfEmpty
        }
    }

    private struct PlaybackHostCandidate {
        let interfaceName: String
        let address: String
        let score: Int
    }

    private struct PlaybackHost {
        let address: String
        let mode: String
        let externalReachable: Bool
    }

    /// Preheat only the target fragment. AVPlayer controls the forward window.
    /// The next actual segment request supersedes stale speculative work.
    private final class Track: @unchecked Sendable {
        let urls: [URL]
        let resource: MediaResource
        let automatic: Bool
        let onReceive: (@Sendable (Int) -> Void)?
        let initial: Range<Int64>?
        let mediaStart: Int64
        let entries: [ISOBMFF.SegmentIndexEntry]
        let warm = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)

        init(urls: [URL], bytes: Int64?, head: Data?, validator: String?,
             plan: HLSPlaylistBuilder.MediaPlan, scale: UInt32, source: Source) {
            self.urls = urls
            self.automatic = source.automatic
            self.onReceive = source.onReceive
            resource = MediaResource(url: urls[0], size: bytes ?? 0, validator: validator, head: head ?? Data())
            entries = plan.entries
            mediaStart = Int64(plan.entries.first?.offset ?? 0)
            var remaining = source.startSeconds * Double(scale)
            let entry = plan.entries.first { entry in
                remaining -= Double(entry.durationTicks)
                return remaining < 0
            }
            initial = entry.map { Int64($0.offset)..<Int64($0.offset + $0.length) }
        }

        func start(head: Data?) {
            guard !urls[0].isFileURL else { return }
            warm.withLock { task in
                task = Task { [weak self] in
                    guard let self else { return }
                    if let head { await MediaByteStore.shared.seed(resource, data: head) }
                    guard let initial, !Task.isCancelled, MediaNetwork.shared.mode != .constrained else { return }
                    let length = min(initial.upperBound - initial.lowerBound, 262_144)
                    _ = try? await read(initial.lowerBound..<(initial.lowerBound + length))
                }
            }
        }

        func cancelWarmup() {
            warm.withLock { $0?.cancel(); $0 = nil }
        }

        func read(_ range: Range<Int64>) async throws -> Data {
            if urls[0].isFileURL {
                return try await ProxyURLLoader.shared.fetch(url: urls[0],
                    range: UInt64(range.lowerBound)...UInt64(range.upperBound - 1)).data
            }
            return try await ProxyURLLoader.shared.read(resource, urls: urls, range: range, retain: true,
                                                        automatic: automatic, onReceive: onReceive)
        }
    }

    private final class RuntimeSource: @unchecked Sendable {
        let source: Source
        let danmaku: CastDanmakuPlaylist?
        let videoPlan: HLSPlaylistBuilder.MediaPlan
        let audioPlan: HLSPlaylistBuilder.MediaPlan?
        let sharedMediaTargetDuration: Int
        let videoOutputEntries: Int
        let audioOutputEntries: Int
        let videoTotalBytes: Int64?
        let audioTotalBytes: Int64?
        let video: Track
        let audio: Track?
        private struct Requests {
            var closed = false
            var active: [UUID: Task<Void, Never>] = [:]
        }
        private let requests = OSAllocatedUnfairLock(initialState: Requests())

        func attach(_ id: UUID, task: Task<Void, Never>) {
            requests.withLock { state in
                if state.closed { task.cancel() } else { state.active[id] = task }
            }
        }

        func detach(_ id: UUID) {
            requests.withLock { $0.active[id] = nil }
        }

        func close() {
            video.cancelWarmup()
            audio?.cancelWarmup()
            requests.withLock { state in
                state.closed = true
                state.active.values.forEach { $0.cancel() }
                state.active.removeAll()
            }
        }

        init(source: Source) {
            self.source = source
            self.videoTotalBytes = source.videoTotalBytes
            self.audioTotalBytes = source.audioTotalBytes
            let targetDuration = Self.sharedTargetDuration(
                videoProbe: source.videoProbe,
                audioProbe: source.audioProbe
            )
            self.sharedMediaTargetDuration = targetDuration
            let videoPlan = HLSPlaylistBuilder.makeMediaPlan(
                probe: source.videoProbe,
                targetDurationOverride: targetDuration
            )
            self.videoPlan = videoPlan
            let audioPlan = source.audioProbe.map {
                HLSPlaylistBuilder.makeMediaPlan(probe: $0, targetDurationOverride: targetDuration)
            }
            self.audioPlan = audioPlan
            self.danmaku = source.danmaku.map {
                CastDanmakuPlaylist(plan: videoPlan, timescale: source.videoProbe.index.timescale, track: $0)
            }
            self.video = Track(urls: source.videoCandidates, bytes: source.videoTotalBytes,
                head: source.videoHeadCache, validator: source.videoValidator, plan: videoPlan,
                scale: source.videoProbe.index.timescale, source: source)
            if let audioProbe = source.audioProbe, let audioPlan {
                self.audio = Track(urls: source.audioCandidates, bytes: source.audioTotalBytes,
                    head: source.audioHeadCache, validator: source.audioValidator, plan: audioPlan,
                    scale: audioProbe.index.timescale, source: source)
            } else {
                self.audio = nil
            }
            self.videoOutputEntries = videoPlan.entries.count
            self.audioOutputEntries = audioPlan?.entries.count ?? 0
        }

        func masterPlaylist(startSeconds: Double? = nil) -> String {
            HLSPlaylistBuilder.makeMaster(
                videoBandwidthHint: source.videoBandwidthHint,
                videoProbe: source.videoProbe,
                audioProbe: source.audioProbe,
                videoMediaPath: "video.m3u8",
                audioMediaPath: source.audioProbe == nil ? nil : "audio.m3u8",
                videoCodec: source.videoCodec,
                audioCodec: source.audioCodec,
                videoResolutionHint: source.videoResolutionHint,
                videoRangeHint: source.videoRangeHint,
                frameRateHint: source.videoFrameRateHint,
                includeDanmaku: source.danmaku != nil,
                startSeconds: startSeconds ?? source.startSeconds
            )
        }

        func mediaPlaylist(track: HLSPlaylistBuilder.Track, startSeconds: Double? = nil) -> String? {
            switch track {
            case .video:
                return HLSPlaylistBuilder.makeMedia(probe: source.videoProbe, track: .video,
                    plan: videoPlan, startSeconds: startSeconds ?? source.startSeconds)
            case .audio:
                guard let probe = source.audioProbe, let audioPlan else { return nil }
                return HLSPlaylistBuilder.makeMedia(probe: probe, track: .audio,
                    plan: audioPlan, startSeconds: startSeconds ?? source.startSeconds)
            }
        }

        private static func sharedTargetDuration(videoProbe: ISOBMFF.Probe, audioProbe: ISOBMFF.Probe?) -> Int {
            let videoTarget = HLSPlaylistBuilder.plannedMediaTargetDuration(probe: videoProbe)
            let audioTarget = audioProbe.map { HLSPlaylistBuilder.plannedMediaTargetDuration(probe: $0) } ?? 0
            return max(1, videoTarget, audioTarget)
        }

    }

    private let queue = DispatchQueue(label: "ibili.hls.proxy", qos: .userInitiated)
    private let listenerController = HLSProxyListener()
    /// All mutable state lives behind this lock. `OSAllocatedUnfairLock` is
    /// async-safe (unlike `NSLock`), which matters because the connection
    /// dispatcher is `async`.
    private let state = OSAllocatedUnfairLock<State>(initialState: State())

    private struct State {
        var port: UInt16 = 0
        var sources: [String: RuntimeSource] = [:]
    }

    /// Whether the local proxy is still serving requests. The Player
    /// view checks this when it returns to foreground so it can rebuild
    /// the AVPlayer item against a freshly-bound port.
    func isHealthy() async -> Bool { await listenerController.isHealthy() }

    var currentPort: UInt16 { state.withLock { $0.port } }

    func canServePlayback(host: String, port: Int) -> Bool {
        port == Int(currentPort) && (host == "127.0.0.1" || Self.playbackHostCandidates().contains { $0.address == host })
    }

    // The listener survives background audio playback; health checks on resume
    // are asynchronous and serialized by HLSProxyListener.
    private init() {}

    // MARK: - Public API

    /// Register a source and receive the `master.m3u8` URL. Every source,
    /// including offline files, publishes a device address when one is
    /// available so AirPlay receivers can fetch the same proxy playlist.
    /// Idempotent: re-registering the same `token` overwrites the prior entry.
    func register(token: String, source: Source) async throws -> URL {
        let readyPort = try await listenerController.port { [weak self] connection in
            self?.handleConnection(connection)
        }
        try Task.checkCancellation()
        let runtime = RuntimeSource(source: source)
        let port = readyPort
        let replaced = state.withLock { s -> RuntimeSource? in
            s.port = readyPort
            return s.sources.updateValue(runtime, forKey: token)
        }
        replaced?.close()
        let playbackHost = Self.playbackHost(for: source)
        runtime.video.start(head: source.videoHeadCache)
        runtime.audio?.start(head: source.audioHeadCache)
        AppLog.info("player", "HLS 代理 source 已注册", metadata: [
            "token": token,
            "host": playbackHost.address,
            "hostMode": playbackHost.mode,
            "externalReachable": String(playbackHost.externalReachable),
            "videoFragments": String(source.videoProbe.index.entries.count),
            "audioFragments": String(source.audioProbe?.index.entries.count ?? 0),
            "videoPlaylistOutputEntries": String(runtime.videoOutputEntries),
            "audioPlaylistOutputEntries": String(runtime.audioOutputEntries),
            "targetDuration": String(runtime.sharedMediaTargetDuration),
            "videoHeadCacheBytes": String(source.videoHeadCache?.count ?? 0),
            "audioHeadCacheBytes": String(source.audioHeadCache?.count ?? 0),
        ])
        guard let url = URL(string: "http://\(playbackHost.address):\(port)/play/\(token)/master.m3u8") else {
            throw ProxyServerError.invalidServerURL
        }
        return url
    }

    /// Drop a token. Callers should call this when they're done with a
    /// particular stream (player teardown, quality switch).
    func unregister(token: String) {
        state.withLock { $0.sources.removeValue(forKey: token) }?.close()
    }

    /// Drop everything. Used by the engine on full teardown.
    func unregisterAll() {
        let sources = state.withLock { state in
            defer { state.sources.removeAll() }
            return state.sources
        }
        sources.values.forEach { $0.close() }
    }

    private func lookupSource(token: String) -> RuntimeSource? {
        state.withLock { $0.sources[token] }
    }

    func exportDiagnostics(token: String, reason: String) async -> URL? {
        guard let runtime = lookupSource(token: token) else {
            AppLog.warning("player", "HLS 诊断导出失败：token 不存在", metadata: ["token": token])
            return nil
        }
        let source = runtime.source
        do {
            let dir = try makeDiagnosticsDirectory(token: token)
            try write(runtime.masterPlaylist(), to: dir.appendingPathComponent("master.m3u8"))
            try write(runtime.mediaPlaylist(track: .video) ?? "", to: dir.appendingPathComponent("video.m3u8"))
            if let audioPlaylist = runtime.mediaPlaylist(track: .audio) {
                try write(audioPlaylist, to: dir.appendingPathComponent("audio.m3u8"))
            }

            var exported: [String: String] = [:]
            exported.merge(try await exportStreamArtifacts(
                label: "video",
                candidates: source.videoCandidates,
                probe: source.videoProbe,
                directory: dir
            )) { _, new in new }
            if let audioProbe = source.audioProbe, !source.audioCandidates.isEmpty {
                exported.merge(try await exportStreamArtifacts(
                    label: "audio",
                    candidates: source.audioCandidates,
                    probe: audioProbe,
                    directory: dir
                )) { _, new in new }
            }

            let metadataURL = dir.appendingPathComponent("metadata.json")
            var metadata: [String: Any] = [
                "reason": reason,
                "token": token,
                "audioCodec": source.audioCodec,
                "videoCandidates": source.videoCandidates.map(\.absoluteString),
                "audioCandidates": source.audioCandidates.map(\.absoluteString),
                "videoInitRange": rangeDescription(source.videoProbe.initSegment.range),
                "videoFirstFragmentRange": source.videoProbe.index.entries.first.map { rangeDescription($0.range) } ?? "-",
                "audioInitRange": source.audioProbe.map { rangeDescription($0.initSegment.range) } ?? "-",
                "audioFirstFragmentRange": source.audioProbe?.index.entries.first.map { rangeDescription($0.range) } ?? "-",
                "videoFragmentCount": source.videoProbe.index.entries.count,
                "audioFragmentCount": source.audioProbe?.index.entries.count ?? 0,
                "videoPlaylistOutputEntries": runtime.videoOutputEntries,
                "audioPlaylistOutputEntries": runtime.audioOutputEntries,
                "playlistTargetDuration": runtime.sharedMediaTargetDuration,
                "videoTotalBytes": runtime.videoTotalBytes.map(String.init) ?? "-",
                "audioTotalBytes": runtime.audioTotalBytes.map(String.init) ?? "-",
                "exported": exported,
            ]
            if let videoCodec = source.authoringVideoCodec {
                metadata["videoCodec"] = videoCodec
            }
            if let supplementalVideoCodec = source.authoringSupplementalVideoCodec {
                metadata["videoSupplementalCodec"] = supplementalVideoCodec
            }
            if let width = source.videoWidthHint ?? source.videoProbe.videoMetadata?.width {
                metadata["videoWidth"] = width
            }
            if let height = source.videoHeightHint ?? source.videoProbe.videoMetadata?.height {
                metadata["videoHeight"] = height
            }
            if let videoRange = source.authoringVideoRange {
                metadata["videoRange"] = videoRange
            }
            if let frameRate = source.videoFrameRateHint, !frameRate.isEmpty {
                metadata["videoFrameRate"] = frameRate
            }
            try writeJSONObject(metadata, to: metadataURL)

            let offlinePackagingBuild = await buildOfflinePackagingWorkspace(diagnosticsDirectory: dir)
            if let workspaceRootDirectory = offlinePackagingBuild["workspaceRootDirectory"] as? String {
                exported["packaging-workspace"] = workspaceRootDirectory
            }

            metadata["offlinePackagingBuild"] = offlinePackagingBuild
            metadata["exported"] = exported
            try writeJSONObject(metadata, to: metadataURL)
            AppLog.info("player", "HLS 诊断导出完成", metadata: [
                "path": dir.path,
                "reason": reason,
                "token": token,
            ])
            return dir
        } catch {
            AppLog.error("player", "HLS 诊断导出失败", error: error, metadata: [
                "token": token,
                "reason": reason,
            ])
            return nil
        }
    }

    private func makeDiagnosticsDirectory(token: String) throws -> URL {
        let documents = try FileManager.default.url(
            for: .documentDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        let root = documents.appendingPathComponent("ibili-diagnostics", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let safeTimestamp = formatter.string(from: Date())
            .replacingOccurrences(of: ":", with: "-")
        let shortToken = String(token.prefix(8))
        let dir = root
            .appendingPathComponent("hls-\(safeTimestamp)-\(shortToken)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        pruneDiagnosticsDirectories(root: root, keepingLatest: Self.maxDiagnosticsExports)
        return dir
    }

    private func pruneDiagnosticsDirectories(root: URL, keepingLatest limit: Int) {
        guard limit > 0 else { return }
        let fm = FileManager.default
        guard let contents = try? fm.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.creationDateKey, .isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }

        let directories = contents.compactMap { url -> (url: URL, createdAt: Date)? in
            guard let values = try? url.resourceValues(forKeys: [.creationDateKey, .isDirectoryKey]),
                  values.isDirectory == true else {
                return nil
            }
            return (url, values.creationDate ?? .distantPast)
        }
        .sorted {
            if $0.createdAt == $1.createdAt {
                return $0.url.lastPathComponent > $1.url.lastPathComponent
            }
            return $0.createdAt > $1.createdAt
        }

        guard directories.count > limit else { return }
        for entry in directories.dropFirst(limit) {
            do {
                try fm.removeItem(at: entry.url)
                AppLog.info("player", "清理过期诊断导出", metadata: [
                    "path": entry.url.path,
                ])
            } catch {
                AppLog.warning("player", "清理过期诊断导出失败", metadata: [
                    "path": entry.url.path,
                    "error": error.localizedDescription,
                ])
            }
        }
    }

    private func exportStreamArtifacts(label: String,
                                       candidates: [URL],
                                       probe: ISOBMFF.Probe,
                                       directory: URL) async throws -> [String: String] {
        guard let url = candidates.first else { return [:] }
        var exported: [String: String] = [:]
        let initRange = probe.initSegment.range
        let initResponse = try await ProxyURLLoader.shared.fetch(url: url, range: initRange)
        let initName = "\(label)-init.mp4"
        try initResponse.data.write(to: directory.appendingPathComponent(initName), options: [.atomic])
        exported[initName] = rangeDescription(initRange)

        if let first = probe.index.entries.first {
            let fragmentResponse = try await ProxyURLLoader.shared.fetch(url: url, range: first.range)
            let fragmentName = "\(label)-fragment-000.m4s"
            try fragmentResponse.data.write(to: directory.appendingPathComponent(fragmentName), options: [.atomic])
            exported[fragmentName] = rangeDescription(first.range)
        }
        return exported
    }

    private func buildOfflinePackagingWorkspace(diagnosticsDirectory: URL) async -> [String: Any] {
        AppLog.info("player", "开始生成 offline packaging workspace", metadata: [
            "diagnostics": diagnosticsDirectory.path,
        ])

        do {
            let result = try await CoreClient.shared.perform(priority: .utility) { core in
                try core.packagingOfflineBuild(
                    diagnosticsDirectory: diagnosticsDirectory.path
                )
            }

            AppLog.info("player", "offline packaging workspace 已生成", metadata: [
                "diagnostics": result.diagnosticsDirectory,
                "workspace": result.workspaceRootDirectory,
                "sourceKind": result.sourceKind,
                "hasAudio": String(result.hasAudio),
                "startupReady": String(result.startupReady),
                "generatedFiles": String(result.generatedFiles.count),
                "warnings": String(result.warnings.count),
            ])

            var summary: [String: Any] = [
                "status": "built",
                "diagnosticsDirectory": result.diagnosticsDirectory,
                "workspaceRootDirectory": result.workspaceRootDirectory,
                "masterPlaylistPath": result.masterPlaylistPath,
                "videoPlaylistPath": result.videoPlaylistPath,
                "streamManifestPath": result.streamManifestPath,
                "authoringSummaryPath": result.authoringSummaryPath,
                "sourceKind": result.sourceKind,
                "hasAudio": result.hasAudio,
                "startupReady": result.startupReady,
                "stagedFiles": result.stagedFiles,
                "generatedFiles": result.generatedFiles,
                "warnings": result.warnings,
            ]
            if let audioPlaylistPath = result.audioPlaylistPath {
                summary["audioPlaylistPath"] = audioPlaylistPath
            }
            return summary
        } catch {
            let nsError = error as NSError
            AppLog.error("player", "offline packaging workspace 生成失败", error: error, metadata: [
                "diagnostics": diagnosticsDirectory.path,
            ])
            return [
                "status": "failed",
                "diagnosticsDirectory": diagnosticsDirectory.path,
                "errorDomain": nsError.domain,
                "errorCode": nsError.code,
                "errorDescription": nsError.localizedDescription,
            ]
        }
    }

    private func write(_ string: String, to url: URL) throws {
        try Data(string.utf8).write(to: url, options: [.atomic])
    }

    private func writeJSONObject(_ object: [String: Any], to url: URL) throws {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: url, options: [.atomic])
    }

    private func rangeDescription(_ range: ClosedRange<UInt64>) -> String {
        "\(range.lowerBound)-\(range.upperBound)"
    }

    // MARK: - Lifecycle

    @discardableResult

    private static func playbackHost(for _: Source) -> PlaybackHost {
        let candidates = playbackHostCandidates()
        guard let selected = candidates.first else {
            AppLog.warning("player", "HLS 代理未找到可发布的本机地址，仅支持本机播放", metadata: [
                "hostMode": "remoteLocalOnlyLoopback",
                "externalReachable": "false",
            ])
            return PlaybackHost(address: "127.0.0.1",
                                mode: "remoteLocalOnlyLoopback",
                                externalReachable: false)
        }
        AppLog.info("player", "HLS 代理播放 host 选择", metadata: [
            "selected": "\(selected.interfaceName)=\(selected.address)",
            "candidates": candidates
                .map { "\($0.interfaceName)=\($0.address)#\($0.score)" }
                .joined(separator: ","),
        ])
        return PlaybackHost(address: selected.address,
                            mode: "publishedInterface",
                            externalReachable: true)
    }

    private static func playbackHostCandidates() -> [PlaybackHostCandidate] {
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0, let first = interfaces else { return [] }
        defer { freeifaddrs(interfaces) }

        var candidates: [PlaybackHostCandidate] = []
        var pointer: UnsafeMutablePointer<ifaddrs>? = first
        while let current = pointer {
            defer { pointer = current.pointee.ifa_next }
            let flags = current.pointee.ifa_flags
            guard flags & UInt32(IFF_UP) != 0,
                  flags & UInt32(IFF_RUNNING) != 0,
                  flags & UInt32(IFF_LOOPBACK) == 0,
                  let rawAddress = current.pointee.ifa_addr,
                  rawAddress.pointee.sa_family == UInt8(AF_INET) else {
                continue
            }

            let name = String(cString: current.pointee.ifa_name)
            guard !isExcludedPlaybackInterface(name) else { continue }
            guard let address = ipv4String(from: rawAddress),
                  !address.isEmpty,
                  isUsablePlaybackIPv4Address(address) else { continue }

            candidates.append(PlaybackHostCandidate(
                interfaceName: name,
                address: address,
                score: playbackHostScore(interfaceName: name, address: address)
            ))
        }

        return candidates.sorted { lhs, rhs in
            if lhs.score == rhs.score {
                if lhs.interfaceName == rhs.interfaceName { return lhs.address < rhs.address }
                return lhs.interfaceName < rhs.interfaceName
            }
            return lhs.score < rhs.score
        }
    }

    private static func ipv4String(from address: UnsafeMutablePointer<sockaddr>) -> String? {
        address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { pointer in
            var sinAddr = pointer.pointee.sin_addr
            var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard inet_ntop(AF_INET, &sinAddr, &buffer, socklen_t(INET_ADDRSTRLEN)) != nil else {
                return nil
            }
            return String(cString: buffer)
        }
    }

    private static func isExcludedPlaybackInterface(_ name: String) -> Bool {
        name.hasPrefix("pdp_ip")
            || name.hasPrefix("utun")
            || name.hasPrefix("ipsec")
            || name.hasPrefix("ppp")
    }

    private static func playbackHostScore(interfaceName: String, address: String) -> Int {
        let addressScore: Int
        if isPrivateLANIPv4Address(address) {
            addressScore = 0
        } else if isSharedAddressSpaceIPv4Address(address) {
            addressScore = 2
        } else if isLinkLocalIPv4Address(address) {
            addressScore = 20
        } else {
            addressScore = 10
        }

        let interfaceScore: Int
        if interfaceName == "en0" {
            interfaceScore = 0
        } else if interfaceName.hasPrefix("en") {
            interfaceScore = 2
        } else if interfaceName.hasPrefix("bridge") {
            interfaceScore = 4
        } else if interfaceName.hasPrefix("awdl") {
            interfaceScore = 6
        } else if interfaceName.hasPrefix("llw") {
            interfaceScore = 7
        } else if interfaceName.hasPrefix("anpi") {
            interfaceScore = 8
        } else {
            interfaceScore = 12
        }
        return addressScore + interfaceScore
    }

    private static func isUsablePlaybackIPv4Address(_ address: String) -> Bool {
        let parts = address.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4 else { return false }
        guard parts[0] != 0,
              parts[0] != 127,
              parts[0] < 224,
              !(parts[0] == 255 && parts[1] == 255 && parts[2] == 255 && parts[3] == 255) else {
            return false
        }
        return true
    }

    private static func isPrivateLANIPv4Address(_ address: String) -> Bool {
        let parts = address.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4 else { return false }
        if parts[0] == 10 { return true }
        if parts[0] == 172, (16...31).contains(parts[1]) { return true }
        if parts[0] == 192, parts[1] == 168 { return true }
        return false
    }

    private static func isSharedAddressSpaceIPv4Address(_ address: String) -> Bool {
        let parts = address.split(separator: ".").compactMap { Int($0) }
        return parts.count == 4 && parts[0] == 100 && (64...127).contains(parts[1])
    }

    private static func isLinkLocalIPv4Address(_ address: String) -> Bool {
        let parts = address.split(separator: ".").compactMap { Int($0) }
        return parts.count == 4 && parts[0] == 169 && parts[1] == 254
    }

    // MARK: - Connection handling

    private final class ConnectionTransfer: @unchecked Sendable {
        private let state = OSAllocatedUnfairLock(initialState: (closed: false, task: Optional<Task<Void, Never>>.none))

        func bind(_ task: Task<Void, Never>?) {
            let closed = state.withLock { value in
                if !value.closed { value.task = task }
                return value.closed
            }
            if closed { task?.cancel() }
        }

        func close() {
            let task = state.withLock { value in
                defer { value = (true, nil) }
                return value.task
            }
            task?.cancel()
        }
    }

    private func handleConnection(_ conn: NWConnection) {
        let transfer = ConnectionTransfer()
        conn.stateUpdateHandler = { state in
            switch state {
            case .failed, .cancelled: transfer.close()
            default: break
            }
        }
        conn.start(queue: queue)
        receiveRequest(conn: conn, transfer: transfer, accumulated: Data())
    }

    private func receiveRequest(conn: NWConnection, transfer: ConnectionTransfer, accumulated: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let error {
                AppLog.warning("player", "HLS 代理收报错误", metadata: ["error": error.debugDescription])
                conn.cancel(); return
            }
            var buf = accumulated
            if let data { buf.append(data) }
            if let headerEnd = buf.range(of: Data("\r\n\r\n".utf8)) {
                let head = buf.subdata(in: 0..<headerEnd.lowerBound)
                guard let request = HTTPRequestHead.parse(head) else {
                    self.respondError(conn: conn, status: 400, body: "Bad Request")
                    return
                }
                Task { [weak self] in
                    await self?.dispatch(request: request, conn: conn, connection: transfer)
                }
            } else if isComplete {
                conn.cancel()
            } else {
                self.receiveRequest(conn: conn, transfer: transfer, accumulated: buf)
            }
        }
    }

    private func dispatch(request: HTTPRequestHead, conn: NWConnection, connection: ConnectionTransfer) async {
        let parts = request.path.split(separator: "/")
        let headOnly = request.method == "HEAD"
        guard headOnly || request.method == "GET" else {
            respondError(conn: conn, status: 405, body: "Method Not Allowed", headers: ["Allow": "GET, HEAD"])
            return
        }
        guard (3...4).contains(parts.count), parts[0] == "play" else {
            respondError(conn: conn, status: 404, body: "Not Found", headOnly: headOnly)
            return
        }
        guard let source = lookupSource(token: String(parts[1])) else {
            respondError(conn: conn, status: 410, body: "Token expired", headOnly: headOnly)
            return
        }
        if parts.count == 3 {
            let startSeconds = request.startSeconds
            let body: String?
            switch parts[2] {
            case "danmaku.m3u8": body = source.danmaku?.manifest
            case "master.m3u8": body = source.masterPlaylist(startSeconds: startSeconds)
            case "video.m3u8": body = source.mediaPlaylist(track: .video, startSeconds: startSeconds)
            case "audio.m3u8": body = source.mediaPlaylist(track: .audio, startSeconds: startSeconds)
            default: body = nil
            }
            guard let body else {
                respondError(conn: conn, status: 404, body: "Not Found", headOnly: headOnly)
                return
            }
            respondBinary(conn: conn, status: 200, body: Data(body.utf8),
                          contentType: "application/vnd.apple.mpegurl", headOnly: headOnly)
            return
        }
        if parts[2] == "danmaku", parts[3].hasSuffix(".vtt"),
           let index = Int(parts[3].dropLast(4)), let data = await source.danmaku?.segment(index) {
            respondBinary(conn: conn, status: 200, body: data, contentType: "text/vtt; charset=utf-8", headOnly: headOnly)
            return
        }
        guard let kind = HLSPlaylistBuilder.Track(rawValue: String(parts[2])),
              let track = kind == .video ? source.video : source.audio,
              let probe = kind == .video ? source.source.videoProbe : source.source.audioProbe else {
            respondError(conn: conn, status: 404, body: "No track", headOnly: headOnly)
            return
        }
        let segment: ClosedRange<UInt64>
        if parts[3] == "init.mp4" {
            segment = probe.initSegment.range
        } else if parts[3].hasSuffix(".m4s"), let index = Int(parts[3].dropLast(4)),
                  track.entries.indices.contains(index) {
            segment = track.entries[index].range
        } else {
            respondError(conn: conn, status: 404, body: "No segment", headOnly: headOnly)
            return
        }
        guard track.resource.size > 0, segment.upperBound < UInt64(track.resource.size) else {
            respondError(conn: conn, status: 502, body: "Invalid segment", headOnly: headOnly)
            return
        }
        let length = segment.upperBound - segment.lowerBound + 1
        guard let slice = request.segmentSlice(in: segment) else {
            respondError(conn: conn, status: 416, body: "Range Not Satisfiable",
                         headers: ["Content-Range": "bytes */\(length)", "Accept-Ranges": "bytes"])
            return
        }
        let lower = Int64(slice.absolute.lowerBound)
        let end = Int64(slice.absolute.upperBound) + 1
        var header = slice.contentRange == nil ? "HTTP/1.1 200 OK\r\n" : "HTTP/1.1 206 Partial Content\r\n"
        header += "Content-Type: \(kind.contentType)\r\nContent-Length: \(end - lower)\r\nAccept-Ranges: bytes\r\n"
        if let contentRange = slice.contentRange { header += "Content-Range: \(contentRange)\r\n" }
        header += "Connection: close\r\n\r\n"
        // Metadata probes must not cancel a warmup or consume upstream bandwidth.
        if headOnly {
            conn.send(content: Data(header.utf8), completion: .contentProcessed { _ in conn.cancel() })
            return
        }
        let id = UUID()
        let transfer = Task { await serveSegment(track, lower: lower, end: end, header: header, conn: conn) }
        source.attach(id, task: transfer)
        connection.bind(transfer)
        await transfer.value
        connection.bind(nil)
        source.detach(id)
    }

    // MARK: - Segment route (with CDN failover)

    private func serveSegment(_ track: Track, lower: Int64, end: Int64, header: String, conn: NWConnection) async {
        if let initial = track.initial, lower >= track.mediaStart, !initial.overlaps(lower..<end) {
            track.cancelWarmup()
        }
        if !track.urls[0].isFileURL { MediaNetwork.shared.playbackDemand() }
        var sentHeader = false
        do {
            // Send a small first piece promptly after a seek. Bound requests
            // and buffered replies together, preserving byte order on slow sockets.
            let local = track.urls[0].isFileURL
            let mode = MediaNetwork.shared.mode
            let width = !local && mode == .wifi ? 2 : 1
            let step: Int64 = mode == .constrained && !local ? 262_144 : 1_048_576
            try await withThrowingTaskGroup(of: (Int64, Data).self) { group in
                var cursor = lower, scheduled = lower
                var ready = [Int64: Data]()
                var inFlight = 0
                while cursor < end {
                    try Task.checkCancellation()
                    while scheduled < end, inFlight + ready.count < width {
                        let length = scheduled == lower && !local ? 262_144 : step
                        let range = scheduled..<(scheduled + min(length, end - scheduled))
                        group.addTask { (range.lowerBound, try await track.read(range)) }
                        scheduled = range.upperBound
                        inFlight += 1
                    }
                    guard let (offset, data) = try await group.next(), !data.isEmpty else {
                        throw ProxyLoaderError.invalidRange
                    }
                    inFlight -= 1
                    ready[offset] = data
                    while let piece = ready.removeValue(forKey: cursor) {
                        try Task.checkCancellation()
                        if !sentHeader {
                            sentHeader = true
                            try await send(Data(header.utf8), to: conn)
                        }
                        try await send(piece, to: conn)
                        cursor += Int64(piece.count)
                    }
                }
            }
            conn.cancel()
        } catch {
            if sentHeader || Task.isCancelled { conn.cancel() }
            else { respondError(conn: conn, status: 502, body: "Media transfer failed") }
        }
    }

    private func send(_ data: Data, to conn: NWConnection) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            conn.send(content: data, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume() }
            })
        }
    }

    private func respondBinary(conn: NWConnection,
                               status: Int,
                               body: Data,
                               contentType: String,
                               headOnly: Bool,
                               extraHeaders: [String: String] = [:]) {
        var head = "HTTP/1.1 \(status) \(httpReason(status))\r\n"
        head += "Content-Type: \(contentType)\r\n"
        head += "Content-Length: \(body.count)\r\n"
        head += "Connection: close\r\n"
        for (k, v) in extraHeaders { head += "\(k): \(v)\r\n" }
        head += "\r\n"
        var packet = Data(head.utf8)
        if !headOnly { packet.append(body) }
        conn.send(content: packet, completion: .contentProcessed { _ in
            conn.cancel()
        })
    }

    private func respondError(conn: NWConnection, status: Int, body: String,
                              headOnly: Bool = false, headers: [String: String] = [:]) {
        respondBinary(conn: conn,
                      status: status,
                      body: Data(body.utf8),
                      contentType: "text/plain; charset=utf-8",
                      headOnly: headOnly, extraHeaders: headers)
    }

    private func httpReason(_ status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 206: return "Partial Content"
        case 400: return "Bad Request"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 410: return "Gone"
        case 416: return "Range Not Satisfiable"
        case 502: return "Bad Gateway"
        default:  return "OK"
        }
    }
}

private extension String {
    var trimmedNilIfEmpty: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

// MARK: - HTTP request parsing

private struct HTTPRequestHead {
    let method: String
    let path: String
    let rangeHeader: String?
    let startSeconds: Double?

    /// A Range retry is relative to this fragment, including suffix reads.
    func segmentSlice(in resource: ClosedRange<UInt64>) -> (absolute: ClosedRange<UInt64>, contentRange: String?)? {
        guard method == "GET", let header = rangeHeader else { return (resource, nil) }
        guard header.lowercased().hasPrefix("bytes=") else { return nil }
        let bounds = header.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
        guard bounds.count == 2 else { return nil }
        let length = resource.upperBound - resource.lowerBound + 1
        let start: UInt64, end: UInt64
        if bounds[0].isEmpty {
            guard let suffix = UInt64(bounds[1]), suffix > 0 else { return nil }
            start = length - min(suffix, length)
            end = length - 1
        } else {
            guard let offset = UInt64(bounds[0]), offset < length,
                  let last = bounds[1].isEmpty ? length - 1 : UInt64(bounds[1]), last >= offset else { return nil }
            start = offset
            end = min(last, length - 1)
        }
        let absolute = (resource.lowerBound + start)...(resource.lowerBound + end)
        return (absolute, "bytes \(start)-\(end)/\(length)")
    }

    static func parse(_ data: Data) -> HTTPRequestHead? {
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        let lines = text.split(separator: "\r\n", omittingEmptySubsequences: false).map(String.init)
        guard let firstLine = lines.first else { return nil }
        let parts = firstLine.split(separator: " ").map(String.init)
        guard parts.count >= 3 else { return nil }
        let method = parts[0]
        let target = parts[1]
        let components = URLComponents(string: target)
        let parsedPath = components?.path.trimmingCharacters(in: .whitespacesAndNewlines)
        let path = parsedPath?.isEmpty == false ? parsedPath! : target.components(separatedBy: "?").first ?? target
        var rangeHeader: String?
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces)
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if key.caseInsensitiveCompare("Range") == .orderedSame {
                rangeHeader = value
            }
        }
        let startSeconds = components?.queryItems?.first(where: { $0.name == "start" })
            .flatMap { $0.value }.flatMap(Double.init)
        return HTTPRequestHead(method: method, path: path, rangeHeader: rangeHeader, startSeconds: startSeconds)
    }
}

enum ProxyServerError: Error, LocalizedError {
    case startupTimedOut
    case invalidServerURL
    case invalidWorkspaceDirectory

    var errorDescription: String? {
        switch self {
        case .startupTimedOut:  return "本地 HLS 代理启动超时"
        case .invalidServerURL: return "本地 HLS 代理 URL 构造失败"
        case .invalidWorkspaceDirectory: return "离线 workspace 目录不存在"
        }
    }
}
