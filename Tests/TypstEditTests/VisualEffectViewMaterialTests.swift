import XCTest
import AppKit
@testable import TypstEdit

/// The window's HUD material is dark even when the app is in light mode. In
/// light mode it must fall back to a light window background material so the
/// title bar controls do not sit dark-on-grey.
final class VisualEffectViewMaterialTests: XCTestCase {

    func testHudWindowResolvesToLightMaterialInLightMode() {
        XCTAssertEqual(
            VisualEffectView.resolvedMaterial(.hudWindow, isDark: false),
            .underWindowBackground
        )
    }

    func testHudWindowStaysHudWindowInDarkMode() {
        XCTAssertEqual(
            VisualEffectView.resolvedMaterial(.hudWindow, isDark: true),
            .hudWindow
        )
    }

    func testOtherMaterialsAreNotRemapped() {
        XCTAssertEqual(
            VisualEffectView.resolvedMaterial(.sidebar, isDark: false),
            .sidebar
        )
        XCTAssertEqual(
            VisualEffectView.resolvedMaterial(.sidebar, isDark: true),
            .sidebar
        )
    }
}
