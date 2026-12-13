import Foundation

// MARK: - Replies

public struct ReplyEmoteDTO: Decodable, Hashable {
    public let name: String
    public let url: String
    /// 1 = small inline (≈18pt), 2 = large inline (≈32pt).
    public let size: Int32

    public init(name: String, url: String, size: Int32) {
        self.name = name
        self.url = url
        self.size = size
    }
}

public struct ReplyJumpUrlDTO: Decodable, Hashable {
    public let keyword: String
    public let title: String
    public let url: String
    public let prefixIcon: String
    enum CodingKeys: String, CodingKey {
        case keyword, title, url
        case prefixIcon = "prefix_icon"
    }
}

public struct ReplyItemDTO: Decodable, Hashable, Identifiable {
    public var id: Int64 { rpid }
    public let rpid: Int64
    public let oid: Int64
    public let root: Int64
    public let parent: Int64
    public let mid: Int64
    public let uname: String
    public let face: String
    public let level: Int32
    public let vipStatus: Int32
    public let message: String
    public let ctime: Int64
    public var like: Int64
    public var action: Int32
    public let replyCount: Int32
    public let upActionLike: Bool
    public let upActionReply: Bool
    public let location: String
    public let previewReplies: [ReplyItemDTO]
    public let emotes: [ReplyEmoteDTO]
    public let pictures: [String]
    public let jumpUrls: [ReplyJumpUrlDTO]

    enum CodingKeys: String, CodingKey {
        case rpid, oid, root, parent, mid, uname, face, level, message, ctime, like, action, location, emotes, pictures
        case vipStatus = "vip_status"
        case replyCount = "reply_count"
        case upActionLike = "up_action_like"
        case upActionReply = "up_action_reply"
        case previewReplies = "preview_replies"
        case jumpUrls = "jump_urls"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        rpid = try c.decode(Int64.self, forKey: .rpid)
        oid = try c.decode(Int64.self, forKey: .oid)
        root = try c.decode(Int64.self, forKey: .root)
        parent = try c.decode(Int64.self, forKey: .parent)
        mid = try c.decode(Int64.self, forKey: .mid)
        uname = try c.decode(String.self, forKey: .uname)
        face = try c.decode(String.self, forKey: .face)
        level = try c.decode(Int32.self, forKey: .level)
        vipStatus = try c.decode(Int32.self, forKey: .vipStatus)
        message = try c.decode(String.self, forKey: .message)
        ctime = try c.decode(Int64.self, forKey: .ctime)
        like = try c.decode(Int64.self, forKey: .like)
        action = try c.decode(Int32.self, forKey: .action)
        replyCount = try c.decode(Int32.self, forKey: .replyCount)
        upActionLike = try c.decode(Bool.self, forKey: .upActionLike)
        upActionReply = try c.decode(Bool.self, forKey: .upActionReply)
        location = try c.decode(String.self, forKey: .location)
        previewReplies = try c.decodeIfPresent([ReplyItemDTO].self, forKey: .previewReplies) ?? []
        emotes = try c.decodeIfPresent([ReplyEmoteDTO].self, forKey: .emotes) ?? []
        pictures = try c.decodeIfPresent([String].self, forKey: .pictures) ?? []
        jumpUrls = try c.decodeIfPresent([ReplyJumpUrlDTO].self, forKey: .jumpUrls) ?? []
    }

    /// Memberwise initializer for synthesizing a local-echo reply when
    /// the user has just submitted a new comment — avoids a refetch
    /// of the entire page just to surface their own message.
    public init(
        rpid: Int64,
        oid: Int64,
        root: Int64 = 0,
        parent: Int64 = 0,
        mid: Int64,
        uname: String,
        face: String,
        level: Int32 = 0,
        vipStatus: Int32 = 0,
        message: String,
        ctime: Int64 = Int64(Date().timeIntervalSince1970),
        like: Int64 = 0,
        action: Int32 = 0,
        replyCount: Int32 = 0,
        upActionLike: Bool = false,
        upActionReply: Bool = false,
        location: String = "",
        previewReplies: [ReplyItemDTO] = [],
        emotes: [ReplyEmoteDTO] = [],
        pictures: [String] = [],
        jumpUrls: [ReplyJumpUrlDTO] = []
    ) {
        self.rpid = rpid
        self.oid = oid
        self.root = root
        self.parent = parent
        self.mid = mid
        self.uname = uname
        self.face = face
        self.level = level
        self.vipStatus = vipStatus
        self.message = message
        self.ctime = ctime
        self.like = like
        self.action = action
        self.replyCount = replyCount
        self.upActionLike = upActionLike
        self.upActionReply = upActionReply
        self.location = location
        self.previewReplies = previewReplies
        self.emotes = emotes
        self.pictures = pictures
        self.jumpUrls = jumpUrls
    }

    public func withReplyAdded(_ reply: ReplyItemDTO? = nil) -> ReplyItemDTO {
        var preview = previewReplies
        if let reply, !preview.contains(where: { $0.rpid == reply.rpid }) {
            preview.insert(reply, at: 0)
            if preview.count > 3 {
                preview = Array(preview.prefix(3))
            }
        }
        return ReplyItemDTO(
            rpid: rpid,
            oid: oid,
            root: root,
            parent: parent,
            mid: mid,
            uname: uname,
            face: face,
            level: level,
            vipStatus: vipStatus,
            message: message,
            ctime: ctime,
            like: like,
            action: action,
            replyCount: replyCount + 1,
            upActionLike: upActionLike,
            upActionReply: upActionReply,
            location: location,
            previewReplies: preview,
            emotes: emotes,
            pictures: pictures,
            jumpUrls: jumpUrls
        )
    }
}

public struct ReplyPageDTO: Decodable {
    public let items: [ReplyItemDTO]
    public let top: ReplyItemDTO?
    public let upperMid: Int64
    public let cursorNext: String
    public let isEnd: Bool
    public let total: Int64
    enum CodingKeys: String, CodingKey {
        case items, top, total
        case upperMid = "upper_mid"
        case cursorNext = "cursor_next"
        case isEnd = "is_end"
    }
}

// MARK: - Interaction results

public struct LikeResultDTO: Decodable {
    public let liked: Int32
    public let toast: String
}

public struct CoinResultDTO: Decodable {
    public let like: Bool
    public let toast: String
}

public struct TripleResultDTO: Decodable {
    public let like: Bool
    public let coin: Bool
    public let fav: Bool
    public let multiply: Int32
    public let prompt: Bool
}

public struct FavoriteResultDTO: Decodable {
    public let prompt: Bool
    public let toast: String
}

/// Server-side relation state for a UGC video.
/// Backed by Rust `interaction.archive_relation`.
public struct ArchiveRelationDTO: Decodable {
    public let liked: Bool
    public let disliked: Bool
    public let favorited: Bool
    public let attention: Bool
    public let coinNumber: Int32

    enum CodingKeys: String, CodingKey {
        case liked, disliked, favorited, attention
        case coinNumber = "coin_number"
    }
}

/// One favourite folder owned by the current user. `favState == 1`
/// indicates the queried video already lives inside this folder.
public struct FavFolderInfoDTO: Decodable, Identifiable, Hashable {
    public var id: Int64 { folderId }
    public let folderId: Int64
    public let fid: Int64
    public let mid: Int64
    public let attr: Int32
    public let title: String
    public let favState: Int32
    public let mediaCount: Int32

    enum CodingKeys: String, CodingKey {
        case folderId = "id"
        case fid, mid, attr, title
        case favState = "fav_state"
        case mediaCount = "media_count"
    }
}

/// One image attached to a comment. Wire-compatible with what the
/// `pictures` parameter on `/x/v2/reply/add` expects.
public struct ReplyPictureDTO: Codable, Hashable, Sendable {
    public let imgSrc: String
    public let imgWidth: Int32
    public let imgHeight: Int32
    public let imgSize: Double

    public init(imgSrc: String, imgWidth: Int32, imgHeight: Int32, imgSize: Double) {
        self.imgSrc = imgSrc
        self.imgWidth = imgWidth
        self.imgHeight = imgHeight
        self.imgSize = imgSize
    }

    enum CodingKeys: String, CodingKey {
        case imgSrc = "img_src"
        case imgWidth = "img_width"
        case imgHeight = "img_height"
        case imgSize = "img_size"
    }
}

public struct ReplyAddResultDTO: Decodable {
    public let rpid: Int64
    public let toast: String
}

public struct UploadedImageDTO: Decodable {
    public let url: String
    public let width: Int32
    public let height: Int32
    public let size: Double
}

public struct EmoteDTO: Decodable, Hashable, Identifiable {
    public var id: String { text + url }
    public let text: String
    public let url: String
}

public struct EmotePackageDTO: Decodable, Hashable, Identifiable {
    public let id: Int64
    public let text: String
    public let url: String
    public let kind: Int32
    public let emotes: [EmoteDTO]
}
