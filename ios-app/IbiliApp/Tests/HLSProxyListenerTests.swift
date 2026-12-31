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

    func testSuspendedListenerRestoresOriginalPlaylistPort() async throws {
        let listener = HLSProxyListener()
        let original = try await listener.port { $0.cancel() }
        await listener.invalidate()
        let restored = try await listener.port { $0.cancel() }
        XCTAssertEqual(restored, original)
        let healthy = await listener.isHealthy()
        XCTAssertTrue(healthy)
    }

    func testVirtualSegmentStreamsMultipleChunksAndResumesRelativeToSegment() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let listener = HLSProxyListener()
        let proxy = LocalHLSProxy(listener: listener)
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
            videoValidator: nil, audioValidator: nil, videoCandidates: [file], audioCandidates: [file],
            videoProbe: probe, audioProbe: probe, videoHeadCache: nil, audioHeadCache: nil,
            videoTotalBytes: Int64(body.count), audioTotalBytes: Int64(body.count), videoBandwidthHint: nil,
            videoCodec: "", audioCodec: "", videoWidthHint: nil, videoHeightHint: nil,
            videoFrameRateHint: nil, videoRangeHint: nil, danmaku: CastDanmakuTrack(blockLevel: 0) { _ in
                [DanmakuItemDTO(timeSec: 1, mode: 1, color: 0, fontSize: 25, text: "电视弹幕")]
            })
        let published = try await proxy.register(token: token, source: source)
        let host = try XCTUnwrap(published.host)
        let port = try XCTUnwrap(published.port)
        let available = await proxy.ensurePlaybackAvailable(host: host, port: port, token: token)
        XCTAssertTrue(available)
        let wrongPort = await proxy.ensurePlaybackAvailable(host: host, port: port + 1, token: token)
        XCTAssertFalse(wrongPort)
        // Exercise the HTTP server independently of the host's LAN/VPN routing.
        var components = try XCTUnwrap(URLComponents(url: published, resolvingAgainstBaseURL: false))
        components.host = "127.0.0.1"
        let master = try XCTUnwrap(components.url)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 5
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let (playlist, _) = try await session.data(from: master.deletingLastPathComponent().appendingPathComponent("video.m3u8"))
        let segment = try XCTUnwrap(String(decoding: playlist, as: UTF8.self).split(separator: "\n").first { $0.hasPrefix("video/") })
        let url = try XCTUnwrap(URL(string: String(segment), relativeTo: master)?.absoluteURL)
        let base = master.deletingLastPathComponent()
        let (masterData, _) = try await session.data(from: master)
        XCTAssertTrue(String(decoding: masterData, as: UTF8.self).contains(#"SUBTITLES="dm""#))
        let (subtitles, _) = try await session.data(from: base.appendingPathComponent("danmaku.m3u8"))
        XCTAssertTrue(String(decoding: subtitles, as: UTF8.self).contains("danmaku/0.vtt"))
        let (vtt, subtitleResponse) = try await session.data(from: base.appendingPathComponent("danmaku/0.vtt"))
        XCTAssertEqual(subtitleResponse.mimeType, "text/vtt")
        XCTAssertTrue(String(decoding: vtt, as: UTF8.self).contains("电视弹幕"))
        let (_, invalidSubtitle) = try await session.data(from: base.appendingPathComponent("danmaku/-1.vtt"))
        XCTAssertEqual((invalidSubtitle as? HTTPURLResponse)?.statusCode, 404)
        let (initialization, _) = try await session.data(from: base.appendingPathComponent("video/init.mp4"))
        XCTAssertEqual(initialization, body.prefix(1024))
        let (_, missing) = try await session.data(from: base.appendingPathComponent("video/1.m4s"))
        XCTAssertEqual((missing as? HTTPURLResponse)?.statusCode, 404)
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 4)
        // Suspend after fetching the playlist, then use the original segment
        // URL without registering a new token or rebuilding the manifest.
        await listener.invalidate()
        let recovered = await proxy.ensurePlaybackAvailable(host: host, port: port, token: token)
        XCTAssertTrue(recovered)
        let resumedSession = URLSession(configuration: configuration)
        defer { resumedSession.invalidateAndCancel() }
        let (full, response) = try await resumedSession.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(full, body.dropFirst(1024))
        XCTAssertEqual(response.mimeType, "video/mp4")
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
        XCTAssertEqual((invalid as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Range"), "bytes */\(body.count - 1024)")
        request.setValue("bytes=-16", forHTTPHeaderField: "Range")
        let (suffix, suffixResponse) = try await session.data(for: request)
        XCTAssertEqual(suffix, body.suffix(16))
        XCTAssertEqual((suffixResponse as? HTTPURLResponse)?.statusCode, 206)
        // A HEAD probe works even without the underlying file. It must never
        // start a media read, or honor Range on a non-GET request.
        try FileManager.default.removeItem(at: file)
        request.url = base.appendingPathComponent("audio/0.m4s")
        request.httpMethod = "HEAD"
        let (empty, head) = try await session.data(for: request)
        XCTAssertEqual((head as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertTrue(empty.isEmpty)
        XCTAssertEqual(head.mimeType, "audio/mp4")
        XCTAssertEqual(head.expectedContentLength, Int64(body.count - 1024))
        request.url = base.appendingPathComponent("video.m3u8")
        let (_, manifest) = try await session.data(for: request)
        XCTAssertEqual(manifest.expectedContentLength, Int64(playlist.count))
        proxy.unregister(token: token)
        let expiredSource = await proxy.ensurePlaybackAvailable(host: host, port: port, token: token)
        XCTAssertFalse(expiredSource)
        let (_, expired) = try await session.data(for: request)
        XCTAssertEqual((expired as? HTTPURLResponse)?.statusCode, 410)
    }
}
