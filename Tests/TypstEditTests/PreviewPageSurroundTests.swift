import XCTest
import AppKit
@testable import TypstEdit

/// The preview's surround has to contrast with the page, or PDFKit's page
/// shadow cannot mark page breaks and the pages run together as one strip.
/// Pages are white in light mode and `#1a1a1a` in dark mode
/// (`TypstCompiler.darkModePreamble`).
@MainActor
final class PreviewPageSurroundTests: XCTestCase {

    private let lightPage = NSColor.white
    private let darkPage = NSColor(srgbRed: CGFloat(0x1a) / 255, green: CGFloat(0x1a) / 255, blue: CGFloat(0x1a) / 255, alpha: 1)

    /// Rec. 601 luma of an opaque colour, in sRGB.
    private func luma(_ color: NSColor) -> CGFloat {
        let srgb = color.usingColorSpace(.sRGB) ?? color
        return 0.299 * srgb.redComponent + 0.587 * srgb.greenComponent + 0.114 * srgb.blueComponent
    }

    func testSurroundIsOpaque() {
        for isDark in [false, true] {
            let surround = ThemeManager.pdfPageSurround(isDark: isDark)
            XCTAssertEqual(surround.alphaComponent, 1,
                           "PDFKit paints a transparent background white, so the surround must be opaque")
        }
    }

    func testLightSurroundContrastsWithWhitePage() {
        let surround = ThemeManager.pdfPageSurround(isDark: false)
        XCTAssertGreaterThanOrEqual(abs(luma(lightPage) - luma(surround)), 0.12,
                                    "A near-white surround makes page breaks invisible")
    }

    func testDarkSurroundContrastsWithDarkPage() {
        let surround = ThemeManager.pdfPageSurround(isDark: true)
        XCTAssertGreaterThanOrEqual(abs(luma(darkPage) - luma(surround)), 0.05,
                                    "A surround close to the page colour makes page breaks invisible")
    }
}
