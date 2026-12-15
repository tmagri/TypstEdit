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
            nsView.needsLayout = true
        }
        
        // Update hosting controllers with new SwiftUI views
        context.coordinator.leftHost?.rootView = left
        context.coordinator.rightHost?.rootView = right
    }
    
    func makeCoordinator() -> Coordinator {
        Coordinator()
    }
    
    final class Coordinator: NSObject, NSSplitViewDelegate {
        var leftHost: NSHostingController<Left>?
        var rightHost: NSHostingController<Right>?
        var isVertical: Bool = true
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

        func resolveDividerPosition(in splitView: NSSplitView, isVertical: Bool) -> CGFloat {
            let length = isVertical ? splitView.bounds.width : splitView.bounds.height
            let fraction = SplitLayoutManager.shared.editorPreviewFraction(for: splitView.window?.screen, isVertical: isVertical)
            return length * fraction
        }

        // Saves the divider's position as a fraction of the split's length,
        // debounced so a drag doesn't write on every pixel of movement.
        func splitViewDidResizeSubviews(_ notification: Notification) {
            guard let splitView = notification.object as? NSSplitView, splitView.subviews.count >= 2 else { return }
            let length = isVertical ? splitView.bounds.width : splitView.bounds.height
            guard length > 1 else { return }
            let leftFrame = splitView.subviews[0].frame
            let leftLength = isVertical ? leftFrame.width : leftFrame.height
            let fraction = leftLength / length
            let screen = splitView.window?.screen
            let isVertical = self.isVertical

            persistWorkItem?.cancel()
            let item = DispatchWorkItem {
                SplitLayoutManager.shared.setEditorPreviewFraction(fraction, for: screen, isVertical: isVertical)
            }
            persistWorkItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: item)
        }

        // "Reset View": the split is already on screen with a known
        // position, so (unlike the initial `pendingDividerPosition`, which
        // must defer until a screen exists) the default can be applied
        // immediately.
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
}
