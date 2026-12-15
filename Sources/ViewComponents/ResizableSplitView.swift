import SwiftUI
import AppKit

// Custom NSSplitView subclass to customize divider
class CustomSplitView: NSSplitView {
    override var dividerThickness: CGFloat {
        return 8
    }

    override func drawDivider(in rect: NSRect) {
        // Draw transparent divider
        NSColor.clear.setFill()
        rect.fill()
    }
}

/// The editor/preview (or editor/Python terminal) split. Restores the
/// divider's last position for the window's current screen and split
/// direction (see `SplitLayoutManager`) instead of always starting even, and
/// keeps saving it as the user drags.
struct ResizableSplitView<Left: View, Right: View>: NSViewRepresentable {
    let left: Left
    let right: Right
    var isVertical: Bool

    init(isVertical: Bool = true, @ViewBuilder left: () -> Left, @ViewBuilder right: () -> Right) {
        self.left = left()
        self.right = right()
        self.isVertical = isVertical
    }

    func makeNSView(context: Context) -> PositionableSplitView {
        let splitView = PositionableSplitView()
        splitView.isVertical = isVertical
        splitView.dividerStyle = .thin
        splitView.delegate = context.coordinator

        // Create hosting controllers for SwiftUI views
        let leftHost = NSHostingController(rootView: left)
        let rightHost = NSHostingController(rootView: right)

        leftHost.view.translatesAutoresizingMaskIntoConstraints = false
        rightHost.view.translatesAutoresizingMaskIntoConstraints = false

        leftHost.view.wantsLayer = true
        rightHost.view.wantsLayer = true

        // Create container views
        let leftContainer = NSView()
        let rightContainer = NSView()

        leftContainer.addSubview(leftHost.view)
        rightContainer.addSubview(rightHost.view)

        // Add constraints
        NSLayoutConstraint.activate([
            leftHost.view.topAnchor.constraint(equalTo: leftContainer.topAnchor),
            leftHost.view.leadingAnchor.constraint(equalTo: leftContainer.leadingAnchor),
            leftHost.view.trailingAnchor.constraint(equalTo: leftContainer.trailingAnchor),
            leftHost.view.bottomAnchor.constraint(equalTo: leftContainer.bottomAnchor),

            rightHost.view.topAnchor.constraint(equalTo: rightContainer.topAnchor),
            rightHost.view.leadingAnchor.constraint(equalTo: rightContainer.leadingAnchor),
            rightHost.view.trailingAnchor.constraint(equalTo: rightContainer.trailingAnchor),
            rightHost.view.bottomAnchor.constraint(equalTo: rightContainer.bottomAnchor)
        ])

        splitView.addArrangedSubview(leftContainer)
        splitView.addArrangedSubview(rightContainer)

        // Low-priority fallback for the very first layout frame, before
        // `pendingDividerPosition` below applies the saved (or 50/50)
        // fraction; also keeps either pane from collapsing to zero if that
        // application is ever skipped (e.g. a zero-size window).
        let equalSize = isVertical
            ? leftContainer.widthAnchor.constraint(equalTo: rightContainer.widthAnchor)
            : leftContainer.heightAnchor.constraint(equalTo: rightContainer.heightAnchor)
        equalSize.priority = .defaultLow
        equalSize.isActive = true

        splitView.setHoldingPriority(.defaultLow, forSubviewAt: 0)
        splitView.setHoldingPriority(.defaultLow, forSubviewAt: 1)

        context.coordinator.leftHost = leftHost
        context.coordinator.rightHost = rightHost
        context.coordinator.isVertical = isVertical
        context.coordinator.splitView = splitView
        splitView.pendingDividerPosition = { [isVertical] splitView in
            context.coordinator.resolveDividerPosition(in: splitView, isVertical: isVertical)
        }
        splitView.schedulePendingDivider()

        return splitView
    }

    func updateNSView(_ nsView: PositionableSplitView, context: Context) {
        // Update orientation
        if nsView.isVertical != isVertical {
            nsView.isVertical = isVertical
            context.coordinator.isVertical = isVertical
            // The saved fraction for the new direction belongs at the
            // divider now, not whatever pixel position the old direction
            // left behind.
            nsView.pendingDividerPosition = { [isVertical] splitView in
                context.coordinator.resolveDividerPosition(in: splitView, isVertical: isVertical)
            }
            nsView.schedulePendingDivider()
        }

        // Update hosting controllers with new SwiftUI views
        (context.coordinator.leftHost as? NSHostingController<Left>)?.rootView = left
        (context.coordinator.rightHost as? NSHostingController<Right>)?.rootView = right
    }

    func makeCoordinator() -> ResizableSplitCoordinator { ResizableSplitCoordinator() }
}

/// The `ResizableSplitView` delegate. Top-level and NOT generic so it can
/// be referenced directly (SplitLayoutTests drives the drag/save paths
/// through it) and keeps an ordinary Objective-C delegate surface. The
/// hosted panes are stored as plain `NSViewController`s so the class needs no
/// generic parameters; the representable casts them back to update content.
final class ResizableSplitCoordinator: NSObject, NSSplitViewDelegate {
    var leftHost: NSViewController?
    var rightHost: NSViewController?
    var isVertical: Bool = true
    weak var splitView: NSSplitView?
    private var persistWorkItem: DispatchWorkItem?
    /// True while the user is dragging the divider. Saving is gated on
    /// this: `splitViewDidResizeSubviews` also fires for the initial auto
    /// layout, the restore's own `setPosition`, and window resizes — none
    /// of which are the user's choice about the split, and any of which
    /// would clobber the saved fraction. Internal (not private) so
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

    func resolveDividerPosition(in splitView: NSSplitView, isVertical: Bool) -> CGFloat {
        let length = isVertical ? splitView.bounds.width : splitView.bounds.height
        let fraction = SplitLayoutManager.shared.editorPreviewFraction(for: splitView.window?.screen, isVertical: isVertical)
        return length * fraction
    }

    // AppKit consults this at the start of a divider drag (and may again
    // during it). With the mouse button held down, that can only be the
    // user: programmatic `setPosition` is also routed through the
    // constraint callbacks, but never while a button is held. This split
    // has no minimum, so the proposal passes through unchanged.
    func splitView(_ splitView: NSSplitView, constrainMinCoordinate proposedMinimumPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat {
        if NSEvent.pressedMouseButtons & 1 != 0 { isUserDraggingDivider = true }
        return proposedMinimumPosition
    }

    // Saves the divider's position as a fraction of the split's length,
    // debounced so a drag doesn't write on every pixel of movement.
    func splitViewDidResizeSubviews(_ notification: Notification) {
        // Save while a drag is live; the clear (below) only ends the drag
        // once the mouse button is up.
        if isUserDraggingDivider,
           let splitView = notification.object as? NSSplitView,
           splitView.subviews.count >= 2 {
            let length = isVertical ? splitView.bounds.width : splitView.bounds.height
            let leftFrame = splitView.subviews[0].frame
            let leftLength = isVertical ? leftFrame.width : leftFrame.height
            if length > 1, leftLength > 1 {
                let fraction = leftLength / length
                if fraction.isFinite, fraction > 0, fraction < 1 {
                    let screen = splitView.window?.screen
                    let isVertical = self.isVertical
                    persistWorkItem?.cancel()
                    let item = DispatchWorkItem {
                        SplitLayoutManager.shared.setEditorPreviewFraction(fraction, for: screen, isVertical: isVertical)
                    }
                    persistWorkItem = item
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: item)
                }
            }
        }
        // The mouse button is up, so a drag that began earlier has ended:
        // from here on, resizes come from something else (the restore
        // itself, a window resize), not from the user.
        if NSEvent.pressedMouseButtons & 1 == 0 { isUserDraggingDivider = false }
    }

    // "Reset View": the split is already on screen with a known position,
    // so (unlike the initial `pendingDividerPosition`, which must defer
    // until a screen exists) the default can be applied immediately.
    @objc private func handleResetSplitLayout(_ notification: Notification) {
        guard let targetWindow = notification.object as? NSWindow,
              let splitView, splitView.window === targetWindow,
              splitView.subviews.count >= 2 else { return }
        persistWorkItem?.cancel()
        let isVertical = self.isVertical
        SplitLayoutManager.shared.resetEditorPreviewFraction(for: splitView.window?.screen, isVertical: isVertical)
        let position = resolveDividerPosition(in: splitView, isVertical: isVertical)
        splitView.setPosition(position, ofDividerAt: 0)
    }
}
