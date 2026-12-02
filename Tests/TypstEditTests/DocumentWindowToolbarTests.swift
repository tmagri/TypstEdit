import XCTest
import AppKit
import SwiftUI
@testable import TypstEdit

/// Which windows get their title bar controls from SwiftUI's `.toolbar` and
/// which need the `DocumentWindowToolbar` host.
///
/// SwiftUI only bridges `.toolbar` into windows it creates itself. The extra
/// document windows are AppKit `NSWindow`s, so at the app's macOS 13 deployment
/// target they came up with an empty title bar: no undo/redo, no document name,
/// and no search, save, print or share buttons. These tests pin down which
/// windows the host must skip.
final class DocumentWindowToolbarTests: XCTestCase {
    private typealias Host = DocumentWindowToolbar<AnyView, AnyView, AnyView>

    private func window(identifier: String?) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: true
        )
        if let identifier {
            window.identifier = NSUserInterfaceItemIdentifier(identifier)
        }
        return window
    }

    func testMainWindowIsFilledBySwiftUI() {
        XCTAssertTrue(Host.isFilledBySwiftUI(window(identifier: "main")))
        // Current macOS: "main-AppWindow-1".
        XCTAssertTrue(Host.isFilledBySwiftUI(window(identifier: "main-AppWindow-1")))
        XCTAssertTrue(Host.isFilledBySwiftUI(window(identifier: "main-AppWindow-7")))
    }

    func testExtraDocumentWindowsGetTheHostedToolbar() {
        XCTAssertFalse(Host.isFilledBySwiftUI(window(identifier: "external-document-7B0F2C4E-1E0B-4F1E-9E4B-1A2B3C4D5E6F")))
        // A window with no identifier at all is not a SwiftUI WindowGroup one.
        XCTAssertFalse(Host.isFilledBySwiftUI(window(identifier: nil)))
        // Some other window type must not be mistaken for the main window.
        XCTAssertFalse(Host.isFilledBySwiftUI(window(identifier: "settings")))
    }
}
