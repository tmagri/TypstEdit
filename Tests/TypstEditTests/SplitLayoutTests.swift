import XCTest
import SwiftUI
import AppKit
@testable import TypstEdit

/// End-to-end tests for the per-screen split layout persistence: a window
/// that reopens must land its sidebar at the width that was last dragged on
/// that display, and nothing except a real user drag may change what is
/// saved — in particular not the restore itself, whose `setPosition` fires
/// the same resize notifications a drag does (the bug that made the
/// sidebar's width reset to the default after every reopen).
@MainActor
final class SplitLayoutTests: XCTestCase {

    private var savedSplitLayoutKeys: [String: Any] = [:]

    override func setUp() async throws {
        // The tests below read and write the real persisted layout; keep
        // whatever the machine already has and put it back afterwards.
        for (key, value) in UserDefaults.standard.dictionaryRepresentation()
        where key.hasPrefix("splitLayout.") {
            savedSplitLayoutKeys[key] = value
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    override func tearDown() async throws {
        for (key, value) in savedSplitLayoutKeys {
            UserDefaults.standard.set(value, forKey: key)
        }
        for key in UserDefaults.standard.dictionaryRepresentation().keys
        where key.hasPrefix("splitLayout.") && savedSplitLayoutKeys[key] == nil {
            UserDefaults.standard.removeObject(forKey: key)
        }
        savedSplitLayoutKeys = [:]
    }

    // MARK: - Harness

    /// Hosts `content` in a window whose frame sits on a real screen (so
    /// the per-display layout resolves), without stealing focus visibly.
    private func hostOnScreen(_ content: some View) -> (NSWindow, NSView) {
        let controller = NSHostingController(rootView: content)
        controller.view.translatesAutoresizingMaskIntoConstraints = false
        let view = NSView()
        view.addSubview(controller.view)
        NSLayoutConstraint.activate([
            controller.view.topAnchor.constraint(equalTo: view.topAnchor),
            controller.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            controller.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            controller.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        let screen = NSScreen.main ?? NSScreen.screens[0]
        let frame = NSRect(
            x: screen.visibleFrame.midX - 450,
            y: screen.visibleFrame.midY - 300,
            width: 900,
            height: 600
        )
        let window = NSWindow(
            contentRect: frame,
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.alphaValue = 0 // invisible, but attached to the screen
        window.contentView = view
        window.orderFrontRegardless()
        view.layoutSubtreeIfNeeded()
        return (window, view)
    }

    private func pump(_ seconds: TimeInterval, _ view: NSView) {
        let until = Date().addingTimeInterval(seconds)
        while Date() < until {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            view.layoutSubtreeIfNeeded()
        }
    }

    /// Pumps until `condition` holds (bounded by `timeout`), so assertions
    /// don't depend on exact async timings under the load of a full test
    /// suite run. Returns whether it did.
    @discardableResult
    private func waitUntil(_ view: NSView, timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
        let until = Date().addingTimeInterval(timeout)
        while Date() < until {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            view.layoutSubtreeIfNeeded()
            if condition() { return true }
        }
        return condition()
    }

    private func findSplitView(in view: NSView) -> PositionableSplitView? {
        if let split = view as? PositionableSplitView { return split }
        for subview in view.subviews {
            if let split = findSplitView(in: subview) { return split }
        }
        return nil
    }

    // MARK: - Sidebar width

    func testSidebarWidthRestoredAndOnlyUserDragsAreSaved() throws {
        let (window, view) = hostOnScreen(
            FractionalSplitView(showLeft: true, initialLeftWidth: 252, minimumLeftWidth: 150) {
                Color.red
            } right: {
                Color.blue
            }
        )
        defer { window.close() }
        let screen = window.screen
        let splitView = try XCTUnwrap(findSplitView(in: view))

        // NSSplitView must be able to reach these through the ObjC runtime;
        // that is what makes AppKit call them at all.
        let dragDelegate = try XCTUnwrap(splitView.delegate as? NSObject)
        XCTAssertTrue(dragDelegate.responds(to: NSSelectorFromString("splitViewDidResizeSubviews:")))
        XCTAssertTrue(dragDelegate.responds(to: NSSelectorFromString("splitView:constrainMinCoordinate:ofSubviewAt:")))
        let coordinator = try XCTUnwrap(splitView.delegate as? FractionalSplitCoordinator)

        // What the user dragged on this display before closing the window.
        SplitLayoutManager.shared.setSidebarWidth(340, for: screen)
        XCTAssertTrue(waitUntil(view, timeout: 2) { abs(splitView.subviews[0].frame.width - 340) < 10 },
                      "the saved width must be restored when the pane appears")

        // The bug this guards against: the restore's own setPosition, the
        // initial auto layout and window resizes all fire the same resize
        // notifications a drag does, and each would overwrite the saved
        // width if saving were not gated on a real drag.
        splitView.setPosition(520, ofDividerAt: 0)
        pump(0.6, view)
        XCTAssertEqual(SplitLayoutManager.shared.sidebarWidth(for: screen, default: -1), 340,
                       "a non-drag resize must not overwrite the saved width")

        // A real drag does save. In the app, `constrainMinCoordinate` —
        // which AppKit consults when a drag begins — sets this flag while
        // the mouse button is held; pressedMouseButtons can't be faked in
        // a test, so set the same flag directly.
        coordinator.isUserDraggingDivider = true
        splitView.setPosition(420, ofDividerAt: 0)
        XCTAssertTrue(waitUntil(view, timeout: 2) {
            abs(SplitLayoutManager.shared.sidebarWidth(for: screen, default: -1) - 420) < 2
        }, "dragging the divider must save the new width")

        // After the drag (no button held), further programmatic moves are
        // ignored again.
        splitView.setPosition(500, ofDividerAt: 0)
        pump(0.6, view)
        XCTAssertEqual(SplitLayoutManager.shared.sidebarWidth(for: screen, default: -1), 420,
                       accuracy: 2,
                       "a resize after the drag ended must not overwrite the saved width")
    }

    func testResetViewRestoresTheDefaultSidebarWidth() throws {
        let (window, view) = hostOnScreen(
            FractionalSplitView(showLeft: true, initialLeftWidth: 252, minimumLeftWidth: 150) {
                Color.red
            } right: {
                Color.blue
            }
        )
        defer { window.close() }
        let screen = window.screen
        let splitView = try XCTUnwrap(findSplitView(in: view))

        SplitLayoutManager.shared.setSidebarWidth(340, for: screen)
        XCTAssertTrue(waitUntil(view, timeout: 2) { abs(splitView.subviews[0].frame.width - 340) < 10 })

        NotificationCenter.default.post(name: .resetSplitLayout, object: window)
        XCTAssertTrue(waitUntil(view, timeout: 2) { abs(splitView.subviews[0].frame.width - 252) < 10 },
                     "Reset View must snap the sidebar back to its default width")
        XCTAssertEqual(SplitLayoutManager.shared.sidebarWidth(for: screen, default: -1), -1,
                       "Reset View must clear the saved width for this screen")
    }

    // MARK: - Editor/preview split

    func testEditorPreviewFractionRestoredAndOnlyUserDragsAreSaved() throws {
        let (window, view) = hostOnScreen(
            ResizableSplitView(isVertical: true) {
                Color.red
            } right: {
                Color.blue
            }
        )
        defer { window.close() }
        let screen = window.screen
        let splitView = try XCTUnwrap(findSplitView(in: view))

        SplitLayoutManager.shared.setEditorPreviewFraction(0.7, for: screen, isVertical: true)
        waitUntil(view, timeout: 2) { splitView.bounds.width > 0 && splitView.pendingDividerPosition == nil }
        let length = splitView.bounds.width
        XCTAssertTrue(waitUntil(view, timeout: 2) { abs(splitView.subviews[0].frame.width - length * 0.7) < 10 },
                      "the saved fraction must be restored when the split appears")

        splitView.setPosition(length * 0.3, ofDividerAt: 0)
        pump(0.6, view)
        XCTAssertEqual(SplitLayoutManager.shared.editorPreviewFraction(for: screen, isVertical: true, default: -1), 0.7,
                       accuracy: 0.01,
                       "a non-drag resize must not overwrite the saved fraction")

        // A real drag does save. In the app, `constrainMinCoordinate` —
        // which AppKit consults when a drag begins — sets this flag while
        // the mouse button is held; pressedMouseButtons can't be faked in
        // a test, so set the same flag directly.
        let coordinator = try XCTUnwrap(splitView.delegate as? ResizableSplitCoordinator)
        coordinator.isUserDraggingDivider = true
        splitView.setPosition(length * 0.4, ofDividerAt: 0)
        XCTAssertTrue(waitUntil(view, timeout: 2) {
            abs(SplitLayoutManager.shared.editorPreviewFraction(for: screen, isVertical: true, default: -1) - 0.4) < 0.01
        }, "dragging the divider must save the new fraction")
    }

    // MARK: - Manager

    func testManagerKeepsLayoutsPerScreenAndOrientation() {
        let manager = SplitLayoutManager.shared
        let screen = NSScreen.main

        // Defaults come back when nothing was saved.
        XCTAssertEqual(manager.sidebarWidth(for: screen, default: 252), 252)
        XCTAssertEqual(manager.editorPreviewFraction(for: screen, isVertical: true), 0.5)

        // Values are keyed per screen: nil (no window yet) is its own key,
        // distinct from a real screen's.
        manager.setSidebarWidth(300, for: screen)
        manager.setSidebarWidth(200, for: nil)
        XCTAssertEqual(manager.sidebarWidth(for: screen, default: -1), 300)
        XCTAssertEqual(manager.sidebarWidth(for: nil, default: -1), 200)

        // Vertical and horizontal splits keep separate fractions.
        manager.setEditorPreviewFraction(0.7, for: screen, isVertical: true)
        manager.setEditorPreviewFraction(0.3, for: screen, isVertical: false)
        XCTAssertEqual(manager.editorPreviewFraction(for: screen, isVertical: true, default: -1), 0.7)
        XCTAssertEqual(manager.editorPreviewFraction(for: screen, isVertical: false, default: -1), 0.3)

        // Degenerate fractions (collapsed panes) are never stored.
        manager.setEditorPreviewFraction(0, for: screen, isVertical: true)
        manager.setEditorPreviewFraction(1, for: screen, isVertical: true)
        XCTAssertEqual(manager.editorPreviewFraction(for: screen, isVertical: true, default: -1), 0.7)

        // Reset clears only its own entry.
        manager.resetEditorPreviewFraction(for: screen, isVertical: true)
        XCTAssertEqual(manager.editorPreviewFraction(for: screen, isVertical: true, default: -1), -1)
        XCTAssertEqual(manager.editorPreviewFraction(for: screen, isVertical: false, default: -1), 0.3)

        manager.resetAll()
        XCTAssertEqual(manager.sidebarWidth(for: screen, default: -1), -1)
        XCTAssertEqual(manager.sidebarWidth(for: nil, default: -1), -1)
        XCTAssertEqual(manager.editorPreviewFraction(for: screen, isVertical: false, default: -1), -1)
    }
}
