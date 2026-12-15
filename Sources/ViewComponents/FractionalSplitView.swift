import SwiftUI
import AppKit

/// A split view that gives its leading pane a fixed, explorer-style default
/// width (like VS Code's side bar) while remaining fully user-resizable, and
/// supports hiding the leading pane without recreating the trailing pane.
///
/// SwiftUI's built-in `HSplitView` re-derives pane widths from min/ideal/max
/// frames on every layout, so a user-resized width never sticks; this wraps a
/// plain `NSSplitView` (the same `CustomSplitView` styling used by the
/// editor/preview split), positions the divider at the requested width when the
/// leading pane appears, then leaves the user's drags in control.
///
/// The width is remembered per display (see `SplitLayoutManager`): every
/// time the leading pane appears — the first time, or after being toggled
/// back on — it is restored to whatever this screen's window last had it at,
/// not reset to `initialLeftWidth`.
///
/// Note: this deliberately does NOT use `NSSplitViewController` — when embedded
/// through `NSViewControllerRepresentable` the controller never installs its
/// items' views into the split view, leaving both panes blank.
struct FractionalSplitView<Left: View, Right: View>: NSViewRepresentable {
    var showLeft: Bool
    var initialLeftWidth: CGFloat
    var minimumLeftWidth: CGFloat
    let left: Left
    let right: Right

    init(
        showLeft: Bool,
        initialLeftWidth: CGFloat = 252,
        minimumLeftWidth: CGFloat = 150,
        @ViewBuilder left: () -> Left,
        @ViewBuilder right: () -> Right
    ) {
        self.showLeft = showLeft
        self.initialLeftWidth = initialLeftWidth
        self.minimumLeftWidth = minimumLeftWidth
        self.left = left()
        self.right = right()
    }

    func makeNSView(context: Context) -> PositionableSplitView {
        let splitView = PositionableSplitView()
        splitView.isVertical = true
        splitView.dividerStyle = .thin
        splitView.delegate = context.coordinator
        context.coordinator.minimumLeftWidth = minimumLeftWidth
        context.coordinator.defaultLeftWidth = initialLeftWidth
        context.coordinator.splitView = splitView

        let leftHost = NSHostingController(rootView: left)
        let rightHost = NSHostingController(rootView: right)
        // The split view sizes the sidebar pane (its minimum width is the
        // delegate's `minimumLeftWidth`), so SwiftUI's own min/ideal/max sizes
        // are never used — but by default the hosting view re-derives them and
        // re-runs Auto Layout on every update. For the AI Chat streaming into a
        // long transcript that was most of the main thread's work (36% vs 8%
        // measured in ChatTranscriptLayoutTests), enough to make a slow Mac
        // stutter while a reply streams.
        leftHost.sizingOptions = []
        leftHost.view.translatesAutoresizingMaskIntoConstraints = false
        rightHost.view.translatesAutoresizingMaskIntoConstraints = false
        leftHost.view.wantsLayer = true
        rightHost.view.wantsLayer = true

        let leftContainer = NSView()
        let rightContainer = NSView()
        leftContainer.addSubview(leftHost.view)
        rightContainer.addSubview(rightHost.view)
        NSLayoutConstraint.activate([
            leftHost.view.topAnchor.constraint(equalTo: leftContainer.topAnchor),
            leftHost.view.leadingAnchor.constraint(equalTo: leftContainer.leadingAnchor),
            leftHost.view.trailingAnchor.constraint(equalTo: leftContainer.trailingAnchor),
            leftHost.view.bottomAnchor.constraint(equalTo: leftContainer.bottomAnchor),

            rightHost.view.topAnchor.constraint(equalTo: rightContainer.topAnchor),
            rightHost.view.leadingAnchor.constraint(equalTo: rightContainer.leadingAnchor),
            rightHost.view.trailingAnchor.constraint(equalTo: rightContainer.trailingAnchor),
            rightHost.view.bottomAnchor.constraint(equalTo: rightContainer.bottomAnchor),
        ])

        context.coordinator.leftHost = leftHost
        context.coordinator.rightHost = rightHost
        context.coordinator.leftContainer = leftContainer
        context.coordinator.rightContainer = rightContainer

        // The content pane absorbs window resizes; the sidebar holds its width.
        splitView.addArrangedSubview(rightContainer)
        splitView.setHoldingPriority(.defaultLow, forSubviewAt: 0)
        if showLeft {
            context.coordinator.showLeft(splitView)
        }
        return splitView
    }

    func updateNSView(_ splitView: PositionableSplitView, context: Context) {
        (context.coordinator.leftHost as? NSHostingController<Left>)?.rootView = left
        (context.coordinator.rightHost as? NSHostingController<Right>)?.rootView = right
        context.coordinator.minimumLeftWidth = minimumLeftWidth
        context.coordinator.defaultLeftWidth = initialLeftWidth

        let isShowing = context.coordinator.leftContainer?.superview === splitView
        if showLeft && !isShowing {
            context.coordinator.showLeft(splitView)
        } else if !showLeft && isShowing {
            context.coordinator.hideLeft(splitView)
        }
    }

    func makeCoordinator() -> FractionalSplitCoordinator { FractionalSplitCoordinator() }
}

/// The `FractionalSplitView` delegate. Top-level and NOT generic so it can
/// be referenced directly (SplitLayoutTests drives the drag/save paths
/// through it) and keeps an ordinary Objective-C delegate surface. The
/// hosted panes are stored as plain `NSViewController`s so the class needs
/// no generic parameters; the representable casts them back to update
/// content.
final class FractionalSplitCoordinator: NSObject, NSSplitViewDelegate {
    var leftHost: NSViewController?
    var rightHost: NSViewController?
    var leftContainer: NSView?
    var rightContainer: NSView?
    var minimumLeftWidth: CGFloat = 150
    var defaultLeftWidth: CGFloat = 252
    weak var splitView: NSSplitView?
    private var persistWorkItem: DispatchWorkItem?
    /// True while the user is dragging the divider. Saving is gated on
    /// this: `splitViewDidResizeSubviews` also fires for the initial auto
    /// layout, the restore's own `setPosition`, and window resizes — none
    /// of which are the user's choice about the sidebar, and any of which
    /// would clobber the saved width. Internal (not private) so
    /// SplitLayoutTests can set it; the app itself only ever sets it from
    /// `splitView(_:constrainMinCoordinate:ofSubviewAt:)` below, which
    /// AppKit consults at the start of a real divider drag.
    var isUserDraggingDivider = false

    override init() {
        super.init()
        NotificationCenter.default.addObserver(
            self, selector: #selector(handleResetSplitLayout(_:)),
            name: .resetSplitLayout, object: nil
        )
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    /// Insert the leading pane at the head and apply its saved (or default)
    /// width. The width is resolved lazily, once the split view actually
    /// has a window on a screen — both are still nil while this runs
    /// inside `makeNSView`.
    @MainActor
    func showLeft(_ splitView: NSSplitView) {
        guard let leftContainer else { return }
        splitView.insertArrangedSubview(leftContainer, at: 0)
        splitView.setHoldingPriority(.defaultHigh, forSubviewAt: 0)
        if let rightContainer, let rightIndex = splitView.subviews.firstIndex(of: rightContainer) {
            splitView.setHoldingPriority(.defaultLow, forSubviewAt: rightIndex)
        }
        guard let positionable = splitView as? PositionableSplitView else { return }
        let defaultLeftWidth = self.defaultLeftWidth
        positionable.pendingDividerPosition = { splitView in
            SplitLayoutManager.shared.sidebarWidth(for: splitView.window?.screen, default: defaultLeftWidth)
        }
        // The toggle-on path can run without the split view's bounds ever
        // changing afterwards, so don't rely on a resize pass.
        positionable.schedulePendingDivider()
    }

    @MainActor
    func hideLeft(_ splitView: NSSplitView) {
        leftContainer?.removeFromSuperview()
    }

    // AppKit consults this at the start of a divider drag (and may again
    // during it). With the mouse button held down, that can only be the
    // user: programmatic `setPosition` is also routed through the
    // constraint callbacks, but never while a button is held.
    func splitView(_ splitView: NSSplitView, constrainMinCoordinate proposedMinimumPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat {
        if NSEvent.pressedMouseButtons & 1 != 0 { isUserDraggingDivider = true }
        guard dividerIndex == 0, leftContainer?.superview === splitView else {
            return proposedMinimumPosition
        }
        return max(proposedMinimumPosition, minimumLeftWidth)
    }

    // Saves the sidebar's width as the user drags it, debounced so a
    // drag doesn't write on every pixel of movement.
    func splitViewDidResizeSubviews(_ notification: Notification) {
        // Save while a drag is live; the clear (below) only ends the drag
        // once the mouse button is up.
        if isUserDraggingDivider,
           let splitView = notification.object as? NSSplitView,
           let leftContainer, leftContainer.superview === splitView,
           splitView.subviews.count >= 2 {
            let width = leftContainer.frame.width
            if width > 1 {
                let screen = splitView.window?.screen
                persistWorkItem?.cancel()
                let item = DispatchWorkItem {
                    SplitLayoutManager.shared.setSidebarWidth(width, for: screen)
                }
                persistWorkItem = item
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: item)
            }
        }
        // The mouse button is up, so a drag that began earlier has ended:
        // from here on, resizes come from something else (the restore
        // itself, a window resize), not from the user.
        if NSEvent.pressedMouseButtons & 1 == 0 { isUserDraggingDivider = false }
    }

    // "Reset View": the sidebar is already on screen with a known width,
    // so (unlike `showLeft`, which must defer until a screen exists) the
    // default can be applied immediately.
    @objc private func handleResetSplitLayout(_ notification: Notification) {
        guard let targetWindow = notification.object as? NSWindow,
              let splitView, splitView.window === targetWindow,
              leftContainer?.superview === splitView else { return }
        persistWorkItem?.cancel()
        let screen = splitView.window?.screen
        SplitLayoutManager.shared.resetSidebarWidth(for: screen)
        let width = SplitLayoutManager.shared.sidebarWidth(for: screen, default: defaultLeftWidth)
        splitView.setPosition(width, ofDividerAt: 0)
    }
}
