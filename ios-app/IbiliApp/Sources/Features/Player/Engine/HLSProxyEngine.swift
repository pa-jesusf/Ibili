import AVFoundation
import Foundation

/// Default playback engine.
///
/// 1. Take the picked video (and optional audio) URL out of `PlayUrlDTO`.
/// 2. Use DASH index hints and bounded CDN probes to (a)
///    pick the fastest host and (b) collect ftyp + moov + sidx, which we
///    parse via ``ISOBMFF/probe(_:)``.
/// 3. Register the parsed `Source` with ``LocalHLSProxy`` and hand a
///    proxy `master.m3u8` URL to AVPlayer. For remote streams the proxy
///    publishes a LAN-reachable host so AirPlay receivers can fetch it too.
/// 4. AVPlayer treats this as a vanilla HLS stream — fast startup, full
///    native UI, system PiP, AirPlay all preserved.
@MainActor
final class HLSProxyEngine: PlaybackEngine {
    static let shared = HLSProxyEngine()

    private var liveTokens: Set<String> = []

    private init() {}

    func makeItem(for source: PlayUrlDTO, startSeconds: Double, automatic: Bool,
                  danmaku: CastDanmakuTrack?, onReceive: @escaping @Sendable (Int) -> Void) async throws -> EnginePreparation {
        let totalStart = CFAbsoluteTimeGetCurrent()
        let videoURLs = Self.validURLs(primary: source.url, backups: source.backupUrls)
        guard !videoURLs.isEmpty else {
            throw HLSProxyEngineError.invalidVideoURL(source.url)
        }
        let audioURLs: [URL]
        if let primary = source.audioUrl {
            audioURLs = Self.validURLs(primary: primary, backups: source.audioBackupUrls)
        } else {
            audioURLs = []
        }

        // Standalone MP4s need no HLS proxy and may have no DASH segment index.
        if videoURLs[0].isFileURL, audioURLs.isEmpty,
           ["mp4", "m4v", "mov"].contains(videoURLs[0].pathExtension.lowercased()) {
            let item = AVPlayerItem(url: videoURLs[0])
            item.audioTimePitchAlgorithm = .spectral
            return EnginePreparation(item: item, logSummary: ["engine": "local_file"],
                                     totalElapsedMs: Int((CFAbsoluteTimeGetCurrent() - totalStart) * 1000),
                                     release: {}, exportDiagnostics: { _ in nil })
        }
        if !videoURLs[0].isFileURL { MediaNetwork.shared.playbackDemand() }
        async let videoOutcome = Self.probeAndParse(label: "video", urls: videoURLs, hint: source.videoHead,
                                                        automatic: automatic, onReceive: onReceive)
        async let audioOutcome: ProbeOutcome? = audioURLs.isEmpty
            ? nil
            : Self.probeAndParse(label: "audio", urls: audioURLs, hint: source.audioHead,
                                           automatic: automatic, onReceive: onReceive)
        let video = try await videoOutcome
        let audio = try await audioOutcome

        // Re-order candidates so the proven-good host is always tried first.
        let videoOrdered = Self.reorder(urls: videoURLs, preferring: video.race.winnerURL)
        let audioOrdered = audio.map { Self.reorder(urls: audioURLs, preferring: $0.race.winnerURL) } ?? []

        let token = UUID().uuidString
        let registered = LocalHLSProxy.Source(
            startSeconds: startSeconds,
            automatic: automatic,
            videoValidator: video.race.validator,
            audioValidator: audio?.race.validator,
            videoCandidates: videoOrdered,
            audioCandidates: audioOrdered,
            videoProbe: video.probe,
            audioProbe: audio?.probe,
            videoHeadCache: video.race.data,
            audioHeadCache: audio?.race.data,
            videoTotalBytes: video.race.totalBytes,
            audioTotalBytes: audio?.race.totalBytes,
            videoBandwidthHint: nil,
            videoCodec: source.videoCodec,
            audioCodec: audio == nil ? "" : source.audioCodec,
            videoWidthHint: source.videoWidth,
            videoHeightHint: source.videoHeight,
            videoFrameRateHint: source.videoFrameRate,
            videoRangeHint: source.videoRange,
            danmaku: videoURLs[0].isFileURL ? nil : danmaku,
            onReceive: onReceive
        )
        let masterURL = try await LocalHLSProxy.shared.register(token: token, source: registered)
        liveTokens.insert(token)

        let asset = AVURLAsset(url: masterURL, options: nil)
        let item = AVPlayerItem(asset: asset)
        // Our generated VOD playlists contain only media fragments and no
        // server-scheduled interstitials. Keep automatic scheduling off here.
        item.automaticallyHandlesInterstitialEvents = false
        if !videoURLs[0].isFileURL {
            item.preferredForwardBufferDuration = MediaNetwork.shared.mode.forwardSeconds
        }
        item.audioTimePitchAlgorithm = .spectral

        let totalMs = Int((CFAbsoluteTimeGetCurrent() - totalStart) * 1000)
        var summary: [String: String] = [
            "engine": "hls_proxy",
            "videoCdn": ProxyURLLoader.displayHost(video.race.winnerURL),
            "videoOpenMs": String(video.race.winnerElapsedMs),
            "videoRaceMs": String(video.race.raceMs),
            "videoFragments": String(video.probe.index.entries.count),
            "videoPlaylistOutputEntries": String(HLSPlaylistBuilder.plannedMediaEntryCount(probe: video.probe)),
            "videoAttempts": video.race.attempts.joined(separator: " | "),
            "proxyToken": token,
        ]
        if let audio {
            summary["audioCdn"] = ProxyURLLoader.displayHost(audio.race.winnerURL)
            summary["audioOpenMs"] = String(audio.race.winnerElapsedMs)
            summary["audioRaceMs"] = String(audio.race.raceMs)
            summary["audioFragments"] = String(audio.probe.index.entries.count)
            summary["audioPlaylistOutputEntries"] = String(HLSPlaylistBuilder.plannedMediaEntryCount(probe: audio.probe))
            summary["audioAttempts"] = audio.race.attempts.joined(separator: " | ")
        } else {
            summary["audioCdn"] = "-"
            summary["audioOpenMs"] = "-"
            summary["audioPlaylistOutputEntries"] = "0"
            summary["audioAttempts"] = "-"
        }
        return EnginePreparation(
            item: item,
            hasCastDanmaku: registered.danmaku != nil,
            logSummary: summary,
            totalElapsedMs: totalMs,
            release: { [weak self] in
                self?.liveTokens.remove(token)
                LocalHLSProxy.shared.unregister(token: token)
            },
            exportDiagnostics: { reason in
                await LocalHLSProxy.shared.exportDiagnostics(token: token, reason: reason)
            }
        )
    }

    func tearDown() {
        for token in liveTokens { LocalHLSProxy.shared.unregister(token: token) }
        liveTokens.removeAll()
    }

    /// A healthy listener is insufficient if an item’s original port or
    /// Wi-Fi address is no longer usable after a network change.
    func isAlive(for item: AVPlayerItem) async -> Bool {
        guard let url = (item.asset as? AVURLAsset)?.url else { return true }
        guard url.path.hasPrefix("/play/"), url.path.hasSuffix("/master.m3u8"),
              let port = url.port, let host = url.host else { return true }
        let token = url.deletingLastPathComponent().lastPathComponent
        return await LocalHLSProxy.shared.ensurePlaybackAvailable(host: host, port: port, token: token)
    }

    // MARK: - Helpers

    private struct ProbeOutcome {
        let race: ProbeRaceOutcome
        let probe: ISOBMFF.Probe
    }

    private nonisolated static func probeAndParse(label: String, urls: [URL], hint: UInt64?,
                                                  automatic: Bool, onReceive: @escaping @Sendable (Int) -> Void) async throws -> ProbeOutcome {
        let limit = UInt64(1_048_576)
        let length = min(limit, max(4096, hint ?? 65_536))
        var race = try await ProxyURLLoader.shared.raceProbe(urls: urls, range: 0...(length - 1), automatic: automatic, onReceive: onReceive)
        while true {
            do {
                let probe = try ISOBMFF.probe(race.data)
                guard let total = race.totalBytes, let last = probe.index.entries.last,
                      last.range.upperBound < UInt64(total) else { throw ProxyLoaderError.invalidRange }
                AppLog.info("player", "媒体索引就绪", metadata: [
                    "track": label, "bytes": String(race.data.count), "raceMs": String(race.raceMs)
                ])
                return ProbeOutcome(race: race, probe: probe)
            } catch let error as ISOBMFF.ProbeError {
                let count = UInt64(race.data.count)
                let end = min(limit, UInt64(race.totalBytes ?? 0), max(262_144, count * 4))
                guard [.missingSidx, .missingMoov, .truncated].contains(error), count < end else {
                    throw HLSProxyEngineError.probeFailed(label: label, underlying: error)
                }
                let tail = try await ProxyURLLoader.shared.fetch(url: race.winnerURL, range: count...(end - 1), onReceive: onReceive)
                guard tail.totalBytes == race.totalBytes, tail.validator == race.validator else {
                    throw ProxyLoaderError.invalidRange
                }
                race.data.append(tail.data)
            }
        }
    }

    private static func validURLs(primary: String, backups: [String]) -> [URL] {
        var seen = Set<URL>()
        var result: [URL] = []
        for value in [primary] + backups {
            guard let url = URL(string: value), seen.insert(url).inserted else { continue }
            result.append(url)
        }
        return result
    }

    private static func reorder(urls: [URL], preferring winner: URL) -> [URL] {
        var rest = urls.filter { $0 != winner }
        rest.insert(winner, at: 0)
        return rest
    }
}

enum HLSProxyEngineError: Error, LocalizedError {
    case invalidVideoURL(String)
    case probeFailed(label: String, underlying: Error)

    var errorDescription: String? {
        switch self {
        case .invalidVideoURL(let url):
            return "无效的视频地址: \(url)"
        case .probeFailed(let label, let underlying):
            return "\(label) 流探针失败: \(underlying.localizedDescription)"
        }
    }
}
