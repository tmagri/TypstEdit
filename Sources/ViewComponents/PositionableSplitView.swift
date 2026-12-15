import AppKit

/// `CustomSplitView` that positions its single divider at a position
/// supplied by a resolver the next time it lays out with a non-empty size —
/// i.e. right after it (or a hidden pane) appears — then leaves the user's
/// drags fully in control from there.
///
/// SwiftUI's built-in `HSplitView` re-derives pane sizes from min/ideal/max
/// frames on every layout, so a user-resized split never sticks. Both the
/// sidebar split (`FractionalSplitView`) and the editor/preview split
/// (`ResizableSplitView`) wrap a plain `NSSplitView` instead, and share this
/// one-shot positioning logic so a saved layout (see `SplitLayoutManager`)
/// is restored once, not fought over on every subsequent resize.
///
/// Note: this deliberately does NOT use `NSSplitViewController` — when
/// embedded through `NSViewControllerRepresentable` the controller never
/// installs its items' views into the split view, leaving every pane blank.
class PositionableSplitView: CustomSplitView {
    /// Resolves to the divider position (in points, from the split view's
    /// leading/top edge) to apply next. Takes the split view itself so the
    /// resolver can read `window?.screen`, which is `nil` while
    /// `makeNSView`/`updateNSView` are still running.
    var pendingDividerPosition: ((NSSplitView) -> CGFloat)?

    override func resizeSubviews(withOldSize oldSize: NSSize) {
        super.resizeSubviews(withOldSize: oldSize)
        guard let resolve = pendingDividerPosition, subviews.count >= 2 else { return }
        let length = isVertical ? bounds.width : bounds.height
        guard length > 0 else { return }
        pendingDividerPosition = nil
        applyDividerPosition(resolve(self))
    }

    /// `setPosition(ofDividerAt:)` must not run inside a resize pass: the
    /// in-flight layout reverts it, the panes fall back to an even split,
    /// and a pane's holding priority then keeps that wrong size (seen as a
    /// sidebar snapping to half the window when a welcome-screen window
    /// stretched while this position was still pending). Applying it on the
    /// next run-loop tick lands after the pass has finished, and holding
    /// priority keeps the position from there on.
    private func applyDividerPosition(_ position: CGFloat) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.pendingDividerPosition == nil, self.subviews.count >= 2 else { return }
            let length = self.isVertical ? self.bounds.width : self.bounds.height
            guard length > 0 else { return }
            // Never starve the other pane if the window is very small.
            self.setPosition(min(max(position, 0), length - 100), ofDividerAt: 0)
        }
    }
}
