import Foundation

// MARK: - Live

public struct LiveFeedItemDTO: Decodable, Identifiable, Hashable {
    public var id: Int64 { roomID }
    public let roomID: Int64
    public let uid: Int64
    public let title: String
    public let cover: String
    public let systemCover: String
    public let uname: String
    public let face: String
    public let areaName: String
    public let watchedLabel: String
    public let isFollowed: Bool

    enum CodingKeys: String, CodingKey {
        case uid, title, cover, uname, face
        case roomID = "room_id"
        case systemCover = "system_cover"
        case areaName = "area_name"
        case watchedLabel = "watched_label"
        case isFollowed = "is_followed"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        roomID = try c.decodeIfPresent(Int64.self, forKey: .roomID) ?? 0
        uid = try c.decodeIfPresent(Int64.self, forKey: .uid) ?? 0
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        cover = try c.decodeIfPresent(String.self, forKey: .cover) ?? ""
        systemCover = try c.decodeIfPresent(String.self, forKey: .systemCover) ?? ""
        uname = try c.decodeIfPresent(String.self, forKey: .uname) ?? ""
        face = try c.decodeIfPresent(String.self, forKey: .face) ?? ""
        areaName = try c.decodeIfPresent(String.self, forKey: .areaName) ?? ""
        watchedLabel = try c.decodeIfPresent(String.self, forKey: .watchedLabel) ?? ""
        isFollowed = try c.decodeIfPresent(Bool.self, forKey: .isFollowed) ?? false
    }
}

public struct LiveFeedPageDTO: Decodable {
    public let items: [LiveFeedItemDTO]
    public let hasMore: Bool
    enum CodingKeys: String, CodingKey {
        case items
        case hasMore = "has_more"
    }
}

public struct LiveQualityDTO: Decodable, Hashable, Identifiable {
    public var id: Int64 { qn }
    public let qn: Int64
    public let label: String
}

public struct LiveRoomInfoDTO: Decodable, Hashable {
    public let roomID: Int64
    public let uid: Int64
    public let title: String
    public let cover: String
    public let anchorName: String
    public let anchorFace: String
    public let watchedLabel: String
    public let liveStatus: Int64
    public let liveTime: Int64

    enum CodingKeys: String, CodingKey {
        case uid, title, cover
        case roomID = "room_id"
        case anchorName = "anchor_name"
        case anchorFace = "anchor_face"
        case watchedLabel = "watched_label"
        case liveStatus = "live_status"
        case liveTime = "live_time"
    }
}

public struct LivePlayUrlDTO: Decodable {
    public let url: String
    public let quality: Int64
    public let acceptQuality: [LiveQualityDTO]
    public let liveStatus: Int64

    enum CodingKeys: String, CodingKey {
        case url, quality
        case acceptQuality = "accept_quality"
        case liveStatus = "live_status"
    }
}

public struct LiveDanmakuHostDTO: Decodable, Hashable {
    public let host: String
    public let port: Int64
    public let wsPort: Int64
    public let wssPort: Int64

    enum CodingKeys: String, CodingKey {
        case host, port
        case wsPort = "ws_port"
        case wssPort = "wss_port"
    }
}

public struct LiveDanmakuInfoDTO: Decodable {
    public let token: String
    public let hostList: [LiveDanmakuHostDTO]

    enum CodingKeys: String, CodingKey {
        case token
        case hostList = "host_list"
    }
}

public struct LiveDanmakuMessageDTO: Decodable, Identifiable, Hashable {
    public let id: String
    public let uid: Int64
    public let name: String
    public let text: String
    public let isSelf: Bool
    public let emotes: [ReplyEmoteDTO]

    enum CodingKeys: String, CodingKey {
        case id
        case uid
        case name
        case text
        case isSelf = "is_self"
        case emotes
    }

    public init(id: String, uid: Int64, name: String, text: String, isSelf: Bool, emotes: [ReplyEmoteDTO] = []) {
        self.id = id
        self.uid = uid
        self.name = name
        self.text = text
        self.isSelf = isSelf
        self.emotes = emotes
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        uid = try c.decode(Int64.self, forKey: .uid)
        name = try c.decode(String.self, forKey: .name)
        text = try c.decode(String.self, forKey: .text)
        isSelf = try c.decodeIfPresent(Bool.self, forKey: .isSelf) ?? false
        emotes = try c.decodeIfPresent([ReplyEmoteDTO].self, forKey: .emotes) ?? []
    }
}

public struct LiveDanmakuHistoryDTO: Decodable {
    public let items: [LiveDanmakuMessageDTO]
}
