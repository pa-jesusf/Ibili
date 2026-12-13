import Foundation

// MARK: - Video detail (full view)

public struct VideoStatDTO: Codable, Hashable {
    public let view: Int64
    public let danmaku: Int64
    public let reply: Int64
    public let favorite: Int64
    public let coin: Int64
    public let share: Int64
    public let like: Int64
}

public struct VideoOwnerDTO: Codable, Hashable {
    public let mid: Int64
    public let name: String
    public let face: String
}

public struct VideoPageDTO: Codable, Hashable, Identifiable {
    public var id: Int64 { cid }
    public let cid: Int64
    public let page: Int32
    public let part: String
    public let durationSec: Int64
    public let firstFrame: String
    public let dimension: VideoDimensionDTO?
    enum CodingKeys: String, CodingKey {
        case cid, page, part, dimension
        case durationSec = "duration_sec"
        case firstFrame = "first_frame"
    }
}

public struct VideoDescNodeDTO: Codable, Hashable {
    /// 1 = plain text, 2 = at-user.
    public let kind: Int32
    public let rawText: String
    public let bizId: Int64
    enum CodingKeys: String, CodingKey {
        case kind = "kind"
        case rawText = "raw_text"
        case bizId = "biz_id"
    }
}

public struct VideoHonorDTO: Codable, Hashable {
    public let kind: Int32
    public let desc: String
}

public struct UgcSeasonEpisodeDTO: Codable, Hashable, Identifiable {
    public var id: Int64 { aid }
    public let episodeId: Int64
    public let aid: Int64
    public let bvid: String
    public let cid: Int64
    public let title: String
    public let cover: String
    public let durationSec: Int64
    enum CodingKeys: String, CodingKey {
        case episodeId = "id"
        case aid, bvid, cid, title, cover
        case durationSec = "duration_sec"
    }
}

public struct UgcSeasonSectionDTO: Codable, Hashable, Identifiable {
    public let id: Int64
    public let title: String
    public let episodes: [UgcSeasonEpisodeDTO]
}

public struct UgcSeasonDTO: Codable, Hashable, Identifiable {
    public let id: Int64
    public let title: String
    public let cover: String
    public let mid: Int64
    public let intro: String
    public let epCount: Int32
    public let sections: [UgcSeasonSectionDTO]
    enum CodingKeys: String, CodingKey {
        case id, title, cover, mid, intro, sections
        case epCount = "ep_count"
    }
}

public struct VideoViewDTO: Codable, Hashable {
    public var isInteractive: Bool? = nil
    public let aid: Int64
    public let bvid: String
    public let cid: Int64
    public let title: String
    public let cover: String
    public let desc: String
    public let descV2: [VideoDescNodeDTO]
    public let durationSec: Int64
    public let pubdate: Int64
    public let ctime: Int64
    public let videos: Int32
    public let stat: VideoStatDTO
    public let owner: VideoOwnerDTO
    public let pages: [VideoPageDTO]
    public internal(set) var tags: [String]
    public let honor: [VideoHonorDTO]
    public let ugcSeason: UgcSeasonDTO?
    public let redirectUrl: String

    enum CodingKeys: String, CodingKey {
        case aid, bvid, cid, title, cover, desc, videos, pubdate, ctime, stat, owner, pages, tags, honor
        case isInteractive = "is_interactive"
        case descV2 = "desc_v2"
        case durationSec = "duration_sec"
        case ugcSeason = "ugc_season"
        case redirectUrl = "redirect_url"
    }
}

public struct RelatedVideoItemDTO: Decodable, Identifiable, Hashable {
    public var id: Int64 { aid }
    public let aid: Int64
    public let bvid: String
    public let cid: Int64
    public let title: String
    public let cover: String
    public let author: String
    public let face: String
    public let mid: Int64
    public let durationSec: Int64
    public let play: Int64
    public let danmaku: Int64
    public let pubdate: Int64
    enum CodingKeys: String, CodingKey {
        case aid, bvid, cid, title, cover, author, face, mid, play, danmaku, pubdate
        case durationSec = "duration_sec"
    }
}
