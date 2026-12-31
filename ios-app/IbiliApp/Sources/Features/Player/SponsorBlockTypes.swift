import Foundation
import CryptoKit

enum SponsorServer {
    static let community = "https://bili-community-segments-pilot-20261205.young-heart-7bbd.workers.dev/community"

    /// Public mirrors used by BiCoBiCo's community-source implementation.
    /// They all expose the compatible SponsorBlock `/api/skipSegments`
    /// protocol. The two mirrors below are enabled for new installations.
    /// The remaining mirrors stay available in settings and can be enabled
    /// when a network can reach them reliably.
    static let knownMirrors = [
        "https://bsb.prts.cc",
        "https://bsb.mugendaimewtype.com",
        "https://120-25-171-215.sslip.io",
        "https://bsb.958008.xyz",
        "https://bsb.nekoha149.dpdns.org",
    ]
    static let defaultMirrors = [
        "https://bsb.prts.cc",
        "https://bsb.nekoha149.dpdns.org",
    ]

    static func normalize(_ input: String) -> String? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.contains(where: { $0.isWhitespace }), !text.contains("\\"),
              var parts = URLComponents(string: text), parts.scheme?.lowercased() == "https",
              let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil,
              parts.query == nil, parts.fragment == nil, parts.url != nil else { return nil }
        parts.scheme = "https"
        parts.host = host.lowercased()
        if let port = parts.port, !(1...65535).contains(port) { return nil }
        if parts.port == 443 { parts.port = nil }
        while parts.percentEncodedPath.hasSuffix("/") { parts.percentEncodedPath.removeLast() }
        let endpoint = "/api/skipSegments"
        if parts.percentEncodedPath.hasSuffix(endpoint) { parts.percentEncodedPath.removeLast(endpoint.count) }
        return parts.url?.standardized.absoluteString
    }

    static func digest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

struct SponsorSource: Codable, Equatable, Identifiable, Sendable {
    let address: String
    var enabled: Bool
    var id: String { address }

    static let builtInAddresses = [SponsorServer.community] + SponsorServer.knownMirrors
    static let defaultEnabled = [SponsorServer.community] + SponsorServer.defaultMirrors
    private static let storageKey = "ibili.sponsorBlock.sourceList"

    static func load(from defaults: UserDefaults) -> [Self] {
        if let data = defaults.data(forKey: storageKey) {
            // An explicitly empty list must stay empty across launches.
            return (try? JSONDecoder().decode([Self].self, from: data)) ?? []
        }
        // The old mirror list only included enabled entries. Preserve a custom
        // community URL, and keep the other built-ins available but switched off.
        let primary = defaults.string(forKey: "ibili.sponsorBlock.server") ?? SponsorServer.community
        let mirrors = defaults.string(forKey: "ibili.sponsorBlock.sources")?
            .split(whereSeparator: \.isNewline).map(String.init) ?? SponsorServer.defaultMirrors
        let enabled = ([primary] + mirrors).compactMap(SponsorServer.normalize)
        var seen = Set<String>()
        return (enabled + builtInAddresses).compactMap { address in
            guard seen.insert(address).inserted else { return nil }
            return Self(address: address, enabled: enabled.contains(address))
        }
    }

    static func save(_ sources: [Self], to defaults: UserDefaults) {
        guard let data = try? JSONEncoder().encode(sources) else { return }
        defaults.set(data, forKey: storageKey)
    }

    static func cacheID(for addresses: [String]) -> String {
        SponsorServer.digest(addresses.sorted().joined(separator: "\n"))
    }
}

struct SponsorVideoLabel: Decodable, Sendable {
    let bvid: String
    let category: SponsorCategory
}

struct SponsorLabelBucket: Decodable, Sendable {
    enum Status: String, Decodable { case supported, missing, unsupported }
    let status: Status
    var labels: [SponsorVideoLabel]?
}

enum SponsorCategory: String, Codable, CaseIterable, Identifiable, Sendable {
    case sponsor, selfpromo, interaction, intro, outro, preview, padding, filler, music_offtopic
    var id: String { rawValue }
    var label: String {
        switch self {
        case .sponsor: return "赞助广告"
        case .selfpromo: return "自我推广"
        case .interaction: return "求赞、关注等互动"
        case .intro: return "开场"
        case .outro: return "结尾"
        case .preview: return "预告与回顾"
        case .padding: return "无内容片段"
        case .filler: return "离题闲聊"
        case .music_offtopic: return "音乐中的非音乐片段"
        }
    }
    var defaultPolicy: SponsorSkipPolicy {
        switch self {
        case .sponsor: return .automatic
        case .interaction, .intro, .outro: return .manual
        default: return .disabled
        }
    }
}

enum SponsorSkipPolicy: String, Codable, CaseIterable, Identifiable, Sendable {
    case automatic, manual, disabled
    var id: String { rawValue }
    var label: String {
        switch self {
        case .automatic: return "自动跳过"
        case .manual: return "手动跳过"
        case .disabled: return "关闭"
        }
    }
}

struct SponsorConfiguration: Equatable, Sendable {
    var sourceServers = SponsorSource.defaultEnabled
    var enabled = true
    var showsNotification = true
    var policies: [SponsorCategory: SponsorSkipPolicy] = [:]
    var disabledVideos: Set<String> = []
    func policy(for category: SponsorCategory) -> SponsorSkipPolicy {
        policies[category] ?? category.defaultPolicy
    }
    func isEnabled(for bvid: String) -> Bool {
        enabled && !sourceServers.isEmpty && !disabledVideos.contains(bvid)
    }
}

struct SponsorVideoKey: Codable, Hashable, Sendable {
    let bvid: String
    let cid: Int64
    var isValid: Bool { cid > 0 && hasValidBVID }
    var hasValidBVID: Bool {
        bvid.count == 12 && bvid.hasPrefix("BV")
            && bvid.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) }
    }
    var fileName: String { "\(bvid)-\(cid).json" }
}

struct SponsorSegment: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let cid: Int64
    let category: SponsorCategory
    let start: Double
    let end: Double
    let videoDuration: Double
    enum CodingKeys: String, CodingKey {
        case id, cid, category, start, end
        case videoDuration = "video_duration"
    }
    func isValid(for key: SponsorVideoKey, duration: Double) -> Bool {
        cid == key.cid && !id.isEmpty && start.isFinite && end.isFinite
            && start >= 0 && end > start && duration.isFinite && duration > 0 && end <= duration
            && videoDuration.isFinite && videoDuration >= 0
            && (videoDuration == 0 || abs(duration - videoDuration) <= 2)
    }
    func contains(_ seconds: Double) -> Bool { seconds >= start && seconds < end }
    var timeLabel: String { "\(Self.timeLabel(start)) – \(Self.timeLabel(end))" }
    static func timeLabel(_ seconds: Double) -> String {
        let value = max(0, seconds)
        return String(format: "%d:%04.1f", Int(value / 60), value.truncatingRemainder(dividingBy: 60))
    }
}

struct SponsorAnnotations: Decodable, Sendable {
    let segments: [SponsorSegment]
    var fullLabel: SponsorCategory? = nil

    enum CodingKeys: String, CodingKey {
        case segments
        case fullLabel = "full_label"
    }
}

struct SponsorSnapshot: Codable, Equatable, Sendable {
    var sourceID: String? = nil
    let schemaVersion: Int
    let key: SponsorVideoKey
    let fetchedAt: Date
    let segments: [SponsorSegment]
    var fullLabel: SponsorCategory? = nil

    func isFresh(at date: Date) -> Bool {
        let age = date.timeIntervalSince(fetchedAt)
        return schemaVersion == 2 && age >= 0 && age < (segments.isEmpty && fullLabel == nil ? 15 * 60 : 60 * 60)
    }
}

struct SponsorInterval: Equatable {
    var start: Double
    var end: Double
    var segments: [SponsorSegment]
    var ids: Set<String> { Set(segments.map(\.id)) }
    func contains(_ seconds: Double) -> Bool { seconds >= start && seconds < end }
    var label: String { segments.first?.category.label ?? "标记片段" }
}

/// A playback pass ends when the playhead leaves an interval. Explicit seeks and
/// undo suppress only that pass, so a later replay can skip normally again.
struct SponsorTimeline {
    private(set) var automatic: [SponsorInterval] = []
    private(set) var manual: [SponsorInterval] = []
    private(set) var suppressed: Set<String> = []

    mutating func configure(segments: [SponsorSegment], configuration: SponsorConfiguration) {
        automatic = []
        manual = []
        for segment in segments.sorted(by: { $0.start < $1.start }) {
            let interval = SponsorInterval(start: segment.start, end: segment.end, segments: [segment])
            switch configuration.policy(for: segment.category) {
            case .automatic:
                if let last = automatic.last, interval.start <= last.end {
                    automatic[automatic.count - 1].end = max(last.end, interval.end)
                    automatic[automatic.count - 1].segments.append(segment)
                } else { automatic.append(interval) }
            case .manual: manual.append(interval)
            case .disabled: break
            }
        }
        suppressed.formIntersection(Set(segments.map(\.id)))
    }

    mutating func seekedByUser(to seconds: Double) {
        suppressed.formUnion(automatic.filter { $0.contains(seconds) }.flatMap { $0.ids })
    }

    mutating func updatePass(at seconds: Double) {
        let current = Set(automatic.filter { $0.contains(seconds) }.flatMap { $0.ids })
        suppressed.formIntersection(current)
    }

    func automaticInterval(at seconds: Double) -> SponsorInterval? {
        automatic.first { $0.contains(seconds) && $0.ids.isDisjoint(with: suppressed) }
    }

    func manualInterval(at seconds: Double) -> SponsorInterval? {
        let candidates = manual + automatic.filter { !$0.ids.isDisjoint(with: suppressed) }
        return candidates.filter { $0.contains(seconds) }.max { $0.end < $1.end }
    }

    var boundaries: [Double] {
        Array(Set((automatic + manual).flatMap { [$0.start, $0.end] })).sorted()
    }
}
