import SwiftUI
import XCTest
@testable import Ibili

final class AppAppearanceTests: XCTestCase {
    func testSystemReleasesTheWindowOverride() {
        XCTAssertNil(AppAppearance.system.colorScheme)
        XCTAssertEqual(AppAppearance.light.colorScheme, .light)
        XCTAssertEqual(AppAppearance.dark.colorScheme, .dark)
    }

    func testLightSurfacesAreSofterAndDarkAndHighContrastKeepSystemColors() {
        let light = UITraitCollection(userInterfaceStyle: .light)
        let dark = UITraitCollection(userInterfaceStyle: .dark)
        let high = UITraitCollection(traitsFrom: [light, UITraitCollection(accessibilityContrast: .high)])
        for (color, system) in [(IbiliTheme.backgroundUIColor, UIColor.systemBackground),
                                (IbiliTheme.surfaceUIColor, UIColor.secondarySystemBackground)] {
            XCTAssertLessThan(luminance(color.resolvedColor(with: light)), luminance(system.resolvedColor(with: light)))
            for traits in [dark, high] {
                XCTAssertEqual(color.resolvedColor(with: traits), system.resolvedColor(with: traits))
            }
        }
        XCTAssertGreaterThan(luminance(IbiliTheme.backgroundUIColor.resolvedColor(with: light)),
                             luminance(IbiliTheme.surfaceUIColor.resolvedColor(with: light)))
    }

    func testAccentTextContrastOnPageAndGroupedSurfaces() {
        for style in [UIUserInterfaceStyle.dark, .light] {
            let traits = UITraitCollection(userInterfaceStyle: style)
            let ink = luminance(IbiliTheme.accentUIColor.resolvedColor(with: traits))
            for surface in [UIColor.systemBackground, .secondarySystemBackground,
                            IbiliTheme.backgroundUIColor, IbiliTheme.surfaceUIColor] {
                let paper = luminance(surface.resolvedColor(with: traits))
                XCTAssertGreaterThanOrEqual((max(ink, paper) + 0.05) / (min(ink, paper) + 0.05), 4.5)
            }
        }
    }

    private func luminance(_ color: UIColor) -> CGFloat {
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        XCTAssertTrue(color.getRed(&red, green: &green, blue: &blue, alpha: &alpha))
        func linear(_ channel: CGFloat) -> CGFloat {
            channel <= 0.04045 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
    }
}
