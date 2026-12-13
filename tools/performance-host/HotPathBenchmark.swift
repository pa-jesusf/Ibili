import Foundation

// The driver injects the original and updated Swift definitions from two Git snapshots.
func measure(_ name: String, _ before: () -> Int, _ after: () -> Int) {
    let expected = before()
    precondition(expected == after())
    func sample(_ work: () -> Int) -> Double {
        autoreleasepool {
            let start = DispatchTime.now().uptimeNanoseconds
            let result = work()
            let end = DispatchTime.now().uptimeNanoseconds
            precondition(result == expected)
            return Double(end - start) / 1_000_000
        }
    }
    var old: [Double] = []
    var new: [Double] = []
    for i in 0..<7 {
        if i.isMultiple(of: 2) {
            old.append(sample(before))
            new.append(sample(after))
        } else {
            new.append(sample(after))
            old.append(sample(before))
        }
    }
    let a = old.sorted()[3], b = new.sorted()[3]
    print(name, String(format: "%.3f ms -> %.3f ms (%.2fx)", a, b, a / b))
}

func bullet(_ index: Int) -> DanmakuItemDTO {
    DanmakuItemDTO(timeSec: Float(index / 4), mode: 1, color: 0xffffff,
                   fontSize: 25, text: "测试弹幕 \(index)", midHash: "u\(index % 97)")
}
let left = (0..<20000).map(bullet)
let right = (18000..<22000).map(bullet)
let original = OriginalTimeline.mergingSortedDanmaku(left, with: right)
let merged = DanmakuTimeline.merge(left, with: right)
precondition(original.count == 22000 && original.map(\.text) == merged.map(\.text))
measure("Merge 20k + 4k comments",
        { OriginalTimeline.mergingSortedDanmaku(left, with: right).count },
        { DanmakuTimeline.merge(left, with: right).count })

let urls = (0..<3000).map { URL(string: "https://example.org/cover/\($0).jpg?w=768&h=432")! }
let oldKeys = urls.map(originalKey)
let keys = urls.map(ImageDiskCache.cacheKey)
precondition(oldKeys == keys)
measure("SHA256 for 3k URLs",
        { urls.map(originalKey).reduce(0) { $0 + $1.utf8.count } },
        { urls.map(ImageDiskCache.cacheKey).reduce(0) { $0 + $1.utf8.count } })

struct Row: Identifiable, Hashable {
    let index: Int
    let title: String
    var id: String { "video-\(index)-\(index % 128)" }
}
let rows = (0..<10000).map { Row(index: $0, title: "标题 \($0)") }
var updated = rows
updated[567] = Row(index: 567, title: "修改")
var oldState = OriginalCollectionItemState<Row>()
var newState = CollectionItemState<Row>()
_ = oldState.update(rows)
_ = newState.update(rows)
precondition(oldState.update(updated).changed == newState.update(updated).changed)
precondition(oldState.itemByID == newState.itemByID && oldState.orderedIDs == newState.orderedIDs)
measure("Build 10k rows and update one",
        {
            var state = OriginalCollectionItemState<Row>()
            let insertions = state.update(rows).changed.count
            return insertions + state.update(updated).changed.count
        },
        {
            var state = CollectionItemState<Row>()
            let insertions = state.update(rows).changed.count
            return insertions + state.update(updated).changed.count
        })
