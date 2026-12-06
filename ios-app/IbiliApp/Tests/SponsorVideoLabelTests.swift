import XCTest
@testable import Ibili

final class SponsorVideoLabelTests: XCTestCase {
    func testLabelsFollowThePartAndShareThePlaybackCache() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let key = SponsorVideoKey(bvid: "BV1fk4y1E7r3", cid: 42)
        let repository = SponsorBlockRepository(directory: folder, resolveDefaultCID: { bvid in
            XCTAssertEqual(bvid, key.bvid)
            return key.cid
        }) { requested, _ in
            SponsorAnnotations(segments: [], fullLabel: requested == key ? .selfpromo : nil)
        }
        let label = await repository.label(for: SponsorVideoKey(bvid: key.bvid, cid: 0))
        XCTAssertEqual(label, .selfpromo)
        let otherPart = await repository.label(for: SponsorVideoKey(bvid: key.bvid, cid: 43))
        XCTAssertNil(otherPart)
        let offline = SponsorBlockRepository(directory: folder) { _, _ in
            XCTFail("A fresh playback snapshot includes the full label")
            throw URLError(.notConnectedToInternet)
        }
        let cachedLabel = await offline.label(for: key)
        XCTAssertEqual(cachedLabel, .selfpromo)
    }

    func testLegacyOfflineSnapshotsRemainReadableAndAreDueForOnlineRefresh() throws {
        let bytes = Data(#"{"schemaVersion":1,"key":{"bvid":"BV1fk4y1E7r3","cid":42},"fetchedAt":0,"segments":[]}"#.utf8)
        let cached = try JSONDecoder().decode(SponsorSnapshot.self, from: bytes)
        XCTAssertNil(cached.fullLabel)
        XCTAssertFalse(cached.isFresh(at: cached.fetchedAt))
    }
}
