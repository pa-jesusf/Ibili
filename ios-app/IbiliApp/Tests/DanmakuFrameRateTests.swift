import XCTest
import AVFoundation
import UIKit
@testable import Ibili

@MainActor
final class DanmakuFrameRateTests: XCTestCase {
    func testSupportedOptionsIncludeHighRefreshRatesAndDefaultToSixty() {
        XCTAssertEqual(
            DanmakuFrameRateOption.allCases.map(\.rawValue),
            [30, 60, 90, 120]
        )
        XCTAssertEqual(DanmakuFrameRateOption.defaultValue, 60)
        XCTAssertEqual(DanmakuFrameRateOption.resolve(75), 60)
    }

    func testRequestedFrameRateIsCappedByDisplayCapability() {
        XCTAssertEqual(
            DanmakuCanvasView.effectiveFrameRate(
                requested: 120,
                maximumFramesPerSecond: 60
            ),
            60
        )
        XCTAssertEqual(
            DanmakuCanvasView.effectiveFrameRate(
                requested: 90,
                maximumFramesPerSecond: 120
            ),
            90
        )
    }

    func testNormalTrackHeightIsTypographyBoundOnTallPlayers() {
        XCTAssertEqual(
            DanmakuCanvasView.normalTrackHeight(
                containerHeight: 844,
                laneCount: 14,
                fontSize: 18
            ),
            29
        )
    }

    func testNormalTrackHeightStillCompressesOnShortPlayers() {
        XCTAssertEqual(
            DanmakuCanvasView.normalTrackHeight(
                containerHeight: 330,
                laneCount: 14,
                fontSize: 18
            ),
            22
        )
        XCTAssertEqual(
            DanmakuCanvasView.normalTrackHeight(
                containerHeight: 220,
                laneCount: 14,
                fontSize: 18
            ),
            20
        )
    }
}

final class DanmakuLaneAllocatorTests: XCTestCase {
    func testBurstReusesEarliestLaneInsteadOfDroppingDanmaku() {
        var allocator = DanmakuLaneAllocator(laneCount: 2)

        XCTAssertEqual(
            allocator.reserveScrollingLane(at: 10, duration: 8),
            0
        )
        XCTAssertEqual(
            allocator.reserveScrollingLane(at: 10, duration: 8),
            1
        )
        XCTAssertEqual(
            allocator.reserveScrollingLane(at: 10, duration: 8),
            0
        )
    }

    func testTopAndBottomLanesHaveIndependentCapacity() {
        var allocator = DanmakuLaneAllocator(laneCount: 3)

        XCTAssertEqual(
            allocator.reserveTopLane(at: 5, duration: 4),
            0
        )
        XCTAssertEqual(
            allocator.reserveBottomLane(at: 5, duration: 4),
            0
        )
    }
}

@MainActor
final class DanmakuSynchronizedLayerTests: XCTestCase {
    func testCastClockTracksRatePauseSeekAndReturnToLocalTimeline() async throws {
        let canvas = DanmakuCanvasView(frame: CGRect(x: 0, y: 0, width: 390, height: 220))
        let window = mount(canvas)
        defer { canvas.detach(); window.isHidden = true }
        let item = AVPlayerItem(asset: AVMutableComposition())
        let player = CastClockPlayer(playerItem: item)
        canvas.usesExternalClock = true
        canvas.attach(player)
        canvas.layoutIfNeeded()
        await Task.yield()
        let clock = try XCTUnwrap(canvas.layer.sublayers?.first)
        XCTAssertFalse(clock is AVSynchronizedLayer)
        XCTAssertEqual(clock.speed, 0)
        canvas.appendLocalEcho(DanmakuItemDTO(timeSec: 0, mode: 1, color: 0xFFFFFF, fontSize: 25, text: "test"))
        XCTAssertEqual(clock.sublayers?.flatMap { $0.sublayers ?? [] }.count, 1)
        player.rate = 2
        await drainMainQueue()
        XCTAssertEqual(clock.speed, 2)
        player.rate = 0
        await drainMainQueue()
        XCTAssertEqual(clock.speed, 0)
        player.seconds = 42
        NotificationCenter.default.post(name: .AVPlayerItemTimeJumped, object: item)
        await drainMainQueue()
        XCTAssertEqual(clock.timeOffset, 42, accuracy: 0.001)
        XCTAssertEqual(clock.sublayers?.flatMap { $0.sublayers ?? [] }.count, 0)
        canvas.usesExternalClock = false
        XCTAssertNil(clock.superlayer)
        let sync = try XCTUnwrap(canvas.layer.sublayers?.first as? AVSynchronizedLayer)
        XCTAssertTrue(sync.playerItem === item)
        canvas.usesExternalClock = true
        XCTAssertNil(sync.superlayer)
        XCTAssertFalse(canvas.layer.sublayers?.first is AVSynchronizedLayer)
    }

    private func drainMainQueue() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    func testPausedLiveMessagesDoNotAccumulateButLocalEchoCanReplay() async throws {
        let canvas = DanmakuCanvasView(frame: CGRect(x: 0, y: 0, width: 390, height: 220))
        let window = mount(canvas)
        defer { window.isHidden = true }
        let player = AVPlayer(playerItem: AVPlayerItem(asset: AVMutableComposition()))
        canvas.attach(player)
        canvas.layoutIfNeeded()
        await Task.yield()
        await Task.yield()
        let sync = try XCTUnwrap(canvas.layer.sublayers?.compactMap { $0 as? AVSynchronizedLayer }.first)
        let item = DanmakuItemDTO(timeSec: 0, mode: 1, color: 0xFFFFFF, fontSize: 25, text: "test")
        canvas.displayLive(repeatElement(item, count: 1000))
        canvas.appendLocalEcho(item)
        canvas.laneCount += 1
        XCTAssertEqual(sync.sublayers?.flatMap { $0.sublayers ?? [] }.count, 1)
        canvas.detach()
    }

    func testDenseBurstMaterializesEveryDanmaku() async throws {
        let canvas = DanmakuCanvasView(frame: CGRect(x: 0, y: 0, width: 390, height: 220))
        let window = mount(canvas)
        defer { window.isHidden = true }
        let items = (0..<200).map { index in
            DanmakuItemDTO(
                timeSec: 0,
                mode: 1,
                color: 0xFFFFFF,
                fontSize: 25,
                text: "burst-\(index)"
            )
        }
        canvas.setItems(items)
        let player = AVPlayer(playerItem: AVPlayerItem(asset: AVMutableComposition()))
        canvas.attach(player)
        canvas.layoutIfNeeded()
        await Task.yield()
        await Task.yield()

        let synchronizedLayer = canvas.layer.sublayers?
            .compactMap { $0 as? AVSynchronizedLayer }
            .first
        XCTAssertNotNil(synchronizedLayer)
        let materializedLayers = synchronizedLayer?.sublayers?
            .flatMap { $0.sublayers ?? [] }
            ?? []
        XCTAssertEqual(materializedLayers.count, items.count)
        let movement = materializedLayers.first?
            .animation(forKey: "danmaku.scroll")
        XCTAssertNotNil(movement)
        XCTAssertEqual(movement?.preferredFrameRateRange.preferred, 60)
        let content = try XCTUnwrap(
            materializedLayers.first?.sublayers?.first(where: { $0.contents != nil })
        )
        let image = try XCTUnwrap(content.contents) as! CGImage
        XCTAssertTrue(hasBrightOpaquePixel(in: image))
        canvas.detach()
    }

    func testNormalAndModeSevenBulletsShareSynchronizedTimeline() async throws {
        let canvas = DanmakuCanvasView(frame: CGRect(x: 0, y: 0, width: 390, height: 220))
        let window = mount(canvas)
        defer { window.isHidden = true }
        let modeSevenPayload: [Any] = [
            "0.1", "0.1", "1-0.4", 4, "advanced", 0, 0,
            "0.7", "0.6", 1_000, 200, 1, "", 1,
        ]
        let payloadData = try JSONSerialization.data(withJSONObject: modeSevenPayload)
        let payloadText = try XCTUnwrap(String(data: payloadData, encoding: .utf8))
        canvas.setItems([
            DanmakuItemDTO(
                timeSec: 0,
                mode: 1,
                color: 0xFFFFFF,
                fontSize: 25,
                text: "normal"
            ),
            DanmakuItemDTO(
                timeSec: 0,
                mode: 7,
                color: 0xFFFFFF,
                fontSize: 25,
                text: payloadText
            ),
        ])
        let player = AVPlayer(playerItem: AVPlayerItem(asset: AVMutableComposition()))
        canvas.attach(player)
        canvas.layoutIfNeeded()
        await Task.yield()
        await Task.yield()

        let synchronizedLayer = try XCTUnwrap(
            canvas.layer.sublayers?.compactMap { $0 as? AVSynchronizedLayer }.first
        )
        XCTAssertEqual(synchronizedLayer.sublayers?.count, 2)
        let materializedLayers = synchronizedLayer.sublayers?
            .flatMap { $0.sublayers ?? [] }
            ?? []
        XCTAssertEqual(materializedLayers.count, 2)
        XCTAssertTrue(materializedLayers.contains(where: {
            $0.animation(forKey: "danmaku.special.position") != nil
                && $0.animation(forKey: "danmaku.visibility") != nil
        }))
        let specialLayer = materializedLayers.first(where: {
            $0.animation(forKey: "danmaku.special.position") != nil
        })
        XCTAssertTrue(specialLayer?.sublayers?.contains(where: { $0.contents != nil }) == true)

        canvas.attach(player)
        await Task.yield()
        let attachedAgain = canvas.layer.sublayers?
            .compactMap { $0 as? AVSynchronizedLayer }
            .first
        XCTAssertTrue(attachedAgain === synchronizedLayer)
        canvas.detach()
    }

    func testDisabledDetachedAndPictureInPictureCanvasStopScheduling() async {
        let canvas = DanmakuCanvasView(frame: CGRect(x: 0, y: 0, width: 390, height: 220))
        let window = mount(canvas)
        defer { window.isHidden = true }
        let player = AVPlayer(playerItem: AVPlayerItem(asset: AVMutableComposition()))
        canvas.attach(player)
        XCTAssertTrue(canvas.isRenderingActive)
        canvas.renderingEnabled = false
        XCTAssertFalse(canvas.isRenderingActive)
        XCTAssertFalse(canvas.layer.sublayers?.contains(where: { $0 is AVSynchronizedLayer }) == true)
        canvas.setItems([DanmakuItemDTO(timeSec: 0, mode: 1, color: 0xFFFFFF, fontSize: 25, text: "resume")])
        canvas.renderingEnabled = true
        XCTAssertTrue(canvas.isRenderingActive)
        canvas.presentationAllowsRendering = false
        XCTAssertFalse(canvas.isRenderingActive)
        canvas.presentationAllowsRendering = true
        XCTAssertTrue(canvas.isRenderingActive)
        canvas.removeFromSuperview()
        XCTAssertFalse(canvas.isRenderingActive)
        window.addSubview(canvas)
        await Task.yield()
        XCTAssertTrue(canvas.isRenderingActive)
        canvas.detach()
        XCTAssertFalse(canvas.isRenderingActive)
    }

    private func mount(_ canvas: DanmakuCanvasView) -> UIWindow {
        let window = UIWindow(frame: canvas.frame)
        window.rootViewController = UIViewController()
        window.isHidden = false
        canvas.renderingEnabled = true
        window.addSubview(canvas)
        return window
    }

    private func hasBrightOpaquePixel(in image: CGImage) -> Bool {
        let bytesPerPixel = 4
        let bytesPerRow = image.width * bytesPerPixel
        var pixels = [UInt8](repeating: 0, count: bytesPerRow * image.height)
        guard let context = CGContext(
            data: &pixels,
            width: image.width,
            height: image.height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                | CGBitmapInfo.byteOrder32Big.rawValue
        ) else {
            return false
        }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))

        return stride(from: 0, to: pixels.count, by: bytesPerPixel).contains { offset in
            let alpha = pixels[offset + 3]
            let brightestChannel = max(pixels[offset], pixels[offset + 1], pixels[offset + 2])
            return alpha > 32 && brightestChannel > 180
        }
    }
}

private final class CastClockPlayer: AVPlayer {
    var seconds = 0.0
    private var speed: Float = 0
    override func currentTime() -> CMTime { CMTime(seconds: seconds, preferredTimescale: 600) }
    override var timeControlStatus: AVPlayer.TimeControlStatus { speed > 0 ? .playing : .paused }
    override var rate: Float {
        get { speed }
        set {
            willChangeValue(forKey: "rate")
            speed = newValue
            didChangeValue(forKey: "rate")
        }
    }
}
