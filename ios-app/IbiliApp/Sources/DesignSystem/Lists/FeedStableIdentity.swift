struct FeedStableIdentity: Hashable, Sendable {
    let aid: Int64
    let bvid: String
    let cid: Int64
    let epID: Int64
    let roomID: Int64

    init(aid: Int64 = 0, bvid: String = "", cid: Int64 = 0, epID: Int64 = 0, roomID: Int64 = 0) {
        self.aid = aid
        self.bvid = bvid
        self.cid = cid
        self.epID = epID
        self.roomID = roomID
    }

    init(_ item: FeedItemDTO) {
        aid = item.aid
        bvid = item.bvid
        cid = item.cid
        epID = item.epID
        roomID = 0
    }

    init(_ item: LiveFeedItemDTO) {
        aid = 0
        bvid = ""
        cid = 0
        epID = 0
        roomID = item.roomID
    }

    init(_ item: RelatedVideoItemDTO) {
        aid = item.aid
        bvid = item.bvid
        cid = item.cid
        epID = 0
        roomID = 0
    }

    init(_ item: SearchVideoItemDTO) {
        aid = item.aid
        bvid = item.bvid
        cid = item.cid
        epID = 0
        roomID = 0
    }

    var isValid: Bool {
        aid > 0 || epID > 0 || cid > 0 || roomID > 0 || !bvid.isEmpty
    }
}
