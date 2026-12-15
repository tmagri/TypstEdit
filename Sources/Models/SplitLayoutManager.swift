import AppKit

/// Persists the sidebar's width and the editor/preview divider's position so
/// a window opens with the same proportions it last had, instead of
/// snapping back to the defaults every time a document, window or the app
/// itself is reopened.
///
/// Stored per display (keyed by Core Graphics' screen number, which survives
/// across launches for the same physical monitor): a window on a small
/// laptop panel and one on a large external display keep their own layouts
/// rather than fighting over a single shared one.
///
/// Not `@MainActor`: it's read and written from `NSSplitViewDelegate`
/// callbacks and `NSView` overrides, which AppKit always calls on the main
/// thread but Swift does not treat as actor-isolated. `UserDefaults` is
/// itself thread-safe, so there is no real synchronization to add.
final class SplitLayoutManager {
    // Only ever touched on the main thread (see the note above); the
    // compiler can't see that from AppKit's un-isolated callbacks, so this
    // is asserted rather than proven.
    nonisolated(unsafe) static let shared = SplitLayoutManager()

    private let defaults = UserDefaults.standard
    private let sidebarKeyPrefix = "splitLayout.sidebarWidth."
    private let editorPreviewKeyPrefix = "splitLayout.editorPreviewFraction."

    private init() {}

    /// A stable-enough identifier for a physical display. Falls back to
    /// "default" when the view has no window yet (still being created) or
    /// is on a screen AppKit can't identify.
    private func screenKey(for screen: NSScreen?) -> String {
        guard let screen,
              let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
            return "default"
        }
        return number.stringValue
    }

    // MARK: Sidebar width

    /// The sidebar's saved width on `screen`, or `defaultValue` if nothing
    /// has been saved for it yet.
    func sidebarWidth(for screen: NSScreen?, default defaultValue: CGFloat) -> CGFloat {
        let stored = defaults.double(forKey: sidebarKeyPrefix + screenKey(for: screen))
        return stored > 0 ? CGFloat(stored) : defaultValue
    }

    func setSidebarWidth(_ width: CGFloat, for screen: NSScreen?) {
        defaults.set(Double(width), forKey: sidebarKeyPrefix + screenKey(for: screen))
    }

    func resetSidebarWidth(for screen: NSScreen?) {
        defaults.removeObject(forKey: sidebarKeyPrefix + screenKey(for: screen))
    }

    // MARK: Editor/preview split

    /// Stored as a fraction (0...1) of the pane's length along the split
    /// axis rather than a point size, so a saved layout still makes sense if
    /// the window moves to a differently sized display before it's reused.
    /// Tracked separately for the vertical (side-by-side) and horizontal
    /// (stacked) arrangements, since "Split Views Vertically/Horizontally"
    /// can switch between them independently of the screen.
    func editorPreviewFraction(for screen: NSScreen?, isVertical: Bool, default defaultValue: CGFloat = 0.5) -> CGFloat {
        let stored = defaults.double(forKey: editorPreviewKey(for: screen, isVertical: isVertical))
        return stored > 0 ? CGFloat(stored) : defaultValue
    }

    func setEditorPreviewFraction(_ fraction: CGFloat, for screen: NSScreen?, isVertical: Bool) {
        guard fraction.isFinite, fraction > 0, fraction < 1 else { return }
        defaults.set(Double(fraction), forKey: editorPreviewKey(for: screen, isVertical: isVertical))
    }

    func resetEditorPreviewFraction(for screen: NSScreen?, isVertical: Bool) {
        defaults.removeObject(forKey: editorPreviewKey(for: screen, isVertical: isVertical))
    }

    private func editorPreviewKey(for screen: NSScreen?, isVertical: Bool) -> String {
        editorPreviewKeyPrefix + screenKey(for: screen) + (isVertical ? ".v" : ".h")
    }

    /// Clears every saved split, on every display — backs the "Reset View"
    /// menu command along with the live layout reset each split view does
    /// for its own window.
    func resetAll() {
        for key in defaults.dictionaryRepresentation().keys
        where key.hasPrefix(sidebarKeyPrefix) || key.hasPrefix(editorPreviewKeyPrefix) {
            defaults.removeObject(forKey: key)
        }
    }
}
