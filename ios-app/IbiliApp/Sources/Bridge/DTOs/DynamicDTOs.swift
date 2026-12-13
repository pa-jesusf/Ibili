import Foundation

// MARK: - Dynamic feed

public enum DynamicKindDTO: String, Decodable {
    case video, draw, word, forward, pgc, article, live
    case unsupported
}

public struct DynamicAuthorDTO: Decodable, Hashable {
    public let mid: Int64
    public let name: String
    public let face: String
    public let pubLabel: String
    public let pubTs: Int64
    enum CodingKeys: String, CodingKey {
        case mid, name, face
        case pubLabel = "pub_label"
        case pubTs = "pub_ts"
    }
}

public struct DynamicStatDTO: Decodable, Hashable {
    public let like: Int64
    public let comment: Int64
    public let forward: Int64
    public let liked: Bool

    public init(like: Int64, comment: Int64, forward: Int64, liked: Bool = false) {
        self.like = like
        self.comment = comment
        self.forward = forward
        self.liked = liked
    }

    private enum CodingKeys: String, CodingKey {
        case like, comment, forward, liked
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        like = try container.decodeIfPresent(Int64.self, forKey: .like) ?? 0
        comment = try container.decodeIfPresent(Int64.self, forKey: .comment) ?? 0
        forward = try container.decodeIfPresent(Int64.self, forKey: .forward) ?? 0
        liked = try container.decodeIfPresent(Bool.self, forKey: .liked) ?? false
    }
}

public struct DynamicVideoDTO: Decodable, Hashable {
    public let aid: Int64
    public let bvid: String
    public let cid: Int64
    public let epID: Int64
    public let seasonID: Int64
    public let isPGC: Bool
    public let title: String
    public let cover: String
    public let durationLabel: String
    public let statLabel: String
    public let playLabel: String
    public let danmakuLabel: String
    enum CodingKeys: String, CodingKey {
        case aid, bvid, cid, title, cover
        case epID = "ep_id"
        case seasonID = "season_id"
        case isPGC = "is_pgc"
        case durationLabel = "duration_label"
        case statLabel = "stat_label"
        case playLabel = "play_label"
        case danmakuLabel = "danmaku_label"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        aid = try c.decodeIfPresent(Int64.self, forKey: .aid) ?? 0
        bvid = try c.decodeIfPresent(String.self, forKey: .bvid) ?? ""
        cid = try c.decodeIfPresent(Int64.self, forKey: .cid) ?? 0
        epID = try c.decodeIfPresent(Int64.self, forKey: .epID) ?? 0
        seasonID = try c.decodeIfPresent(Int64.self, forKey: .seasonID) ?? 0
        isPGC = try c.decodeIfPresent(Bool.self, forKey: .isPGC) ?? false
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        cover = try c.decodeIfPresent(String.self, forKey: .cover) ?? ""
        durationLabel = try c.decodeIfPresent(String.self, forKey: .durationLabel) ?? ""
        statLabel = try c.decodeIfPresent(String.self, forKey: .statLabel) ?? ""
        playLabel = try c.decodeIfPresent(String.self, forKey: .playLabel) ?? ""
        danmakuLabel = try c.decodeIfPresent(String.self, forKey: .danmakuLabel) ?? ""
    }
}

public struct DynamicLiveDTO: Decodable, Hashable {
    public let roomID: Int64
    public let title: String
    public let cover: String
    public let areaName: String
    public let watchedLabel: String
    public let liveStatus: Int64

    public var isOpenable: Bool {
        roomID > 0
    }

    enum CodingKeys: String, CodingKey {
        case title, cover
        case roomID = "room_id"
        case areaName = "area_name"
        case watchedLabel = "watched_label"
        case liveStatus = "live_status"
    }
}

public struct DynamicArticleDTO: Decodable, Hashable {
    public let id: String
    public let kind: String
    public let title: String
    public let summary: String
    public let cover: String
    public let jumpURL: String
    public let commentId: Int64
    public let commentType: Int32

    enum CodingKeys: String, CodingKey {
        case id, kind, title, summary, cover
        case jumpURL = "jump_url"
        case commentId = "comment_id"
        case commentType = "comment_type"
    }
}

public struct DynamicImageDTO: Decodable, Hashable {
    public let url: String
    public let width: Int64
    public let height: Int64
}

public struct DynamicItemDTO: Decodable, Identifiable, Hashable {
    public var id: String { idStr }
    public let idStr: String
    public let kind: DynamicKindDTO
    public let author: DynamicAuthorDTO
    public let stat: DynamicStatDTO
    public let text: String
    public let video: DynamicVideoDTO?
    public let live: DynamicLiveDTO?
    public let article: DynamicArticleDTO?
    public let images: [DynamicImageDTO]
    public let commentId: Int64
    public let commentType: Int32
    /// One-level forward original; the wire layer flattens deeper
    /// nesting so we only carry a single optional indirection here.
    public let orig: DynamicItemRefDTO?

    enum CodingKeys: String, CodingKey {
        case kind, author, stat, text, video, live, article, images, orig
        case idStr = "id_str"
        case commentId = "comment_id"
        case commentType = "comment_type"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        idStr = try c.decode(String.self, forKey: .idStr)
        kind = (try? c.decode(DynamicKindDTO.self, forKey: .kind)) ?? .unsupported
        author = try c.decode(DynamicAuthorDTO.self, forKey: .author)
        stat = (try? c.decode(DynamicStatDTO.self, forKey: .stat)) ?? DynamicStatDTO(like: 0, comment: 0, forward: 0)
        text = (try? c.decode(String.self, forKey: .text)) ?? ""
        video = try? c.decodeIfPresent(DynamicVideoDTO.self, forKey: .video)
        live = try? c.decodeIfPresent(DynamicLiveDTO.self, forKey: .live)
        article = try? c.decodeIfPresent(DynamicArticleDTO.self, forKey: .article)
        images = (try? c.decodeIfPresent([DynamicImageDTO].self, forKey: .images)) ?? []
        commentId = (try? c.decode(Int64.self, forKey: .commentId)) ?? 0
        commentType = (try? c.decode(Int32.self, forKey: .commentType)) ?? 0
        orig = try? c.decodeIfPresent(DynamicItemRefDTO.self, forKey: .orig)
    }
}

/// Same shape as `DynamicItemDTO` minus the `orig` field (no
/// recursion). Splitting them avoids the infinite-type dance we'd
/// otherwise need for `DynamicItemDTO` to embed itself.
public struct DynamicItemRefDTO: Decodable, Hashable {
    public let idStr: String
    public let kind: DynamicKindDTO
    public let author: DynamicAuthorDTO
    public let stat: DynamicStatDTO
    public let text: String
    public let video: DynamicVideoDTO?
    public let live: DynamicLiveDTO?
    public let article: DynamicArticleDTO?
    public let images: [DynamicImageDTO]

    enum CodingKeys: String, CodingKey {
        case kind, author, stat, text, video, live, article, images
        case idStr = "id_str"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        idStr = try c.decode(String.self, forKey: .idStr)
        kind = (try? c.decode(DynamicKindDTO.self, forKey: .kind)) ?? .unsupported
        author = try c.decode(DynamicAuthorDTO.self, forKey: .author)
        stat = (try? c.decode(DynamicStatDTO.self, forKey: .stat)) ?? DynamicStatDTO(like: 0, comment: 0, forward: 0)
        text = (try? c.decode(String.self, forKey: .text)) ?? ""
        video = try? c.decodeIfPresent(DynamicVideoDTO.self, forKey: .video)
        live = try? c.decodeIfPresent(DynamicLiveDTO.self, forKey: .live)
        article = try? c.decodeIfPresent(DynamicArticleDTO.self, forKey: .article)
        images = (try? c.decodeIfPresent([DynamicImageDTO].self, forKey: .images)) ?? []
    }

    /// Memberwise init used by `DynamicFeedView` when projecting a
    /// fully-formed `DynamicItemDTO` into the (non-recursive) ref
    /// type for shared body rendering.
    public init(idStr: String, kind: DynamicKindDTO, author: DynamicAuthorDTO,
                stat: DynamicStatDTO, text: String,
                video: DynamicVideoDTO?, live: DynamicLiveDTO?, article: DynamicArticleDTO? = nil,
                images: [DynamicImageDTO]) {
        self.idStr = idStr
        self.kind = kind
        self.author = author
        self.stat = stat
        self.text = text
        self.video = video
        self.live = live
        self.article = article
        self.images = images
    }
}

public struct DynamicFeedPageDTO: Decodable {
    public let items: [DynamicItemDTO]
    public let offset: String
    public let hasMore: Bool
    public let updateBaseline: String
    public let updateNum: Int64
    enum CodingKeys: String, CodingKey {
        case items, offset
        case hasMore = "has_more"
        case updateBaseline = "update_baseline"
        case updateNum = "update_num"
    }
}

public struct SpaceArcItemDTO: Decodable, Identifiable, Hashable {
    public var id: Int64 { aid }
    public let aid: Int64
    public let bvid: String
    public let title: String
    public let cover: String
    public let author: String
    public let durationLabel: String
    public let play: Int64
    public let danmaku: Int64
    public let comment: Int64
    public let created: Int64
    enum CodingKeys: String, CodingKey {
        case aid, bvid, title, cover, author, play, danmaku, comment, created
        case durationLabel = "duration_label"
    }
}

public struct SpaceArcSearchPageDTO: Decodable {
    public let items: [SpaceArcItemDTO]
    public let count: Int64
    public let page: Int64
    public let pageSize: Int64
    enum CodingKeys: String, CodingKey {
        case items, count, page
        case pageSize = "page_size"
    }
}
