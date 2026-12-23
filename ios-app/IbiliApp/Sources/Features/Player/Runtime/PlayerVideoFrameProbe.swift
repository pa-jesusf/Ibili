import AVFoundation
import CoreVideo
import QuartzCore

/// A short-lived observer used after a network stall. AVKit keeps rendering
/// normally. The output confirms decoder activity independently of audio.
@MainActor
final class PlayerVideoFrameProbe {
    private weak var item: AVPlayerItem?
    private let output = AVPlayerItemVideoOutput(outputSettings: nil)
    private var lastFrameTime: CMTime?
    private var unchangedSamples = 0
    private(set) var advancingFrameCount = 0
    private(set) var lastPixelBuffer: CVPixelBuffer?

    init(item: AVPlayerItem) {
        self.item = item
        item.add(output)
        sample()
    }

    func sample() {
        let time = output.itemTime(forHostTime: CACurrentMediaTime())
        var displayTime = CMTime.invalid
        if time.isNumeric, output.hasNewPixelBuffer(forItemTime: time),
           let buffer = output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: &displayTime),
           displayTime.isNumeric, lastFrameTime != displayTime {
            if lastFrameTime != nil { advancingFrameCount += 1 }
            lastFrameTime = displayTime
            lastPixelBuffer = buffer
            unchangedSamples = 0
        } else if lastFrameTime != nil {
            unchangedSamples += 1
        }
    }

    var hasAdvancingFrames: Bool { advancingFrameCount > 0 && unchangedSamples == 0 }
    var hasStalledFrames: Bool { unchangedSamples >= 3 }

    func detach() {
        item?.remove(output)
        item = nil
    }
}
