import SwiftUI
import AppKit

/// Actions available from one graph row, pre-resolved by the sidebar.
struct GitGraphRowActions {
    let isBusy: Bool
    let canChangeWorkingTree: Bool
    let hasOperation: Bool
    let onReword: (GitCommit) -> Void
    let onUndo: (GitCommit) -> Void
    let onCheckoutDetached: (GitCommit) -> Void
    let onCreateBranchHere: (GitCommit) -> Void
    let onCreateTagHere: (GitCommit) -> Void
    let onCherryPick: (GitCommit) -> Void
    let onRevert: (GitCommit) -> Void
    let onOpenCommitFileDiff: (GitCommit, GitCommitFileChange) -> Void
}

/// The scrolling commit history with lanes. Unpushed commits draw a hollow
/// dot (with a "Not pushed" tooltip); HEAD gets a ring around its dot.
/// Clicking a commit expands it to list the files it changed; clicking a file
/// opens its diff.
struct GitGraphView: View {
    @ObservedObject var manager: SourceControlManager
    let actions: GitGraphRowActions
    var onHasExpandedChange: ((Bool) -> Void)? = nil
    @EnvironmentObject private var themeManager: ThemeManager
    @State private var expandedCommitIDs: Set<String> = []
    @State private var commitFiles: [String: [GitCommitFileChange]] = [:]
    @State private var loadingCommitIDs: Set<String> = []
    @State private var commitFileErrors: [String: String] = [:]

    var body: some View {
        ScrollView {
            if manager.commits.isEmpty {
                Text("No commits yet")
                    .font(.system(size: 11))
                    .foregroundColor(themeManager.secondaryTextColor)
                    .padding(10)
            } else {
                let rows = GitGraphRow.build(from: manager.commits)
                let laneCount = max(1, rows.map(\.laneCount).max() ?? 1)
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(rows) { row in
                        let isExpanded = expandedCommitIDs.contains(row.id)
                        GitCommitGraphRowView(
                            row: row,
                            laneCount: laneCount,
                            isExpanded: isExpanded,
                            files: commitFiles[row.id],
                            isLoadingFiles: loadingCommitIDs.contains(row.id),
                            filesError: commitFileErrors[row.id],
                            actions: actions,
                            onToggleExpand: { toggle(row.commit) }
                        )
                    }
                }
                .padding(.horizontal, 10)
            }
        }
        .onChange(of: manager.repositoryRoot) { _ in
            expandedCommitIDs.removeAll()
            commitFiles.removeAll()
            loadingCommitIDs.removeAll()
            commitFileErrors.removeAll()
            onHasExpandedChange?(false)
        }
    }

    private func toggle(_ commit: GitCommit) {
        if expandedCommitIDs.contains(commit.id) {
            expandedCommitIDs.remove(commit.id)
            onHasExpandedChange?(!expandedCommitIDs.isEmpty)
            return
        }
        expandedCommitIDs.insert(commit.id)
        onHasExpandedChange?(true)
        guard commitFiles[commit.id] == nil, !loadingCommitIDs.contains(commit.id) else { return }
        let expectedRoot = manager.repositoryRoot
        loadingCommitIDs.insert(commit.id)
        commitFileErrors[commit.id] = nil
        Task {
            do {
                let files = try await manager.files(in: commit)
                guard manager.repositoryRoot == expectedRoot else { return }
                commitFiles[commit.id] = files
            } catch {
                guard manager.repositoryRoot == expectedRoot else { return }
                commitFileErrors[commit.id] = error.localizedDescription
            }
            loadingCommitIDs.remove(commit.id)
        }
    }
}

struct GitCommitGraphRowView: View {
    let row: GitGraphRow
    let laneCount: Int
    let isExpanded: Bool
    let files: [GitCommitFileChange]?
    let isLoadingFiles: Bool
    let filesError: String?
    let actions: GitGraphRowActions
    let onToggleExpand: () -> Void
    @EnvironmentObject private var themeManager: ThemeManager
    private let laneWidth: CGFloat = 10
    private static let colors: [Color] = [.blue, .purple, .orange, .green, .pink, .teal]

    private var mark: GitGraphDotMark {
        GitGraphDotMark.mark(isHead: row.commit.isHead, isUnpushed: row.commit.isUnpushed)
    }
    private var canReword: Bool { row.commit.isUnpushed && !actions.hasOperation && !actions.isBusy }
    private var canUndo: Bool {
        row.commit.isHead && row.commit.isUnpushed && !actions.hasOperation && !actions.isBusy
    }
    private var lanesWidth: CGFloat {
        CGFloat(min(laneCount, 8)) * laneWidth + 4
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: onToggleExpand) {
                HStack(spacing: 5) {
                    lanes
                        .frame(width: lanesWidth, height: 23)
                        .clipped()
                        .accessibilityHidden(true)
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundColor(themeManager.secondaryTextColor)
                        .frame(width: 8)
                    Text(row.commit.subject)
                        .font(.system(size: 11))
                        .foregroundColor(themeManager.textColor)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if !row.commit.refs.isEmpty {
                        Text(row.commit.refs)
                            .font(.system(size: 9, weight: .medium))
                            .foregroundColor(themeManager.textColor)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(themeManager.accentColor.opacity(0.2))
                            .clipShape(Capsule())
                            .frame(maxWidth: 90)
                    }
                }
                .frame(height: 23)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .background(isExpanded ? themeManager.accentColor.opacity(0.10) : Color.clear)
            .clipShape(RoundedRectangle(cornerRadius: 3))
            .help(tooltip)
            .contextMenu { rowContextMenu }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(accessibilityText)
            .accessibilityHint(isExpanded ? "Click to hide changed files" : "Click to show changed files")

            if isExpanded {
                commitFilesList
            }
        }
    }

    @ViewBuilder
    private var commitFilesList: some View {
        let indent = lanesWidth + 14
        if isLoadingFiles {
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini).scaleEffect(0.75)
                Text("Loading files…")
                    .font(.system(size: 10))
                    .foregroundColor(themeManager.secondaryTextColor)
            }
            .padding(.leading, indent)
            .padding(.vertical, 3)
        } else if let filesError {
            Text(filesError)
                .font(.system(size: 10))
                .foregroundColor(.orange)
                .lineLimit(2)
                .padding(.leading, indent)
                .padding(.vertical, 3)
        } else if let files {
            if files.isEmpty {
                Text("No files changed")
                    .font(.system(size: 10))
                    .foregroundColor(themeManager.secondaryTextColor)
                    .padding(.leading, indent)
                    .padding(.vertical, 3)
            } else {
                ForEach(files) { file in
                    GitCommitFileRowView(
                        commit: row.commit,
                        file: file,
                        indent: indent,
                        onOpenDiff: { actions.onOpenCommitFileDiff(row.commit, file) }
                    )
                }
            }
        }
    }

    private var lanes: some View {
        Canvas { context, size in
            let originX: CGFloat = 2
            for segment in row.segments {
                let start = CGPoint(x: originX + CGFloat(segment.startLane) * laneWidth + 5, y: segment.startY * size.height)
                let end = CGPoint(x: originX + CGFloat(segment.endLane) * laneWidth + 5, y: segment.endY * size.height)
                var path = Path()
                path.move(to: start)
                if start.x == end.x {
                    path.addLine(to: end)
                } else {
                    let middle = (start.y + end.y) / 2
                    path.addCurve(to: end, control1: CGPoint(x: start.x, y: middle), control2: CGPoint(x: end.x, y: middle))
                }
                context.stroke(path, with: .color(Self.colors[segment.colorLane % Self.colors.count]), lineWidth: 1.3)
            }
            let center = CGPoint(x: originX + CGFloat(row.lane) * laneWidth + 5, y: size.height / 2)
            let laneColor = Self.colors[row.lane % Self.colors.count]
            let dot = CGRect(x: center.x - 3.5, y: center.y - 3.5, width: 7, height: 7)
            if mark.isHollow {
                context.stroke(Path(ellipseIn: dot), with: .color(laneColor), lineWidth: 1.5)
            } else {
                context.fill(Path(ellipseIn: dot), with: .color(laneColor))
            }
            if mark.hasHeadRing {
                let ring = CGRect(x: center.x - 5.5, y: center.y - 5.5, width: 11, height: 11)
                context.stroke(Path(ellipseIn: ring), with: .color(themeManager.textColor.opacity(0.8)), lineWidth: 1)
            }
        }
    }

    private var tooltip: String {
        var text = "\(row.commit.shortHash) · \(row.commit.author) · \(row.commit.date.formatted())\n\(row.commit.subject)"
        if !row.commit.refs.isEmpty { text += "\n\(row.commit.refs)" }
        if row.commit.isUnpushed { text += "\nNot pushed" }
        return text
    }

    private var accessibilityText: String {
        "Commit \(row.commit.shortHash): \(row.commit.subject)\(row.commit.refs.isEmpty ? "" : ", \(row.commit.refs)"), by \(row.commit.author)\(row.commit.isUnpushed ? ", not pushed" : "")"
    }

    @ViewBuilder
    private var rowContextMenu: some View {
        Button("Reword Message…") { actions.onReword(row.commit) }
            .disabled(!canReword)
            .help(row.commit.isUnpushed ? "" : "This commit is already pushed; its message cannot be changed here.")
        Button("Undo Commit") { actions.onUndo(row.commit) }
            .disabled(!canUndo)
        Divider()
        Button("Checkout (Detached)…") { actions.onCheckoutDetached(row.commit) }
            .disabled(!actions.canChangeWorkingTree)
            .help(actions.canChangeWorkingTree ? "" : "Save the open file before you check out a commit.")
        Button("Create Branch Here…") { actions.onCreateBranchHere(row.commit) }
            .disabled(!actions.canChangeWorkingTree)
            .help(actions.canChangeWorkingTree ? "" : "Save the open file first.")
        Button("Create Tag Here…") { actions.onCreateTagHere(row.commit) }
        Divider()
        Button("Cherry-pick") { actions.onCherryPick(row.commit) }
            .disabled(!actions.canChangeWorkingTree || actions.hasOperation)
            .help(actions.canChangeWorkingTree ? "" : "Save the open file before you cherry-pick.")
        Button("Revert…") { actions.onRevert(row.commit) }
            .disabled(!actions.canChangeWorkingTree || actions.hasOperation)
            .help(actions.canChangeWorkingTree ? "" : "Save the open file before you revert.")
        Divider()
        Button("Copy Commit Hash") { copy(row.commit.id) }
        Button("Copy Commit Message") { copy(row.commit.subject) }
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

private struct GitCommitFileRowView: View {
    let commit: GitCommit
    let file: GitCommitFileChange
    let indent: CGFloat
    let onOpenDiff: () -> Void
    @EnvironmentObject private var themeManager: ThemeManager

    private var statusDescription: String {
        switch file.status {
        case "A": return "Added"
        case "D": return "Deleted"
        case "R": return "Renamed"
        case "C": return "Copied"
        case "T": return "Type changed"
        default: return "Modified"
        }
    }

    private var statusColor: Color {
        switch file.status {
        case "A": return .green
        case "D": return .red
        case "R", "C": return .blue
        default: return .orange
        }
    }

    private var tooltipText: String {
        var text = "\(file.path) — \(statusDescription)"
        if let original = file.originalPath {
            text += "\nRenamed from \(original)"
        }
        text += "\nClick to view diff for \(commit.shortHash)"
        return text
    }

    var body: some View {
        Button(action: onOpenDiff) {
            HStack(spacing: 5) {
                Image(systemName: "doc.text")
                    .font(.system(size: 10))
                    .foregroundColor(statusColor)
                Text(file.path)
                    .font(.system(size: 10.5))
                    .foregroundColor(themeManager.textColor)
                    .strikethrough(file.status == "D")
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(file.status)
                    .font(.system(size: 9, weight: .semibold, design: .monospaced))
                    .foregroundColor(statusColor)
                    .frame(width: 12, alignment: .trailing)
            }
            .padding(.leading, indent)
            .padding(.trailing, 4)
            .frame(height: 20)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(tooltipText)
        .accessibilityLabel("View diff for \(file.path) in \(commit.shortHash), \(statusDescription)")
    }
}
