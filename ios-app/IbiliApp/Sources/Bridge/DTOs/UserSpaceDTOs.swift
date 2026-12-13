import Foundation

// MARK: - User space

public struct UserCardDTO: Decodable, Hashable {
    public let mid: Int64
    public let name: String
    public let face: String
    public let sign: String
    public let follower: Int64
    public let following: Int64
    public let archiveCount: Int64
    public let isFollowed: Bool
    public let relationEditable: Bool
    public let vipType: Int64
    public let vipStatus: Int64
    public let vipLabel: String

    enum CodingKeys: String, CodingKey {
        case mid, name, face, sign, follower, following
        case archiveCount = "archive_count"
        case isFollowed = "is_followed"
        case relationEditable = "relation_editable"
        case vipType = "vip_type"
        case vipStatus = "vip_status"
        case vipLabel = "vip_label"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        mid = try c.decode(Int64.self, forKey: .mid)
        name = try c.decode(String.self, forKey: .name)
        face = try c.decode(String.self, forKey: .face)
        sign = try c.decode(String.self, forKey: .sign)
        follower = try c.decode(Int64.self, forKey: .follower)
        following = try c.decode(Int64.self, forKey: .following)
        archiveCount = try c.decode(Int64.self, forKey: .archiveCount)
        isFollowed = try c.decodeIfPresent(Bool.self, forKey: .isFollowed) ?? false
        relationEditable = try c.decodeIfPresent(Bool.self, forKey: .relationEditable) ?? true
        vipType = try c.decode(Int64.self, forKey: .vipType)
        vipStatus = try c.decode(Int64.self, forKey: .vipStatus)
        vipLabel = try c.decode(String.self, forKey: .vipLabel)
    }
}

public struct UserLiveRoomDTO: Decodable, Hashable {
    public let roomID: Int64
    public let liveStatus: Int64
    public let title: String
    public let cover: String
    public let online: Int64
    public let url: String

    public var isLive: Bool {
        liveStatus == 1 && roomID > 0
    }

    enum CodingKeys: String, CodingKey {
        case title, cover, online, url
        case roomID = "room_id"
        case liveStatus = "live_status"
    }
}

public struct HistoryItemDTO: Decodable, Identifiable, Hashable {
    public var id: Int64 { aid }
    public var resumePositionMs: Int64 {
        guard progressSec > 0 else { return 0 }
        let (milliseconds, overflow) = progressSec.multipliedReportingOverflow(by: 1_000)
        return overflow ? Int64.max : milliseconds
    }
    public let aid: Int64
    public let bvid: String
    public let cid: Int64
    public let title: String
    public let cover: String
    public let author: String
    public let durationSec: Int64
    public let progressSec: Int64
    public let viewAt: Int64
    enum CodingKeys: String, CodingKey {
        case aid, bvid, cid, title, cover, author
        case durationSec = "duration_sec"
        case progressSec = "progress_sec"
        case viewAt = "view_at"
    }
}

public struct HistoryPageDTO: Decodable {
    public let items: [HistoryItemDTO]
    public let nextMax: Int64
    public let nextViewAt: Int64
    enum CodingKeys: String, CodingKey {
        case items
        case nextMax = "next_max"
        case nextViewAt = "next_view_at"
    }
}

public struct FavResourceItemDTO: Decodable, Identifiable, Hashable {
    /// A favorite folder can contain multiple parts of the same稿件. The
    /// diffable virtualized list needs the part identity, not just the aid,
    /// otherwise cells collide and later rows stop receiving taps.
    public var id: String { "\(aid):\(bvid):\(cid)" }
    public let aid: Int64
    public let bvid: String
    public let cid: Int64
    public let title: String
    public let cover: String
    public let author: String
    public let durationSec: Int64
    public let play: Int64
    public let danmaku: Int64
    public let pubdate: Int64
    enum CodingKeys: String, CodingKey {
        case aid, bvid, cid, title, cover, author, play, danmaku, pubdate
        case durationSec = "duration_sec"
    }
}

public struct FavResourcePageDTO: Decodable {
    public let items: [FavResourceItemDTO]
    public let hasMore: Bool
    enum CodingKeys: String, CodingKey {
        case items
        case hasMore = "has_more"
    }
}

public struct SubscriptionFolderDTO: Decodable, Identifiable, Hashable {
    public var id: Int64 { folderID }
    public let folderID: Int64
    public let fid: Int64
    public let mid: Int64
    public let title: String
    public let cover: String
    public let intro: String
    public let upperMid: Int64
    public let upperName: String
    public let mediaCount: Int64
    public let viewCount: Int64
    public let favState: Int64
    public let type: Int64

    enum CodingKeys: String, CodingKey {
        case folderID = "id"
        case fid, mid, title, cover, intro
        case upperMid = "upper_mid"
        case upperName = "upper_name"
        case mediaCount = "media_count"
        case viewCount = "view_count"
        case favState = "fav_state"
        case type
    }
}

public struct SubscriptionFolderPageDTO: Decodable {
    public let items: [SubscriptionFolderDTO]
    public let hasMore: Bool
    enum CodingKeys: String, CodingKey {
        case items
        case hasMore = "has_more"
    }
}

public struct SubscriptionResourceDTO: Decodable, Identifiable, Hashable {
    public var id: Int64 { aid }
    public let aid: Int64
    public let bvid: String
    public let cid: Int64
    public let title: String
    public let cover: String
    public let durationSec: Int64
    public let play: Int64
    public let danmaku: Int64
    public let pubdate: Int64
    enum CodingKeys: String, CodingKey {
        case aid, bvid, cid, title, cover, play, danmaku, pubdate
        case durationSec = "duration_sec"
    }
}

public struct SubscriptionResourcePageDTO: Decodable {
    public let info: SubscriptionFolderDTO?
    public let items: [SubscriptionResourceDTO]
    public let hasMore: Bool
    enum CodingKeys: String, CodingKey {
        case info, items
        case hasMore = "has_more"
    }
}

public struct FollowedPgcItemDTO: Decodable, Identifiable, Hashable {
    public var id: Int64 { seasonID }
    public let seasonID: Int64
    public let title: String
    public let cover: String
    public let isFinish: Int64
    public let badge: String
    public let newEpIndex: String
    public let newEpTitle: String
    public let renewalTime: String
    public let progress: String

    enum CodingKeys: String, CodingKey {
        case seasonID = "season_id"
        case title, cover, badge, progress
        case isFinish = "is_finish"
        case newEpIndex = "new_ep_index"
        case newEpTitle = "new_ep_title"
        case renewalTime = "renewal_time"
    }
}

public struct FollowedPgcPageDTO: Decodable {
    public let items: [FollowedPgcItemDTO]
    public let total: Int64
    public let hasMore: Bool

    enum CodingKeys: String, CodingKey {
        case items, total
        case hasMore = "has_more"
    }
}

public struct MessageUnreadSummaryDTO: Decodable, Hashable {
    public let reply: Int64
    public let at: Int64
    public let like: Int64
    public let sysMsg: Int64
    public let whisper: Int64
    public let total: Int64

    public static let empty = MessageUnreadSummaryDTO(reply: 0, at: 0, like: 0, sysMsg: 0, whisper: 0, total: 0)

    enum CodingKeys: String, CodingKey {
        case reply, at, like, whisper, total
        case sysMsg = "sys_msg"
    }
}

public struct MessageItemDTO: Decodable, Identifiable, Hashable {
    public let id: String
    public let kind: String
    public let userMid: Int64
    public let userName: String
    public let userAvatar: String
    public let action: String
    public let title: String
    public let content: String
    public let secondaryContent: String
    public let image: String
    public let nativeUri: String
    public let subjectID: Int64?
    public let businessID: Int64?
    public let timestamp: Int64
    public let timeText: String
    public let count: Int64

    enum CodingKeys: String, CodingKey {
        case id, kind, action, title, content, image, timestamp, count
        case userMid = "user_mid"
        case userName = "user_name"
        case userAvatar = "user_avatar"
        case secondaryContent = "secondary_content"
        case nativeUri = "native_uri"
        case subjectID = "subject_id"
        case businessID = "business_id"
        case timeText = "time_text"
    }
}

public struct MessagePageDTO: Decodable {
    public let items: [MessageItemDTO]
    public let nextCursorID: Int64
    public let nextCursorTime: Int64
    public let hasMore: Bool

    enum CodingKeys: String, CodingKey {
        case items
        case nextCursorID = "next_cursor_id"
        case nextCursorTime = "next_cursor_time"
        case hasMore = "has_more"
    }
}

public struct MessageSessionDTO: Decodable, Identifiable, Hashable {
    public var id: Int64 { talkerID }
    public let talkerID: Int64
    public let name: String
    public let avatar: String
    public let lastMessage: String
    public let timestamp: Int64
    public let unread: Int64
    public let isPinned: Bool
    public let isMuted: Bool

    enum CodingKeys: String, CodingKey {
        case name, avatar, timestamp, unread
        case talkerID = "talker_id"
        case lastMessage = "last_message"
        case isPinned = "is_pinned"
        case isMuted = "is_muted"
    }
}

public struct MessageSessionPageDTO: Decodable {
    public let items: [MessageSessionDTO]
    public let hasMore: Bool

    enum CodingKeys: String, CodingKey {
        case items
        case hasMore = "has_more"
    }
}

public struct MessageChatItemDTO: Decodable, Identifiable, Hashable {
    public let id: String
    public let senderID: Int64
    public let isSelf: Bool
    public let kind: String
    public let text: String
    public let image: String
    public let timestamp: Int64
    public let sequence: Int64

    enum CodingKeys: String, CodingKey {
        case id, kind, text, image, timestamp, sequence
        case senderID = "sender_id"
        case isSelf = "is_self"
    }
}

public struct MessageConversationPageDTO: Decodable {
    public let items: [MessageChatItemDTO]
    public let nextSequence: Int64
    public let ackSequence: Int64
    public let hasMore: Bool

    enum CodingKeys: String, CodingKey {
        case items
        case nextSequence = "next_sequence"
        case ackSequence = "ack_sequence"
        case hasMore = "has_more"
    }
}

public struct WatchLaterItemDTO: Decodable, Identifiable, Hashable {
    public var id: Int64 { aid }
    public let aid: Int64
    public let bvid: String
    public let cid: Int64
    public let title: String
    public let cover: String
    public let author: String
    public let durationSec: Int64
    public let progressSec: Int64
    enum CodingKeys: String, CodingKey {
        case aid, bvid, cid, title, cover, author
        case durationSec = "duration_sec"
        case progressSec = "progress_sec"
    }
}

public struct RelationUserDTO: Decodable, Identifiable, Hashable {
    public var id: Int64 { mid }
    public let mid: Int64
    public let name: String
    public let face: String
    public let sign: String
}

public struct RelationPageDTO: Decodable {
    public let items: [RelationUserDTO]
    public let total: Int64
}
