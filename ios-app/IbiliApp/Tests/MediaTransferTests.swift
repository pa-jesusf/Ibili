import Foundation
import XCTest
@testable import Ibili

final class MediaTransferTests: XCTestCase {
    private let url = URL(string: "https://example.org/video.m4s")!

    func testOnlyExactOrEOFClampedRangesAreAccepted() throws {
        func parse(_ status: Int, _ value: String) throws -> Int64 {
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil,
                headerFields: ["Content-Range": value])!
            return try ProxyURLLoader.validatedRange(response, request: 10...29)
        }
        XCTAssertEqual(try parse(206, "bytes 10-29/31"), 31)
        XCTAssertEqual(try parse(206, "bytes 10-21/22"), 22)
        XCTAssertThrowsError(try parse(200, "bytes 10-29/31"))
        XCTAssertThrowsError(try parse(206, "bytes 11-30/31"))
        XCTAssertThrowsError(try parse(206, "bytes 10-27/31"))
        XCTAssertThrowsError(try parse(206, "bytes 10-29/*"))
        XCTAssertThrowsError(try parse(416, "bytes */9"))
    }

    func testDownloadReusesPartialCachedRangesAndEvictsByBytes() async throws {
        let store = MediaByteStore(limit: 8)
        let resource = MediaResource(url: url, size: 20, validator: "one", head: Data([0]))
        let fetch: MediaByteStore.Fetch = { range in Data(range.map(UInt8.init)) }
        _ = try await store.read(resource, range: 4..<8, retain: true, fetch: fetch)
        await store.seed(resource, data: Data([0, 1]))
        let combined = try await store.read(resource, range: 0..<8, retain: false) { range in
            XCTAssertEqual(range, 2..<4)
            return try await fetch(range)
        }
        XCTAssertEqual(combined, Data(0..<8))
        _ = try await store.read(resource, range: 8..<16, retain: true, fetch: fetch)
        let again = try await store.read(resource, range: 0..<8, retain: true) { range in
            XCTAssertEqual(range, 0..<8)
            return try await fetch(range)
        }
        XCTAssertEqual(again, combined)
    }

    func testInvalidDiskBlockFallsBackToNetwork() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let store = MediaByteStore()
        let resource = MediaResource(url: url, size: 5, validator: "two", head: Data())
        try Data([0, 0, 1, 2, 3]).write(to: file)
        await store.publish(resource, range: 2..<5, file: file, digest: MediaResource.digest(Data([1, 2, 3])))
        let data = try await store.read(resource, range: 3..<5, retain: true) { _ in throw URLError(.badURL) }
        XCTAssertEqual(data, Data([2, 3]))
        await store.trim(to: 0)
        try Data([0, 0, 7, 2, 3]).write(to: file)
        let new = try await store.read(resource, range: 2..<5, retain: true) { _ in Data([8, 8, 8]) }
        XCTAssertEqual(new, Data([8, 8, 8]))
    }

    func testOverlappingInflightReadSharesBytes() async throws {
        let store = MediaByteStore()
        let resource = MediaResource(url: url, size: 20, validator: "three", head: Data())
        let started = expectation(description: "range requested")
        let first = Task {
            try await store.read(resource, range: 3..<10, retain: true) { range in
                started.fulfill()
                try await Task.sleep(for: .milliseconds(50))
                return Data(range.map(UInt8.init))
            }
        }
        await fulfillment(of: [started], timeout: 2)
        let second = try await store.read(resource, range: 5..<12, retain: true) { range in
            XCTAssertEqual(range, 10..<12)
            return Data(range.map(UInt8.init))
        }
        _ = try await first.value
        XCTAssertEqual(second, Data(5..<12))
    }
}
