/// Seekable video tracks arrive as ordered segments. Live chat never enters this history.
enum DanmakuTimeline {
    static func ordered(_ items: [DanmakuItemDTO]) -> [DanmakuItemDTO] {
        for index in items.indices.dropFirst() where items[index - 1].timeSec > items[index].timeSec {
            return items.sorted { $0.timeSec < $1.timeSec }
        }
        return items
    }

    static func insertEcho(_ item: DanmakuItemDTO, into track: inout [DanmakuItemDTO]) -> Int {
        var lower = 0
        var upper = track.count
        while lower < upper {
            let middle = (lower + upper) / 2
            if track[middle].timeSec <= item.timeSec {
                lower = middle + 1
            } else {
                upper = middle
            }
        }
        track.insert(item, at: lower)
        return lower
    }

    // Equal timestamps are adjacent in the merged stream. Keep only that group's
    // keys, so adding a segment doesn't allocate a formatted string for every row.
    private struct Identity: Hashable {
        let mode: Int32
        let color: UInt32
        let fontSize: Int32
        let midHash: String
        let text: String

        init(_ item: DanmakuItemDTO) {
            mode = item.mode
            color = item.color
            fontSize = item.fontSize
            midHash = item.midHash
            text = item.text
        }
    }

    static func merge(_ lhs: [DanmakuItemDTO], with rhs: [DanmakuItemDTO]) -> [DanmakuItemDTO] {
        var merged: [DanmakuItemDTO] = []
        merged.reserveCapacity(lhs.count + rhs.count)
        var left = 0
        var right = 0
        var seen = Set<Identity>()
        while left < lhs.count || right < rhs.count {
            let item: DanmakuItemDTO
            if right == rhs.count || (left < lhs.count && lhs[left].timeSec <= rhs[right].timeSec) {
                item = lhs[left]
                left += 1
            } else {
                item = rhs[right]
                right += 1
            }
            if let last = merged.last, item.timeSec == last.timeSec {
                if seen.isEmpty { seen.insert(Identity(last)) }
                guard seen.insert(Identity(item)).inserted else { continue }
            } else if !seen.isEmpty {
                seen.removeAll(keepingCapacity: true)
            }
            merged.append(item)
        }
        return merged
    }
}
