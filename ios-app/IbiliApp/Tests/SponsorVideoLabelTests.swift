import XCTest
@testable import Ibili

final class SponsorVideoLabelTests: XCTestCase {
    actor Fetcher {
        var calls = 0
        var fails = false
        func fetch(_ prefix: String) async throws -> [SponsorVideoLabel] {
            calls += 1
            if fails { throw URLError(.notConnectedToInternet) }
            return [SponsorVideoLabel(bvid: "BV1fk4y1E7r3", category: .sponsor)]
        }
        func setFailure() { fails = true }
    }

    func testPrefixValidationAndOfficialHash() {
        XCTAssertEqual(SponsorVideoLabelRepository.prefix(for: "BV1fk4y1E7r3"), "1804")
        XCTAssertNil(SponsorVideoLabelRepository.prefix(for: "BV1fk4y1E7r3?cid=1"))
        XCTAssertNil(SponsorVideoLabelRepository.prefix(for: "av123"))
    }

    func testConcurrentLookupsReusePrefixAndTTLRefreshesLabels() async {
        let fetcher = Fetcher()
        let repository = SponsorVideoLabelRepository { try await fetcher.fetch($0) }
        let date = Date(timeIntervalSince1970: 100_000)
        let values = await withTaskGroup(of: SponsorCategory?.self) { group in
            for _ in 0..<20 { group.addTask { await repository.label(for: "BV1fk4y1E7r3", now: date) } }
            var values: [SponsorCategory?] = []
            for await value in group { values.append(value) }
            return values
        }
        XCTAssertTrue(values.allSatisfy { $0 == .sponsor })
        let initialCalls = await fetcher.calls
        XCTAssertEqual(initialCalls, 1)
        _ = await repository.label(for: "BV1fk4y1E7r3", now: date.addingTimeInterval(3601))
        let refreshedCalls = await fetcher.calls
        XCTAssertEqual(refreshedCalls, 2)
    }

    func testEmptyResultsAreCachedAndOfflineFailuresBackOff() async {
        let empty = Fetcher()
        let repository = SponsorVideoLabelRepository { prefix in
            _ = try await empty.fetch(prefix)
            return []
        }
        _ = await repository.label(for: "BV1fk4y1E7r3")
        _ = await repository.label(for: "BV1fk4y1E7r3")
        let calls = await empty.calls
        XCTAssertEqual(calls, 1)

        let failed = Fetcher()
        await failed.setFailure()
        let unavailable = SponsorVideoLabelRepository { try await failed.fetch($0) }
        let date = Date()
        _ = await unavailable.label(for: "BV1fk4y1E7r3", now: date)
        _ = await unavailable.label(for: "BV1bY4y1v7Mb", now: date)
        let failedCalls = await failed.calls
        XCTAssertEqual(failedCalls, 1)
        _ = await unavailable.label(for: "BV1bY4y1v7Mb", now: date.addingTimeInterval(61))
        let retryCalls = await failed.calls
        XCTAssertEqual(retryCalls, 2)
    }

    func testFreshDiskLabelsSurviveRestartAndExpiredLabelsSurviveOfflineRefresh() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("labels.json")
        let date = Date()
        let block = SponsorVideoLabelRepository.Block(fetchedAt: date,
            labels: [SponsorVideoLabel(bvid: "BV1fk4y1E7r3", category: .selfpromo)])
        try JSONEncoder().encode(["1804": block]).write(to: file)
        let fetcher = Fetcher()
        await fetcher.setFailure()
        let repository = SponsorVideoLabelRepository(file: file) { try await fetcher.fetch($0) }
        let fresh = await repository.label(for: "BV1fk4y1E7r3", now: date)
        XCTAssertEqual(fresh, .selfpromo)
        let initialCalls = await fetcher.calls
        XCTAssertEqual(initialCalls, 0)
        let stale = await repository.label(for: "BV1fk4y1E7r3", now: date.addingTimeInterval(3601))
        XCTAssertEqual(stale, .selfpromo)
        let refreshedCalls = await fetcher.calls
        XCTAssertEqual(refreshedCalls, 1)
    }
}
