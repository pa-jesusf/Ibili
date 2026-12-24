import Foundation

// MARK: - DTOs mirrored from Rust core JSON output.

public struct SessionSnapshotDTO: Decodable {
    public let loggedIn: Bool
    public let mid: Int64
    public let expiresAtSecs: Int64
    enum CodingKeys: String, CodingKey {
        case loggedIn = "logged_in"
        case mid
        case expiresAtSecs = "expires_at_secs"
    }
}

public struct PersistedSessionDTO: Codable {
    public let accessToken: String
    public let refreshToken: String
    public let mid: Int64
    public let expiresAtSecs: Int64
    /// Web cookies (SESSDATA / bili_jct / DedeUserID …) returned by the TV
    /// QR poll. Required to authenticate `/x/player/wbi/playurl` and other
    /// web endpoints; absence caps playback at 480p (qn=64). Encoded as a
    /// JSON array of `[name, value]` pairs to match the Rust `Vec<(String,String)>`
    /// representation. Optional for back-compat with sessions saved before
    /// this field existed.
    public let webCookies: [[String]]?
    enum CodingKeys: String, CodingKey {
        case accessToken = "access_token"
        case refreshToken = "refresh_token"
        case mid
        case expiresAtSecs = "expires_at_secs"
        case webCookies = "web_cookies"
    }
}

public struct TvQrStartDTO: Decodable {
    public let authCode: String
    public let url: String
    enum CodingKeys: String, CodingKey {
        case authCode = "auth_code"
        case url
    }
}

public enum TvQrPollDTO: Decodable {
    case pending
    case scanned
    case expired
    case confirmed(PersistedSessionDTO)

    private enum CK: String, CodingKey { case state, session }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CK.self)
        let state = try c.decode(String.self, forKey: .state)
        switch state {
        case "pending": self = .pending
        case "scanned": self = .scanned
        case "expired": self = .expired
        case "confirmed":
            let s = try c.decode(PersistedSessionDTO.self, forKey: .session)
            self = .confirmed(s)
        default: self = .pending
        }
    }
}

public struct FeedPageDTO: Decodable {
    public let items: [FeedItemDTO]
    public let source: String
}

public struct FeedDislikeReasonDTO: Codable, Identifiable, Hashable {
    public let id: Int64
    public let name: String
    public let toast: String

    public init(id: Int64, name: String, toast: String = "") {
        self.id = id
        self.name = name
        self.toast = toast
    }
}

public struct VideoDimensionDTO: Codable, Hashable {
    public let width: Int64
    public let height: Int64

    public var isValid: Bool { width > 0 && height > 0 }
}

public struct FeedItemDTO: Codable, Identifiable, Hashable {
    public var id: Int64 { isPGC ? (epID > 0 ? epID : aid) : aid }
    public let aid: Int64
    public let bvid: String
    public let cid: Int64
    public let epID: Int64
    public let seasonID: Int64
    public let isPGC: Bool
    public let title: String
    public let cover: String
    public let author: String
    public let ownerMID: Int64
    public let durationSec: Int64
    public let play: Int64
    public let danmaku: Int64
    /// Unix seconds. `0` when upstream did not provide a publish date —
    /// the recommendation feed often omits it, search always carries it.
    public let pubdate: Int64
    public let isFollowed: Bool
    public let feedGoto: String
    public let feedID: Int64
    public let dislikeReasons: [FeedDislikeReasonDTO]
    public let feedbackReasons: [FeedDislikeReasonDTO]
    /// Explicit one-shot resume instruction. `0` intentionally suppresses
    /// account-level playurl progress and starts from the beginning.
    public let resumePositionMs: Int64?
    public let dimension: VideoDimensionDTO?
    public let linkSelection: VideoLinkSelection?
    // Navigation-only identity. Never populated from feed or deep-link input.
    var offlineEntryID: String? = nil

    enum CodingKeys: String, CodingKey {
        case aid, bvid, cid, title, cover, author, play, danmaku, pubdate
        case ownerMID = "owner_mid"
        case epID = "ep_id"
        case seasonID = "season_id"
        case isPGC = "is_pgc"
        case durationSec = "duration_sec"
        case isFollowed = "is_followed"
        case feedGoto = "feed_goto"
        case feedID = "feed_id"
        case dislikeReasons = "dislike_reasons"
        case feedbackReasons = "feedback_reasons"
        case resumePositionMs = "resume_position_ms"
        case linkSelection = "link_selection"
        case dimension
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        aid = try c.decode(Int64.self, forKey: .aid)
        bvid = try c.decodeIfPresent(String.self, forKey: .bvid) ?? ""
        cid = try c.decodeIfPresent(Int64.self, forKey: .cid) ?? 0
        epID = try c.decodeIfPresent(Int64.self, forKey: .epID) ?? 0
        seasonID = try c.decodeIfPresent(Int64.self, forKey: .seasonID) ?? 0
        isPGC = try c.decodeIfPresent(Bool.self, forKey: .isPGC) ?? false
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        cover = try c.decodeIfPresent(String.self, forKey: .cover) ?? ""
        author = try c.decodeIfPresent(String.self, forKey: .author) ?? ""
        ownerMID = try c.decodeIfPresent(Int64.self, forKey: .ownerMID) ?? 0
        durationSec = try c.decodeIfPresent(Int64.self, forKey: .durationSec) ?? 0
        play = try c.decodeIfPresent(Int64.self, forKey: .play) ?? 0
        danmaku = try c.decodeIfPresent(Int64.self, forKey: .danmaku) ?? 0
        pubdate = try c.decodeIfPresent(Int64.self, forKey: .pubdate) ?? 0
        isFollowed = try c.decodeIfPresent(Bool.self, forKey: .isFollowed) ?? false
        feedGoto = try c.decodeIfPresent(String.self, forKey: .feedGoto) ?? ""
        feedID = try c.decodeIfPresent(Int64.self, forKey: .feedID) ?? aid
        dislikeReasons = try c.decodeIfPresent([FeedDislikeReasonDTO].self, forKey: .dislikeReasons) ?? []
        feedbackReasons = try c.decodeIfPresent([FeedDislikeReasonDTO].self, forKey: .feedbackReasons) ?? []
        resumePositionMs = try c.decodeIfPresent(Int64.self, forKey: .resumePositionMs)
        dimension = try c.decodeIfPresent(VideoDimensionDTO.self, forKey: .dimension)
        linkSelection = try c.decodeIfPresent(VideoLinkSelection.self, forKey: .linkSelection)
    }

    /// Memberwise convenience init for synthetic feed items (related,
    /// season episodes, deep-link routing). Mirrors the wire format
    /// field order; `pubdate` defaults to 0 since these synthetic
    /// origins never carry a publish date.
    public init(
        aid: Int64, bvid: String, cid: Int64, title: String,
        cover: String, author: String, durationSec: Int64,
        play: Int64, danmaku: Int64, pubdate: Int64 = 0,
        isFollowed: Bool = false, epID: Int64 = 0,
        seasonID: Int64 = 0, isPGC: Bool = false,
        ownerMID: Int64 = 0,
        feedGoto: String = "",
        feedID: Int64 = 0,
        dislikeReasons: [FeedDislikeReasonDTO] = [],
        feedbackReasons: [FeedDislikeReasonDTO] = [],
        resumePositionMs: Int64? = nil,
        dimension: VideoDimensionDTO? = nil,
        linkSelection: VideoLinkSelection? = nil
    ) {
        self.aid = aid; self.bvid = bvid; self.cid = cid
        self.epID = epID; self.seasonID = seasonID; self.isPGC = isPGC
        self.title = title; self.cover = cover; self.author = author
        self.ownerMID = ownerMID
        self.durationSec = durationSec; self.play = play
        self.danmaku = danmaku; self.pubdate = pubdate
        self.isFollowed = isFollowed
        self.feedGoto = feedGoto
        self.feedID = feedID > 0 ? feedID : aid
        self.dislikeReasons = dislikeReasons
        self.feedbackReasons = feedbackReasons
        self.resumePositionMs = resumePositionMs
        self.dimension = dimension
        self.linkSelection = linkSelection
    }
}
