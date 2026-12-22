import SwiftUI
import AppKit

/// Pure height allocation and proportional resize math for the sidebar's
/// vertical sections (Files/Notebooks, Source Control, and Issues).
///
/// Weights are positive relative proportions, so resizing the window scales
/// every visible expanded section proportionally instead of letting one
/// section crowd out the others.
struct SidebarSectionLayout: Equatable {
    static let defaultFiles: Double = 0.44
    static let defaultSourceControl: Double = 0.36
    static let defaultIssues: Double = 0.20

    static let sourceControlHeaderHeight: CGFloat = 34
    static let issuesHeaderHeight: CGFloat = 32

    static let minFilesHeight: CGFloat = 100
    static let minSourceControlBodyHeight: CGFloat = 80
    static let minIssuesBodyHeight: CGFloat = 48

    var filesWeight: Double
    var sourceControlWeight: Double
    var issuesWeight: Double

    static let `default` = SidebarSectionLayout(
        filesWeight: defaultFiles,
        sourceControlWeight: defaultSourceControl,
        issuesWeight: defaultIssues
    )

    struct Heights: Equatable {
        /// Total height for the top browser section (Files or Notebooks),
        /// including its own header and optional Find in Project bar.
        let files: CGFloat
        /// Body height for Source Control below its 34pt header.
        let sourceControlBody: CGFloat
        /// Body height for Issues below its 32pt header.
        let issuesBody: CGFloat
    }

    init(filesWeight: Double, sourceControlWeight: Double, issuesWeight: Double) {
        self.filesWeight = Self.sanitized(filesWeight, fallback: Self.defaultFiles)
        self.sourceControlWeight = Self.sanitized(sourceControlWeight, fallback: Self.defaultSourceControl)
        self.issuesWeight = Self.sanitized(issuesWeight, fallback: Self.defaultIssues)
    }

    private static func sanitized(_ value: Double, fallback: Double) -> Double {
        guard value.isFinite, value > 0 else { return fallback }
        return max(0.05, min(10.0, value))
    }

    /// Computes exact heights for all visible sections given the height below
    /// the top browser tab strip.
    func allocate(
        availableHeight: CGFloat,
        showsSourceControl: Bool,
        isSourceControlExpanded: Bool,
        showsIssues: Bool,
        isIssuesExpanded: Bool
    ) -> Heights {
        let fixedHeaders = (showsSourceControl ? Self.sourceControlHeaderHeight : 0)
            + (showsIssues ? Self.issuesHeaderHeight : 0)
        // Account for 1pt dividers between adjacent visible sections.
        let dividerCount = (showsSourceControl ? 1 : 0) + (showsIssues ? 1 : 0)
        let pool = max(0, availableHeight - fixedHeaders - CGFloat(dividerCount))

        let scActive = showsSourceControl && isSourceControlExpanded
        let issuesActive = showsIssues && isIssuesExpanded

        // Build list of active sections with (weight, minHeight).
        var weights: [Double] = [filesWeight]
        var minimums: [CGFloat] = [Self.minFilesHeight]

        if scActive {
            weights.append(sourceControlWeight)
            minimums.append(Self.minSourceControlBodyHeight)
        }
        if issuesActive {
            weights.append(issuesWeight)
            minimums.append(Self.minIssuesBodyHeight)
        }

        let allocated = Self.distribute(pool: pool, weights: weights, minimums: minimums)

        let filesHeight = allocated[0]
        var nextIndex = 1
        let scBodyHeight: CGFloat
        if scActive {
            scBodyHeight = allocated[nextIndex]
            nextIndex += 1
        } else {
            scBodyHeight = 0
        }
        let issuesBodyHeight: CGFloat = issuesActive ? allocated[nextIndex] : 0

        return Heights(
            files: filesHeight,
            sourceControlBody: scBodyHeight,
            issuesBody: issuesBodyHeight
        )
    }

    /// Distributes `pool` across slots proportionally to `weights` while
    /// enforcing `minimums` whenever `pool` is large enough to satisfy them.
    /// If `pool` is smaller than `sum(minimums)`, slots scale down
    /// proportionally to their minimums so none gets crushed to zero while
    /// another overflows.
    static func distribute(pool: CGFloat, weights: [Double], minimums: [CGFloat]) -> [CGFloat] {
        guard !weights.isEmpty, pool > 0 else {
            return Array(repeating: 0, count: weights.count)
        }
        if weights.count == 1 {
            return [pool]
        }

        let totalMin = minimums.reduce(0, +)
        if pool <= totalMin {
            guard totalMin > 0 else {
                let even = pool / CGFloat(weights.count)
                return Array(repeating: even, count: weights.count)
            }
            return minimums.map { floor(pool * ($0 / totalMin)) }
        }

        // Start from proportional allocation, then clamp any slot below its
        // minimum and redistribute the remaining pool across unlocked slots.
        var result = Array(repeating: CGFloat(0), count: weights.count)
        var locked = Array(repeating: false, count: weights.count)
        var remainingPool = pool

        while true {
            let unlockedIndices = weights.indices.filter { !locked[$0] }
            guard !unlockedIndices.isEmpty else { break }

            let unlockedWeightSum = unlockedIndices.reduce(0.0) { $0 + max(0.0001, weights[$1]) }
            var clampedAny = false

            for i in unlockedIndices {
                let share = remainingPool * CGFloat(max(0.0001, weights[i]) / unlockedWeightSum)
                if share < minimums[i] {
                    result[i] = minimums[i]
                    remainingPool -= minimums[i]
                    locked[i] = true
                    clampedAny = true
                }
            }

            if !clampedAny {
                for i in unlockedIndices {
                    result[i] = remainingPool * CGFloat(max(0.0001, weights[i]) / unlockedWeightSum)
                }
                break
            }
        }

        return result
    }

    /// Returns a new layout after dragging the divider between Files and
    /// Source Control by `delta` points (positive drags down, growing Files).
    func resizedFilesVsSourceControl(
        delta: CGFloat,
        startHeights: Heights,
        showsIssues: Bool,
        isIssuesExpanded: Bool
    ) -> SidebarSectionLayout {
        let pairTotal = startHeights.files + startHeights.sourceControlBody
        guard pairTotal > 0 else { return self }

        let minFirst = min(Self.minFilesHeight, pairTotal * 0.5)
        let minSecond = min(Self.minSourceControlBodyHeight, pairTotal * 0.5)
        let newFirst = min(max(startHeights.files + delta, minFirst), pairTotal - minSecond)
        let newSecond = pairTotal - newFirst

        let pairWeight = filesWeight + sourceControlWeight
        let updated = SidebarSectionLayout(
            filesWeight: pairWeight * Double(newFirst / pairTotal),
            sourceControlWeight: pairWeight * Double(newSecond / pairTotal),
            issuesWeight: issuesWeight
        )
        return updated.normalized()
    }

    /// Returns a new layout after dragging the divider above Issues by `delta`
    /// points (positive drags down, shrinking Issues and growing the section
    /// directly above it).
    func resizedUpperVsIssues(
        delta: CGFloat,
        upperIsSourceControl: Bool,
        startHeights: Heights
    ) -> SidebarSectionLayout {
        let upperHeight = upperIsSourceControl ? startHeights.sourceControlBody : startHeights.files
        let pairTotal = upperHeight + startHeights.issuesBody
        guard pairTotal > 0 else { return self }

        let rawMinUpper = upperIsSourceControl ? Self.minSourceControlBodyHeight : Self.minFilesHeight
        let minUpper = min(rawMinUpper, pairTotal * 0.5)
        let minIssues = min(Self.minIssuesBodyHeight, pairTotal * 0.5)
        let newUpper = min(max(upperHeight + delta, minUpper), pairTotal - minIssues)
        let newIssues = pairTotal - newUpper

        if upperIsSourceControl {
            let pairWeight = sourceControlWeight + issuesWeight
            return SidebarSectionLayout(
                filesWeight: filesWeight,
                sourceControlWeight: pairWeight * Double(newUpper / pairTotal),
                issuesWeight: pairWeight * Double(newIssues / pairTotal)
            ).normalized()
        } else {
            let pairWeight = filesWeight + issuesWeight
            return SidebarSectionLayout(
                filesWeight: pairWeight * Double(newUpper / pairTotal),
                sourceControlWeight: sourceControlWeight,
                issuesWeight: pairWeight * Double(newIssues / pairTotal)
            ).normalized()
        }
    }

    /// Normalizes weights to sum to 1.0 so stored values stay tidy.
    func normalized() -> SidebarSectionLayout {
        let sum = filesWeight + sourceControlWeight + issuesWeight
        guard sum > 0, sum.isFinite else { return .default }
        return SidebarSectionLayout(
            filesWeight: filesWeight / sum,
            sourceControlWeight: sourceControlWeight / sum,
            issuesWeight: issuesWeight / sum
        )
    }
}

/// A compact horizontal resize handle between stacked sidebar sections.
/// Renders as a 1pt hairline that highlights on hover/drag, swaps the cursor
/// to `resizeUpDown`, and resets proportions on double-click.
struct SidebarResizeDivider: View {
    let isInteractive: Bool
    let onDragChanged: (CGFloat) -> Void
    let onDragEnded: () -> Void
    let onReset: () -> Void

    @EnvironmentObject private var themeManager: ThemeManager
    @State private var isHovering = false
    @State private var isDragging = false

    private var lineColor: Color {
        if isInteractive && (isDragging || isHovering) {
            return themeManager.accentColor.opacity(isDragging ? 0.9 : 0.65)
        }
        return themeManager.secondaryTextColor.opacity(0.3)
    }

    private var lineHeight: CGFloat {
        isInteractive && (isDragging || isHovering) ? 2 : 1
    }

    var body: some View {
        Rectangle()
            .fill(lineColor)
            .frame(maxWidth: .infinity)
            .frame(height: lineHeight)
            .frame(height: 1)
            .overlay {
                if isInteractive {
                    Color.clear
                        .frame(maxWidth: .infinity)
                        .frame(height: 9)
                        .contentShape(Rectangle())
                        .onHover { hovering in
                            if hovering != isHovering {
                                isHovering = hovering
                                updateCursor()
                            }
                        }
                        .gesture(
                            DragGesture(minimumDistance: 1, coordinateSpace: .global)
                                .onChanged { value in
                                    if !isDragging {
                                        isDragging = true
                                        updateCursor()
                                    }
                                    onDragChanged(value.translation.height)
                                }
                                .onEnded { _ in
                                    isDragging = false
                                    updateCursor()
                                    onDragEnded()
                                }
                        )
                        .onTapGesture(count: 2) {
                            onReset()
                        }
                        .help("Drag to resize section • Double-click to reset proportions")
                        .accessibilityLabel("Resize sidebar section")
                }
            }
            .zIndex(isDragging || isHovering ? 10 : 1)
            .onDisappear {
                if isHovering || isDragging {
                    isHovering = false
                    isDragging = false
                    NSCursor.arrow.set()
                }
            }
    }

    private func updateCursor() {
        if isHovering || isDragging {
            NSCursor.resizeUpDown.set()
        } else {
            NSCursor.arrow.set()
        }
    }
}
