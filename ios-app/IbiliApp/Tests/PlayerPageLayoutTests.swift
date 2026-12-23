import XCTest
import UIKit
@testable import Ibili

final class PlayerPageLayoutTests: XCTestCase {
    func testPhoneLandscapeUsesViewportHeightForPlayerAndDetailPages() {
        let metrics = PlayerPageLayoutMetrics(
            viewportSize: CGSize(width: 844, height: 390),
            interfaceIdiom: .phone
        )

        XCTAssertTrue(metrics.usesLandscapePageScroll)
        XCTAssertEqual(metrics.expandedPlayerHeight, 390)
        XCTAssertEqual(metrics.detailViewportHeight(visiblePlayerHeight: 390), 390)
    }

    func testPhonePortraitKeepsExistingFixedPlayerAndDetailViewportLayout() {
        let metrics = PlayerPageLayoutMetrics(
            viewportSize: CGSize(width: 390, height: 844),
            interfaceIdiom: .phone,
            videoSizeHint: CGSize(width: 1920, height: 1080)
        )
        let playerHeight = 390 * 9.0 / 16.0

        XCTAssertFalse(metrics.usesLandscapePageScroll)
        XCTAssertEqual(metrics.expandedPlayerHeight, playerHeight, accuracy: 0.001)
        XCTAssertEqual(
            metrics.detailViewportHeight(visiblePlayerHeight: playerHeight),
            844 - playerHeight,
            accuracy: 0.001
        )
    }

    func testPhonePortraitVerticalVideoKeepsHalfForDetail() {
        let metrics = PlayerPageLayoutMetrics(
            viewportSize: CGSize(width: 390, height: 844),
            interfaceIdiom: .phone,
            videoSizeHint: CGSize(width: 1080, height: 1920)
        )

        XCTAssertFalse(metrics.usesLandscapePageScroll)
        XCTAssertEqual(metrics.expandedPlayerHeight, 844 * 0.5, accuracy: 0.001)
        XCTAssertEqual(
            metrics.detailViewportHeight(visiblePlayerHeight: metrics.expandedPlayerHeight),
            844 * 0.5,
            accuracy: 0.001
        )
    }

    func testPhonePortraitSquareVideoUsesFullAvailableWidth() {
        let metrics = PlayerPageLayoutMetrics(
            viewportSize: CGSize(width: 390, height: 844),
            interfaceIdiom: .phone,
            videoSizeHint: CGSize(width: 1080, height: 1080)
        )

        XCTAssertEqual(metrics.expandedPlayerHeight, 390, accuracy: 0.001)
    }

    func testVeryWideVideoKeepsMinimumHeightForNativeControls() {
        let metrics = PlayerPageLayoutMetrics(
            viewportSize: CGSize(width: 390, height: 844),
            interfaceIdiom: .phone,
            videoSizeHint: CGSize(width: 3840, height: 720)
        )

        XCTAssertEqual(metrics.expandedPlayerHeight, 180, accuracy: 0.001)
    }

    func testInvalidVideoSizeFallsBackToSixteenByNine() {
        let metrics = PlayerPageLayoutMetrics(
            viewportSize: CGSize(width: 390, height: 844),
            interfaceIdiom: .phone,
            videoSizeHint: CGSize(width: 0, height: 1080)
        )

        XCTAssertEqual(metrics.expandedPlayerHeight, 390 * 9.0 / 16.0, accuracy: 0.001)
    }

    func testIPadLandscapeDoesNotUsePhonePageScrollAndKeepsHalfForDetail() {
        let metrics = PlayerPageLayoutMetrics(
            viewportSize: CGSize(width: 1194, height: 834),
            interfaceIdiom: .pad,
            videoSizeHint: CGSize(width: 1080, height: 1920)
        )

        XCTAssertFalse(metrics.usesLandscapePageScroll)
        XCTAssertEqual(metrics.expandedPlayerHeight, 834 * 0.5, accuracy: 0.001)
        XCTAssertEqual(
            metrics.detailViewportHeight(visiblePlayerHeight: metrics.expandedPlayerHeight),
            834 * 0.5,
            accuracy: 0.001
        )
    }

    func testPortraitDetailWidthUsesLivePlayerWidthAfterLandscapeSafeAreaMeasurement() {
        let metrics = PlayerPageLayoutMetrics(
            viewportSize: CGSize(width: 390, height: 844),
            interfaceIdiom: .phone
        )

        XCTAssertEqual(
            metrics.detailContentWidth(
                playerWidth: 390,
                safeViewportWidth: 724,
                leadingInset: 59
            ),
            390
        )
    }

    func testLandscapeDetailWidthStaysInsidePlayerAfterSafeAreaPadding() {
        let metrics = PlayerPageLayoutMetrics(
            viewportSize: CGSize(width: 844, height: 390),
            interfaceIdiom: .phone
        )

        XCTAssertEqual(
            metrics.detailContentWidth(
                playerWidth: 844,
                safeViewportWidth: 900,
                leadingInset: 59
            ),
            785
        )
    }
}

final class PlayerCollapseScrollTrackerTests: XCTestCase {
    func testCollapseLatchesAfterPausedScrollThreshold() {
        let tracker = PlayerCollapseScrollTracker(
            collapseTriggerDistance: 56,
            topRestoreOverscroll: 36
        )
        _ = tracker.update(offset: 120, pauseEligible: false, isCollapsed: false)
        tracker.pauseBecameEligible()

        XCTAssertNil(tracker.update(offset: 175, pauseEligible: true, isCollapsed: false))
        XCTAssertEqual(
            tracker.update(offset: 176, pauseEligible: true, isCollapsed: false),
            .collapse
        )
    }

    func testCollapsedPlayerIgnoresRememberedPositionAndOnlyExpandsPastTop() {
        let tracker = PlayerCollapseScrollTracker(
            collapseTriggerDistance: 56,
            topRestoreOverscroll: 36
        )

        XCTAssertNil(tracker.update(offset: 120, pauseEligible: true, isCollapsed: true))
        XCTAssertNil(tracker.update(offset: 0, pauseEligible: true, isCollapsed: true))
        XCTAssertNil(tracker.update(offset: -35, pauseEligible: true, isCollapsed: true))
        XCTAssertEqual(
            tracker.update(offset: -36, pauseEligible: true, isCollapsed: true),
            .expandAtTop
        )
    }

    func testPlayingScrollNeverArmsCollapse() {
        let tracker = PlayerCollapseScrollTracker()

        XCTAssertNil(tracker.update(offset: 0, pauseEligible: false, isCollapsed: false))
        XCTAssertNil(tracker.update(offset: 200, pauseEligible: false, isCollapsed: false))
    }
}

final class DynamicLayoutTests: XCTestCase {
    func testCardAndInnerContentWidthsUseDistinctInsets() {
        let cardWidth = DynamicLayout.cardWidth(containerWidth: 390)
        let contentWidth = DynamicLayout.contentWidth(cardWidth: cardWidth)

        XCTAssertEqual(cardWidth, 366)
        XCTAssertEqual(contentWidth, 338)
        XCTAssertEqual(
            contentWidth + DynamicLayout.cardPad * 2 + DynamicLayout.outerPad * 2,
            390
        )
    }

    func testActiveSplitUsesActualContainerInsteadOfPreviewWidth() {
        XCTAssertEqual(
            DynamicLayout.feedWidth(
                containerSize: CGSize(width: 1024, height: 768),
                isPad: true,
                splitRootIsActive: true,
                splitPreviewLeftWidth: 780
            ),
            1024
        )
    }

    func testActiveSplitIgnoresNarrowStalePreviewWidth() {
        XCTAssertEqual(
            DynamicLayout.feedWidth(
                containerSize: CGSize(width: 1024, height: 768),
                isPad: true,
                splitRootIsActive: true,
                splitPreviewLeftWidth: 390
            ),
            1024
        )
    }

    func testPortraitIgnoresStaleLandscapePreviewWidth() {
        XCTAssertEqual(
            DynamicLayout.feedWidth(
                containerSize: CGSize(width: 768, height: 1024),
                isPad: true,
                splitRootIsActive: false,
                splitPreviewLeftWidth: 640
            ),
            768
        )
    }

    func testWidePadPreviewWidthIsClampedToCurrentContainer() {
        XCTAssertEqual(
            DynamicLayout.feedWidth(
                containerSize: CGSize(width: 1024, height: 768),
                isPad: true,
                splitRootIsActive: false,
                splitPreviewLeftWidth: 1200
            ),
            1024
        )
    }

    func testPhoneLandscapeUsesCompactReadingWidth() {
        XCTAssertEqual(
            DynamicLayout.feedWidth(
                containerSize: CGSize(width: 844, height: 390),
                isPad: false,
                splitRootIsActive: false,
                splitPreviewLeftWidth: 560
            ),
            DynamicLayout.phoneLandscapeMaxFeedWidth
        )
    }

    func testNarrowPhoneLandscapeDoesNotAddArtificialWidth() {
        XCTAssertEqual(
            DynamicLayout.feedWidth(
                containerSize: CGSize(width: 568, height: 320),
                isPad: false,
                splitRootIsActive: false,
                splitPreviewLeftWidth: nil
            ),
            568
        )
    }

    func testPhonePortraitStillUsesItsActualContainerWidth() {
        XCTAssertEqual(
            DynamicLayout.feedWidth(
                containerSize: CGSize(width: 390, height: 844),
                isPad: false,
                splitRootIsActive: false,
                splitPreviewLeftWidth: 620
            ),
            390
        )
    }
}
