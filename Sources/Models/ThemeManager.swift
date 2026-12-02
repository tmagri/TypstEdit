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
    
    var mainBackground: Color { .clear }
    var sidebarBackground: Color { .clear }
    
    var editorBackground: Color {
        Color(NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? 
            NSColor.black.withAlphaComponent(0.25) : NSColor.white.withAlphaComponent(0.5)
        })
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
    
    var sidebarOverlay: Color {
        Color(NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? 
            NSColor.black : NSColor.white
        })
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