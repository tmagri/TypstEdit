import XCTest
import AppKit
@testable import TypstEdit

/// The sidebar tabs sit on a light, slightly cool surface in light mode and a
/// near-black frosted surface in dark mode. The selected tab paints a faint
/// tint of its own accent behind the label, so the contrast check includes
/// that tint; otherwise the orange Projects label washes out even with a
/// darker accent.
@MainActor
final class ThemeContrastTests: XCTestCase {

    private func luminance(_ color: NSColor) -> CGFloat {
        let srgb = color.usingColorSpace(.sRGB) ?? color
        func linear(_ c: CGFloat) -> CGFloat {
            c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(srgb.redComponent)
            + 0.7152 * linear(srgb.greenComponent)
            + 0.0722 * linear(srgb.blueComponent)
    }

    private func contrast(_ a: NSColor, _ b: NSColor) -> CGFloat {
        let la = luminance(a), lb = luminance(b)
        return (max(la, lb) + 0.05) / (min(la, lb) + 0.05)
    }

    private func blended(_ foreground: NSColor, over background: NSColor, opacity: CGFloat) -> NSColor {
        func mix(_ f: CGFloat, _ b: CGFloat) -> CGFloat { opacity * f + (1 - opacity) * b }
        return NSColor(
            srgbRed: mix(foreground.redComponent, background.redComponent),
            green: mix(foreground.greenComponent, background.greenComponent),
            blue: mix(foreground.blueComponent, background.blueComponent),
            alpha: 1
        )
    }

    func testTabAccentsMeetWCAGAAOnTheirSidebarSurface() {
        let lightSidebar = NSColor(srgbRed: 0.949, green: 0.953, blue: 0.969, alpha: 1)
        let darkSidebar = NSColor(srgbRed: 0.165, green: 0.165, blue: 0.176, alpha: 1)
        let accents: [ThemeManager.TabAccent] = [.orange, .indigo, .blue, .purple, .green]

        for accent in accents {
            for (isDark, sidebar) in [(false, lightSidebar), (true, darkSidebar)] {
                let accentColor = ThemeManager.tabAccent(accent, isDark: isDark)
                let selectedBackground = blended(accentColor, over: sidebar, opacity: 0.08)
                XCTAssertGreaterThanOrEqual(
                    contrast(accentColor, selectedBackground), 4.5,
                    "\(accent) in \(isDark ? "dark" : "light") mode must stay readable on its selected tint"
                )
            }
        }
    }

    func testLightTabAccentsAreDarkerThanDarkTabAccents() {
        let accents: [ThemeManager.TabAccent] = [.orange, .indigo, .blue, .purple, .green]
        for accent in accents {
            let light = ThemeManager.tabAccent(accent, isDark: false)
            let dark = ThemeManager.tabAccent(accent, isDark: true)
            XCTAssertLessThan(
                luminance(light), luminance(dark),
                "\(accent) needs a deeper light-mode variant than its dark-mode one"
            )
        }
    }
}
