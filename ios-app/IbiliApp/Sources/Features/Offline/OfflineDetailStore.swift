import Foundation

enum OfflineDetailStore {
    static func load(_ directory: URL) async -> OfflineDetailSnapshot? {
        try? await BlockingWorkQueue.files.run { OfflineDetailSnapshot.read(directory) }
    }

    /// Snapshots are optional. Missing artwork or subtitles must not discard
    /// completed media. Store only public metadata, never account relations.
    static func capture(item: FeedItemDTO, directory: URL, subtitles: [VideoSubtitleDTO],
                        force: Bool = false) async -> OfflineDetailSnapshot? {
        let video: VideoViewDTO?
        let season: PgcSeasonDTO?
        if item.isPGC {
            video = nil
            season = try? await CoreClient.shared.perform(priority: .utility) {
                try $0.pgcSeason(seasonID: item.seasonID, epID: item.epID)
            }
        } else {
            season = nil
            video = try? await VideoDetailRepository.shared.detail(aid: item.aid, bvid: item.bvid, force: force)
        }
        guard !Task.isCancelled else { return nil }
        let snapshot = OfflineDetailSnapshot(video: video, season: season,
            cover: season?.cover ?? video?.cover ?? item.cover, face: video?.owner.face ?? "")
        if video != nil || season != nil {
            try? JSONEncoder().encode(snapshot).write(to: directory.appendingPathComponent("detail.json"), options: .atomic)
        }
        async let cover: Void = image(snapshot.cover, at: directory.appendingPathComponent("cover.image"))
        async let face: Void = image(snapshot.face, at: directory.appendingPathComponent("avatar.image"))
        if !subtitles.isEmpty {
            var tracks: [String: SubtitleTrackDTO] = [:]
            // Bound optional work even if many subtitle languages are advertised.
            let deadline = ProcessInfo.processInfo.systemUptime + 12
            for track in subtitles {
                var tried = Set<String>()
                for raw in [track.subtitleUrl, track.subtitleUrlV2] where !raw.isEmpty && tried.insert(raw).inserted {
                    guard !Task.isCancelled else { return nil }
                    let remaining = deadline - ProcessInfo.processInfo.systemUptime
                    guard remaining > 0 else { break }
                    if let value = try? await CoreClient.shared.subtitleTrack(from: raw, timeout: min(8, remaining)), !value.items.isEmpty {
                        tracks[track.lan] = value
                        break
                    }
                }
            }
            if !tracks.isEmpty, !Task.isCancelled {
                try? JSONEncoder().encode(tracks).write(to: directory.appendingPathComponent("subtitles.json"), options: .atomic)
            }
        }
        _ = await (cover, face)
        return video != nil || season != nil ? snapshot : nil
    }

    static func subtitle(_ track: VideoSubtitleDTO, directory: URL) async -> SubtitleTrackDTO? {
        try? await BlockingWorkQueue.files.run {
            let data = try Data(contentsOf: directory.appendingPathComponent("subtitles.json"))
            return try JSONDecoder().decode([String: SubtitleTrackDTO].self, from: data)[track.lan]
        }
    }

    private static func image(_ raw: String, at file: URL) async {
        guard !raw.isEmpty, let url = URL(string: BiliImageURL.normalized(raw)), url.scheme == "https" else { return }
        var request = URLRequest(url: url, timeoutInterval: 8)
        request.allHTTPHeaderFields = BiliHTTP.headers
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200, !Task.isCancelled, !data.isEmpty else { return }
        try? data.write(to: file, options: .atomic)
    }
}
