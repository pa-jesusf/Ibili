import Foundation

public struct PlayUrlVolumeDTO: Codable, Equatable {
    public let measuredI: Double?
    public let measuredLra: Double?
    public let measuredTp: Double?
    public let measuredThreshold: Double?
    public let targetOffset: Double?
    public let targetI: Double?
    public let targetTp: Double?

    public init(
        measuredI: Double?,
        measuredLra: Double? = nil,
        measuredTp: Double? = nil,
        measuredThreshold: Double? = nil,
        targetOffset: Double? = nil,
        targetI: Double? = nil,
        targetTp: Double? = nil
    ) {
        self.measuredI = measuredI
        self.measuredLra = measuredLra
        self.measuredTp = measuredTp
        self.measuredThreshold = measuredThreshold
        self.targetOffset = targetOffset
        self.targetI = targetI
        self.targetTp = targetTp
    }

    enum CodingKeys: String, CodingKey {
        case measuredI = "measured_i"
        case measuredLra = "measured_lra"
        case measuredTp = "measured_tp"
        case measuredThreshold = "measured_threshold"
        case targetOffset = "target_offset"
        case targetI = "target_i"
        case targetTp = "target_tp"
    }
}

struct VideoVariantDTO: Decodable {
    let quality: Int64
    let urls: [String]
    let codec: String
    let width: Int?
    let height: Int?
    let fps: String?
    let range: String?
    let head: UInt64?
}

public struct PlayUrlDTO: Codable {
    // Transient signed alternatives are never archived into the offline library.
    private(set) var variants: [VideoVariantDTO] = []
    private(set) var videoHead: UInt64?
    private(set) var audioHead: UInt64?

    func selecting(_ qn: Int64) -> PlayUrlDTO? {
        if quality == qn { return self }
        guard let other = variants.first(where: { $0.quality == qn }), let first = other.urls.first else { return nil }
        var selected = PlayUrlDTO(url: first, audioUrl: audioUrl, format: format,
            streamType: streamType, quality: qn, durationMs: durationMs,
            backupUrls: Array(other.urls.dropFirst()), audioBackupUrls: audioBackupUrls,
            acceptQuality: acceptQuality, acceptDescription: acceptDescription,
            videoCodec: other.codec, audioCodec: audioCodec, videoWidth: other.width, videoHeight: other.height,
            videoFrameRate: other.fps, videoRange: other.range, debugMessage: debugMessage,
            audioQuality: audioQuality, audioQualityLabel: audioQualityLabel,
            acceptAudioQuality: acceptAudioQuality, acceptAudioDescription: acceptAudioDescription,
            lastPlayTimeMs: lastPlayTimeMs, lastPlayCid: lastPlayCid, volume: volume,
            subtitles: subtitles, viewPoints: viewPoints, interaction: interaction)
        selected.videoHead = other.head
        selected.audioHead = audioHead
        return selected
    }

    public let interaction: InteractiveVideoInfoDTO?
    public let url: String
    public let audioUrl: String?
    public let format: String
    public let streamType: String
    public let quality: Int64
    public let durationMs: Int64
    public let backupUrls: [String]
    public let audioBackupUrls: [String]
    public let acceptQuality: [Int64]
    public let acceptDescription: [String]
    /// RFC6381 codec string for the video track (e.g. `"avc1.640032"`,
    /// `"hvc1.2.4.L150.B0"`). Empty string when unknown (legacy `durl`
    /// MP4 path). Forwarded into the local HLS master playlist's
    /// `CODECS` attribute so AVPlayer can dispatch to the correct
    /// decoder pipeline (HEVC Main10 / HDR) before fetching segments.
    public let videoCodec: String
    /// RFC6381 codec string for the audio track (e.g. `"mp4a.40.2"`,
    /// `"ec-3"`). Empty when there is no separate audio track or the
    /// upstream omitted it.
    public let audioCodec: String
    public let videoWidth: Int?
    public let videoHeight: Int?
    public let videoFrameRate: String?
    public let videoRange: String?
    public let debugMessage: String?
    public let audioQuality: Int64
    public let audioQualityLabel: String
    public let acceptAudioQuality: [Int64]
    public let acceptAudioDescription: [String]
    /// Bilibili's optional per-video loudness analysis.
    public let volume: PlayUrlVolumeDTO?
    /// Server-recorded resume position for this cid, in milliseconds.
    /// Zero when the account has no history for the cid (or playback
    /// is anonymous). The player seeks to it on first ready.
    public let lastPlayTimeMs: Int64
    /// Server's preferred resume cid for the same aid — set when the
    /// last watch was on a different page. Currently exposed but not
    /// auto-followed.
    public let lastPlayCid: Int64
    public let subtitles: [VideoSubtitleDTO]
    public let viewPoints: [VideoViewPointDTO]

    public init(
        url: String,
        audioUrl: String?,
        format: String,
        streamType: String,
        quality: Int64,
        durationMs: Int64,
        backupUrls: [String],
        audioBackupUrls: [String],
        acceptQuality: [Int64],
        acceptDescription: [String],
        videoCodec: String,
        audioCodec: String,
        videoWidth: Int?,
        videoHeight: Int?,
        videoFrameRate: String?,
        videoRange: String?,
        debugMessage: String?,
        audioQuality: Int64,
        audioQualityLabel: String,
        acceptAudioQuality: [Int64],
        acceptAudioDescription: [String],
        lastPlayTimeMs: Int64,
        lastPlayCid: Int64,
        volume: PlayUrlVolumeDTO? = nil,
        subtitles: [VideoSubtitleDTO] = [],
        viewPoints: [VideoViewPointDTO] = [],
        interaction: InteractiveVideoInfoDTO? = nil
    ) {
        self.url = url
        self.audioUrl = audioUrl
        self.format = format
        self.streamType = streamType
        self.quality = quality
        self.durationMs = durationMs
        self.backupUrls = backupUrls
        self.audioBackupUrls = audioBackupUrls
        self.acceptQuality = acceptQuality
        self.acceptDescription = acceptDescription
        self.videoCodec = videoCodec
        self.audioCodec = audioCodec
        self.videoWidth = videoWidth
        self.videoHeight = videoHeight
        self.videoFrameRate = videoFrameRate
        self.videoRange = videoRange
        self.debugMessage = debugMessage
        self.audioQuality = audioQuality
        self.audioQualityLabel = audioQualityLabel
        self.acceptAudioQuality = acceptAudioQuality
        self.acceptAudioDescription = acceptAudioDescription
        self.volume = volume
        self.lastPlayTimeMs = lastPlayTimeMs
        self.lastPlayCid = lastPlayCid
        self.subtitles = subtitles
        self.viewPoints = viewPoints
        self.interaction = interaction
    }
    enum CodingKeys: String, CodingKey {
        case url, format, quality, variants
        case videoHead = "video_head"
        case audioHead = "audio_head"
        case audioUrl = "audio_url"
        case streamType = "stream_type"
        case durationMs = "duration_ms"
        case backupUrls = "backup_urls"
        case audioBackupUrls = "audio_backup_urls"
        case acceptQuality = "accept_quality"
        case acceptDescription = "accept_description"
        case videoCodec = "video_codec"
        case audioCodec = "audio_codec"
        case videoWidth = "video_width"
        case videoHeight = "video_height"
        case videoFrameRate = "video_frame_rate"
        case videoRange = "video_range"
        case debugMessage = "debug_message"
        case audioQuality = "audio_quality"
        case audioQualityLabel = "audio_quality_label"
        case acceptAudioQuality = "accept_audio_quality"
        case acceptAudioDescription = "accept_audio_description"
        case volume
        case lastPlayTimeMs = "last_play_time_ms"
        case lastPlayCid = "last_play_cid"
        case subtitles
        case viewPoints = "view_points"
        case interaction
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        url = try c.decode(String.self, forKey: .url)
        audioUrl = try c.decodeIfPresent(String.self, forKey: .audioUrl)
        format = try c.decode(String.self, forKey: .format)
        streamType = try c.decode(String.self, forKey: .streamType)
        quality = try c.decode(Int64.self, forKey: .quality)
        durationMs = try c.decode(Int64.self, forKey: .durationMs)
        backupUrls = try c.decodeIfPresent([String].self, forKey: .backupUrls) ?? []
        audioBackupUrls = try c.decodeIfPresent([String].self, forKey: .audioBackupUrls) ?? []
        acceptQuality = try c.decodeIfPresent([Int64].self, forKey: .acceptQuality) ?? []
        acceptDescription = try c.decodeIfPresent([String].self, forKey: .acceptDescription) ?? []
        videoCodec = try c.decodeIfPresent(String.self, forKey: .videoCodec) ?? ""
        audioCodec = try c.decodeIfPresent(String.self, forKey: .audioCodec) ?? ""
        if let width = try c.decodeIfPresent(Int.self, forKey: .videoWidth), width > 0 {
            videoWidth = width
        } else {
            videoWidth = nil
        }
        if let height = try c.decodeIfPresent(Int.self, forKey: .videoHeight), height > 0 {
            videoHeight = height
        } else {
            videoHeight = nil
        }
        videoFrameRate = try c.decodeIfPresent(String.self, forKey: .videoFrameRate)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .nilIfEmpty
        videoRange = try c.decodeIfPresent(String.self, forKey: .videoRange)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .nilIfEmpty
        debugMessage = try c.decodeIfPresent(String.self, forKey: .debugMessage)
        audioQuality = try c.decodeIfPresent(Int64.self, forKey: .audioQuality) ?? 0
        audioQualityLabel = try c.decodeIfPresent(String.self, forKey: .audioQualityLabel) ?? ""
        acceptAudioQuality = try c.decodeIfPresent([Int64].self, forKey: .acceptAudioQuality) ?? []
        acceptAudioDescription = try c.decodeIfPresent([String].self, forKey: .acceptAudioDescription) ?? []
        volume = try c.decodeIfPresent(PlayUrlVolumeDTO.self, forKey: .volume)
        lastPlayTimeMs = try c.decodeIfPresent(Int64.self, forKey: .lastPlayTimeMs) ?? 0
        lastPlayCid = try c.decodeIfPresent(Int64.self, forKey: .lastPlayCid) ?? 0
        subtitles = try c.decodeIfPresent([VideoSubtitleDTO].self, forKey: .subtitles) ?? []
        viewPoints = try c.decodeIfPresent([VideoViewPointDTO].self, forKey: .viewPoints) ?? []
        variants = try c.decodeIfPresent([VideoVariantDTO].self, forKey: .variants) ?? []
        videoHead = try c.decodeIfPresent(UInt64.self, forKey: .videoHead)
        audioHead = try c.decodeIfPresent(UInt64.self, forKey: .audioHead)
        interaction = try c.decodeIfPresent(InteractiveVideoInfoDTO.self, forKey: .interaction)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(url, forKey: .url)
        try c.encodeIfPresent(audioUrl, forKey: .audioUrl)
        try c.encode(format, forKey: .format)
        try c.encode(streamType, forKey: .streamType)
        try c.encode(quality, forKey: .quality)
        try c.encode(durationMs, forKey: .durationMs)
        try c.encode(backupUrls, forKey: .backupUrls)
        try c.encode(audioBackupUrls, forKey: .audioBackupUrls)
        try c.encode(acceptQuality, forKey: .acceptQuality)
        try c.encode(acceptDescription, forKey: .acceptDescription)
        try c.encode(videoCodec, forKey: .videoCodec)
        try c.encode(audioCodec, forKey: .audioCodec)
        try c.encodeIfPresent(videoWidth, forKey: .videoWidth)
        try c.encodeIfPresent(videoHeight, forKey: .videoHeight)
        try c.encodeIfPresent(videoFrameRate, forKey: .videoFrameRate)
        try c.encodeIfPresent(videoRange, forKey: .videoRange)
        try c.encodeIfPresent(debugMessage, forKey: .debugMessage)
        try c.encode(audioQuality, forKey: .audioQuality)
        try c.encode(audioQualityLabel, forKey: .audioQualityLabel)
        try c.encode(acceptAudioQuality, forKey: .acceptAudioQuality)
        try c.encode(acceptAudioDescription, forKey: .acceptAudioDescription)
        try c.encodeIfPresent(volume, forKey: .volume)
        try c.encode(lastPlayTimeMs, forKey: .lastPlayTimeMs)
        try c.encode(lastPlayCid, forKey: .lastPlayCid)
        try c.encode(subtitles, forKey: .subtitles)
        try c.encode(viewPoints, forKey: .viewPoints)
        try c.encodeIfPresent(interaction, forKey: .interaction)
    }

    public func replacingLocalMediaURLs(videoURL: URL, audioURL: URL?) -> PlayUrlDTO {
        PlayUrlDTO(
            url: videoURL.absoluteString,
            audioUrl: audioURL?.absoluteString,
            format: format,
            streamType: "offline_\(streamType)",
            quality: quality,
            durationMs: durationMs,
            backupUrls: [],
            audioBackupUrls: [],
            acceptQuality: acceptQuality,
            acceptDescription: acceptDescription,
            videoCodec: videoCodec,
            audioCodec: audioURL == nil ? "" : audioCodec,
            videoWidth: videoWidth,
            videoHeight: videoHeight,
            videoFrameRate: videoFrameRate,
            videoRange: videoRange,
            debugMessage: debugMessage,
            audioQuality: audioURL == nil ? 0 : audioQuality,
            audioQualityLabel: audioURL == nil ? "" : audioQualityLabel,
            acceptAudioQuality: acceptAudioQuality,
            acceptAudioDescription: acceptAudioDescription,
            lastPlayTimeMs: 0,
            lastPlayCid: lastPlayCid,
            volume: volume,
            subtitles: subtitles,
            viewPoints: viewPoints,
            interaction: interaction
        )
    }
}

public struct VideoSubtitleDTO: Codable, Identifiable, Hashable {
    public var id: String { "\(lan)|\(subtitleUrl)|\(subtitleUrlV2)" }
    public let lan: String
    public let lanDoc: String
    public let subtitleUrl: String
    public let subtitleUrlV2: String
    public let isAI: Bool

    enum CodingKeys: String, CodingKey {
        case lan
        case lanDoc = "lan_doc"
        case subtitleUrl = "subtitle_url"
        case subtitleUrlV2 = "subtitle_url_v2"
        case isAI = "is_ai"
    }
}

public struct VideoViewPointDTO: Codable, Identifiable, Hashable {
    public var id: String { "\(fromSec)-\(toSec)-\(content)" }
    public let kind: Int64
    public let fromSec: Int64
    public let toSec: Int64
    public let content: String
    public let imageUrl: String

    enum CodingKeys: String, CodingKey {
        case kind
        case fromSec = "from_sec"
        case toSec = "to_sec"
        case content
        case imageUrl = "image_url"
    }
}

public struct SubtitleTrackDTO: Codable, Hashable {
    public let items: [SubtitleCueDTO]
}

public struct SubtitleCueDTO: Codable, Hashable, Identifiable {
    public var id: String { "\(fromSec)-\(toSec)-\(content)" }
    public let fromSec: Double
    public let toSec: Double
    public let content: String
}

struct SubtitleResponseDTO: Decodable {
    let body: [SubtitleBodyDTO]

    enum CodingKeys: String, CodingKey {
        case body
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        body = try c.decodeIfPresent([SubtitleBodyDTO].self, forKey: .body) ?? []
    }
}

struct SubtitleBodyDTO: Decodable {
    let from: Double
    let to: Double
    let content: String
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

public struct PackagingOfflineBuildDTO: Decodable {
    public let diagnosticsDirectory: String
    public let workspaceRootDirectory: String
    public let masterPlaylistPath: String
    public let videoPlaylistPath: String
    public let audioPlaylistPath: String?
    public let streamManifestPath: String
    public let authoringSummaryPath: String
    public let sourceKind: String
    public let hasAudio: Bool
    public let startupReady: Bool
    public let stagedFiles: [String]
    public let generatedFiles: [String]
    public let warnings: [String]

    enum CodingKeys: String, CodingKey {
        case diagnosticsDirectory = "diagnostics_dir"
        case workspaceRootDirectory = "workspace_root_dir"
        case masterPlaylistPath = "master_playlist_path"
        case videoPlaylistPath = "video_playlist_path"
        case audioPlaylistPath = "audio_playlist_path"
        case streamManifestPath = "stream_manifest_path"
        case authoringSummaryPath = "authoring_summary_path"
        case sourceKind = "source_kind"
        case hasAudio = "has_audio"
        case startupReady = "startup_ready"
        case stagedFiles = "staged_files"
        case generatedFiles = "generated_files"
        case warnings
    }
}

public struct OfflinePlayUrlDTO: Decodable {
    public let play: PlayUrlDTO
    public let losslessContainerCandidates: [String]
    public let canLosslessRemux: Bool
    public let losslessNote: String

    enum CodingKeys: String, CodingKey {
        case losslessContainerCandidates = "lossless_container_candidates"
        case canLosslessRemux = "can_lossless_remux"
        case losslessNote = "lossless_note"
    }

    public init(from decoder: Decoder) throws {
        play = try PlayUrlDTO(from: decoder)
        let c = try decoder.container(keyedBy: CodingKeys.self)
        losslessContainerCandidates = try c.decodeIfPresent([String].self, forKey: .losslessContainerCandidates) ?? ["mp4", "m4v", "mov"]
        canLosslessRemux = try c.decodeIfPresent(Bool.self, forKey: .canLosslessRemux) ?? false
        losslessNote = try c.decodeIfPresent(String.self, forKey: .losslessNote) ?? ""
    }
}

public struct DanmakuItemDTO: Codable {
    public let timeSec: Float
    public let mode: Int32
    public let color: UInt32
    public let fontSize: Int32
    public let text: String
    public let weight: Int32
    public let hasWeight: Bool
    public let midHash: String
    public let likeCount: Int64
    public let colorful: Int32
    public let count: Int32
    public let isSelf: Bool
    enum CodingKeys: String, CodingKey {
        case timeSec = "time_sec"
        case mode
        case color
        case fontSize = "font_size"
        case text
        case weight
        case hasWeight = "has_weight"
        case midHash = "mid_hash"
        case likeCount = "like_count"
        case colorful
        case count
        case isSelf = "is_self"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        timeSec = try c.decode(Float.self, forKey: .timeSec)
        mode = try c.decode(Int32.self, forKey: .mode)
        color = try c.decode(UInt32.self, forKey: .color)
        fontSize = try c.decode(Int32.self, forKey: .fontSize)
        text = try c.decode(String.self, forKey: .text)
        weight = try c.decodeIfPresent(Int32.self, forKey: .weight) ?? 0
        hasWeight = try c.decodeIfPresent(Bool.self, forKey: .hasWeight) ?? false
        midHash = try c.decodeIfPresent(String.self, forKey: .midHash) ?? ""
        likeCount = try c.decodeIfPresent(Int64.self, forKey: .likeCount) ?? 0
        colorful = try c.decodeIfPresent(Int32.self, forKey: .colorful) ?? 0
        count = try c.decodeIfPresent(Int32.self, forKey: .count) ?? 0
        isSelf = try c.decodeIfPresent(Bool.self, forKey: .isSelf) ?? false
    }

    /// Memberwise convenience init for synthesizing local-echo bullets
    /// after a successful send. Defaults match the wire-format zeros so
    /// callers only have to fill in the user-visible fields.
    public init(
        timeSec: Float,
        mode: Int32,
        color: UInt32,
        fontSize: Int32,
        text: String,
        weight: Int32 = 0,
        hasWeight: Bool = false,
        midHash: String = "",
        likeCount: Int64 = 0,
        colorful: Int32 = 0,
        count: Int32 = 0,
        isSelf: Bool = false
    ) {
        self.timeSec = timeSec
        self.mode = mode
        self.color = color
        self.fontSize = fontSize
        self.text = text
        self.weight = weight
        self.hasWeight = hasWeight
        self.midHash = midHash
        self.likeCount = likeCount
        self.colorful = colorful
        self.count = count
        self.isSelf = isSelf
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(timeSec, forKey: .timeSec)
        try c.encode(mode, forKey: .mode)
        try c.encode(color, forKey: .color)
        try c.encode(fontSize, forKey: .fontSize)
        try c.encode(text, forKey: .text)
        try c.encode(weight, forKey: .weight)
        try c.encode(hasWeight, forKey: .hasWeight)
        try c.encode(midHash, forKey: .midHash)
        try c.encode(likeCount, forKey: .likeCount)
        try c.encode(colorful, forKey: .colorful)
        try c.encode(count, forKey: .count)
        try c.encode(isSelf, forKey: .isSelf)
    }
}

public struct DanmakuTrackDTO: Codable {
    public let items: [DanmakuItemDTO]
}
