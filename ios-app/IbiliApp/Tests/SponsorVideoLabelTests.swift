import XCTest
@testable import Ibili

final class SponsorVideoLabelTests: XCTestCase {
    func testUnsupportedEndpointIsProbedOnceAndCachedFullLabelsStayPartScoped() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let requests = LabelRequests()
        let key = SponsorVideoKey(bvid: "BV1fk4y1E7r3", cid: 42)
        let repo = SponsorBlockRepository(directory: folder, fetchLabels: { prefix in
            await requests.record(prefix)
            return SponsorLabelBucket(status: .unsupported)
        }) { requested, _ in
            XCTAssertEqual(requested, key)
            return SponsorAnnotations(segments: [], fullLabel: .selfpromo)
        }
        _ = try await repo.refresh(key)
        let label = await repo.label(for: key)
        let other = await repo.label(for: SponsorVideoKey(bvid: key.bvid, cid: 43))
        XCTAssertEqual(label, .selfpromo)
        XCTAssertNil(other)
        let prefixes = await requests.prefixes
        XCTAssertEqual(prefixes, [String(SponsorServer.digest(key.bvid).prefix(4))])
    }

    func testSupportedLabelsAreWholeVideoAndConcurrentCardsShareOneProbe() async {
        let key = SponsorVideoKey(bvid: "BV1fk4y1E7r3", cid: 0)
        let other = SponsorVideoKey(bvid: key.bvid, cid: 43)
        let requests = LabelRequests()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let repo = SponsorBlockRepository(directory: folder, fetchLabels: { prefix in
            await requests.record(prefix)
            try await Task.sleep(nanoseconds: 10_000_000)
            return SponsorLabelBucket(status: .supported, labels: [SponsorVideoLabel(bvid: key.bvid, category: .sponsor)])
        }) { _, _ in XCTFail("Cards must only query labels"); throw URLError(.badURL) }
        async let first = repo.label(for: key)
        async let second = repo.label(for: other)
        let labels = await [first, second]
        XCTAssertEqual(labels, [.sponsor, .sponsor])
        let prefixes = await requests.prefixes
        XCTAssertEqual(prefixes.count, 1)
    }

    func testMissingFirstBucketAndValidEmptyBucketDoNotDisableOtherPrefixes() async {
        let requests = LabelRequests()
        let keys = ["BV1fk4y1E7r3", "BV1fVySYpEtH", "BV1Yq4D6PENU"].map { SponsorVideoKey(bvid: $0, cid: 0) }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let repo = SponsorBlockRepository(directory: folder, fetchLabels: { prefix in
            await requests.record(prefix)
            if prefix == String(SponsorServer.digest(keys[0].bvid).prefix(4)) {
                return SponsorLabelBucket(status: .missing)
            }
            if prefix == String(SponsorServer.digest(keys[1].bvid).prefix(4)) {
                return SponsorLabelBucket(status: .supported, labels: [])
            }
            return SponsorLabelBucket(status: .supported, labels: [SponsorVideoLabel(bvid: keys[2].bvid, category: .selfpromo)])
        }) { _, _ in XCTFail("Expected no playback query"); throw URLError(.badURL) }
        for key in keys.prefix(2) {
            let value = await repo.label(for: key)
            XCTAssertNil(value)
        }
        let label = await repo.label(for: keys[2])
        XCTAssertEqual(label, .selfpromo)
        let prefixes = await requests.prefixes
        XCTAssertEqual(prefixes.count, 3)
    }

    @MainActor
    func testServerPathsNormalizeAndKeepIndependentRepositories() {
        XCTAssertEqual(SponsorServer.normalize(" HTTPS://EXAMPLE.org:443/community/ "), "https://example.org/community")
        XCTAssertNil(SponsorServer.normalize("https://token@example.org/community"))
        XCTAssertNil(SponsorServer.normalize("https://example.org/community?key=1"))
        XCTAssertNil(SponsorServer.normalize("http://example.org"))
        let one = SponsorBlockRepository.forServer("https://example.org/one")
        let two = SponsorBlockRepository.forServer("https://example.org/two")
        XCTAssertFalse(one === two)
        XCTAssertTrue(one === SponsorBlockRepository.forServer("https://example.org/one"))
    }

    func testLegacyOfflineSnapshotsRemainReadableAndAreDueForOnlineRefresh() throws {
        let bytes = Data(#"{"schemaVersion":1,"key":{"bvid":"BV1fk4y1E7r3","cid":42},"fetchedAt":0,"segments":[]}"#.utf8)
        let cached = try JSONDecoder().decode(SponsorSnapshot.self, from: bytes)
        XCTAssertNil(cached.fullLabel)
        XCTAssertFalse(cached.isFresh(at: cached.fetchedAt))
    }
}

private actor LabelRequests {
    private(set) var prefixes: [String] = []
    func record(_ prefix: String) { prefixes.append(prefix) }
}
