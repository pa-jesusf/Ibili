import XCTest
import Network
@testable import Ibili

final class HLSProxyListenerTests: XCTestCase {
    func testConcurrentCallersShareListenerAndOneCancellationDoesNotStopIt() async throws {
        let listener = HLSProxyListener()
        let first = Task { try await listener.port { $0.cancel() } }
        let second = Task { try await listener.port { $0.cancel() } }
        first.cancel()
        let secondPort = try await second.value
        let firstPort = try await first.value
        XCTAssertGreaterThan(secondPort, 0)
        XCTAssertEqual(firstPort, secondPort)
        let healthy = await listener.isHealthy()
        XCTAssertTrue(healthy)
        let reused = try await listener.port { $0.cancel() }
        XCTAssertEqual(reused, secondPort)
    }

    func testVirtualSegmentStreamsMultipleChunksAndResumesRelativeToSegment() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let proxy = LocalHLSProxy.shared
        let token = UUID().uuidString
        defer {
            proxy.unregister(token: token)
            try? FileManager.default.removeItem(at: file)
        }
        let payload = Data((0..<251).map { UInt8($0) })
        var body = Data()
        for _ in 0..<9000 { body.append(payload) }
        try body.write(to: file)
        let probe = ISOBMFF.Probe(initSegment: .init(offset: 0, length: 1024),
            index: .init(timescale: 1000, entries: [
                .init(offset: 1024, length: UInt64(body.count - 1024), durationTicks: 4000)
            ]), videoMetadata: nil)
        let source = LocalHLSProxy.Source(startSeconds: 0, automatic: true,
            videoValidator: nil, audioValidator: nil, videoCandidates: [file], audioCandidates: [],
            videoProbe: probe, audioProbe: nil, videoHeadCache: nil, audioHeadCache: nil,
            videoTotalBytes: Int64(body.count), audioTotalBytes: nil, videoBandwidthHint: nil,
            videoCodec: "", audioCodec: "", videoWidthHint: nil, videoHeightHint: nil,
            videoFrameRateHint: nil, videoRangeHint: nil)
        let master = try await proxy.register(token: token, source: source)
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let (playlist, _) = try await session.data(from: master.deletingLastPathComponent().appendingPathComponent("video.m3u8"))
        let segment = try XCTUnwrap(String(decoding: playlist, as: UTF8.self).split(separator: "\n").first { $0.hasPrefix("v.seg?") })
        let url = try XCTUnwrap(URL(string: String(segment), relativeTo: master)?.absoluteURL)
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 4)
        let (full, response) = try await session.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(full, body.dropFirst(1024))
        request.setValue("bytes=512-1535", forHTTPHeaderField: "Range")
        let (slice, partial) = try await session.data(for: request)
        XCTAssertEqual((partial as? HTTPURLResponse)?.statusCode, 206)
        XCTAssertEqual((partial as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Range"), "bytes 512-1535/\(body.count - 1024)")
        XCTAssertEqual(slice, body[1536..<2560])
        request.setValue("bytes=\(body.count - 1030)-", forHTTPHeaderField: "Range")
        let (tail, _) = try await session.data(for: request)
        XCTAssertEqual(tail, body.suffix(6))
        request.setValue("bytes=\(body.count - 1024)-", forHTTPHeaderField: "Range")
        let (_, invalid) = try await session.data(for: request)
        XCTAssertEqual((invalid as? HTTPURLResponse)?.statusCode, 416)
        proxy.unregister(token: token)
        let (_, expired) = try await session.data(for: request)
        XCTAssertEqual((expired as? HTTPURLResponse)?.statusCode, 410)
    }
}
