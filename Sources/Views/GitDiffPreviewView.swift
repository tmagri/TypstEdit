import SwiftUI
import AppKit

/// One classified line of `git diff` output.
struct GitDiffLine: Identifiable {
    enum Kind { case header, hunk, added, removed, context }
    let id: Int
    let text: String
    let kind: Kind
    /// Line number in the old (pre-image) file, when this line appears there.
    let oldLineNumber: Int?
    /// Line number in the new (post-image) file, when this line appears there.
    let newLineNumber: Int?

    /// Uses hunk state instead of prefixes alone, so an added line that
    /// starts with `++` is not shown as a `+++` file header.
    static func parse(_ diff: String) -> [GitDiffLine] {
        var inHunk = false
        var oldLine = 0
        var newLine = 0
        return diff.components(separatedBy: "\n").enumerated().map { index, line in
            let kind: Kind
            var oldNumber: Int?
            var newNumber: Int?
            if line.hasPrefix("diff --git ") || line.hasPrefix("diff --cc ") || line.hasPrefix("diff --combined ") {
                inHunk = false
                kind = .header
            } else if line.hasPrefix("@@") {
                inHunk = true
                kind = .hunk
                (oldLine, newLine) = hunkStart(line)
            } else if !inHunk {
                kind = .header
            } else if line.hasPrefix("+") {
                kind = .added
                newNumber = newLine
                newLine += 1
            } else if line.hasPrefix("-") {
                kind = .removed
                oldNumber = oldLine
                oldLine += 1
            } else {
                kind = .context
                oldNumber = oldLine
                newNumber = newLine
                oldLine += 1
                newLine += 1
            }
            return GitDiffLine(id: index, text: line, kind: kind, oldLineNumber: oldNumber, newLineNumber: newNumber)
        }
    }

    /// Reads the starting old/new line numbers from a hunk header, such as
    /// `@@ -12,5 +12,7 @@`. Falls back to `0` for malformed headers.
    private static func hunkStart(_ line: String) -> (old: Int, new: Int) {
        var old = 0
        var new = 0
        for token in line.split(separator: " ") {
            if token.hasPrefix("-"), let value = Int(token.dropFirst().split(separator: ",").first ?? "") {
                old = value
            } else if token.hasPrefix("+"), let value = Int(token.dropFirst().split(separator: ",").first ?? "") {
                new = value
            }
        }
        return (old, new)
    }
}

/// What a diff preview window compares.
enum GitDiffTarget {
    case workingTree(change: GitChange, group: GitChangeGroup)
    case commitFile(commit: GitCommit, file: GitCommitFileChange)

    var title: String {
        switch self {
        case .workingTree(let change, _):
            return change.path
        case .commitFile(_, let file):
            return file.path
        }
    }

    var windowTitle: String {
        switch self {
        case .workingTree(let change, _):
            return change.path
        case .commitFile(let commit, let file):
            return "\(file.path) (\(commit.shortHash))"
        }
    }

    var subtitle: String {
        switch self {
        case .workingTree(_, let group):
            return group == .staged ? "Staged changes · HEAD → Index" : "Saved changes · Index → Working Tree"
        case .commitFile(let commit, let file):
            let renameNote = file.originalPath.map { "Renamed from \($0) · " } ?? ""
            return "\(renameNote)\(commit.shortHash) · \(commit.subject)"
        }
    }

    var footer: String {
        switch self {
        case .workingTree:
            return "Diffs show saved files only. Binary changes appear as a Git summary."
        case .commitFile:
            return "Commit diffs are read-only. Binary changes appear as a Git summary."
        }
    }
}

/// A read-only, unified diff. For working-tree changes it compares Git's index
/// and saved working-tree bytes; for historical commits it shows the diff for
/// a single file in that commit.
struct GitDiffPreviewView: View {
    @ObservedObject var manager: SourceControlManager
    let target: GitDiffTarget
    let repository: URL
    @EnvironmentObject private var themeManager: ThemeManager
    @Environment(\.dismiss) private var dismiss
    @State private var diff: String?
    @State private var lines: [GitDiffLine] = []
    @State private var error: String?
    /// Wraps long lines to the view's width instead of scrolling horizontally.
    @State private var wrapText = true
    /// The window this view is hosted in (set by `WindowAccessor` below), so
    /// Close works both in a standalone preview window and in a sheet.
    @State private var hostingWindow: NSWindow?

    init(manager: SourceControlManager, change: GitChange, group: GitChangeGroup, repository: URL) {
        self.manager = manager
        self.target = .workingTree(change: change, group: group)
        self.repository = repository
    }

    init(manager: SourceControlManager, commit: GitCommit, file: GitCommitFileChange, repository: URL) {
        self.manager = manager
        self.target = .commitFile(commit: commit, file: file)
        self.repository = repository
    }

    init(manager: SourceControlManager, target: GitDiffTarget, repository: URL) {
        self.manager = manager
        self.target = target
        self.repository = repository
    }

    private let previewLineLimit = 3000

    /// The gutter's total width: two 32pt line-number columns, the spacing
    /// between them, and their horizontal padding.
    private let gutterWidth: CGFloat = 32 + 32 + 6 + 6 + 6
    /// The text's own horizontal padding, on both sides.
    private let textHorizontalPadding: CGFloat = 24
    /// A monospaced character's rendered width at the diff's font size.
    /// `LazyVStack` only measures the rows it has materialized, so its
    /// scrollable width can undershoot the longest line and clip it out of
    /// reach. Computing the exact width up front, instead of relying on each
    /// row's intrinsic size, keeps every line reachable by scrolling.
    private static let monospacedCharacterWidth: CGFloat = {
        let font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        return ("0" as NSString).size(withAttributes: [.font: font]).width
    }()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(target.title).font(.headline).textSelection(.enabled)
                    Text(target.subtitle)
                        .font(.caption)
                        .foregroundColor(themeManager.secondaryTextColor)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                Spacer()
                Toggle(isOn: $wrapText) {
                    Label("Wrap", systemImage: "text.wrap")
                }
                .toggleStyle(.button)
                .help("Wrap Long Lines")
                Button("Copy Diff") {
                    guard let diff else { return }
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(diff, forType: .string)
                }
                .disabled(diff?.isEmpty ?? true)
                Button("Close") {
                    if let hostingWindow {
                        hostingWindow.performClose(nil)
                    } else {
                        dismiss()
                    }
                }
                .keyboardShortcut(.escape, modifiers: [])
            }
            .padding(16)
            Divider()
            content
            Divider()
            Text(target.footer)
                .font(.caption)
                .foregroundColor(themeManager.secondaryTextColor)
                .padding(12)
        }
        .frame(minWidth: 720, minHeight: 480)
        .background(themeManager.editorBackground)
        .background(WindowAccessor { hostingWindow = $0 })
        .task { await load() }
    }

    @ViewBuilder
    private var content: some View {
        if let error {
            ScrollView {
                Text(error)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
            }
        } else if let diff {
            if diff.isEmpty {
                Text("No text changes to display.")
                    .foregroundColor(themeManager.secondaryTextColor)
                    .padding(16)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                GeometryReader { geometry in
                    // Computed once for every row, rather than measured from
                    // each row's own intrinsic size: `LazyVStack` only knows
                    // about the rows it has materialized, so a width derived
                    // from on-screen rows alone can be narrower than the
                    // longest line and leave it unreachable by scrolling.
                    let rowWidth = max(geometry.size.width, contentWidth)
                    // Wrapped text never needs horizontal scrolling; scrolling
                    // both axes at once made wrapped rows measure oddly.
                    ScrollViewReader { proxy in
                        ScrollView(wrapText ? [.vertical] : [.horizontal, .vertical]) {
                            LazyVStack(alignment: .leading, spacing: 0) {
                                ForEach(lines.prefix(previewLineLimit)) { line in
                                    if line.id == 0 {
                                        row(for: line, width: wrapText ? geometry.size.width : rowWidth)
                                            .id("diff-top")
                                    } else {
                                        row(for: line, width: wrapText ? geometry.size.width : rowWidth)
                                    }
                                }
                                if lines.count > previewLineLimit {
                                    Text("Preview limited to \(previewLineLimit) lines. Use Copy Diff for the full text.")
                                        .font(.caption)
                                        .foregroundColor(themeManager.secondaryTextColor)
                                        .padding(12)
                                }
                            }
                            .padding(.vertical, 8)
                            // Switching axes keeps SwiftUI's scroll offset,
                            // which lands unwrapped text mid-scroll instead
                            // of at the left. Reset to the first line.
                            .onChange(of: wrapText) { _ in
                                proxy.scrollTo("diff-top", anchor: .topLeading)
                            }
                        }
                    }
                }
            }
        } else {
            ProgressView("Loading changes…").frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    /// The exact width needed to show every line in full: the longest
    /// line's text plus the gutter and the text's own padding.
    private var contentWidth: CGFloat {
        let longestLine = lines.prefix(previewLineLimit).map(\.text.count).max() ?? 0
        // A small safety margin: character-count measurement only
        // approximates the rendered width, and this must never truncate.
        return gutterWidth + textHorizontalPadding + CGFloat(longestLine) * Self.monospacedCharacterWidth + 8
    }

    @ViewBuilder
    private func row(for line: GitDiffLine, width: CGFloat) -> some View {
        HStack(alignment: .top, spacing: 0) {
            lineNumberGutter(for: line)
            Text(line.text.isEmpty ? " " : line.text)
                .font(.system(size: 11, design: .monospaced))
                .foregroundColor(color(for: line.kind))
                .multilineTextAlignment(.leading)
                .padding(.horizontal, 12)
                .padding(.vertical, 1)
                // Wrapped rows let the text flow to the next line; unwrapped
                // rows stay single-line, since `width` already fits them.
                .lineLimit(wrapText ? nil : 1)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        // A precomputed, explicit width, so every row — on screen or not —
        // agrees on how wide the scrollable content is.
        .frame(width: width, alignment: .leading)
        .background(background(for: line.kind))
    }

    /// Fixed-width old/new line-number columns, GitHub-diff style. Header and
    /// hunk lines have no line numbers, so both columns stay blank.
    private func lineNumberGutter(for line: GitDiffLine) -> some View {
        HStack(spacing: 6) {
            Text(line.oldLineNumber.map(String.init) ?? "")
                .frame(width: 32, alignment: .trailing)
            Text(line.newLineNumber.map(String.init) ?? "")
                .frame(width: 32, alignment: .trailing)
        }
        .font(.system(size: 10, design: .monospaced))
        .foregroundColor(themeManager.secondaryTextColor)
        .padding(.horizontal, 6)
        .padding(.vertical, 1)
    }

    private func load() async {
        guard manager.repositoryRoot == repository else {
            error = "The repository changed. Close this preview and select the file again."
            return
        }
        do {
            let result: String
            switch target {
            case .workingTree(let change, let group):
                result = try await manager.diff(for: change, group: group)
            case .commitFile(let commit, let file):
                result = try await manager.diff(for: file, in: commit)
            }
            guard !Task.isCancelled else { return }
            guard manager.repositoryRoot == repository else {
                error = "The repository changed. Close this preview and select the file again."
                return
            }
            lines = GitDiffLine.parse(result)
            diff = result
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }

    private func color(for kind: GitDiffLine.Kind) -> Color {
        switch kind {
        case .header: return themeManager.secondaryTextColor
        case .hunk: return themeManager.accentColor
        case .added: return .green
        case .removed: return .red
        case .context: return themeManager.textColor
        }
    }

    private func background(for kind: GitDiffLine.Kind) -> Color {
        switch kind {
        case .added: return .green.opacity(0.08)
        case .removed: return .red.opacity(0.08)
        default: return .clear
        }
    }
}

/// Opens the diff preview in its own AppKit window — resizable and full
/// screen capable — instead of a fixed sheet. Each project window reuses a
/// single diff preview window (keyed by its `SourceControlManager`).
/// It closes with the Close button, Escape, or Cmd+W.
@MainActor
enum GitDiffPreviewWindow {
    static func open(
        manager: SourceControlManager,
        change: GitChange,
        group: GitChangeGroup,
        repository: URL,
        themeManager: ThemeManager
    ) {
        GitDiffWindowKeeper.shared.open(
            manager: manager,
            target: .workingTree(change: change, group: group),
            repository: repository,
            themeManager: themeManager
        )
    }

    static func open(
        manager: SourceControlManager,
        commit: GitCommit,
        file: GitCommitFileChange,
        repository: URL,
        themeManager: ThemeManager
    ) {
        GitDiffWindowKeeper.shared.open(
            manager: manager,
            target: .commitFile(commit: commit, file: file),
            repository: repository,
            themeManager: themeManager
        )
    }
}

/// Retains one visible diff window per project window (identified by its
/// `SourceControlManager`) and its delegate so it stays alive while open and
/// is released when closed.
@MainActor
private final class GitDiffWindowKeeper {
    static let shared = GitDiffWindowKeeper()
    private var windowsByManager: [ObjectIdentifier: NSWindow] = [:]
    private var delegates: [NSWindow: GitDiffWindowDelegate] = [:]

    func open(
        manager: SourceControlManager,
        target: GitDiffTarget,
        repository: URL,
        themeManager: ThemeManager
    ) {
        let key = ObjectIdentifier(manager)
        let content = GitDiffPreviewView(
            manager: manager,
            target: target,
            repository: repository
        )
        .environmentObject(themeManager)

        if let existing = windowsByManager[key] {
            existing.title = target.windowTitle
            existing.contentView = NSHostingView(rootView: content)
            if existing.isMiniaturized {
                existing.deminiaturize(nil)
            }
            existing.makeKeyAndOrderFront(nil)
            existing.orderFrontRegardless()
            return
        }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 940, height: 640),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullScreen],
            backing: .buffered,
            defer: false
        )
        window.title = target.windowTitle
        window.identifier = NSUserInterfaceItemIdentifier("git-diff-preview-\(key.hashValue)")
        window.tabbingMode = .disallowed
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 480, height: 320)

        let delegate = GitDiffWindowDelegate { [weak self] closedWindow in
            if self?.windowsByManager[key] === closedWindow {
                self?.windowsByManager[key] = nil
            }
            self?.delegates[closedWindow] = nil
        }
        window.delegate = delegate
        delegates[window] = delegate
        windowsByManager[key] = window

        window.contentView = NSHostingView(rootView: content)
        window.center()
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
    }
}

/// Retained by the keeper so the weak `window.delegate` stays set until the
/// window closes.
@MainActor
private final class GitDiffWindowDelegate: NSObject, NSWindowDelegate {
    private let onClose: (NSWindow) -> Void

    init(onClose: @escaping (NSWindow) -> Void) {
        self.onClose = onClose
    }

    func windowWillClose(_ notification: Notification) {
        if let window = notification.object as? NSWindow {
            onClose(window)
        }
    }
}
