import Foundation
import XCTest
@testable import Ibili

final class MediaTransferTests: XCTestCase {
    private let url = URL(string: "https://example.org/video.m4s")!

    func testSelectingAnotherQualityRetainsAudioAndUsesTheMatchingIndexHint() throws {
        let json = """
        {"url":"https://example.org/120","audio_url":"https://example.org/audio",
         "format":"dash","stream_type":"dash","quality":120,"duration_ms":10000,
         "video_head":5000,"audio_head":6000,"audio_quality":30280,
         "variants":[{"quality":80,"urls":["https://example.org/80","https://backup.org/80"],
                      "codec":"avc1.640032","width":1920,"height":1080,"head":7000}]}
        """
        let original = try JSONDecoder().decode(PlayUrlDTO.self, from: Data(json.utf8))
        let alternate = try XCTUnwrap(original.selecting(80))
        XCTAssertEqual(alternate.audioUrl, original.audioUrl)
        XCTAssertEqual(alternate.audioQuality, 30280)
        XCTAssertEqual(alternate.audioHead, 6000)
        XCTAssertEqual(alternate.videoHead, 7000)
        XCTAssertEqual(alternate.videoWidth, 1920)
        XCTAssertEqual(alternate.url, "https://example.org/80")
        XCTAssertEqual(alternate.backupUrls, ["https://backup.org/80"])
        XCTAssertNil(original.selecting(64))
        let archive = try JSONEncoder().encode(original)
        XCTAssertFalse(String(decoding: archive, as: UTF8.self).contains("variants"))
    }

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

    func testChangedURLNeedsMatchingValidatorForCacheReuse() {
        let second = URL(string: "https://other.example/video.m4s?changed=1")!
        func key(_ url: URL, _ version: String?) -> MediaResource {
            MediaResource(url: url, size: 5, validator: version, head: Data([1, 2]))
        }
        XCTAssertNotEqual(key(url, nil), key(second, nil))
        XCTAssertNotEqual(key(url, "old"), key(second, "new"))
        XCTAssertEqual(key(url, "same"), key(second, "same"))
    }

    func testCancellingOneReaderLeavesTheOtherRunning() async throws {
        let store = MediaByteStore()
        let resource = MediaResource(url: url, size: 100, validator: "shared", head: Data())
        let started = expectation(description: "download started")
        let download = Task {
            try await store.read(resource, range: 0..<100, retain: false) { range in
                started.fulfill()
                try await Task.sleep(for: .milliseconds(100))
                return Data(range.map(UInt8.init))
            }
        }
        await fulfillment(of: [started], timeout: 2)
        let playback = Task {
            try await store.read(resource, range: 1..<60, retain: true) { _ in
                XCTFail("duplicate request")
                throw URLError(.badURL)
            }
        }
        try await Task.sleep(for: .milliseconds(15))
        playback.cancel()
        do {
            _ = try await playback.value
            XCTFail("cancelled read unexpectedly completed")
        } catch is CancellationError {}
        let bytes = try await download.value
        XCTAssertEqual(bytes, Data(0..<100))
    }

    func testPlaybackStallEnablesOnlyShortAlternateProbeWindow() {
        let network = MediaNetwork.shared
        XCTAssertFalse(network.shouldProbeAlternateRoutes)
        network.notePlaybackStall()
        if network.mode == .wifi {
            XCTAssertTrue(network.shouldProbeAlternateRoutes)
        }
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
