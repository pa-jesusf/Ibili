import AVKit

/// AirPlay owns the decoder. Give AVKit a single status frame rather than
/// binding a second video output to the receiver's player.
@MainActor
final class CastPictureInPictureSource: NSObject, @preconcurrency AVPictureInPictureSampleBufferPlaybackDelegate {
    let layer = AVSampleBufferDisplayLayer()
    private var observation: NSKeyValueObservation?
    private weak var controller: AVPictureInPictureController?
    private weak var player: AVPlayer?
    private var paused = true
    private let setPlaying: (Bool) -> Void
    private let skipByInterval: (CMTime) -> Void

    init(setPlaying: @escaping (Bool) -> Void,
         skipByInterval: @escaping (CMTime) -> Void) {
        self.setPlaying = setPlaying
        self.skipByInterval = skipByInterval
    }

    func install(in view: UIView, player: AVPlayer, title: String) -> AVPictureInPictureController? {
        guard let sample = Self.statusFrame(title: title) else { return nil }
        self.player = player
        paused = player.timeControlStatus != .playing && player.rate == 0
        layer.frame = view.bounds
        view.layer.addSublayer(layer)
        let source = AVPictureInPictureController.ContentSource(sampleBufferDisplayLayer: layer, playbackDelegate: self)
        let controller = AVPictureInPictureController(contentSource: source)
        self.controller = controller
        // This is a VOD status layer. Marking it linear makes AVKit expose a
        // Live style PiP surface with only Stop and hides the ±10 second
        // controls that the underlying AVPlayer can handle.
        controller.requiresLinearPlayback = false
        layer.enqueue(sample)
        observation = player.observe(\.rate, options: [.initial, .new]) { [weak self] _, change in
            guard let rate = change.newValue else { return }
            Task { @MainActor [weak self] in
                guard let self, self.paused != (rate == 0) else { return }
                self.paused = rate == 0
                self.controller?.invalidatePlaybackState()
            }
        }
        return controller
    }

    private static func statusFrame(title: String) -> CMSampleBuffer? {
        let width = 640, height = 360
        var image: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:] as NSDictionary] as CFDictionary
        guard CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, attributes, &image) == 0,
              let image, CVPixelBufferLockBaseAddress(image, []) == 0 else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(image, []) }
        guard let context = CGContext(data: CVPixelBufferGetBaseAddress(image), width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(image), space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue) else { return nil }
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: 1, y: -1)
        UIGraphicsPushContext(context)
        context.setFillColor(UIColor(white: 0.09, alpha: 1).cgColor)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        UIImage(systemName: "airplayvideo")?.withTintColor(.white, renderingMode: .alwaysOriginal)
            .draw(in: CGRect(x: 280, y: 96, width: 80, height: 68))
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        style.lineBreakMode = .byTruncatingTail
        for (text, y, size) in [("正在投屏", 188, 34), (title, 240, 24)] {
            (text as NSString).draw(in: CGRect(x: 40, y: y, width: 560, height: size + 10),
                withAttributes: [.font: UIFont.systemFont(ofSize: CGFloat(size), weight: .medium),
                                 .foregroundColor: UIColor.white, .paragraphStyle: style])
        }
        UIGraphicsPopContext()
        var format: CMVideoFormatDescription?
        var sample: CMSampleBuffer?
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: image,
                  formatDescriptionOut: &format) == 0, let format,
              CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: image, formatDescription: format,
                  sampleTiming: &timing, sampleBufferOut: &sample) == 0, let sample else { return nil }
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
              let flags = (attachments as NSArray).firstObject as? NSMutableDictionary else { return nil }
        flags[kCMSampleAttachmentKey_DisplayImmediately] = true
        return sample
    }

    func pictureInPictureController(_ controller: AVPictureInPictureController, setPlaying playing: Bool) {
        setPlaying(playing)
    }

    func pictureInPictureControllerTimeRangeForPlayback(_ controller: AVPictureInPictureController) -> CMTimeRange {
        guard let duration = player?.currentItem?.duration,
              duration.isNumeric, duration.seconds.isFinite, duration.seconds > 0 else {
            return CMTimeRange(start: .zero, duration: .positiveInfinity)
        }
        return CMTimeRange(start: .zero, duration: duration)
    }

    func pictureInPictureControllerIsPlaybackPaused(_ controller: AVPictureInPictureController) -> Bool { paused }

    func pictureInPictureController(_ controller: AVPictureInPictureController, didTransitionToRenderSize size: CMVideoDimensions) {}

    func pictureInPictureController(_ controller: AVPictureInPictureController, skipByInterval interval: CMTime,
                                    completion: @escaping () -> Void) {
        skipByInterval(interval)
        completion()
    }
}
