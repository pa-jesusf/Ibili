import UIKit

struct PlayerPageLayoutMetrics: Equatable {
    let viewportSize: CGSize
    let interfaceIdiom: UIUserInterfaceIdiom
    var videoSizeHint: CGSize? = nil

    private var maximumInlinePlayerHeight: CGFloat {
        max(1, viewportSize.height * 0.5)
    }

    private var minimumInlinePlayerHeight: CGFloat {
        min(
            maximumInlinePlayerHeight,
            max(180, viewportSize.width * 9.0 / 32.0)
        )
    }

    var usesLandscapePageScroll: Bool {
        interfaceIdiom == .phone && viewportSize.width > viewportSize.height
    }

    var expandedPlayerHeight: CGFloat {
        guard !usesLandscapePageScroll else {
            return max(1, viewportSize.height)
        }

        let fallbackHeight = viewportSize.width * 9.0 / 16.0
        guard let videoSizeHint,
              videoSizeHint.width.isFinite,
              videoSizeHint.height.isFinite,
              videoSizeHint.width > 0,
              videoSizeHint.height > 0 else {
            return min(maximumInlinePlayerHeight, max(1, fallbackHeight))
        }

        let aspectFittedHeight = viewportSize.width * videoSizeHint.height / videoSizeHint.width
        return min(
            maximumInlinePlayerHeight,
            max(minimumInlinePlayerHeight, aspectFittedHeight)
        )
    }

    func detailViewportHeight(visiblePlayerHeight: CGFloat) -> CGFloat {
        usesLandscapePageScroll
            ? max(1, viewportSize.height)
            : max(1, viewportSize.height - visiblePlayerHeight)
    }

    /// Resolves the detail width from the live player viewport. This avoids
    /// carrying a landscape safe-area width into the portrait layout during
    /// an orientation transition.
    func detailContentWidth(
        playerWidth: CGFloat,
        safeViewportWidth: CGFloat,
        leadingInset: CGFloat
    ) -> CGFloat {
        let availableWidth = max(1, playerWidth - max(0, leadingInset))
        guard usesLandscapePageScroll else { return max(1, playerWidth) }
        guard safeViewportWidth.isFinite, safeViewportWidth > 0 else {
            return availableWidth
        }
        return min(safeViewportWidth, availableWidth)
    }
}

enum PlayerCollapseScrollAction: Equatable {
    case collapse
    case expandAtTop
}

final class PlayerCollapseScrollTracker {
    private let collapseTriggerDistance: CGFloat
    private let topRestoreOverscroll: CGFloat

    private(set) var currentOffset: CGFloat = 0
    private var collapseStartOffset: CGFloat?

    init(collapseTriggerDistance: CGFloat = 56, topRestoreOverscroll: CGFloat = 36) {
        self.collapseTriggerDistance = collapseTriggerDistance
        self.topRestoreOverscroll = topRestoreOverscroll
    }

    func pauseBecameEligible() {
        collapseStartOffset = max(0, currentOffset)
    }

    func update(
        offset: CGFloat,
        pauseEligible: Bool,
        isCollapsed: Bool
    ) -> PlayerCollapseScrollAction? {
        currentOffset = offset

        if isCollapsed {
            guard offset <= -topRestoreOverscroll else { return nil }
            collapseStartOffset = 0
            return .expandAtTop
        }

        guard pauseEligible else {
            collapseStartOffset = nil
            return nil
        }

        let clampedOffset = max(0, offset)
        let startOffset = collapseStartOffset ?? clampedOffset
        collapseStartOffset = startOffset
        guard clampedOffset - startOffset >= collapseTriggerDistance else { return nil }
        collapseStartOffset = nil
        return .collapse
    }

    func reset() {
        currentOffset = 0
        collapseStartOffset = nil
    }
}
