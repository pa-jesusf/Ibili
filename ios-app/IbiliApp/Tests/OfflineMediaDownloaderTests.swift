import Foundation
import XCTest
@testable import Ibili

final class OfflineMediaDownloaderTests: XCTestCase {
    func testRateUsesTransportBytesAndCheckpointUsesOnlyVerifiedBlocks() {
        let meter = OfflineTransferMeter(total: 12000, verified: 4000, now: 0)
        meter.receive(2000)
        XCTAssertEqual(meter.sample(now: 0.5).speed, 4000)
        meter.update(verified: 8000, active: 2)
        let sample = meter.sample(now: 1)
        XCTAssertEqual(sample.speed, 2000)
        XCTAssertEqual(sample.bytes, 8000)
        XCTAssertEqual(sample.concurrency, 2)
        XCTAssertEqual(meter.sample(now: 5).speed, 0)
    }

    func testDuplicateFailuresBackOffOnceAndRespectPlaybackBudget() {
        var window = OfflineDownloadWindow()
        XCTAssertEqual(window.limit(budget: 6), 6)
        window.completed(retried: true, now: 1)
        window.completed(retried: true, now: 2)
        XCTAssertEqual(window.limit(budget: 6), 3)
        XCTAssertEqual(window.limit(budget: 1), 1)
        for _ in 0..<3 { window.completed(retried: false, now: 5) }
        XCTAssertEqual(window.limit(budget: 6), 4)
        XCTAssertEqual(window.limit(budget: 2), 2)
    }

    func testRangedHTTPResumeRechecksOnlyDamagedBlocksAndVersionChange() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RangeFixture.self]
        let loader = ProxyURLLoader(configuration: configuration)
        let inputs = ["video", "audio"].map {
            OfflineMediaDownloader.Input(name: $0, urls: [URL(string: "https://example.org/\($0)")!], encoding: $0)
        }
        let downloader = OfflineMediaDownloader(loader: loader, blockSize: 8192, automatic: false)
        let final = directory.appendingPathComponent("final")
        RangeFixture.reset(version: "a")
        let files = try await downloader.download(inputs, directory: directory, destination: final) { _ in }
        XCTAssertEqual(try Data(contentsOf: files[0]), RangeFixture.body)
        XCTAssertEqual(try Data(contentsOf: files[1]), RangeFixture.body)
        let handle = try FileHandle(forWritingTo: files[1])
        try handle.seek(toOffset: 8300)
        try handle.write(contentsOf: Data([0, 0]))
        try handle.close()
        RangeFixture.reset(version: "a")
        _ = try await downloader.download(inputs, directory: directory, destination: final) { _ in }
        XCTAssertEqual(try Data(contentsOf: files[1]), RangeFixture.body)
        XCTAssertEqual(RangeFixture.history.sorted(), ["audio:0-4095", "audio:8192-16383", "video:0-4095"])
        RangeFixture.reset(version: "b")
        _ = try await downloader.download(inputs, directory: directory, destination: final) { _ in }
        XCTAssertTrue(RangeFixture.history.contains("video:8192-16383"))
        XCTAssertTrue(RangeFixture.history.contains("audio:8192-16383"))
    }

    func testOfflineDownloadSkipsBytesAlreadyReadByPlayback() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RangeFixture.self]
        let loader = ProxyURLLoader(configuration: configuration)
        let url = URL(string: "https://example.org/shared.m4s")!
        RangeFixture.reset(version: "shared")
        let resource = MediaResource(url: url, size: Int64(RangeFixture.body.count),
                                     validator: "shared", head: RangeFixture.body.prefix(4096))
        let data = try await loader.read(resource, urls: [url], range: 4096..<49152, retain: true, automatic: false)
        XCTAssertEqual(data, RangeFixture.body[4096..<49152])
        RangeFixture.reset(version: "shared")
        let downloader = OfflineMediaDownloader(loader: loader, blockSize: 8192, automatic: false)
        let input = OfflineMediaDownloader.Input(name: "video", urls: [url], encoding: "avc")
        let files = try await downloader.download([input], directory: directory, destination: directory) { _ in }
        XCTAssertEqual(try Data(contentsOf: files[0]), RangeFixture.body)
        XCTAssertEqual(RangeFixture.history.sorted(), [
            "shared.m4s:0-4095", "shared.m4s:49152-57343", "shared.m4s:57344-65535", "shared.m4s:65536-65542"
        ])
    }

    func testProbeRejectsIgnoredRangeBeforeUsingBodyAndTruncatedReplies() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RangeFixture.self]
        let loader = ProxyURLLoader(configuration: configuration)
        RangeFixture.reset(version: "check")
        let ignored = URL(string: "https://example.org/ignored")!
        let short = URL(string: "https://example.org/short")!
        let good = URL(string: "https://example.org/good")!
        do {
            _ = try await loader.fetch(url: ignored, range: 0...4095)
            XCTFail("HTTP 200 accepted as a range")
        } catch ProxyLoaderError.unsupportedRange {}
        do {
            _ = try await loader.fetch(url: short, range: 0...4095)
            XCTFail("truncated range accepted")
        } catch ProxyLoaderError.invalidRange {}
        let probe = try await loader.raceProbe(urls: [ignored, short, good], range: 0...4095, automatic: false)
        XCTAssertEqual(probe.winnerURL, good)
        XCTAssertEqual(probe.data, RangeFixture.body.prefix(4096))
    }

    func testExpiredURLKeepsPreviousBlocksForNextRun() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RangeFixture.self]
        let downloader = OfflineMediaDownloader(loader: ProxyURLLoader(configuration: configuration),
                                                blockSize: 8192, automatic: false)
        func run(_ suffix: String) async throws -> [URL] {
            let input = OfflineMediaDownloader.Input(name: "video",
                urls: [URL(string: "https://example.org/resume?signature=\(suffix)")!], encoding: "avc")
            return try await downloader.download([input], directory: directory, destination: directory) { _ in }
        }
        RangeFixture.reset(version: "stable", failLast: true)
        do {
            _ = try await run("old")
            XCTFail("expired URL should stop this attempt")
        } catch ProxyLoaderError.httpStatus(403, _) {}
        RangeFixture.reset(version: "stable")
        let files = try await run("new")
        XCTAssertEqual(try Data(contentsOf: files[0]), RangeFixture.body)
        XCTAssertFalse(RangeFixture.history.contains("resume:4096-8191"))
        XCTAssertTrue(RangeFixture.history.contains("resume:65536-65542"))
    }
}

private final class RangeFixture: URLProtocol {
    static let body = Data((0..<65543).map { UInt8($0 % 251) })
    private static let lock = NSLock()
    private static var requests: [String] = []
    private static var version = ""
    private static var failLast = false
    static var history: [String] { lock.withLock { requests } }

    static func reset(version: String, failLast: Bool = false) {
        lock.withLock {
            requests = []
            self.version = version
            self.failLast = failLast
        }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let range = String(request.value(forHTTPHeaderField: "Range")!.dropFirst(6))
        let bounds = range.split(separator: "-").compactMap { Int($0) }
        let url = request.url!
        let (version, fail) = Self.lock.withLock {
            Self.requests.append(url.lastPathComponent + ":" + range)
            return (Self.version, Self.failLast && bounds[0] >= 65536)
        }
        let status = fail ? 403 : (url.lastPathComponent == "ignored" ? 200 : 206)
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Range": "bytes \(range)/\(Self.body.count)", "ETag": version])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        let end = bounds[1] + (url.lastPathComponent == "short" ? 0 : 1)
        if status == 206 { client?.urlProtocol(self, didLoad: Self.body.subdata(in: bounds[0]..<end)) }
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
