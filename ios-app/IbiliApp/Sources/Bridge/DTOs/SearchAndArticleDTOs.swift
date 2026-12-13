import Foundation

// MARK: - Search

/// One video result from `/x/web-interface/wbi/search/type?search_type=video`.
/// Field set is a strict superset of `FeedItemDTO`, with extra `like` and
/// `pubdate` (unix seconds) for the search result row.
public struct SearchVideoItemDTO: Decodable, Identifiable, Hashable {
    public var id: Int64 { aid }
    public let aid: Int64
    public let bvid: String
    public let cid: Int64
    public let title: String
    public let cover: String
    public let author: String
    public let ownerMID: Int64
    public let durationSec: Int64
    public let play: Int64
    public let danmaku: Int64
    public let like: Int64
    /// Unix seconds. `0` means upstream did not provide a publish date.
    public let pubdate: Int64

    enum CodingKeys: String, CodingKey {
        case aid, bvid, cid, title, cover, author, play, danmaku, like, pubdate
        case ownerMID = "owner_mid"
        case durationSec = "duration_sec"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        aid = try c.decodeIfPresent(Int64.self, forKey: .aid) ?? 0
        bvid = try c.decodeIfPresent(String.self, forKey: .bvid) ?? ""
        cid = try c.decodeIfPresent(Int64.self, forKey: .cid) ?? 0
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        cover = try c.decodeIfPresent(String.self, forKey: .cover) ?? ""
        author = try c.decodeIfPresent(String.self, forKey: .author) ?? ""
        ownerMID = try c.decodeIfPresent(Int64.self, forKey: .ownerMID) ?? 0
        durationSec = try c.decodeIfPresent(Int64.self, forKey: .durationSec) ?? 0
        play = try c.decodeIfPresent(Int64.self, forKey: .play) ?? 0
        danmaku = try c.decodeIfPresent(Int64.self, forKey: .danmaku) ?? 0
        like = try c.decodeIfPresent(Int64.self, forKey: .like) ?? 0
        pubdate = try c.decodeIfPresent(Int64.self, forKey: .pubdate) ?? 0
    }
}

public struct SearchVideoPageDTO: Decodable {
    public let items: [SearchVideoItemDTO]
    public let numResults: Int64
    public let numPages: Int64
    enum CodingKeys: String, CodingKey {
        case items
        case numResults = "num_results"
        case numPages = "num_pages"
    }
}

public struct SearchLiveItemDTO: Decodable, Identifiable, Hashable {
    public var id: Int64 { roomID }
    public let roomID: Int64
    public let uid: Int64
    public let title: String
    public let cover: String
    public let uname: String
    public let face: String
    public let online: Int64
    public let areaName: String

    enum CodingKeys: String, CodingKey {
        case uid, title, cover, uname, face, online
        case roomID = "room_id"
        case areaName = "area_name"
    }
}

public struct SearchLivePageDTO: Decodable {
    public let items: [SearchLiveItemDTO]
    public let numResults: Int64
    public let numPages: Int64
    enum CodingKeys: String, CodingKey {
        case items
        case numResults = "num_results"
        case numPages = "num_pages"
    }
}

public struct SearchUserItemDTO: Decodable, Identifiable, Hashable {
    public var id: Int64 { mid }
    public let mid: Int64
    public let uname: String
    public let face: String
    public let sign: String
    public let fans: Int64
    public let videos: Int64
    public let level: Int32
    public let isLive: Bool
    public let roomID: Int64
    public let officialDesc: String

    enum CodingKeys: String, CodingKey {
        case mid, uname, face, sign, fans, videos, level
        case isLive = "is_live"
        case roomID = "room_id"
        case officialDesc = "official_desc"
    }
}

public struct SearchUserPageDTO: Decodable {
    public let items: [SearchUserItemDTO]
    public let numResults: Int64
    public let numPages: Int64
    enum CodingKeys: String, CodingKey {
        case items
        case numResults = "num_results"
        case numPages = "num_pages"
    }
}

public struct SearchArticleItemDTO: Decodable, Identifiable, Hashable {
    public let id: Int64
    public let title: String
    public let desc: String
    public let cover: String
    public let mid: Int64
    public let categoryName: String
    public let view: Int64
    public let like: Int64
    public let reply: Int64
    public let pubTime: Int64

    enum CodingKeys: String, CodingKey {
        case id, title, desc, cover, mid, view, like, reply
        case categoryName = "category_name"
        case pubTime = "pub_time"
    }
}

public struct SearchArticlePageDTO: Decodable {
    public let items: [SearchArticleItemDTO]
    public let numResults: Int64
    public let numPages: Int64
    enum CodingKeys: String, CodingKey {
        case items
        case numResults = "num_results"
        case numPages = "num_pages"
    }
}

public struct SearchPgcItemDTO: Decodable, Identifiable, Hashable, Sendable {
    public var id: Int64 { seasonID }
    public let seasonID: Int64
    public let mediaID: Int64
    public let title: String
    public let cover: String
    public let areas: String
    public let styles: String
    public let seasonType: Int64
    public let seasonTypeName: String
    public let score: String
    public let indexShow: String
    public let desc: String
    public let pubtime: Int64

    enum CodingKeys: String, CodingKey {
        case title, cover, areas, styles, score, desc, pubtime
        case seasonID = "season_id"
        case mediaID = "media_id"
        case seasonType = "season_type"
        case seasonTypeName = "season_type_name"
        case indexShow = "index_show"
    }
}

public struct SearchPgcPageDTO: Decodable {
    public let items: [SearchPgcItemDTO]
    public let numResults: Int64
    public let numPages: Int64
    enum CodingKeys: String, CodingKey {
        case items
        case numResults = "num_results"
        case numPages = "num_pages"
    }
}

public struct PgcEpisodeDTO: Codable, Hashable, Identifiable {
    public var id: Int64 { epID }
    public let epID: Int64
    public let aid: Int64
    public let bvid: String
    public let cid: Int64
    public let title: String
    public let longTitle: String
    public let cover: String
    public let durationSec: Int64
    public let pubTime: Int64
    public let badge: String

    enum CodingKeys: String, CodingKey {
        case aid, bvid, cid, title, cover, badge
        case epID = "ep_id"
        case longTitle = "long_title"
        case durationSec = "duration_sec"
        case pubTime = "pub_time"
    }
}

public struct PgcStatDTO: Codable, Hashable {
    public let view: Int64
    public let danmaku: Int64
    public let reply: Int64
    public let favorite: Int64
    public let coin: Int64
    public let share: Int64
    public let like: Int64
}

public struct PgcSeasonDTO: Codable, Hashable {
    public let seasonID: Int64
    public let mediaID: Int64
    public let title: String
    public let seasonTitle: String
    public let cover: String
    public let evaluate: String
    public let subtitle: String
    public let areas: [String]
    public let actors: String
    public let ratingScore: String
    public let newEpDesc: String
    public let seasonType: Int64
    public let upMID: Int64
    public let upName: String
    public let stat: PgcStatDTO
    public let episodes: [PgcEpisodeDTO]

    enum CodingKeys: String, CodingKey {
        case title, cover, evaluate, subtitle, areas, actors, stat, episodes
        case seasonID = "season_id"
        case mediaID = "media_id"
        case seasonTitle = "season_title"
        case ratingScore = "rating_score"
        case newEpDesc = "new_ep_desc"
        case seasonType = "season_type"
        case upMID = "up_mid"
        case upName = "up_name"
    }
}

// MARK: - Article / opus

public struct ArticleDetailDTO: Decodable, Hashable {
    public let id: String
    public let kind: String
    public let title: String
    public let summary: String
    public let cover: String
    public let author: ArticleAuthorDTO
    public let stat: ArticleStatDTO
    public let pubTs: Int64
    public let commentId: Int64
    public let commentType: Int32
    public let dynId: String
    public let url: String
    public let blocks: [ArticleBlockDTO]

    enum CodingKeys: String, CodingKey {
        case id, kind, title, summary, cover, author, stat, url, blocks
        case pubTs = "pub_ts"
        case commentId = "comment_id"
        case commentType = "comment_type"
        case dynId = "dyn_id"
    }
}

public struct ArticleAuthorDTO: Decodable, Hashable {
    public let mid: Int64
    public let name: String
    public let face: String
}

public struct ArticleStatDTO: Decodable, Hashable {
    public let view: Int64
    public let like: Int64
    public let reply: Int64
    public let favorite: Int64
    public let share: Int64
}

public struct ArticleImageDTO: Decodable, Hashable {
    public let url: String
    public let width: Int64
    public let height: Int64
}

public struct ArticleLinkCardDTO: Decodable, Hashable {
    public let title: String
    public let subtitle: String
    public let cover: String
    public let url: String
}

public struct ArticleBlockDTO: Decodable, Hashable, Identifiable {
    public var id: Int { hashValue }
    public let kind: String
    public let text: String
    public let richText: [ArticleRichNodeDTO]
    public let images: [ArticleImageDTO]
    public let linkCard: ArticleLinkCardDTO?
    public let codeLang: String

    enum CodingKeys: String, CodingKey {
        case kind, text, images
        case richText = "rich_text"
        case linkCard = "link_card"
        case codeLang = "code_lang"
    }
}

public struct ArticleRichNodeDTO: Decodable, Hashable, Identifiable {
    public var id: Int { hashValue }
    public let text: String
    public let url: String
    public let kind: String
    public let rid: String
    public let emojiURL: String
    public let bold: Bool
    public let italic: Bool
    public let strikethrough: Bool

    enum CodingKeys: String, CodingKey {
        case text, url, kind, rid, bold, italic, strikethrough
        case emojiURL = "emoji_url"
    }
}
