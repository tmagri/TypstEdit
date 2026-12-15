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
        context.coordinator.leftHost?.rootView = left
        context.coordinator.rightHost?.rootView = right
        context.coordinator.minimumLeftWidth = minimumLeftWidth
        context.coordinator.defaultLeftWidth = initialLeftWidth

        let isShowing = context.coordinator.leftContainer?.superview === splitView
        if showLeft && !isShowing {
            context.coordinator.showLeft(splitView)
        } else if !showLeft && isShowing {
            context.coordinator.hideLeft(splitView)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator: NSObject, NSSplitViewDelegate {
        var leftHost: NSHostingController<Left>?
        var rightHost: NSHostingController<Right>?
        var leftContainer: NSView?
        var rightContainer: NSView?
        var minimumLeftWidth: CGFloat = 150
        var defaultLeftWidth: CGFloat = 252
        weak var splitView: NSSplitView?
        private var persistWorkItem: DispatchWorkItem?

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

        /// Insert the leading pane at the head and apply its saved (or
        /// default) width on the next layout pass. The width is resolved
        /// lazily, once the split view actually has a window and a screen —
        /// both are still nil while this runs inside `makeNSView`.
        @MainActor
        func showLeft(_ splitView: NSSplitView) {
            guard let leftContainer else { return }
            splitView.insertArrangedSubview(leftContainer, at: 0)
            splitView.setHoldingPriority(.defaultHigh, forSubviewAt: 0)
            if let rightContainer, let rightIndex = splitView.subviews.firstIndex(of: rightContainer) {
                splitView.setHoldingPriority(.defaultLow, forSubviewAt: rightIndex)
            }
            let defaultLeftWidth = self.defaultLeftWidth
            (splitView as? PositionableSplitView)?.pendingDividerPosition = { splitView in
                SplitLayoutManager.shared.sidebarWidth(for: splitView.window?.screen, default: defaultLeftWidth)
            }
        }

        @MainActor
        func hideLeft(_ splitView: NSSplitView) {
            leftContainer?.removeFromSuperview()
        }

        // Keep the sidebar drag-resizable but never narrower than its minimum.
        func splitView(_ splitView: NSSplitView, constrainMinCoordinate proposedMinimumPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat {
            guard dividerIndex == 0, leftContainer?.superview === splitView else {
                return proposedMinimumPosition
            }
            return max(proposedMinimumPosition, minimumLeftWidth)
        }

        // Saves the sidebar's width as the user drags it, debounced so a
        // drag doesn't write on every pixel of movement.
        func splitViewDidResizeSubviews(_ notification: Notification) {
            guard let splitView = notification.object as? NSSplitView,
                  let leftContainer, leftContainer.superview === splitView,
                  splitView.subviews.count >= 2 else { return }
            let width = leftContainer.frame.width
            guard width > 1 else { return }
            let screen = splitView.window?.screen

            persistWorkItem?.cancel()
            let item = DispatchWorkItem {
                SplitLayoutManager.shared.setSidebarWidth(width, for: screen)
            }
            persistWorkItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: item)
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
}
