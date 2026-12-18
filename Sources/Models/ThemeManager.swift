import SwiftUI
import AppKit

enum AppTheme: String, CaseIterable, Identifiable {
    case system = "System"
    case light = "Light"
    case dark = "Dark"
    var id: String { self.rawValue }
    
    var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}

@MainActor
class ThemeManager: ObservableObject {
    @AppStorage("appTheme") var appTheme: AppTheme = .system {
        willSet { objectWillChange.send() }
        didSet { Self.applyDockIcon(for: appTheme) }
    }

    init() {
        // Picks up a persisted "Dark" preference immediately on launch, before
        // any explicit theme change happens this session.
        Self.applyDockIcon(for: appTheme)
    }

    /// The Dock tile normally stays the default light/blue artwork. When the
    /// user explicitly forces Dark theme in Settings, swap the running app's
    /// Dock icon for the black "dark mode" variant so it matches the rest of
    /// the system's dark utility icons (FaceTime, Phone, Reminders, ...).
    /// This only affects the live running app; Finder/Launchpad keep showing
    /// the bundle's default icon.
    private static func applyDockIcon(for theme: AppTheme) {
        NSApp.applicationIconImage = (theme == .dark) ? darkIconImage : nil
    }

    private static let darkIconImage: NSImage? = {
        if let path = ModuleResources.main.path(forResource: "AppIconDark", ofType: "png") {
            return NSImage(contentsOfFile: path)
        }
        return nil
    }()
    
    /// The tab strip's accent roles. Each role gets a deeper variant in light
    /// mode because the stock system colours are too bright on a pale surface,
    /// and a brighter one in dark mode so it stays legible on the dark sidebar.
    enum TabAccent {
        case orange, indigo, blue, purple, green
    }

    /// Returns a colour that resolves against the current appearance.
    private static func adaptive(light: NSColor, dark: NSColor) -> Color {
        Color(NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
        })
    }

    private static func rgb(_ hex: UInt32, alpha: CGFloat = 1) -> NSColor {
        NSColor(
            srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255,
            alpha: alpha
        )
    }

    static func tabAccent(_ accent: TabAccent, isDark: Bool) -> NSColor {
        switch accent {
        case .orange:
            return isDark ? rgb(0xFF9F0A) : rgb(0xAC4500)
        case .indigo:
            return isDark ? rgb(0x9B99FF) : rgb(0x4338CA)
        case .blue:
            return isDark ? rgb(0x66B2FF) : rgb(0x0B5FCC)
        case .purple:
            return isDark ? rgb(0xD883FF) : rgb(0x7E22CE)
        case .green:
            return isDark ? rgb(0x3DDC68) : rgb(0x187138)
        }
    }

    func tabColor(_ accent: TabAccent) -> Color {
        Color(NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return Self.tabAccent(accent, isDark: isDark)
        })
    }

    /// Slightly opaque scrim painted once over the window's material. The
    /// material still gives the frosted look, but the desktop behind the
    /// window can no longer wash out sidebar labels and tab accents.
    var windowTint: Color {
        Self.adaptive(
            light: NSColor.white.withAlphaComponent(0.50),
            dark: NSColor.black.withAlphaComponent(0.20)
        )
    }

    var mainBackground: Color { .clear }

    /// The sidebar pane's surface. Layered over `windowTint`, this makes the
    /// sidebar mostly opaque without flattening the vibrancy entirely.
    var sidebarBackground: Color {
        Self.adaptive(
            light: Self.rgb(0xF2F3F7, alpha: 0.45),
            dark: NSColor.black.withAlphaComponent(0.22)
        )
    }
    
    var editorBackground: Color {
        Self.adaptive(
            light: NSColor.white.withAlphaComponent(0.68),
            dark: NSColor.black.withAlphaComponent(0.33)
        )
    }
    
    /// Opaque colour drawn around and between the preview's pages. The 20 pt
    /// frame around the `PDFView` uses it as well as the view itself, so the
    /// two read as one surface.
    ///
    /// It has to contrast with the page, or page breaks vanish. PDFKit does
    /// draw a gap and a shadow between pages, but that shadow is only a few
    /// percent darker than the page, which is invisible once the page and its
    /// surround share a colour: white pages on the old white background ran
    /// together into one continuous strip. Pages are white in light mode and
    /// `#1a1a1a` in dark mode (`TypstCompiler.darkModePreamble`), so the light
    /// surround is a mid grey and the dark one near-black.
    ///
    /// Must stay opaque: PDFKit paints a transparent background white, and the
    /// colour must not depend on the vibrancy behind the window, which the
    /// `PDFView` cannot see.
    static func pdfPageSurround(isDark: Bool) -> NSColor {
        isDark
            ? NSColor(srgbRed: 0.04, green: 0.04, blue: 0.04, alpha: 1)   // #0a0a0a
            : NSColor(srgbRed: 0.82, green: 0.82, blue: 0.82, alpha: 1)   // #d1d1d1
    }
    
    var pdfBackground: Color {
        Color(NSColor(name: nil) { appearance in
            Self.pdfPageSurround(isDark: appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua)
        })
    }
    
    var textColor: Color { Color.primary }
    var secondaryTextColor: Color { Color.secondary }
    var accentColor: Color { Color.accentColor }
    var shadowColor: Color { Color.black.opacity(0.3) }
    var shadowRadius: CGFloat { 10 }
    var contentOverlay: Color { .clear }
    
    /// Header strip for sections inside the sidebar (Source Control, Issues).
    /// More opaque than the sidebar surface so the header reads as its own row.
    var sidebarHeaderBackground: Color {
        Self.adaptive(
            light: NSColor.white.withAlphaComponent(0.55),
            dark: NSColor.black.withAlphaComponent(0.35)
        )
    }

    /// Subtle fill behind icon buttons in the document title bar. Kept light
    /// enough that the primary-coloured icon stays legible in both themes.
    var toolbarButtonBackground: Color {
        Self.adaptive(
            light: NSColor.black.withAlphaComponent(0.06),
            dark: NSColor.white.withAlphaComponent(0.14)
        )
    }

    /// Fill behind the document name chip and the Share control.
    var toolbarChipBackground: Color {
        Self.adaptive(
            light: NSColor.black.withAlphaComponent(0.09),
            dark: NSColor.white.withAlphaComponent(0.24)
        )
    }

    /// Divider between title-bar action groups.
    var toolbarSeparator: Color {
        Self.adaptive(
            light: NSColor.black.withAlphaComponent(0.18),
            dark: NSColor.white.withAlphaComponent(0.22)
        )
    }
    
    var searchPanelBackground: Color {
        Color(NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? 
            NSColor.black.withAlphaComponent(0.6) : NSColor.white.withAlphaComponent(0.8)
        })
    }
    
    var searchFieldBackground: Color {
        Color(NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? 
            NSColor.black.withAlphaComponent(0.3) : NSColor.black.withAlphaComponent(0.1)
        })
    }
    
    var searchMatchHighlight: Color { Color.yellow.opacity(0.3) }
    var searchCurrentMatchHighlight: Color { Color.yellow.opacity(0.5) }
}