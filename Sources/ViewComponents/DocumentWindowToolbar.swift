import SwiftUI
import AppKit

/// Installs a document window's title bar controls as a real `NSToolbar`.
///
/// The main window is created by SwiftUI, which bridges the `.toolbar`
/// declaration in `ContentView` into it. Every extra document window is a plain
/// `NSWindow` (`AppDelegate.openDocumentWindow`), and SwiftUI does not bridge a
/// `.toolbar` into a window it did not create when the app is built for
/// macOS 13. Those windows came up with an empty title bar: no undo/redo, no
/// document name, and no search, save, print or share buttons.
///
/// This host gives them an `NSToolbar` of their own, hosting the very same
/// SwiftUI views as items, so both kinds of window look and behave the same
/// (native dragging, double-click zoom, the title menu and the proxy icon all
/// keep working).
struct DocumentWindowToolbar<Left: View, Title: View, Right: View>: NSViewRepresentable {
    var left: Left
    var title: Title
    var right: Right

    /// True for windows whose title bar SwiftUI already fills from `.toolbar`.
    ///
    /// Kept as a pure function so the rule can be unit tested without AppKit
    /// window plumbing.
    static func isFilledBySwiftUI(_ window: NSWindow) -> Bool {
        // Current macOS names `WindowGroup(id: "main")` windows
        // "main-AppWindow-N"; older versions used "main".
        window.identifier?.rawValue.hasPrefix("main") == true
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(left: left, title: title, right: right)
    }

    func makeNSView(context: Context) -> NSView {
        let anchor = NSView(frame: .zero)
        anchor.isHidden = true
        // A view only reaches its window once SwiftUI has attached it.
        scheduleInstall(context.coordinator, anchor: anchor, attempts: 20)
        return anchor
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        // Document name, save state and print/share availability change as the
        // document does; hand the new values to the hosted item views.
        context.coordinator.update(left: left, title: title, right: right)
        if context.coordinator.window !== nsView.window {
            scheduleInstall(context.coordinator, anchor: nsView, attempts: 20)
        }
    }

    /// Retries until the anchor has a window. A document window can load its
    /// file before the window is on screen, and the host must not be left
    /// uninstalled just because it ran one run loop too early.
    private func scheduleInstall(_ coordinator: Coordinator, anchor: NSView, attempts: Int) {
        DispatchQueue.main.async {
            if let window = anchor.window {
                if coordinator.window !== window { coordinator.install(on: window) }
            } else if attempts > 0 {
                scheduleInstall(coordinator, anchor: anchor, attempts: attempts - 1)
            }
        }
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.remove()
    }

    /// One item identifier per view, so the delegate can rebuild them.
    private enum Item {
        static var left: NSToolbarItem.Identifier { NSToolbarItem.Identifier("typstedit.document.left") }
        static var title: NSToolbarItem.Identifier { NSToolbarItem.Identifier("typstedit.document.title") }
        static var right: NSToolbarItem.Identifier { NSToolbarItem.Identifier("typstedit.document.right") }
    }

    @MainActor
    final class Coordinator: NSObject, NSToolbarDelegate {
        private var left: Left
        private var title: Title
        private var right: Right

        /// The window this host installed into. Exposed for the sibling checks.
        private(set) weak var window: NSWindow?
        private var toolbar: NSToolbar?
        private var leftHost: NSHostingView<Left>?
        private var titleHost: NSHostingView<Title>?
        private var rightHost: NSHostingView<Right>?
        /// The window's own toolbar when this host took over. Restored when the
        /// host goes away, so the window is not left with a stale one.
        private weak var previousToolbar: NSToolbar?

        init(left: Left, title: Title, right: Right) {
            self.left = left
            self.title = title
            self.right = right
        }

        func install(on window: NSWindow?) {
            guard let window else { return }
            // The SwiftUI main window already shows `.toolbar`; a second
            // toolbar there would duplicate every control.
            guard !DocumentWindowToolbar<Left, Title, Right>.isFilledBySwiftUI(window) else { return }
            if self.window === window, toolbar != nil { return }
            remove()
            self.window = window

            let toolbar = NSToolbar(identifier: "typstedit.document.\(UUID().uuidString)")
            toolbar.delegate = self
            toolbar.displayMode = .iconOnly
            toolbar.allowsUserCustomization = false
            toolbar.autosavesConfiguration = false
            previousToolbar = window.toolbar
            window.toolbar = toolbar
            window.toolbarStyle = .unified
            // The toolbar carries the document name; leaving the system title in
            // place would print it twice. The main window is
            // `.hiddenTitleBar` for the same reason.
            window.titleVisibility = .hidden
            self.toolbar = toolbar
        }

        func update(left: Left, title: Title, right: Right) {
            self.left = left
            self.title = title
            self.right = right
            leftHost?.rootView = left
            titleHost?.rootView = title
            rightHost?.rootView = right
        }

        func remove() {
            guard let window, let toolbar, window.toolbar === toolbar else {
                self.toolbar = nil
                return
            }
            // The window is going back to the welcome screen or closing. Undo
            // the title changes with the toolbar, so a reused window is not
            // left with a hidden title and no controls to replace it.
            window.toolbar = previousToolbar
            window.titleVisibility = .visible
            self.toolbar = nil
            self.window = nil
        }

        // MARK: NSToolbarDelegate

        func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
            // Matches the main window's `.toolbar`: undo/redo at the leading
            // edge, the document name centred, actions at the trailing edge.
            // The trailing flexible space keeps the actions group off the very
            // edge, the same amount of empty title bar the main window has.
            [Item.left, .flexibleSpace, Item.title, Item.right, .flexibleSpace]
        }

        func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
            [Item.left, Item.title, Item.right, .flexibleSpace, .space]
        }

        func toolbar(
            _ toolbar: NSToolbar,
            itemForItemIdentifier identifier: NSToolbarItem.Identifier,
            willBeInsertedIntoToolbar flag: Bool
        ) -> NSToolbarItem? {
            let item = NSToolbarItem(itemIdentifier: identifier)
            // Labels only appear in the customization palette, which is off.
            item.label = ""
            item.paletteLabel = ""
            switch identifier {
            case Item.left:
                let host = NSHostingView(rootView: left)
                leftHost = host
                item.view = host
            case Item.title:
                let host = NSHostingView(rootView: title)
                titleHost = host
                item.view = host
            case Item.right:
                let host = NSHostingView(rootView: right)
                rightHost = host
                item.view = host
            default:
                return nil
            }
            return item
        }
    }
}
