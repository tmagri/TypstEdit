import AppKit

/// `CustomSplitView` that positions its single divider at a position
/// supplied by a resolver, once, as soon as it has a non-empty size and a
/// window on a screen — i.e. right after it (or a hidden pane) appears —
/// then leaves the user's drags fully in control.
///
/// SwiftUI's built-in `HSplitView` re-derives pane sizes from min/ideal/max
/// frames on every layout, so a user-resized split never sticks. Both the
/// sidebar split (`FractionalSplitView`) and the editor/preview split
/// (`ResizableSplitView`) wrap a plain `NSSplitView` instead, and share this
/// one-shot positioning logic so a saved layout (see `SplitLayoutManager`)
/// is restored once, not fought over on every subsequent resize.
///
/// The resolver runs lazily, at apply time, not when the position is
/// scheduled: `makeNSView`/`updateNSView` and the first layout passes can
/// all run before the window is placed on a screen, and the saved layout is
/// per display — resolving too early reads no saved value at all and applies
/// the default. If the window still has no screen after a short wait, the
/// resolver's default is applied instead.
///
/// Note: this deliberately does NOT use `NSSplitViewController` — when
/// embedded through `NSViewControllerRepresentable` the controller never
/// installs its items' views into the split view, leaving every pane blank.
class PositionableSplitView: CustomSplitView {
    /// Resolves to the divider position (in points, from the split view's
    /// leading/top edge) to apply next. Takes the split view itself so the
    /// resolver can read `window?.screen`, which is nil while
    /// `makeNSView`/`updateNSView` are still running.
    var pendingDividerPosition: ((NSSplitView) -> CGFloat)?

    /// True strictly while the user is dragging this split view's divider.
    /// Tracked in `mouseDown(with:)` instead of `constrainMinCoordinate`,
    /// because AppKit also calls `constrainMinCoordinate` during window edge
    /// resizes and titlebar drags across monitors (while the left mouse
    /// button is held down), which would falsely look like a divider drag and
    /// overwrite the saved proportions.
    var isUserDraggingDivider = false

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let hitsDivider = isPointInDivider(point)
        if hitsDivider { isUserDraggingDivider = true }
        super.mouseDown(with: event)
        if hitsDivider { isUserDraggingDivider = false }
    }

    private func isPointInDivider(_ point: NSPoint) -> Bool {
        guard subviews.count >= 2 else { return false }
        let tolerance = max(dividerThickness, 8)
        let first = subviews[0].frame
        if isVertical {
            let dividerMinX = first.maxX - 2
            let dividerMaxX = dividerMinX + tolerance + 4
            return point.x >= dividerMinX && point.x <= dividerMaxX
        } else {
            let dividerMinY = first.maxY - 2
            let dividerMaxY = dividerMinY + tolerance + 4
            return point.y >= dividerMinY && point.y <= dividerMaxY
        }
    }

    override func resizeSubviews(withOldSize oldSize: NSSize) {
        super.resizeSubviews(withOldSize: oldSize)
        schedulePendingDivider()
    }

    /// Starts the attempt to apply `pendingDividerPosition` on the next
    /// run-loop tick. Safe to call repeatedly and from anywhere: it only
    /// dispatches while a position is actually pending.
    ///
    /// `setPosition(ofDividerAt:)` must not run inside a resize pass: the
    /// in-flight layout reverts it, the panes fall back to an even split,
    /// and a pane's holding priority then keeps that wrong size (seen as a
    /// sidebar snapping to half the window when a welcome-screen window
    /// stretched while this position was still pending). Applying it on the
    /// next run-loop tick lands after the pass has finished, and holding
    /// priority keeps the position from there on.
    func schedulePendingDivider() {
        guard pendingDividerPosition != nil, subviews.count >= 2 else { return }
        let length = isVertical ? bounds.width : bounds.height
        guard length > 0 else { return }
        DispatchQueue.main.async { [weak self] in
            self?.applyPendingDivider()
        }
    }

    private func applyPendingDivider(attempt: Int = 0) {
        guard pendingDividerPosition != nil, subviews.count >= 2 else { return }
        let length = isVertical ? bounds.width : bounds.height
        guard length > 0 else { return }
        // The window may not sit on a screen yet (cold launch, placement) or
        // may still be at a transient tiny size before its final frame lands.
        // Wait a moment (bounded); after that apply the resolver's value (or
        // an even split if still very narrow).
        if (window?.screen == nil || length <= 100), attempt < 20 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                self?.applyPendingDivider(attempt: attempt + 1)
            }
            return
        }
        guard let resolve = pendingDividerPosition else { return }
        pendingDividerPosition = nil
        if length <= 100 {
            setPosition(length / 2, ofDividerAt: 0)
        } else {
            // Never starve the other pane if the window is very small.
            setPosition(min(max(resolve(self), 0), length - 100), ofDividerAt: 0)
        }
    }
}
