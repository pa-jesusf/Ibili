import Foundation

/// The text rendition shares video segment boundaries. A seek into a cue must
/// receive its full, original timestamps, even when it began in a previous VTT.
struct CastDanmakuPlaylist {
    let manifest: String
    private let boundaries: [Double]
    private let track: CastDanmakuTrack

    init(plan: HLSPlaylistBuilder.MediaPlan, timescale: UInt32, track: CastDanmakuTrack) {
        self.track = track
        var ends = [0.0]
        var lines = ["#EXTM3U", "#EXT-X-VERSION:7", "#EXT-X-TARGETDURATION:\(plan.targetDuration)",
                     "#EXT-X-PLAYLIST-TYPE:VOD", "#EXT-X-MEDIA-SEQUENCE:0"]
        for (index, entry) in plan.entries.enumerated() {
            let duration = Double(entry.durationTicks) / Double(max(1, timescale))
            ends.append(ends[index] + duration)
            lines.append(String(format: "#EXTINF:%.6f,", locale: Locale(identifier: "en_US_POSIX"), duration))
            lines.append("danmaku/\(index).vtt")
        }
        boundaries = ends
        manifest = lines.joined(separator: "\n") + "\n#EXT-X-ENDLIST\n"
    }

    func segment(_ index: Int) async -> Data? {
        guard index >= 0, index < boundaries.count - 1 else { return nil }
        return await track.webVTT(from: boundaries[index], to: boundaries[index + 1], duration: boundaries[boundaries.count - 1])
    }
}

/// Build at most one pair of short lines per three seconds. Cache only the
/// current six-minute Bilibili page and its neighbours, even in long videos.
actor CastDanmakuTrack {
    typealias Loader = @Sendable (Int64) async -> [DanmakuItemDTO]
    private let load: Loader
    private let blockLevel: Int32
    private var pages: [Int64: Task<[Int: [String]], Never>] = [:]

    init(blockLevel: Int, load: @escaping Loader) {
        self.blockLevel = Int32(clamping: blockLevel)
        self.load = load
    }

    private func page(_ index: Int64) async -> [Int: [String]] {
        if let task = pages[index] { return await task.value }
        let task = Task { [load, blockLevel] in
            let items = await load(index)
            let start = Int(index - 1) * 360
            var lines: [Int: [String]] = [:]
            for item in items {
                let time = Double(item.timeSec)
                guard time >= Double(start), time < Double(start + 360), (1...6).contains(item.mode),
                      !item.hasWeight || item.isSelf || item.weight >= blockLevel else { continue }
                let slot = Int(time) / 3 * 3
                guard lines[slot, default: []].count < 2 else { continue }
                let text = item.text.components(separatedBy: CharacterSet.controlCharacters.union(.newlines))
                    .joined(separator: " ").trimmingCharacters(in: .whitespaces)
                let short = String(text.prefix(24))
                guard !short.isEmpty, !lines[slot, default: []].contains(short) else { continue }
                lines[slot, default: []].append(short)
            }
            return lines
        }
        pages = pages.filter { abs($0.key - index) <= 1 }
        pages[index] = task
        return await task.value
    }

    func webVTT(from start: Double, to end: Double, duration: Double) async -> Data {
        var output = "WEBVTT\nX-TIMESTAMP-MAP=LOCAL:00:00:00.000,MPEGTS:0\n\n"
        for slot in stride(from: Int(start) / 3 * 3, to: Int(ceil(end)), by: 3) {
            let lines = await page(Int64(slot / 360 + 1))
            guard let texts = lines[slot], !texts.isEmpty else { continue }
            let stop = min(Double(slot + 3), duration)
            let body = texts.joined(separator: "\n")
                .replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;")
            output += "\(Self.timestamp(Double(slot))) --> \(Self.timestamp(stop)) line:8% align:center\n\(body)\n\n"
        }
        return Data(output.utf8)
    }

    private static func timestamp(_ seconds: Double) -> String {
        let ms = Int((seconds * 1000).rounded())
        return String(format: "%02d:%02d:%02d.%03d", ms / 3600000, ms / 60000 % 60, ms / 1000 % 60, ms % 1000)
    }
}
