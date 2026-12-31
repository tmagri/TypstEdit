import SwiftUI
import AppKit
import UniformTypeIdentifiers
import Vision
import ImageIO


extension Notification.Name {
    static let refreshProjectSidebar = Notification.Name("refreshProjectSidebar")
    static let openProjectAndFile = Notification.Name("openProjectAndFile")
    static let openStandaloneFile = Notification.Name("openStandaloneFile")
    static let openProjectFolder = Notification.Name("openProjectFolder")
    static let openNotebooks = Notification.Name("openNotebooks")
    /// Posted (object: the file's `URL`) whenever AI Chat's `write_file` or
    /// `edit_file` tool actually changes a file on disk — so any window with
    /// that file open can reload it (or warn if it would clobber unsaved
    /// edits) instead of silently going stale. See `LocalToolExecutor`.
    static let aiChatModifiedFile = Notification.Name("aiChatModifiedFile")
}

import CodeEditSourceEditor
import CodeEditLanguages
import CodeEditTextView
import Combine

enum FormattingRegex {
    static let typstLength = try! NSRegularExpression(pattern: "^-?(\\d+(\\.\\d+)?)(pt|mm|cm|in|%|em|fr)$")
    static let allList = try! NSRegularExpression(pattern: #"^([-*]|\+|\d+\.|/)\s+"#)
    static let whitespace = try! NSRegularExpression(pattern: #"^\s+"#)
    static let heading = try! NSRegularExpression(pattern: #"^(=+|#+)\s"#)
    static let markerOnly = try! NSRegularExpression(pattern: #"^(=+|#+)\s*$"#)
    static let title = try! NSRegularExpression(pattern: #"^#title\s*\[(.*?)\]\s*$"#)
    static let textColor = try! NSRegularExpression(pattern: "(#text\\s*\\(\\s*fill\\s*:\\s*)(?:[a-zA-Z0-9]+|rgb\\([^)]+\\))(\\s*\\)\\s*\\[)")
    static let unwrapUnderline = try! NSRegularExpression(pattern: #"^#underline\s*[\[\(]"#)
    static let unwrapHighlight = try! NSRegularExpression(pattern: #"^#highlight\s*[\[\(]"#)
    static let unwrapStrike = try! NSRegularExpression(pattern: #"^#strike\s*[\[\(]"#)
    static let unwrapSub = try! NSRegularExpression(pattern: #"^#sub\s*[\[\(]"#)
    static let unwrapSuper = try! NSRegularExpression(pattern: #"^#super\s*[\[\(]"#)
    static let unwrapTextColor = try! NSRegularExpression(pattern: #"^#text\s*\(\s*fill\s*:\s*(?:[a-zA-Z0-9]+|rgb\([^)]+\))\s*\)\s*[\[(]"#)
    static let linkURL = try! NSRegularExpression(pattern: "(?<=\"|')[^\"']+(?=\"|')")
    static let linkText = try! NSRegularExpression(pattern: "(?<=\\[)[^\\]]+(?=\\])")
    static let autoformatHeading = try! NSRegularExpression(pattern: "^(#{1,6})( )")
    static let autoformatImage = try! NSRegularExpression(pattern: "!\\[([^\\]]*)\\]\\(\\s*([^)\\s]+)(?:\\s+\"[^\"]*\")?\\s*\\)")
    static let autoformatLink = try! NSRegularExpression(pattern: "(?<!!)\\[([^\\]]+)\\]\\(\\s*([^)\\s]+)(?:\\s+\"[^\"]*\")?\\s*\\)")
    static let autoformatBold = try! NSRegularExpression(pattern: "\\*\\*(.+?)\\*\\*")
    static let brackets = try! NSRegularExpression(pattern: "\\[|\\]")
}

enum TabularImportResult: Equatable {
    case success(rows: Int, cols: Int)
    case emptyClipboard
    case notATable
}

@MainActor
class EditorController: NSObject, ObservableObject {
    enum SupportedFileType {
        case typst
        case text
        case markdown
        case image
        case pdf
        case binary
        case other
        
        var isTextual: Bool {
            switch self {
            case .typst, .text, .markdown: return true
            default: return false
            }
        }
    }

    enum ViewMode {
        case both
        case editorOnly
        case previewOnly
    }
    
    enum ColorBlindnessMode: String, CaseIterable {
        case none = "None"
        case protanopia = "Protanopia"
        case deuteranopia = "Deuteranopia"
        case tritanopia = "Tritanopia"
    }
    
    // --- Equation Editor State ---
    @Published var showEquationEditor: Bool = false
    @Published var showTableEditor: Bool = false
    @Published var currentEquationContent: String = ""
    var currentEquationRange: NSRange?
    
    // --- Table Editor State ---
    var currentTableRange: NSRange?
    @Published var currentTableCells: [String] = []
    @Published var tableEditInitialRows: Int = 0
    @Published var tableEditInitialCols: Int = 0
    @Published var tableColumnsString: String = ""
    @Published var tableInset: String = ""
    @Published var tableAlign: String = ""
    @Published var useTableHeader: Bool = false
    @Published var tableHeaderCells: [String] = []
    
    // --- Link ---
    @Published var isLinkActive: Bool = false
    @Published var showLinkEditor: Bool = false
    @Published var currentLinkRange: NSRange?
    @Published var currentLinkURL: String = ""
    @Published var currentLinkText: String = ""
    
    // --- Quote Editor State ---
    @Published var showQuoteEditor: Bool = false
    @Published var currentQuoteRange: NSRange?
    @Published var currentQuoteContent: String = ""
    @Published var currentQuoteAttribution: String = ""
    @Published var isQuoteBlock: Bool = true
    
    // --- Bibliography Editor State ---
    @Published var showBibliographyEditor: Bool = false
    @Published var currentBibliographyRange: NSRange?
    @Published var bibSources: String = ""
    @Published var bibTitle: String = ""
    @Published var bibFull: Bool = false
    @Published var bibStyle: String = "apa"
    
    // --- Outline Editor State ---
    @Published var showOutlineEditor: Bool = false
    @Published var currentOutlineRange: NSRange?
    @Published var outlineTitle: String = ""
    @Published var outlineTarget: String = "Heading"
    @Published var outlineDepthString: String = ""
    @Published var outlineIndent: Bool = false
    
    // --- Figure Editor State ---
    @Published var showFigureEditor: Bool = false
    @Published var isFigureActive: Bool = false
    @Published var currentFigureRange: NSRange?
    @Published var currentFigureContent: String = ""
    @Published var currentFigureCaption: String = ""
    @Published var currentFigureLabel: String = ""
    @Published var currentFigureKind: String = ""
    @Published var currentFigureSupplement: String = ""
    
    // --- Block Editor State ---
    @Published var isBlockActive: Bool = false
    @Published var showBlockEditor: Bool = false
    @Published var currentBlockRange: NSRange?
    @Published var blockFill: String = ""
    @Published var blockInset: String = ""
    @Published var blockRadius: String = ""
    @Published var blockWidth: String = ""
    @Published var blockStroke: String = ""
    @Published var blockContent: String = ""

    // --- Grid Editor State ---
    @Published var isGridActive: Bool = false
    @Published var showGridEditor: Bool = false
    @Published var currentGridRange: NSRange?
    @Published var gridColumns: String = ""
    @Published var gridGutter: String = ""
    @Published var gridCells: [String] = []

    // --- External Data Editor State ---
    @Published var showExternalDataEditor: Bool = false
    
    // --- AI Prompt Editor State ---
    @Published var showAIPromptEditor: Bool = false
    @Published var showProjectSettings: Bool = false
    @Published var aiPromptText: String = ""
    @Published var isAIGenerating: Bool = false
    @Published var useMCPForPrompt: Bool = true

    // --- AI Skills & MCP Tool Selection (AI Prompt) ---
    /// Skill ids (see `AISkill.id`, "scope:folderName") enabled for the next
    /// AI Prompt generation. Populated from the project's default
    /// `enabledSkillIDs` when the prompt editor opens, user-adjustable per request.
    @Published var selectedSkillIDs: Set<String> = []
    /// MCP server ids (see `ScopedMCPServer.id`) enabled for the next AI
    /// Prompt generation — the model may call any tool these servers expose.
    @Published var selectedMCPServerIDs: Set<String> = []
    /// Human-readable trace of tool calls made during the current/last
    /// generation, shown in the AI Prompt panel's "Tool Activity" log.
    @Published var aiToolActivityLog: [String] = []
    
    // --- AI Refine / Grammar State ---
    @Published var showAIRefinePreview: Bool = false
    @Published var isAIRefining: Bool = false
    @Published var aiRefineOriginalText: String = ""
    @Published var aiRefineResultText: String = ""
    @Published var aiRefineError: String? = nil
    var aiRefineRange: NSRange? = nil
    
    // MARK: - New Features (Symbol Picker & Word Count)
    @Published var showSymbolPicker: Bool = false
    @Published var wordCount: Int = 0
    
    // --- Print / Share Support ---
    @Published var cleanPDFURL: URL? = nil
    
    // MARK: - Symbol Insertion
    // MARK: - Helper Properties
    
    var selectedRange: NSRange {
        get {
            // Prefer the LIVE text view's selection. `editorState.cursorPositions` is a
            // published mirror that can transiently lag the view (or briefly hold a
            // range-only entry while a line awaits layout in large documents); every
            // caller of this getter writes into the view, so the view's own caret is
            // the only authoritative source.
            if let tvRange = textViewController?.textView.selectedRange(), tvRange.location != NSNotFound {
                return tvRange
            }
            if let pos = editorState.cursorPositions?.first {
                // Clamp to the current string length. NSRange uses UTF-16 code units, so measure
                // with NSString.length. This prevents out-of-range ranges (and the resulting
                // "index out of range" / display desync) after inserts/deletes.
                let len = (sourceCode as NSString).length
                let loc = max(0, min(pos.range.location, len))
                let maxLen = max(0, len - loc)
                let length = max(0, min(pos.range.length, maxLen))
                return NSRange(location: loc, length: length)
            }
            // Fallback: end of document (UTF-16 units, not grapheme `count`).
            return NSRange(location: (sourceCode as NSString).length, length: 0)
        }
        set {
            editorState.cursorPositions = [.init(range: newValue)]
        }
    }
    
    func insertText(_ text: String, replacementRange: NSRange? = nil, newCursorRange: NSRange? = nil) {
        // Repair any view/model divergence BEFORE deriving the replacement range. The
        // range below is used both as a model offset (`Range(range, in: sourceCode)`)
        // and as a view offset (`textView.replaceCharacters`), which is only sound when
        // the two match. With divergence, the old flow either took the full-setText
        // path here or let a surgical write land at a stale offset — the latter being
        // the "edit lands on the wrong line / caret jumps" bug. reconcileTextViewIfNeeded
        // rebuilds via setText (re-running setUpHighlighter), so highlighter integrity
        // is preserved, and is a no-op when already in sync.
        reconcileTextViewIfNeeded()

        let range = replacementRange ?? selectedRange

        // Validate the range against the model. `Range(_:in:)` is a cheap bounds +
        // grapheme-boundary check; it is the mutation below that used to be the
        // expensive part (see the note on `replaceSubrange`).
        guard Range(range, in: sourceCode) != nil else {
             print("[EditorController] insertText FAILED: Invalid range \(range) for len \(TextEquality.length(sourceCode))")
             showStatus("Insert failed: invalid range")
             return
        }

        // Capture whether the live text view matches the model BEFORE editing the model.
        // `range` was derived from `sourceCode` (via `selectedRange`), so it is only a valid
        // location in the text view's NSTextStorage when the two are in sync. If they have
        // diverged (e.g. a completion was applied directly to the text view, or a prior
        // surgical update landed at a stale offset), a surgical `replaceCharacters` would
        // write at the wrong offset and corrupt the tree-sitter Highlighter's parse tree /
        // StyledRangeContainer for that region — leaving the section unstyled/blank with no
        // completion until the document is reopened (the "paste loses completion / goes blank"
        // bug). reconcileTextViewIfNeeded() above handles any divergence via a full setText
        // rebuild, so by the time we get here the view matches the model and a surgical
        // replaceCharacters is safe.
        
        // Mutate the model in UTF-16 space, then hand back a native string.
        //
        // This is the programmatic edit path (toolbar, snippets, paste,
        // autoformat); ordinary typing goes through the text view directly.
        //
        // (1) `replaceSubrange(Range(_:in: sourceCode), …)` walked every
        // grapheme cluster from the start of the document to resolve the range:
        // ~26 ms on a 1.6 MB non-ASCII document. Editing through
        // `NSMutableString` addresses text in the same UTF-16 units as the text
        // view's `NSRange`. It is still O(n) — the document is copied twice, once
        // into the `NSMutableString` and once on bridging back (~4-5 ms at
        // 1.6 MB) — so it scales with document size, just ~6x more cheaply.
        //
        // (2) `NSTextStorage.string` hands back a *foreign* UTF-16-backed
        // string, and every later `String.count` / `index(offsetBy:)` on it
        // walks grapheme clusters: ~99 ms per call at this size. The bridged
        // result is a contiguous native string, where the same calls take
        // ~1.4 ms — so this also repays the cost of the edits that follow.
        let mutable = NSMutableString(string: sourceCode)
        mutable.replaceCharacters(in: range, with: text)
        // `isApplyingProgrammaticChange` must cover the assignment so listeners
        // observe a programmatic edit (and refresh the preview), not a keystroke.
        isApplyingProgrammaticChange = true
        defer { isApplyingProgrammaticChange = false }
        sourceCode = mutable as String

        // --- Sync with actual editor if available ---
        // This is necessary because SourceEditor's binding is one-way (upwards) in some versions
         if let tvc = textViewController {
              // Always use surgical replaceCharacters so an undo mutation is registered.
              // reconcileTextViewIfNeeded() above already handled any view/model divergence
              // via setText (which rebuilds the highlighter). For an empty view the
              // highlighter has nothing to rebuild, and replaceCharacters triggers a
              // re-highlight via the storage delegate. Using setText here would clear
              // the undo stack and make this edit impossible to undo.
              tvc.textView.replaceCharacters(in: range, with: text)

             // Force layout update and redraw to ensure changes are visible immediately
             tvc.textView.updateFrameIfNeeded()
             tvc.textView.layoutManager.layoutLines()
             tvc.textView.needsDisplay = true
         } else {
             print("[EditorController] WARNING: No TextViewController available for sync")
         }
        
        if let explicitCursor = newCursorRange {
            editorState.cursorPositions = [.init(range: explicitCursor)]
            textViewController?.setCursorPositions([.init(range: explicitCursor)], scrollToVisible: true)
        } else {
            // Default behavior: move to end. Offset math in UTF-16 units — the
            // range is UTF-16, so the caret lands after the inserted text
            // without walking grapheme clusters.
            let loc = min(range.location + TextEquality.length(text), TextEquality.length(sourceCode))
            let newRange = NSRange(location: loc, length: 0)
            editorState.cursorPositions = [.init(range: newRange)]
            textViewController?.setCursorPositions([.init(range: newRange)], scrollToVisible: true)
        }
    }

    /// True when this window's editor text view is the one the user is
    /// typing into. Used to put the caret back after a rebuild that has to
    /// replace the text view (a re-render, a file reload, an AI edit), so a
    /// background refresh can never move the cursor into some other control.
    var isEditorFirstResponder: Bool {
        guard let textView = textViewController?.textView else { return false }
        return textView.window?.firstResponder === textView
    }

    /// Gives keyboard focus back to the editor after its view had to be
    /// rebuilt, but only when the user was already typing in it. Rebuilding
    /// (SwiftUI's `.id()` change on a document reload, the AI writing the
    /// file back) drops first responder; without this the focus lands on
    /// whatever control SwiftUI picks next — most visibly the AI Chat input
    /// box, which then steals the caret from under the user. Never called
    /// for a window in the background: that window must stay untouched.
    /// `restoreEditorFocusIfNeeded(wasFocused:)` is the only entry point.
    private func restoreEditorFocus() {
        guard let window = textViewController?.textView?.window,
              window.isKeyWindow, NSApp.isActive else { return }
        guard window.firstResponder !== textViewController?.textView else { return }
        textViewController?.textView.window?.makeFirstResponder(textViewController?.textView)
    }

    /// Called after a document rebuild replaced the hosted editor view.
    /// Hands focus back only when this window is the key window of an active
    /// app, so a background re-render can never pull the caret into this
    /// window (or into any control inside it) while the user is elsewhere.
    func restoreEditorFocusAfterRebuild() {
        restoreEditorFocus()
    }

    /// Safety net: if the underlying text view's displayed string has diverged from `sourceCode`
    /// (the model the preview/saving rely on), force the view back in sync. This is what makes the
    /// "editor goes blank / loses text while the PDF preview shows the change" class of bugs
    /// impossible — any operation that fails to update the view cleanly is recovered here.
    func reconcileTextViewIfNeeded() {
        guard let tvc = textViewController, let textView = tvc.textView else { return }
        let current = textView.string
        // Length first: a divergent view almost always differs in length, so the
        // common "already in sync" case costs one `utf16.count` rather than a
        // full multi-megabyte comparison on every edit.
        guard !TextEquality.equal(current, sourceCode) else { return }

        print("[EditorController] reconcileTextViewIfNeeded: view (len \(TextEquality.length(current))) != sourceCode (len \(TextEquality.length(sourceCode))); forcing full resync")

        let previousRange = textView.selectionManager.textSelections.first?.range
            ?? NSRange(location: (sourceCode as NSString).length, length: 0)
        let clamped = max(0, min(previousRange.location, (sourceCode as NSString).length))

        // Anchor the viewport across the rebuild. A full setText relayouts from scratch;
        // without this, the scroll origin can end up wherever the fresh layout leaves it
        // (often the top of the document) — the "editing resets the view to the top" bug.
        // If the caret was on-screen before the resync, restore the exact viewport; only
        // fall back to scrolling the caret into view when it was off-screen.
        let previousOrigin = tvc.scrollView?.contentView.bounds.origin
        let caretWasVisible: Bool = {
            guard let rect = textView.layoutManager.rectForOffset(clamped) else { return false }
            return textView.visibleRect.contains(rect)
        }()

        // Always use the view controller's setText so the highlighter is torn down and
        // rebuilt against the new text storage. The previous replaceCharacters(0..<len)
        // approach left the tree-sitter parse tree / StyledRangeContainer in a stale state
        // for non-empty documents — the root cause of sections going blank / losing
        // completion after paste. setText calls setUpHighlighter(), guaranteeing every
        // range is re-queried.
        let hadFocus = isEditorFirstResponder
        tvc.setText(sourceCode)

        textView.selectionManager.setSelectedRange(NSRange(location: clamped, length: 0))
        textView.updateFrameIfNeeded()
        textView.layoutManager.layoutLines()
        textView.needsDisplay = true
        if caretWasVisible, let previousOrigin, let scrollView = tvc.scrollView {
            scrollView.scroll(scrollView.contentView, to: previousOrigin)
            scrollView.reflectScrolledClipView(scrollView.contentView)
        } else {
            textView.scrollSelectionToVisible()
        }
        // A full resync replaces the text storage under a live editor; put
        // the caret back where the user was typing instead of letting focus
        // fall to the AI Chat input or any other control.
        if hadFocus { restoreEditorFocus() }
    }


    private var scrollMonitor: Any?
    private var findPanelClickMonitor: Any?
    private var findPanelCloseTask: Task<Void, Never>?
    private var pasteMonitor: Any?

    override init() {
        super.init()
        self.sourceEditorBridge = SourceEditorBridge(controller: self)
        setupDefaultConfiguration()
        
        // Listen for Ctrl+Scroll or Cmd+Scroll to zoom
        scrollMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            guard let self = self else { return event }
            
            // Check if Control or Command is held down
            if event.modifierFlags.contains(.control) || event.modifierFlags.contains(.command) {
                // Trackpads provide precise scrolling deltas, mice provide standard deltas
                let delta = event.hasPreciseScrollingDeltas ? (event.scrollingDeltaY * 0.01) : (event.deltaY * 0.1)
                
                // Adjust the zoom smoothly
                self.adjustZoom(by: delta)
                
                return nil // Consume the event so the page doesn't scroll
            }
            return event
        }
        // Listen for Cmd+V to paste with conversion, Cmd+Shift+V / Cmd+Option+Shift+V
        // for plain text, and Cmd+Option+V to force-convert Markdown to Typst
        pasteMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self = self else { return event }

            if event.charactersIgnoringModifiers?.lowercased() == "v" {
                let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
                let isCmdV = flags == .command
                let isCmdShiftV = flags == [.command, .shift]
                let isCmdOptShiftV = flags == [.command, .option, .shift]
                let isCmdOptV = flags == [.command, .option]

                if isCmdV || isCmdShiftV || isCmdOptShiftV || isCmdOptV {
                    // Code editor focused → paste with the app's conversion logic.
                    if let textView = self.textViewController?.textView,
                       NSApp.keyWindow?.firstResponder == textView {

                        if isCmdShiftV || isCmdOptShiftV {
                            self.pasteAsPlainText()
                        } else if isCmdOptV {
                            self.pasteForceConvertToTypst()
                        } else {
                            self.pasteSelection()
                        }
                        return nil // Consume the event so macOS doesn't double-paste
                    }

                    // Any OTHER focused text view — form field editors (Insert Link,
                    // rename alerts, find panel, …). Consume the event and perform
                    // exactly ONE native paste. Without this, the Edit ▸ Paste menu
                    // accelerator (forwarded here) AND the field editor's own Cmd+V
                    // key handling each pasted, duplicating the text in every form.
                    if NSApp.keyWindow?.firstResponder is NSTextView {
                        NSApp.sendAction(#selector(NSText.paste(_:)), to: nil, from: nil)
                        return nil
                    }
                }
            }
            return event
        }

        // Funnel the text view's own responder-chain `paste:` (fires via
        // `interpretKeyEvents`/`sendAction` whenever the Cmd+V monitor above does not
        // consume — e.g. the file-switch race where `textViewController` briefly points
        // at a stale controller) through the same single-insertion logic the monitor
        // and menu paths use. Without this, that path runs the library default, which
        // inserts the full clipboard once per cursor/selection (the "4-line text,
        // 4 copies pasted" bug with a multi-line column selection).
        TextView.appPasteHandler = { [weak self] textView in
            MainActor.assumeIsolated {
                guard let self = self else { return false }
                // Always funnel through the single deduped paste implementation, targeting the
                // view that actually received the `paste:` action (the first responder). That is
                // the view the user is looking at, even during a file-switch race where
                // `self.textViewController` briefly points at a stale controller. The previous
                // `===` check routed the stale case to an unguarded plain insert that could
                // double-paste alongside the monitor/menu routes. `performPaste`'s shared
                // changeCount dedup guarantees at most one insertion no matter how many routes fire.
                return self.performPaste(into: textView, mode: .smart)
            }
        }
    }

    deinit {
        // The registry is main-actor isolated; hop there for the final
        // cleanup so a closed window can never leave a stale dirty entry.
        let id = ObjectIdentifier(self)
        Task { @MainActor in
            OpenDocumentRegistry.shared.removeEditor(id)
        }
    }

    func setupDefaultConfiguration() {
        let baseFontSize: CGFloat = 13.0
        let scaledFontSize = baseFontSize * zoomLevel
        
        let newFont = NSFont(name: "Menlo", size: scaledFontSize) ?? .monospacedSystemFont(ofSize: scaledFontSize, weight: .regular)

        // Typst and Markdown read well at two-space indentation, but Python is
        // indentation-sensitive and the ecosystem convention is four spaces.
        // Tab width follows the language so pasted or reindented code lines up.
        let isCodeFile = currentFileType == .text && !isTypstFile && !isMarkdownFile
        let indentWidth = isCodeFile ? 4 : 2
        
        self.editorConfiguration = SourceEditorConfiguration(
            appearance: .init(
                theme: customTheme,
                font: newFont,
                wrapLines: wrapLines,
                tabWidth: indentWidth
            ),
            behavior: .init(
                indentOption: .spaces(count: indentWidth)
            )
        )
        
        // Force the underlying native text view to accept the new font immediately
        if let tvc = textViewController {
            tvc.textView.font = newFont
            tvc.textView.layoutManager.setNeedsLayout()
            tvc.textView.needsDisplay = true
        }
        
        updateTextViewWrapping(force: true)
    }

    func updateTextViewWrapping(force: Bool = false) {
        guard let tvc = textViewController,
              let textView = tvc.textView,
              let scrollView = tvc.scrollView else { return }

        // Called on every keystroke/selection change. Once wrapping is configured
        // for this text view there is nothing to re-apply, so skip the work. We only
        // short-circuit in wrap-ON mode (the default): wrap-OFF forces a layout pass
        // to size the canvas for horizontal scrolling, so that path is left intact.
        let textViewID = ObjectIdentifier(textView)
        if !force, wrapLines, lastAppliedWrapLines == wrapLines, lastWrappedTextViewID == textViewID {
            return
        }
        lastAppliedWrapLines = wrapLines
        lastWrappedTextViewID = textViewID
        
        textView.translatesAutoresizingMaskIntoConstraints = true
        textView.wrapLines = wrapLines
        
        if wrapLines {
            textView.autoresizingMask = [.width, .height]
            scrollView.hasHorizontalScroller = false
        } else {
            textView.autoresizingMask = [.height]
            
            scrollView.hasHorizontalScroller = true
            scrollView.horizontalScroller?.isHidden = false
            scrollView.autohidesScrollers = false
            scrollView.hasVerticalScroller = true
            
            // Force the layout manager to recalculate visible lines with infinite width
            textView.layoutManager.setNeedsLayout()
            textView.layoutManager.layoutLines()
            
            textView.needsLayout = true
            textView.updateFrameIfNeeded()
            
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                textView.translatesAutoresizingMaskIntoConstraints = true
                textView.layoutManager.layoutLines()
                textView.updateFrameIfNeeded()
                scrollView.hasHorizontalScroller = true
                scrollView.horizontalScroller?.isHidden = false
                scrollView.reflectScrolledClipView(scrollView.contentView)
            }
        }
    }
    func insertSymbol(code: String, unicode: String) {
        // Detect if we are in math mode ($ ... $)
        let index = selectedRange.location
        
        // Simple heuristic: count unescaped $ before cursor. Odd = math mode.
        let isMathMode = FormatDetector.isMathMode(in: sourceCode, at: index)
        
        let contentToInsert = isMathMode ? code : unicode
        insertText(contentToInsert)
        showStatus("Inserted Symbol")
    }
    
    
    // MARK: - Typst Insertion Logic
    lazy var aiCompletionProvider = AICompletionProvider(controller: self)
    
    @Published var currentFileURL: URL? {
        didSet {
            updateFileType()
            if currentFileURL != oldValue {
                clearBinaryDocument()
            }
            guard currentFileURL != oldValue else { return }
            projectContext.chat.updateContext(projectRoot: projectRootURL, currentFileURL: currentFileURL)
            OpenDocumentRegistry.shared.updateEditor(
                ObjectIdentifier(self),
                fileURL: currentFileURL,
                hasUnsavedChanges: hasUnsavedChanges
            )
        }
    }
    @Published var projectRootURL: URL? {
        didSet {
            guard projectRootURL != oldValue else { return }
            projectContext.setProjectRoot(projectRootURL)
            projectSettings = projectRootURL.map { ProjectSettingsManager(projectRoot: $0) }
            projectContext.chat.updateContext(projectRoot: projectRootURL, currentFileURL: currentFileURL)
        }
    }
    /// This window's own index, chat sessions, MCP servers and skills. Never
    /// shared with another window, so two open projects cannot see each
    /// other's state.
    let projectContext = ProjectContext()
    /// Project-scoped settings (temp/vectorcache storage overrides, default
    /// enabled skills/MCP servers) for the active project. `nil` in
    /// standalone-file mode.
    @Published var projectSettings: ProjectSettingsManager?

    /// What the left-hand panel (where the file browser normally lives)
    /// currently shows. AI Chat shares that real estate with the file list
    /// instead of taking its own column, keeping the editor and preview
    /// full-width. Switched via the in-panel segmented control, the status
    /// bar icon, or Editor → Open AI Chat. Visibility is controlled from
    /// View → Sidebar Features (see `SidebarVisibility`).
    enum SidebarContent: Hashable {
        case files
        case aiChat
        case calculator
    }
    @Published var sidebarContent: SidebarContent = .files

    /// The Calculator panel's session (history, modes, saved file). Kept on
    /// the controller — not in the view — so switching to Files or AI Chat
    /// doesn't wipe the history, like a TI-89's home screen.
    let calculatorSession = CalculatorSession()

    /// Reveals AI Chat only when its existing opt-in is enabled.
    func toggleAIChatPanel() {
        toggleSidebarPanel(.aiChat)
    }

    /// Reveals the Calculator only when it is visible in Settings.
    func toggleCalculatorPanel() {
        toggleSidebarPanel(.calculator)
    }

    private func toggleSidebarPanel(_ panel: SidebarContent) {
        let panels = GeneralSettingsManager.shared
            .sidebarVisibility(chatEnabled: AISettingsManager.shared.chatEnabled).panels
        guard panels.contains(panel) else { return }
        if isSidebarVisible && sidebarContent == panel {
            if let fallback = panels.first(where: { $0 != panel }) {
                sidebarContent = fallback
            } else {
                isSidebarVisible = false
            }
        } else {
            isSidebarVisible = true
            sidebarContent = panel
        }
    }

    // MARK: - Editor ↔ Calculator

    /// Loads the equation at `range` (or under the caret when nil) into the
    /// Calculator's entry line and reveals the panel. The Typst math is
    /// translated to TI/Giac syntax first; a construct the translator cannot
    /// handle is reported in the status bar instead of loading a wrong
    /// expression.
    func sendEquationToCalculator(at range: NSRange? = nil) {
        guard GeneralSettingsManager.shared.showCalculator else {
            showStatus("Calculator is hidden. Show it in View → Sidebar Features.", duration: 4)
            return
        }
        let caret = range?.location ?? selectedRange.location
        guard let equationRange = range ?? EquationDetector.findEquationRange(in: sourceCode, at: caret) else {
            showStatus("No equation at the cursor — put the caret inside $ … $", duration: 3)
            return
        }
        guard equationRange.location + equationRange.length <= (sourceCode as NSString).length,
              let swiftRange = Range(equationRange, in: sourceCode) else {
            showStatus("Could not read the equation", duration: 3)
            return
        }

        let raw = String(sourceCode[swiftRange])
        do {
            let converted = try TypstMathToTI.convert(raw: raw)
            calculatorSession.entryLine = converted
            if !(isSidebarVisible && sidebarContent == .calculator) {
                isSidebarVisible = true
                sidebarContent = .calculator
            }
            showStatus("Sent to Calculator: \(converted)", duration: 3)
        } catch {
            showStatus("Cannot send to Calculator — \(error.localizedDescription)", duration: 5)
        }
    }

    /// True when the equation under the caret can be sent to the Calculator.
    /// Used by the context menu and toolbar to enable/disable the action.
    var canSendEquationToCalculator: Bool {
        guard GeneralSettingsManager.shared.showCalculator, isTypstFile else { return false }
        return EquationDetector.findEquationRange(in: sourceCode, at: selectedRange.location) != nil
    }
    @Published var shouldCopyImages: Bool = true
    
    // --- Image Editor State ---
    @Published var showImageEditor: Bool = false
    @Published var showLayoutEditor: Bool = false
    @Published var pendingImagePath: String = ""
    @Published var imageWidth: String = "auto"
    @Published var imageHeight: String = "auto"
    @Published var imageAlt: String = ""
    @Published var imageFit: String = "contain"
    @Published var imageValidationError: String? = nil
    @Published var imageValidationWarning: String? = nil
    @Published var selectedImageURL: URL? = nil
    @Published var isBoldActive: Bool = false
    @Published var isItalicActive: Bool = false
    @Published var isUnderlineActive: Bool = false
    @Published var isHighlightActive: Bool = false
    @Published var isTextColorActive: Bool = false
    @Published var isStrikeActive: Bool = false
    @Published var isSubscriptActive: Bool = false
    @Published var isSuperscriptActive: Bool = false
    @Published var isQuoteActive: Bool = false
    @Published var isCodeBlockActive: Bool = false
    @Published var isTitleActive: Bool = false
    @Published var currentHeadingLevel: Int = 0
    @Published var isEquationActive: Bool = false
    @Published var isTableActive: Bool = false
    @Published var isImageActive: Bool = false
    @Published var isBibliographyActive: Bool = false
    @Published var isOutlineActive: Bool = false
    @Published var isCodeActive: Bool = false
    @Published var isScopedBlockActive: Bool = false
    @Published var showDeleteEquationAlert: Bool = false
    @Published var showDeleteCodeAlert: Bool = false
    @Published var showGoToLineAlert: Bool = false
    @Published var showExportErrorAlert: Bool = false
    @Published var showHelp: Bool = false
    @Published var showFileNotFoundAlert: Bool = false
    /// Confirmation before reloading over unsaved edits — only ever shown
    /// from a user-initiated reload (the toolbar button or the "changed on
    /// disk" badge), never popped up automatically just because a change was
    /// detected. See `externalDiskChangeAvailable` below.
    @Published var showExternalChangeAlert: Bool = false
    @Published var lastExportError: String = ""
    @Published var missingFileName: String = ""
    @Published var externalChangeFileName: String = ""

    /// The open file's on-disk modification date as of the last time *we*
    /// loaded, saved, or reloaded it — the baseline `checkForExternalDiskChange`
    /// compares against to notice something else (AI Chat, another app, a
    /// sync tool) touched it. `nil` with no file open or no baseline yet.
    @Published private(set) var knownDiskModificationDate: Date?

    /// True once the open file's content on disk is known to differ from
    /// what's loaded, *and* there are unsaved edits so a reload can't just
    /// happen silently. Drives the toolbar reload button's highlighted state
    /// and the "changed on disk" badge — never blocks anything by itself.
    @Published var externalDiskChangeAvailable: Bool = false

    /// Snapshots `url`'s current on-disk modification date as the new
    /// baseline and clears the pending-change flag. Call after successfully
    /// loading, saving, or reloading a file — including when `url` is `nil`
    /// (no file open).
    func noteDiskState(for url: URL?) {
        externalDiskChangeAvailable = false
        guard let url else {
            knownDiskModificationDate = nil
            isFileDeletedOnDisk = false
            return
        }
        knownDiskModificationDate = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
        isFileDeletedOnDisk = !FileManager.default.fileExists(atPath: url.path)
    }

    /// True while the open file no longer exists on disk (deleted or moved in
    /// Finder, the sidebar, or by Git). The buffer stays open; nothing writes
    /// the file back except an explicit Save.
    @Published var isFileDeletedOnDisk: Bool = false

    /// "Don't Save": accepts the buffer as-is so no later close, quit or file
    /// switch asks about the same edits again.
    func discardUnsavedChanges() {
        if let url = currentFileURL {
            AutoRecoveryManager.shared.clearRecovery(for: url)
        }
        if currentFileType == .binary {
            syncSavedBinaryContent(binaryData ?? Data())
        } else {
            savedContent = sourceCode
        }
        hasUnsavedChanges = false
    }

    /// Forgets the open document entirely (window closed, file deleted).
    /// Clears the URL first so selection observers see nothing to save.
    func closeDocument() {
        currentFileURL = nil
        savedContent = ""
        hasUnsavedChanges = false
        sourceCode = ""
        clearBinaryDocument()
        editorState = .init()
        // The highlight grammar is chosen per document; drop the latch so the
        // next file is judged on its own size rather than inheriting this one.
        largeDocumentHighlighting = false
        // The count describes the document that was just closed; leaving it
        // would show it against the next window state in the status bar.
        wordCount = 0
        noteDiskState(for: nil)
    }
    @Published var targetLineNumber: String = ""
    @Published var showFoundationEditor: Bool = false
    @Published var showPackageManager: Bool = false
    
    // --- Status Message ---
    @Published var statusMessage: String = ""
    @Published var showStatusMessage: Bool = false
    
    @Published var zoomLevel: CGFloat = 1.0 {
        didSet {
            if zoomLevel != oldValue {
                setupDefaultConfiguration()
            }
        }
    }

    // MARK: - PDF preview zoom (per window)
    /// Preview zoom for the window that owns this controller. `0` means
    /// "fit to window". Kept here, not in `ContentView` or `@AppStorage`,
    /// because each window has its own controller: zooming one window must
    /// never change the scale shown in another.
    @Published var pdfZoomFactor: Double = 0
    /// The scale currently on screen, including the value PDFKit's
    /// autoScales picks while fitting. Zoom-in/out start from this so the
    /// first step from "Fit" does not jump to 100%. Not `@Published`: it
    /// changes on every resize/layout pass and is only read on demand.
    var pdfEffectiveScale: CGFloat = 1.0

    func pdfZoomIn() {
        adjustPDFZoom(by: 1.2)
    }

    func pdfZoomOut() {
        adjustPDFZoom(by: 1.0 / 1.2)
    }

    func fitPDFToWindow() {
        pdfZoomFactor = 0
    }

    func adjustPDFZoom(by factor: Double) {
        let current = pdfZoomFactor > 0 ? pdfZoomFactor : max(0.01, Double(pdfEffectiveScale))
        pdfZoomFactor = max(0.1, min(5.0, current * factor))
    }

    @Published var isSidebarVisible: Bool = true
    /// Set when a Dock-click reopen should land on the welcome screen. The
    /// close-time `.resetToWelcome` notification is unreliable (SwiftUI tears
    /// down the view before the `onReceive` fires), so this flag is honored in
    /// `ContentView.onAppear`, where the view is guaranteed alive.
    @Published var pendingWelcomeReset: Bool = false
    @Published var wrapLines: Bool = true {
        didSet {
            setupDefaultConfiguration()
        }
    }
    // Tracks the last wrapping configuration applied to a given text view so
    // `updateTextViewWrapping` can skip redundant per-keystroke work.
    private var lastAppliedWrapLines: Bool?
    private var lastWrappedTextViewID: ObjectIdentifier?
    @Published var isBulletListActive: Bool = false
    @Published var isNumberListActive: Bool = false
    @Published var isDescriptionListActive: Bool = false
    @Published var isFootnoteActive: Bool = false
    @Published var isPageBreakActive: Bool = false
    @Published var isHorizontalLineActive: Bool = false
    
    // --- Footnote Editor State ---
    @Published var showFootnoteEditor: Bool = false
    @Published var footnoteBody: String = ""
    @Published var footnoteNumbering: String = "1"
    @Published var currentFootnoteRange: NSRange?
    
    // --- Tag Editor State ---
    @Published var isTagActive: Bool = false
    @Published var showTagEditor: Bool = false
    @Published var tagLabel: String = ""
    @Published var currentTagRange: NSRange?
    
    @Published var hasUnsavedChanges: Bool = false {
        didSet {
            guard hasUnsavedChanges != oldValue else { return }
            // Keep the app-wide registry of dirty documents in sync so the
            // Source Control panel protects this file in every window.
            OpenDocumentRegistry.shared.updateEditor(
                ObjectIdentifier(self),
                fileURL: currentFileURL,
                hasUnsavedChanges: hasUnsavedChanges
            )
        }
    }
    private var savedContent: String = ""
    /// Binary documents stream one 64 KB window at a time so arbitrarily large
    /// files open instantaneously without exhausting RAM.
    @Published var binaryData: Data? {
        didSet {
            binaryRows = BinaryHex.rows(binaryData ?? Data(), baseOffset: binaryWindowOffset)
            recomputeBinaryDirtyState()
        }
    }
    @Published private(set) var binaryRows: [BinaryHex.Row] = []
    @Published private(set) var binaryFileSize: UInt64 = 0
    @Published private(set) var binaryWindowOffset: UInt64 = 0
    @Published var binaryHexText: String = "" {
        didSet {
            recomputeBinaryDirtyState()
        }
    }
    @Published var binaryParseError: String?
    private var savedBinaryWindowData: Data?
    private var formattedBinaryHexBaseline: String = ""

    var binaryPageSize: Int { BinaryFileStream.pageSize }

    var binaryTotalPages: Int {
        guard binaryFileSize > 0 else { return 1 }
        return Int((binaryFileSize + UInt64(binaryPageSize) - 1) / UInt64(binaryPageSize))
    }

    var binaryCurrentPage: Int {
        Int(binaryWindowOffset / UInt64(binaryPageSize)) + 1
    }

    private func recomputeBinaryDirtyState() {
        guard currentFileType == .binary else { return }
        let bytesChanged = binaryData != savedBinaryWindowData
        let textDraftChanged = binaryHexText != formattedBinaryHexBaseline
        hasUnsavedChanges = bytesChanged || textDraftChanged
    }

    func clearBinaryDocument() {
        savedBinaryWindowData = nil
        formattedBinaryHexBaseline = ""
        binaryParseError = nil
        binaryFileSize = 0
        binaryWindowOffset = 0
        binaryData = nil
        binaryRows = []
        binaryHexText = ""
    }

    func loadBinaryDocument(url: URL, data: Data, totalFileSize: UInt64? = nil, windowOffset: UInt64 = 0) {
        if currentFileURL != url {
            currentFileURL = url
        }
        currentFileType = .binary
        sourceCode = ""
        savedContent = ""
        binaryFileSize = totalFileSize ?? UInt64(data.count)
        binaryWindowOffset = windowOffset
        savedBinaryWindowData = data
        binaryParseError = nil
        let formatted = BinaryHex.format(data)
        formattedBinaryHexBaseline = formatted
        binaryData = data
        binaryHexText = formatted
        hasUnsavedChanges = false
        noteDiskState(for: url)
        showStatus("Binary file loaded", duration: 2)
    }

    func loadBinaryWindow(at requestedOffset: UInt64) {
        guard currentFileType == .binary, let url = currentFileURL else { return }
        let clampedOffset: UInt64
        if binaryFileSize == 0 {
            clampedOffset = 0
        } else {
            let maxStart = binaryFileSize > UInt64(binaryPageSize)
                ? binaryFileSize - UInt64(binaryPageSize)
                : 0
            clampedOffset = min(requestedOffset, maxStart)
        }
        do {
            let size = try BinaryFileStream.fileSize(at: url)
            let chunk = try BinaryFileStream.readChunk(from: url, offset: clampedOffset, length: binaryPageSize)
            binaryFileSize = size
            binaryWindowOffset = clampedOffset
            savedBinaryWindowData = chunk
            binaryParseError = nil
            let formatted = BinaryHex.format(chunk)
            formattedBinaryHexBaseline = formatted
            binaryData = chunk
            binaryHexText = formatted
            hasUnsavedChanges = false
        } catch {
            binaryParseError = "Failed to read offset 0x\(String(clampedOffset, radix: 16).uppercased()): \(error.localizedDescription)"
        }
    }

    func applyBinaryHexText(_ text: String) throws {
        let data = try BinaryHex.parse(text)
        let formatted = BinaryHex.format(data)
        binaryParseError = nil
        formattedBinaryHexBaseline = formatted
        binaryData = data
        binaryHexText = formatted
    }

    /// Ensures any unapplied hex draft in `binaryHexText` is parsed into
    /// `binaryData` before writing to disk on Cmd+S.
    func prepareBinaryDataForSave() throws -> Data {
        if binaryHexText != formattedBinaryHexBaseline {
            try applyBinaryHexText(binaryHexText)
        }
        return binaryData ?? Data()
    }

    /// Persists the current binary window back to `url` using constant-memory
    /// streaming (in-place when length is unchanged, streamed rewrite otherwise).
    func writeBinaryWindow(to url: URL) throws -> Data {
        let newData = try prepareBinaryDataForSave()
        let originalLength = savedBinaryWindowData?.count ?? 0
        try BinaryFileStream.writeChunk(
            to: url,
            offset: binaryWindowOffset,
            data: newData,
            originalLength: originalLength
        )
        if let updatedSize = try? BinaryFileStream.fileSize(at: url) {
            binaryFileSize = updatedSize
        } else {
            let delta = Int64(newData.count) - Int64(originalLength)
            binaryFileSize = UInt64(max(0, Int64(binaryFileSize) + delta))
        }
        syncSavedBinaryContent(newData)
        return newData
    }

    func syncSavedBinaryContent(_ data: Data) {
        savedBinaryWindowData = data
        let formatted = BinaryHex.format(data)
        formattedBinaryHexBaseline = formatted
        binaryHexText = formatted
        binaryParseError = nil
        hasUnsavedChanges = false
    }

    @Published var viewMode: ViewMode = .both
    @Published var isVerticalSplit: Bool = true
    @Published var colorBlindnessMode: ColorBlindnessMode = .none
    @Published var isPreviewDarkMode: Bool = true
    @Published var cursorSize: CGFloat = 2.0 // Default thickness
    
    // --- CodeEditSourceEditor State ---
    //
    // `sourceCode` and `editorState` are not `@Published`. They change on every keystroke, and
    // `objectWillChange` re-evaluates every view that observes this controller (ContentView, the
    // menu commands, the sidebars, AI chat). Changes that come from the text view already show in
    // it, so they are applied silently with `syncFromTextView`. Programmatic changes still send
    // `objectWillChange`, so that `SourceEditor` pushes them down to the text view.
    // Observe `sourceCodeDidChange` to react to every change, as `.onChange` did before.
    var sourceCode: String = "" {
        willSet {
            if !isSyncingFromTextView { objectWillChange.send() }
        }
        didSet {
            // `TextEquality.equal` compares lengths before contents. Typing always
            // changes the length, so this stays O(1) on a large document; a bare
            // `sourceCode != oldValue` compared both multi-megabyte strings.
            if !TextEquality.equal(sourceCode, oldValue) {
                if cleanPDFURL != nil { cleanPDFURL = nil }
                scheduleSourceCodeDidChange()
            }
        }
    }
    var editorState: SourceEditorState = .init() {
        willSet {
            if !isSyncingFromTextView { objectWillChange.send() }
        }
        didSet {
            // Check if selection changed to update UI state
            let oldRanges = oldValue.cursorPositions?.map { $0.range }
            let newRanges = editorState.cursorPositions?.map { $0.range }
            if oldRanges != newRanges {
                 // Debounced: this fires on every keystroke because the caret moves.
                 scheduleFormattingUpdate()
            }
        }
    }
    
    /// Sends the latest `sourceCode` on the next run loop turn after it changes. Several changes in
    /// one turn are sent once, like SwiftUI's `.onChange`.
    let sourceCodeDidChange = PassthroughSubject<String, Never>()
    private var isSyncingFromTextView = false
    private var sourceCodeDidChangePending = false

    private func scheduleSourceCodeDidChange() {
        guard !sourceCodeDidChangePending else { return }
        sourceCodeDidChangePending = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.sourceCodeDidChangePending = false
            self.sourceCodeDidChange.send(self.sourceCode)
        }
    }

    /// Applies a change that came from the text view, without invalidating SwiftUI views.
    func syncFromTextView(_ update: () -> Void) {
        let wasSyncing = isSyncingFromTextView
        isSyncingFromTextView = true
        defer { isSyncingFromTextView = wasSyncing }
        update()
    }

    /// Bindings for `SourceEditor`. Its writes come from the text view, so they are applied silently.
    ///
    /// SwiftUI can keep more than one `SourceEditor` alive for this controller at once (a view
    /// rebuilt while the old one is still being torn down, a duplicate main window). Each one
    /// writes its own text and caret through these bindings. Only the active editor may write:
    /// a stale editor would put its old text and caret back into the model, and the next SwiftUI
    /// update would push them into the editor the user types in — the caret jumps back and the
    /// new keystrokes land before text that was already typed.
    var sourceCodeBinding: Binding<String> {
        Binding(
            get: { [weak self] in self?.sourceCode ?? "" },
            set: { [weak self] newValue in
                guard let self else { return }
                // Length only: O(1) on both sides, and a stale editor's text differs in length
                // from the live one as soon as the user has typed.
                if let storage = self.textViewController?.textView?.textStorage,
                   storage.length != (newValue as NSString).length {
                    return
                }
                self.syncFromTextView { self.sourceCode = newValue }
            }
        )
    }

    var editorStateBinding: Binding<SourceEditorState> {
        Binding(
            get: { [weak self] in self?.editorState ?? .init() },
            set: { [weak self] newValue in
                guard let self else { return }
                var newValue = newValue
                // The coordinator copies its own controller's carets into the state. Keep the
                // carets of the active editor when the write comes from another one.
                if let tvc = self.textViewController,
                   let positions = newValue.cursorPositions,
                   positions != tvc.cursorPositions {
                    newValue.cursorPositions = self.editorState.cursorPositions
                }
                self.syncFromTextView { self.editorState = newValue }
            }
        )
    }

    /// Makes `controller` the editor that programmatic edits and the bindings follow, when it
    /// is the one the user is typing in. Several editors can be alive at once, and the one
    /// prepared last is not always the one SwiftUI keeps on screen.
    /// - Returns: `true` when `controller` is (now) the active editor.
    @discardableResult
    func adoptTextViewControllerIfFocused(_ controller: TextViewController) -> Bool {
        if textViewController === controller { return true }
        // A hidden window (a duplicate that was ordered out) can still have the text view as
        // its first responder, so the window must also be on screen.
        guard let textView = controller.textView,
              let window = textView.window,
              window.isVisible,
              window.firstResponder === textView else { return false }
        textViewController = controller
        return true
    }

    // Bridge to the actual editor for programmatic updates
    var sourceEditorBridge: SourceEditorBridge!
    weak var textViewController: TextViewController?
    
    /// True while the controller is driving the underlying text view programmatically
    /// (insertText / restoreContent / reconcileTextView). Used to suppress the bridge's
    /// text-change side effects (markdown autoformat, wrap re-application) that would
    /// otherwise re-enter `insertText` recursively and desync `sourceCode` from the view.
    @Published var isApplyingProgrammaticChange: Bool = false
    
    // Stable configuration to prevent "going white" due to frequent resets
    @Published var editorConfiguration: SourceEditorConfiguration!
    
    // Locate the _customTheme variable around line 155
    private var _customTheme: EditorTheme?
    private var _customThemeIsDark: Bool?
    
    var customTheme: EditorTheme {
        let appThemeString = UserDefaults.standard.string(forKey: "appTheme") ?? "System"
        let isDark: Bool
        switch appThemeString {
        case "Light": isDark = false
        case "Dark": isDark = true
        default: isDark = (NSApp?.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) ?? .darkAqua) == .darkAqua
        }
        
        // Return cached theme if the color scheme hasn't changed
        if let theme = _customTheme, _customThemeIsDark == isDark { return theme }
        
        func safeColor(_ color: NSColor) -> NSColor { return color.usingColorSpace(.sRGB) ?? color }
        func attr(_ color: NSColor, bold: Bool = false, italic: Bool = false) -> EditorTheme.Attribute {
            return EditorTheme.Attribute(color: safeColor(color), bold: bold, italic: italic)
        }
        
        let bg = isDark ? NSColor(red: 40/255, green: 44/255, blue: 52/255, alpha: 1.0) : NSColor.white
        let fg = isDark ? NSColor(red: 171/255, green: 178/255, blue: 191/255, alpha: 1.0) : NSColor.black

        let green = isDark ? NSColor(red: 152/255, green: 195/255, blue: 121/255, alpha: 1.0) : NSColor(red: 24/255, green: 112/255, blue: 51/255, alpha: 1.0)
        let yellow = isDark ? NSColor(red: 229/255, green: 192/255, blue: 123/255, alpha: 1.0) : NSColor(red: 136/255, green: 90/255, blue: 10/255, alpha: 1.0)
        let blue = isDark ? NSColor(red: 97/255, green: 175/255, blue: 239/255, alpha: 1.0) : NSColor(red: 9/255, green: 80/255, blue: 208/255, alpha: 1.0)
        let purple = isDark ? NSColor(red: 198/255, green: 120/255, blue: 221/255, alpha: 1.0) : NSColor(red: 130/255, green: 40/255, blue: 180/255, alpha: 1.0)
        let teal = isDark ? NSColor(red: 86/255, green: 182/255, blue: 194/255, alpha: 1.0) : NSColor(red: 20/255, green: 120/255, blue: 130/255, alpha: 1.0)
        let orange = isDark ? NSColor(red: 209/255, green: 154/255, blue: 102/255, alpha: 1.0) : NSColor(red: 180/255, green: 90/255, blue: 30/255, alpha: 1.0)
        let gray = isDark ? NSColor(red: 92/255, green: 99/255, blue: 112/255, alpha: 1.0) : NSColor(red: 120/255, green: 120/255, blue: 130/255, alpha: 1.0)
        
        let insertionPoint: NSColor
        if #available(macOS 14.0, *) {
            insertionPoint = safeColor(NSColor.textInsertionPointColor)
        } else {
            insertionPoint = fg
        }
        
        let isMarkdown = isMarkdownFile
        // Code files get their own palette; Typst documents keep the refined
        // purple-forward scheme they were tuned with. In code, keywords are
        // blue and types are teal — the convention every programmer's editor
        // uses — so Python/JSON/XML read instantly.
        let isCode = currentFileType == .text

        func keywordColor() -> NSColor { isCode ? blue : (isMarkdown ? blue : purple) }
        func typeColor() -> NSColor { isCode ? teal : (isMarkdown ? orange : blue) }
        func variableColor() -> NSColor { isCode ? fg : (isMarkdown ? yellow : purple) }
        func attributeColor() -> NSColor { isCode ? orange : (isMarkdown ? green : purple) }

        let theme = EditorTheme(
            text: attr(fg),
            insertionPoint: insertionPoint,
            invisibles: attr(gray.withAlphaComponent(0.5)),
            background: safeColor(bg),
            lineHighlight: safeColor(isDark ? NSColor.white.withAlphaComponent(0.05) : NSColor.black.withAlphaComponent(0.05)),
            selection: safeColor(NSColor.selectedTextBackgroundColor).withAlphaComponent(0.4),
            keywords: attr(keywordColor(), bold: true),
            commands: attr(isMarkdown ? teal : (isCode ? blue : purple)),
            types: attr(typeColor(), bold: !isCode),
            attributes: attr(attributeColor(), italic: !isCode),
            variables: attr(variableColor()),
            // Functions get their own hue only for code; Typst and Markdown keep
            // their established look where functions read like variables.
            functions: attr(isCode ? yellow : variableColor()),
            values: attr(teal),
            numbers: attr(yellow),
            strings: attr(green),
            characters: attr(isCode ? orange : green),
            comments: attr(gray, italic: true),
            markupHeading: attr(blue, bold: true),
            markupBold: attr(orange, bold: true),
            markupItalic: attr(purple, italic: true),
            markupStrikethrough: attr(gray),
            markupList: attr(orange),
            markupQuote: attr(green, italic: true),
            markupLink: attr(teal),
            operators: attr(orange),
            // Dimmed structural punctuation: Markdown `#` heading markers, fence
            // backticks, list/escape characters.
            punctuation: attr(gray)
        )
        _customTheme = theme
        _customThemeIsDark = isDark
        return theme
    }

    func applyTheme() {
        // Clear the cache to force a recalculation
        _customTheme = nil 
        _customThemeIsDark = nil
        
        // Regenerate the editor configuration to push the new theme to the source editor
        self.setupDefaultConfiguration()
    }
    var currentImageRange: NSRange? = nil
    
    @Published var currentFileType: SupportedFileType = .typst
    
   private func updateFileType() {
        guard let url = currentFileURL else {
            currentFileType = .typst // Default for new unsaved files
            applyTheme()
            return
        }
        
        let ext = url.pathExtension.lowercased()
        switch ext {
        case "typ", "note":
            currentFileType = .typst
        case "md", "markdown", "mkd", "mkdn", "mdwn", "mdown":
            currentFileType = .markdown
        case "png", "jpg", "jpeg", "gif", "tiff", "bmp", "heic", "webp":
            currentFileType = .image
        case "pdf":
            currentFileType = .pdf
        default:
            // Every other text file — source code, JSON, XML, YAML, logs —
            // opens in the plain text editor. `EditorFileTypes` is the one
            // place that decides what counts as text. Preserve `.binary` if
            // this URL is already loaded as a binary document.
            if EditorFileTypes.isEditableTextFile(url) {
                currentFileType = .text
            } else if currentFileType == .binary && binaryData != nil {
                currentFileType = .binary
            } else {
                currentFileType = .other
            }
        }
        applyTheme() // Auto-update the theme if the file type switches natively
    }

    var isTypstFile: Bool {
        let ext = currentFileURL?.pathExtension.lowercased()
        return ext == "typ" || ext == "note"
    }
    
    var isMarkdownFile: Bool {
        currentFileType == .markdown
    }

    /// True for `.py` and friends. Those files have no compilable preview, so
    /// the right pane is a terminal (the Python pane) instead of a PDF.
    var isPythonFile: Bool {
        guard let url = currentFileURL else { return false }
        return EditorFileTypes.isPythonFile(url)
    }

    /// `.note` files share the Typst compiler pipeline but are treated as notes:
    /// Markdown-with-Typst-overlay. Used to gate expensive auto-compile behavior.
    var isNoteFile: Bool {
        currentFileURL?.pathExtension.lowercased() == "note"
    }

    /// True for documents whose content is prose markup (Typst, Markdown,
    /// notes) rather than source code. The Typst ribbon, the formatting
    /// commands (bold, lists, headings…) and the PDF preview only make sense
    /// for these; code files are edited as plain text with highlighting.
    var isProseFile: Bool {
        isTypstFile || isMarkdownFile
    }

    /// True when the PDF preview is out of date relative to the editor's text.
    /// Only meaningful for `.note` files, whose preview is regenerated solely on
    /// explicit Save (not on every edit/autosave) to keep large documents responsive.
    @Published var previewStale: Bool = false

    /// The `CodeLanguage` used by the source editor for syntax highlighting.
    /// `.note` files use a Markdown grammar with a Typst overlay: Typst constructs are
    /// highlighted as Typst and win on overlap, while Markdown fills in everything else.
    /// Every other editable file asks `EditorFileTypes`: source code gets its own
    /// tree-sitter grammar (Python, JSON, XML, YAML, …), and plain text gets the
    /// no-grammar language so nothing is mis-colored.
    ///
    /// Optionally, very large Markdown/`.note` documents drop to plain text; see
    /// ``largeDocumentHighlighting``.
    var highlightLanguage: CodeLanguage {
        guard let url = currentFileURL else { return .typst }
        let isNote = EditorFileTypes.noteExtensions.contains(url.pathExtension.lowercased())
        let isMarkdown = EditorFileTypes.markdownExtensions.contains(url.pathExtension.lowercased())

        // Plain text, not the Typst grammar, is the fallback for notes too. Measured at 1.6 MB while typing:
        //
        //                      CPU while typing (one core = 100%)
        //   hybrid .note        82%
        //   Typst grammar       52%   <- keeps a miscolored document and saves little
        //   plain text           9%
        if (isNote || isMarkdown), largeDocumentHighlighting { return .default }

        if isNote { return .note }
        if isMarkdown { return .markdown }
        if EditorFileTypes.isTypstFamily(url) { return .typst }
        return EditorFileTypes.syntax(for: url)?.language ?? .default
    }

    /// True when the user's size limit says this document should be shown as plain text.
    ///
    /// **Latched per document, never recomputed per keystroke.** The choice lives in a stored property set
    /// when a document is loaded, because `SourceEditor` responds to a language change by re-highlighting the
    /// entire document. Recomputing from live text length would send the whole file through a full re-highlight
    /// every time an edit straddled the limit.
    private(set) var largeDocumentHighlighting: Bool = false

    /// Recomputes ``largeDocumentHighlighting`` for a freshly loaded document.
    /// Call this only when the document changes (open, reload, restore), not on edits.
    func updateLargeDocumentHighlighting(for contentLength: Int) {
        let limit = GeneralSettingsManager.shared.markdownHighlightLimitKilochars
        // `0` means "no limit": always use the full hybrid grammar.
        let shouldSuppress = limit > 0 && contentLength > limit * 1000
        if shouldSuppress != largeDocumentHighlighting {
            largeDocumentHighlighting = shouldSuppress
            // A language change only takes effect when `SourceEditor` reloads,
            // which `objectWillChange` triggers for the views that read it.
            objectWillChange.send()
        }
    }

    /// Human-readable name of the current file's syntax, for the status bar
    /// and tooltips (e.g. "Python", "XML", "Markdown", "Plain Text").
    var currentSyntaxName: String {
        EditorFileTypes.displayName(for: currentFileURL)
    }
    
    func openEquationEditor(at range: NSRange, initialContent: String) {
        currentEquationRange = range
        currentEquationContent = initialContent
        showEquationEditor = true
    }
    
    func adjustZoom(by delta: CGFloat) {
        let newZoom = zoomLevel + delta
        zoomLevel = max(0.5, min(3.0, newZoom))
    }
    
    func setZoomLevel(_ level: CGFloat) {
        zoomLevel = max(0.5, min(3.0, level))
    }
    
    func saveEquation(_ newContent: String) {
        guard let range = currentEquationRange else {
            print("[ERROR] saveEquation aborted: range is nil")
            return
        }

        // An equation the user opened as `$$ … $$` must stay a display
        // equation; rewriting it with single dollars would silently change
        // how the document lays out.
        let isDisplay = range.length >= 4
            && (sourceCode as NSString).substring(with: NSRange(location: range.location, length: 2)) == "$$"
        let delimiter = isDisplay ? "$$" : "$"
        let replacement = "\(delimiter)\(newContent)\(delimiter)"
        
        if range.location != NSNotFound {
            insertText(replacement, replacementRange: range)
            
            // For a better UX, select the newly inserted equation
            let newRange = NSRange(location: range.location, length: replacement.utf16.count)
            self.selectedRange = newRange
        }
        
        showEquationEditor = false
    }
    
    // --- Error Highlighting ---
    
    private func attributes(for severity: TypstError.Severity) -> [NSAttributedString.Key: Any] {
        let color: NSColor = (severity == .warning) ? NSColor.yellow : NSColor.red
        return [
            .underlineStyle: NSUnderlineStyle.single.rawValue | NSUnderlineStyle.thick.rawValue,
            .underlineColor: color
        ]
    }
    
    /// Listens to this window's compiler only (never another window's).
    /// Called by `ContentView`, which owns the compiler.
    func observeCompiler(_ compiler: TypstCompiler) {
        NotificationCenter.default.removeObserver(self, name: .typstErrorsUpdated, object: nil)
        NotificationCenter.default.removeObserver(self, name: .calcDocumentParametersChanged, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(handleTypstErrors(_:)), name: .typstErrorsUpdated, object: compiler)
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleCalcDocumentParameters(_:)),
            name: .calcDocumentParametersChanged,
            object: compiler)
    }

    /// Mirrors the open document's `calc-param` declarations onto the
    /// Calculator panel (display-only; the document is the source of truth).
    @objc private func handleCalcDocumentParameters(_ notification: Notification) {
        let parameters = notification.userInfo?["parameters"] as? [CalculatorStoredVariable] ?? []
        guard calculatorSession.documentParameters != parameters else { return }
        calculatorSession.documentParameters = parameters
    }
    
    @objc private func handleTypstErrors(_ notification: Notification) {
        if let errors = notification.userInfo?["errors"] as? [TypstError] {
             self.errors = errors
             DispatchQueue.main.async {
                 self.updateErrorHighlights(errors: errors)
             }
        }
    }
    
    func updateErrorHighlights(errors: [TypstError]) {
        guard let tvc = textViewController, let textStorage = tvc.textView.textStorage else { return }
        let fullRange = NSRange(location: 0, length: textStorage.length)

        // Find the ranges marked by the previous call. Only those are cleared: attribute changes
        // invalidate layout for the changed range, and this runs after every compile.
        var previousRanges: [NSRange] = []
        if fullRange.length > 0 {
            textStorage.enumerateAttribute(.toolTip, in: fullRange) { value, range, _ in
                if value != nil { previousRanges.append(range) }
            }
        }

        let lineRanges = rangesForLines(Set(errors.compactMap(\.line)))
        guard !previousRanges.isEmpty || !lineRanges.isEmpty else { return }

        textStorage.beginEditing()
        for range in previousRanges {
            textStorage.removeAttribute(.underlineColor, range: range)
            textStorage.removeAttribute(.underlineStyle, range: range)
            textStorage.removeAttribute(.toolTip, range: range)
        }
        for error in errors {
            if let line = error.line, let range = lineRanges[line],
               range.location + range.length <= textStorage.length {
                textStorage.addAttributes(attributes(for: error.severity), range: range)
                textStorage.addAttribute(.toolTip, value: error.message, range: range)
            }
        }
        textStorage.endEditing()

        tvc.textView.layoutManager.layoutLines()
        tvc.textView.needsDisplay = true
    }

    /// The ranges of the given 1-based lines in `sourceCode`, found in one pass.
    private func rangesForLines(_ lines: Set<Int>) -> [Int: NSRange] {
        guard let maxLine = lines.max(), maxLine > 0 else { return [:] }
        let s = sourceCode as NSString
        var result: [Int: NSRange] = [:]
        var lineNumber = 0
        var index = 0
        while index < s.length, lineNumber < maxLine {
            lineNumber += 1
            let lineRange = s.lineRange(for: NSRange(location: index, length: 0))
            if lines.contains(lineNumber) { result[lineNumber] = lineRange }
            index = NSMaxRange(lineRange)
        }
        return result
    }
    
    func getRangeForLine(_ line: Int) -> NSRange? {
        guard line > 0 else { return nil }
        let s = sourceCode as NSString
        var numberOfLines = 0
        var index = 0
        
        while index < s.length {
            numberOfLines += 1
            let lineRange = s.lineRange(for: NSRange(location: index, length: 0))
            if numberOfLines == line {
                return lineRange
            }
            index = NSMaxRange(lineRange)
        }
        return nil
    }

    /// The exact span (`^^^`) the compiler reported, as a range in the editor.
    /// Only available when the error is in this document and the editor line
    /// still reads exactly as the compiler saw it (for `.note`/`.md` files and
    /// dark-mode previews the compiled text differs, so columns don't apply).
    func spanRange(for error: TypstError) -> NSRange? {
        guard error.file == nil,
              let line = error.line,
              let column = error.column,
              let snippet = error.snippet,
              let lineRange = getRangeForLine(line) else { return nil }
        var lineText = (sourceCode as NSString).substring(with: lineRange)
        while lineText.hasSuffix("\n") || lineText.hasSuffix("\r") { lineText.removeLast() }
        guard lineText == snippet else { return nil }

        let count = lineText.count
        let start = lineText.index(lineText.startIndex, offsetBy: min(column, count))
        let spanLength = min(max(error.length ?? 0, 0), lineText.distance(from: start, to: lineText.endIndex))
        let end = lineText.index(start, offsetBy: spanLength)
        let utf16Start = lineText.utf16.distance(from: lineText.utf16.startIndex, to: start)
        let utf16Length = lineText.utf16.distance(from: start, to: end)
        return NSRange(location: lineRange.location + utf16Start, length: utf16Length)
    }

    /// Jumps to an error: selects its exact span when known, otherwise the line start.
    @MainActor
    func goToError(_ error: TypstError) {
        guard let line = error.line else { return }
        if let span = spanRange(for: error) {
            reveal(range: span)
        } else {
            goToLine(line)
        }
    }

    /// Line-level quick fixes for an error, with replacement ranges in the editor.
    func quickFixes(for error: TypstError) -> [TypstFix] {
        guard error.file == nil, let line = error.line, let range = getRangeForLine(line),
              let r = Range(range, in: sourceCode) else { return [] }
        let lineCode = String(sourceCode[r])
        // The engine works on the line without its newline; keep the newline in
        // the replacement so applying a fix doesn't join lines.
        let cleanLine = lineCode.hasSuffix("\n") ? String(lineCode.dropLast()) : lineCode
        let suffix = lineCode.hasSuffix("\n") ? "\n" : ""
        return TypstSuggestionEngine.shared.suggestFixes(for: error, in: cleanLine).map {
            TypstFix(title: $0.title, replacement: $0.replacement + suffix, range: range)
        }
    }

    func applyQuickFix(_ fix: TypstFix) {
        guard let range = fix.range else { return }
        insertText(fix.replacement, replacementRange: range)
        showStatus("Fixed: \(fix.title)")
    }

    @Published var errors: [TypstError] = []
    @Published var scrollPosition: CGFloat = 0
    
    // Old textView reference removed.
    // We now use direct state manipulation.

    
    // Recherche
    // Search state removed in favor of native find panel

    
    // Demande de redessiner la règle (numéros de ligne)
    // Demande de redessiner la règle (numéros de ligne)
    func needsRedraw() {
        // textView?.enclosingScrollView?.verticalRulerView?.needsDisplay = true
    }

    // --- Unsaved Changes Comparison logic ---
    func syncSavedContent(_ content: String) {
        self.savedContent = content
        print("[DEBUG] EditorController: syncSavedContent (len=\(content.count))")
        self.hasUnsavedChanges = false
        self.showStatus("File Loaded")
    }

    func checkUnsavedChanges(currentContent: String) {
        // Normalize by trimming trailing whitespace/newlines to avoid SourceEditor auto-adjustments
        // from triggering a false "dirty" state immediately after load.
        //
        // This runs on every keystroke. `TextEquality` checks the trimmed
        // lengths first, so typing — which always changes the document
        // length — resolves in O(1) instead of comparing two 1.6 MB strings
        // (~56 ms measured on a 250k-word document).
        let dirty = !TextEquality.equalIgnoringSurroundingWhitespace(currentContent, savedContent)
        
        if self.hasUnsavedChanges != dirty {
            print("[DEBUG] EditorController(\(ObjectIdentifier(self))): checkUnsavedChanges changing to \(dirty) (prev=\(self.hasUnsavedChanges))")
            self.hasUnsavedChanges = dirty
        }
        
        // Auto-Recovery: Update if dirty, Clear if clean (e.g. reverted to saved state manually)
        if let url = currentFileURL {
            if dirty {
                AutoRecoveryManager.shared.updateRecovery(content: currentContent, for: url)
            } else {
                // If it became clean (e.g. undo until saved state), we can clear recovery
                AutoRecoveryManager.shared.clearRecovery(for: url)
            }
        }
    }
    
    func restoreContent(_ content: String) {
        // A restored document can be a different size than the one the highlight
        // grammar was chosen for (recovery, AI rewrite), so re-evaluate before
        // the text lands.
        updateLargeDocumentHighlighting(for: content.utf16.count)
        self.sourceCode = content
        
        // Force update the underlying text view if available
        isApplyingProgrammaticChange = true
        defer { isApplyingProgrammaticChange = false }
         if let tvc = textViewController {
             // restoreContent replaces the entire document. Use the view controller's setText
             // so the tree-sitter highlighter is torn down and rebuilt against the new text
             // storage — otherwise pasting/loading into a fresh editor leaves syntax colours
             // and bold styling in a stale (often all-white) state.
             tvc.setText(content)
             // Ensure the view is in sync (recovery path for any partial failure above)
             reconcileTextViewIfNeeded()
         }
        
        // Reset cursor to start
        self.editorState = .init()
        
        // Check unsaved changes (will likely match 'content' but differ from 'savedContent')
        checkUnsavedChanges(currentContent: content)
    }

    
    // --- Undo/Redo Functions ---
    
    /// Forwards `action` up the native responder chain and reports `true` ("I'm
    /// done, don't do your own thing") only when some *other* real responder —
    /// e.g. a native dialog's text field (Insert Link, rename, find panel) —
    /// genuinely has keyboard focus right now. If our own editor simply isn't
    /// wired up yet (`textViewController == nil`, e.g. immediately after
    /// creating/opening a file, before the SwiftUI coordinator finishes
    /// attaching it) there is no other responder to hand this off to — forwarding
    /// anyway would call `NSApp.sendAction` on a selector nothing implements,
    /// silently discarding the action instead of letting the caller fall through
    /// to its own `pasteViaModel`/model-based fallback. That was the root cause
    /// of "Paste as Plain Text does nothing" right after creating a new note.
    private func forwardActionIfNotFirstResponder(_ action: Selector) -> Bool {
        guard let tvc = textViewController else { return false }
        let isEditorFocused = NSApp.keyWindow?.firstResponder == tvc.textView
        if !isEditorFocused {
            NSApp.sendAction(action, to: nil, from: nil)
            return true
        }
        return false
    }

    func undo() {
        if forwardActionIfNotFirstResponder(#selector(UndoManager.undo)) { return }
        isApplyingProgrammaticChange = true
        defer { isApplyingProgrammaticChange = false }
        textViewController?.textView.undoManager?.undo()
        if let tv = textViewController?.textView, sourceCode != tv.string {
            sourceCode = tv.string
        }
    }

    func redo() {
        if forwardActionIfNotFirstResponder(#selector(UndoManager.redo)) { return }
        isApplyingProgrammaticChange = true
        defer { isApplyingProgrammaticChange = false }
        textViewController?.textView.undoManager?.redo()
        if let tv = textViewController?.textView, sourceCode != tv.string {
            sourceCode = tv.string
        }
    }
    
    func cutSelection() {
        if forwardActionIfNotFirstResponder(#selector(NSText.cut(_:))) { return }
        let range = selectedRange
        if range.length > 0, let r = Range(range, in: sourceCode) {
            let text = String(sourceCode[r])
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            insertText("", replacementRange: range)
        }
    }
    
    func copySelection() {
        if forwardActionIfNotFirstResponder(#selector(NSText.copy(_:))) { return }
        let range = selectedRange
        if range.length > 0, let r = Range(range, in: sourceCode) {
            let text = String(sourceCode[r])
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        }
    }

    private func markdownFileLoader() -> ((String) -> String?)? {
        let baseDirectory = currentFileURL?.deletingLastPathComponent()
            ?? projectRootURL
        guard let baseDirectory else { return nil }

        return { filename in
            let fileURL = baseDirectory.appendingPathComponent(filename)
            return try? String(contentsOf: fileURL, encoding: .utf8)
        }
    }

    /// Converts the current document (or selection, if any) to Markdown and puts it
    /// on the system clipboard. Works for both Typst (.typ) and Markdown (.md/.note)
    /// files.
    func copyAsMarkdown() {
        let alreadyMarkdown = isMarkdownFile
        let range = selectedRange
        // Use selection if non-empty, otherwise convert the full document.
        let rawText: String
        if range.length > 0, let r = Range(range, in: sourceCode) {
            rawText = String(sourceCode[r])
        } else {
            rawText = sourceCode
        }
        let markdown = TypstToMarkdownConverter.convert(
            rawText,
            isAlreadyMarkdown: alreadyMarkdown,
            fileLoader: markdownFileLoader()
        )
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(markdown, forType: .string)
        showStatus("Copied as Markdown")
    }

    func pasteSelection() {
        if forwardActionIfNotFirstResponder(#selector(NSText.paste(_:))) { return }
        if let textView = textViewController?.textView {
            performPaste(into: textView, mode: .smart)
        } else {
            // Fallback when no live text view is available (e.g. unit tests)
            pasteViaModel(mode: .smart)
        }
    }

    // --- Paste dedupe state ---
    // A single physical Cmd+V can trigger more than one paste entry point (the keyDown
    // monitor, the SwiftUI menu, and the text view's responder-chain `paste:` via
    // `interpretKeyEvents`), all of which now funnel into `performPaste`. Duplicates of
    // the same pasteboard changeCount arriving within 500ms are dropped unless it is a
    // genuine key repeat.
    private var lastPaste: (changeCount: Int, time: CFAbsoluteTime, event: NSEvent?)?

    /// Returns `true` if this paste invocation is a racing duplicate of a recent paste and
    /// should be dropped. A single physical Cmd+V can fire across the local keyDown monitor,
    /// the SwiftUI menu shortcut, the responder-chain `paste:`, and the model-only fallback.
    /// Sharing this state across every insertion route guarantees at most one insertion.
    /// Genuine key repeats (a held Cmd+V) are allowed through.
    private func shouldDropDuplicatePaste() -> Bool {
        let currentEvent = NSApp.currentEvent
        let changeCount = NSPasteboard.general.changeCount
        let now = CFAbsoluteTimeGetCurrent()
        if let last = lastPaste,
           last.changeCount == changeCount,
           now - last.time < 0.5 {
            let isNewRepeatEvent = currentEvent != nil && currentEvent !== last.event && currentEvent?.isARepeat == true
            return !isNewRepeatEvent
        }
        lastPaste = (changeCount, now, currentEvent)
        return false
    }

    /// Which Markdown→Typst conversion policy a paste applies.
    enum PasteConversionMode {
        /// Convert unless the clipboard already looks like Typst (default, Cmd+V).
        case smart
        /// Insert verbatim, never convert (Cmd+Shift+V).
        case plain
        /// Always run the Markdown→Typst conversion, ignoring the "looks like
        /// Typst" skip heuristic (Cmd+Option+V).
        case forceTypst
    }

    /// The single paste implementation. Every route — the Cmd+V event monitor, the Edit
    /// menu, the context menu, and the TextView's own responder-chain `paste:` (via
    /// `TextView.appPasteHandler`) — funnels here, so one keystroke can only ever
    /// produce one insertion.
    ///
    /// Inserts at the FIRST selection only, then collapses the selection to a single
    /// caret. Multi-cursor paste is deliberately disabled: the app UI never exposes
    /// multi-cursor editing, and inserting the clipboard at every cursor (one full copy
    /// per cursor) was the source of the "4-line text, 4 copies pasted" bug whenever a
    /// multi-line column selection was active.
    /// - Returns: `true` if the paste was handled (consumed by the library hook).
    @discardableResult
    func performPaste(into textView: TextView, mode: PasteConversionMode) -> Bool {
        let pasteboard = NSPasteboard.general

        // 1. Prefer text data (with optional HTML/Markdown→Typst conversion).
        if let content = readPasteboardContent(pasteboard, mode: mode) {
            let textToInsert = content.text

            if textToInsert.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                showStatus("Nothing to paste")
                return true
            }

            // Guard against a missing/cleared selection — fall back to end of document.
            var range = textView.selectedRange()
            if range.location == NSNotFound {
                range = NSRange(location: (textView.string as NSString).length, length: 0)
            }

            // Drop racing duplicate invocations of the same physical paste. A single physical
            // Cmd+V can fire across the local keyDown monitor, the SwiftUI menu shortcut, and
            // the responder-chain `paste:`. Dropping invocations of the identical pasteboard
            // changeCount within 500ms reliably drops all duplicate routes while permitting
            // genuine key repeats (where event.isARepeat is true on a subsequent repeat event).
            // The window is generous because in large documents the duplicate route can be
            // delayed well past 250ms by main-thread work (tree-sitter highlighting, preview
            // relayout) — which is exactly when the "pastes twice" symptom resurfaced.
            if shouldDropDuplicatePaste() {
                return true
            }

            // Route through the text view's own replaceCharacters so the CEUndoManager
            // correctly records the mutation and undo works. Using insertText/setText for
            // pastes previously called _undoManager.clearStack() (via setText → setTextStorage),
            // wiping the undo history and making paste appear invisible until undo was pressed.
            isApplyingProgrammaticChange = true
            defer { isApplyingProgrammaticChange = false }
            textView.replaceCharacters(in: range, with: textToInsert)
            // Keep the model in sync; textViewDidChangeText will also do this but we set
            // it early so any code that reads sourceCode afterwards sees the correct value.
            // Only sync when pasting into the controller's current view — during a file-switch
            // race `textView` may be a different (transient) view, and copying its text into
            // `sourceCode` would clobber the active document's model.
            if textView === self.textViewController?.textView {
                sourceCode = textView.string
            }

            // Collapse any extra cursors (e.g. a leftover column selection) to a single
            // caret after the inserted text. Without this, surviving cursors would make
            // the next typed character duplicate once per leftover selection.
            textView.selectionManager.setSelectedRange(
                NSRange(location: range.location + (textToInsert as NSString).length, length: 0))
            textView.scrollSelectionToVisible()
            if content.wasHTML {
                showStatus(currentFileType == .typst ? "Pasted HTML as Typst" : "Pasted HTML as Markdown")
            }
            return true
        }

        // 2. Fall back to image data on the clipboard. Plain paste runs OCR and
        //    inserts the raw text; force-convert runs OCR and force-converts any
        //    Markdown in the recognized text to Typst; smart paste saves the image
        //    next to the document and inserts an #image() reference.
        switch mode {
        case .plain:
            return pasteImageAsOCR(from: pasteboard, forceConvert: false)
        case .forceTypst:
            return pasteImageAsOCR(from: pasteboard, forceConvert: true)
        case .smart:
            return pasteImageAsFile(from: pasteboard)
        }
    }

    /// Model-only paste used when no live text view exists (e.g. unit tests).
    private func pasteViaModel(mode: PasteConversionMode) {
        let pasteboard = NSPasteboard.general
        if let content = readPasteboardContent(pasteboard, mode: mode) {
            if content.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                showStatus("Nothing to paste")
                return
            }
            if shouldDropDuplicatePaste() { return }
            insertText(content.text, replacementRange: selectedRange)
        } else {
            switch mode {
            case .plain: _ = pasteImageAsOCR(from: pasteboard, forceConvert: false)
            case .forceTypst: _ = pasteImageAsOCR(from: pasteboard, forceConvert: true)
            case .smart: _ = pasteImageAsFile(from: pasteboard)
            }
        }
    }

    /// Reads the clipboard and returns the text to insert together with whether it
    /// came from a rich HTML flavor.
    ///
    /// Rich sources (web pages, Word, Google Docs) publish a `public.html` flavor
    /// alongside the plain-text fallback. Preferring the HTML flavor preserves
    /// structure — headings, lists, links, tables — that the plain-text flavor
    /// flattens away. Plain-text paste (`mode == .plain`) deliberately ignores HTML
    /// so "Paste as Plain Text" still yields the literal text.
    private func readPasteboardContent(
        _ pasteboard: NSPasteboard,
        mode: PasteConversionMode
    ) -> (text: String, wasHTML: Bool)? {
        if mode != .plain,
           let html = pasteboard.string(forType: .html),
           HTMLToMarkdownConverter.looksLikeHTML(html) {
            let converted = convertHTMLToCurrentFileType(html)
            if !converted.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return (converted, true)
            }
        }

        guard let text = pasteboard.string(forType: .string) else { return nil }
        return (applyPasteConversion(text, mode: mode), false)
    }

    /// Converts clipboard HTML into the syntax of the current document.
    ///
    /// HTML is always normalized to Markdown first, then rendered to native Typst
    /// for `.typ` and `.note` documents. Notes use the *hybrid* sanitizer (the same
    /// one the compiler and force-convert paste use) so Typst constructs survive,
    /// while `.md` files receive the Markdown verbatim.
    private func convertHTMLToCurrentFileType(_ html: String) -> String {
        let markdown = HTMLToMarkdownConverter.convert(html)
        guard currentFileType == .typst else { return markdown }
        return AICompletionService.shared.sanitizeMarkdownToTypst(markdown, isHybrid: isNoteFile)
    }

    /// Applies the paste's conversion mode to clipboard text. Only converts while
    /// editing a Typst file — other file types always get the verbatim text.
    ///
    /// `.note` files are handled differently: they are Markdown with a Typst overlay,
    /// and the compiler already runs the hybrid Markdown conversion on every compile.
    /// So a smart paste inserts the Markdown verbatim (the note will render it), and
    /// force-convert normalizes through the *hybrid* sanitizer — the pure-Markdown
    /// sanitizer would escape Typst constructs (`$math$`, `@refs`, `#calls`) that
    /// `.note` files support natively, and double-convert the content on compile.
    private func applyPasteConversion(_ text: String, mode: PasteConversionMode) -> String {
        guard currentFileType == .typst else { return text }
        let isNote = isNoteFile
        switch mode {
        case .plain:
            return text
        case .forceTypst:
            // Force convert: always run the conversion, no "looks like Typst" skip.
            return AICompletionService.shared.sanitizeMarkdownToTypst(text, isHybrid: isNote)
        case .smart:
            // Notes render pasted Markdown themselves — leave it untouched.
            if isNote { return text }
            // Fast heuristic to skip content that is already Typst
            let looksLikeTypst = text.contains("#image") || text.contains("#link")
                || text.contains("#align") || text.contains("#box")
                || text.contains("#rect") || text.hasPrefix("#") || text.hasPrefix("=")
            return looksLikeTypst ? text : AICompletionService.shared.sanitizeMarkdownToTypst(text)
        }
    }

    /// Paste clipboard image data as a saved PNG file with an #image() reference.
    /// Read raw bytes eagerly on the main thread via data(forType:) to avoid
    /// the lazy-data IPC deadlock described in `pasteImageAsOCR`.
    /// - Returns: `true` if the clipboard contained image data (handled).
    @discardableResult
    private func pasteImageAsFile(from pasteboard: NSPasteboard) -> Bool {
        let imageTypes: [NSPasteboard.PasteboardType] = [
            .tiff,
            NSPasteboard.PasteboardType("public.png"),
            NSPasteboard.PasteboardType("public.jpeg"),
            NSPasteboard.PasteboardType("com.apple.pict")
        ]

        var rawData: Data?
        for type in imageTypes {
            if let d = pasteboard.data(forType: type) {
                rawData = d
                break
            }
        }

        guard let data = rawData else { return false }

        // Convert to PNG regardless of source format
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            showStatus("Could not decode clipboard image")
            return true
        }

        let bitmapRep = NSBitmapImageRep(cgImage: cgImage)
        guard let pngData = bitmapRep.representation(using: .png, properties: [:]) else {
            showStatus("Could not encode image as PNG")
            return true
        }

        // Determine save directory: current file's directory > project root
        let saveDir: URL
        if let fileDir = currentFileURL?.deletingLastPathComponent() {
            saveDir = fileDir
        } else if let root = projectRootURL {
            saveDir = root
        } else {
            showStatus("No project or file open — cannot save pasted image")
            return true
        }

        let timestamp = Int(Date().timeIntervalSince1970)
        let fileName = "pasted_image_\(timestamp).png"
        let fileURL = saveDir.appendingPathComponent(fileName)

        do {
            try pngData.write(to: fileURL)
        } catch {
            showStatus("Failed to save pasted image: \(error.localizedDescription)")
            return true
        }

        // Compute the path to use in the #image() reference.
        // The image is saved next to the current file, so use a path relative to
        // the current file's directory. This is unambiguous and works correctly
        // both in live preview (--root is set but paths resolve from the source file
        // directory) and when printing from the temp/ subdirectory (rewriteRelativeImports
        // will prepend ../ as needed).
        let imagePath: String
        if let currentFile = currentFileURL {
            let rel = relativePath(from: currentFile.deletingLastPathComponent(), to: fileURL) ?? fileName
            imagePath = rel
        } else {
            imagePath = fileName
        }

        insertText("#image(\"\(imagePath)\")")
        showStatus("Pasted image saved as \(fileName)")
        NotificationCenter.default.post(name: .refreshProjectSidebar, object: projectRootURL ?? currentFileURL)
        return true
    }
    
    /// Paste the clipboard contents as literal plain text, bypassing any
    /// Markdown-to-Typst conversion that `pasteSelection()` would apply.
    /// If the clipboard holds an image instead of text, Vision OCR is used
    /// to extract text from it and insert the result at the cursor.
    func pasteAsPlainText() {
        if forwardActionIfNotFirstResponder(NSSelectorFromString("pasteAsPlainText:")) { return }
        if let textView = textViewController?.textView {
            performPaste(into: textView, mode: .plain)
        } else {
            pasteViaModel(mode: .plain)
        }
    }

    /// Paste the clipboard with forced Markdown→Typst conversion: any detected
    /// Markdown syntax is converted regardless of the "already looks like Typst"
    /// heuristic that the default paste uses to skip conversion. If the clipboard
    /// holds an image, Vision OCR extracts its text and any Markdown in the
    /// recognized text is likewise force-converted.
    func pasteForceConvertToTypst() {
        if forwardActionIfNotFirstResponder(#selector(NSText.paste(_:))) { return }
        if let textView = textViewController?.textView {
            performPaste(into: textView, mode: .forceTypst)
        } else {
            pasteViaModel(mode: .forceTypst)
        }
    }

    /// Paste clipboard image data by running Vision OCR and inserting the
    /// recognized text at the cursor.
    /// - Parameter forceConvert: when `true`, any Markdown detected in the
    ///   recognized text is force-converted to Typst before insertion.
    /// - Returns: `true` if the clipboard contained image data (handled).
    @discardableResult
    private func pasteImageAsOCR(from pasteboard: NSPasteboard, forceConvert: Bool) -> Bool {
        // Critically: read the raw bytes eagerly here on the MAIN thread using
        // data(forType:) — NOT NSImage(pasteboard:), which uses a lazy data
        // provider that can IPC back to the source app and trigger a
        // dispatch_sync-on-main-queue deadlock (→ EXC_BREAKPOINT / libdispatch crash).
        let imageTypes: [NSPasteboard.PasteboardType] = [
            .tiff,
            NSPasteboard.PasteboardType("public.png"),
            NSPasteboard.PasteboardType("public.jpeg"),
            NSPasteboard.PasteboardType("com.apple.pict")
        ]

        var rawData: Data?
        for type in imageTypes {
            if let d = pasteboard.data(forType: type) {
                rawData = d
                break
            }
        }

        guard let data = rawData else {
            showStatus("Nothing to paste")
            return true
        }

        showStatus("Running OCR on clipboard image…")

        // All heavy work (image decode + Vision) runs off the main thread.
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }

            guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
                DispatchQueue.main.async { self.showStatus("Could not decode clipboard image") }
                return
            }

            let request = VNRecognizeTextRequest { req, _ in
                let lines = (req.results as? [VNRecognizedTextObservation] ?? [])
                    .compactMap { $0.topCandidates(1).first?.string }
                let recognized = lines.joined(separator: "\n")
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    if recognized.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        self.showStatus("OCR found no text in the image")
                    } else {
                        // Force-convert mode: any Markdown in the recognized text is
                        // converted to Typst (no "looks like Typst" skip). No-op for
                        // non-Typst files and for text without Markdown syntax.
                        let output = forceConvert
                            ? self.applyPasteConversion(recognized, mode: .forceTypst)
                            : recognized
                        self.insertText(output)
                        self.showStatus(output != recognized
                            ? "Pasted \(lines.count) line(s) via OCR, converted to Typst"
                            : "Pasted \(lines.count) line(s) via OCR")
                    }
                }
            }
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = true

            let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
            try? handler.perform([request])
        }
        return true
    }
    
    func deleteSelection() {
        if forwardActionIfNotFirstResponder(#selector(NSText.delete(_:))) { return }
        let range = selectedRange
        if range.length > 0 {
            insertText("", replacementRange: range)
        }
    }
    
    // --- Snippet Functions ---
    
    
    func importLyx() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [UTType(filenameExtension: "lyx")!]
        panel.title = "Import LyX File"
        
        if panel.runModal() == .OK, let selectedURL = panel.url {
            var shouldCopy = true
            
            if let projectRoot = projectRootURL {
                let isOutside = !selectedURL.path.hasPrefix(projectRoot.path)
                if isOutside {
                    let alert = NSAlert()
                    alert.messageText = "Import LyX File"
                    alert.informativeText = "The LyX file is outside your current project. Would you like to copy it into your project or open its directory as a new project?"
                    alert.addButton(withTitle: "Copy to Project")
                    alert.addButton(withTitle: "Open Directory")
                    alert.addButton(withTitle: "Cancel")
                    
                    let response = alert.runModal()
                    if response == .alertFirstButtonReturn {
                        shouldCopy = true
                    } else if response == .alertSecondButtonReturn {
                        shouldCopy = false
                    } else {
                        return // Cancel
                    }
                }
            } else {
                shouldCopy = false // No project open, so we'll open the directory by default
            }
            
            do {
                let content = try LyxToTypstConverter.load(from: selectedURL)
                
                let converter = LyxToTypstConverter(content: content)
                let typstContent = converter.convert()
                
                let fileName = selectedURL.deletingPathExtension().lastPathComponent
                let targetFileName = "\(fileName).typ"
                
                let targetURL: URL
                if shouldCopy, let projectRoot = projectRootURL {
                    targetURL = projectRoot.appendingPathComponent(targetFileName)
                } else if projectRootURL != nil && !shouldCopy {
                     // Specifically requested "Open Directory" while a project was open
                     targetURL = selectedURL.deletingPathExtension().appendingPathExtension("typ")
                } else {
                    // No project root - original behavior or open in place?
                    // Let's stick to opening in place if no project root is set.
                    targetURL = selectedURL.deletingPathExtension().appendingPathExtension("typ")
                }
                
                try typstContent.write(to: targetURL, atomically: true, encoding: .utf8)
                
                if projectRootURL == nil || !shouldCopy {
                    AppDelegate.shared?.openProject(at: targetURL.deletingLastPathComponent(), file: targetURL, preferring: self)
                } else {
                    NotificationCenter.default.post(name: .refreshProjectSidebar, object: projectRootURL)
                    NotificationCenter.default.post(name: .fileDidCreate, object: ["target": self, "url": targetURL])
                }
                
                showStatus("LyX File Imported")
            } catch {
                print("[ERROR] Failed to import LyX file: \(error.localizedDescription)")
                showStatus("Import failed: \(error.localizedDescription)")
            }
        }
    }

    func insertTableSnippet() {
        let range = selectedRange
        setupTableEditor(at: range.location)
        self.showTableEditor = true
    }
    
    func openTableEditor(at range: NSRange) {
        setupTableEditor(at: range.location)
        self.showTableEditor = true
    }
    
    func textViewDidChangeSelection() {
        DispatchQueue.main.async {
            self.updateFormattingState()
        }
    }
    
    private func setupTableEditor(at location: Int) {
        // Reset state
        self.currentTableRange = nil
        self.currentTableCells = []
        self.tableEditInitialRows = 0
        self.tableEditInitialCols = 0
        self.tableColumnsString = ""
        self.tableInset = ""
        self.tableAlign = ""
        self.useTableHeader = false
        self.tableHeaderCells = []
        
        // Detect existing table
        if let tableInfo = TableDetector.parseTable(in: sourceCode, at: location) {
            self.currentTableRange = tableInfo.range
            self.currentTableCells = tableInfo.cells
            self.tableEditInitialRows = tableInfo.rows
            self.tableEditInitialCols = tableInfo.columns
            self.tableColumnsString = tableInfo.columnsString ?? "\(tableInfo.columns)"
            self.tableInset = tableInfo.inset ?? ""
            self.tableAlign = tableInfo.align ?? ""
            if let headers = tableInfo.headerCells {
                self.useTableHeader = true
                self.tableHeaderCells = headers
            }
        }
    }

    func importTabularData(from text: String) -> TabularImportResult {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .emptyClipboard }
        guard let data = TabularConverter.parse(trimmed) else { return .notATable }

        let cols = data.columnCount
        let padded = data.rows.map { row -> [String] in
            var r = row
            while r.count < cols { r.append("") }
            return Array(r.prefix(cols))
        }

        let headerRow = padded.first ?? []
        let bodyRows = Array(padded.dropFirst())

        self.useTableHeader = true
        self.tableHeaderCells = headerRow
        self.currentTableCells = bodyRows.flatMap { $0 }
        self.tableEditInitialRows = bodyRows.count
        self.tableEditInitialCols = cols

        return .success(rows: bodyRows.count, cols: cols)
    }

    func importTabularDataFromClipboard() -> TabularImportResult {
        importTabularData(from: NSPasteboard.general.string(forType: .string) ?? "")
    }

    func ensureTypstContent(_ str: String) -> String {
        let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "[]" }
        
        // If it's already wrapped in [] or "", or is a number, return as is
        if (trimmed.hasPrefix("[") && trimmed.hasSuffix("]")) ||
           (trimmed.hasPrefix("\"") && trimmed.hasSuffix("\"")) ||
           (Double(trimmed) != nil) ||
           (trimmed == "true" || trimmed == "false" || trimmed == "none") {
            return trimmed
        }
        
        // If it's a Typst expression (starts with #) or math ($...$), return as is.
        // A "(" in the middle of text is just a literal character inside a content
        // block, so we deliberately do not treat it as an expression here.
        if trimmed.hasPrefix("#") || (trimmed.hasPrefix("$") && trimmed.hasSuffix("$")) {
            return trimmed
        }

        return "[\(trimmed)]"
    }
    
    func insertTable(rows: Int, cols: Int, columnsString: String, inset: String, align: String, useHeader: Bool, headerCells: [String]) {
        if isMarkdownFile {
            var mdSnippet = ""
            var headerRow = "|"
            var separatorRow = "|"
            
            for c in 0..<cols {
                let cell = useHeader && c < headerCells.count ? headerCells[c] : " Header \(c+1) "
                headerRow += " \(cell) |"
                separatorRow += "---|"
            }
            mdSnippet += headerRow + "\n"
            mdSnippet += separatorRow + "\n"
            
            let totalCellsNeeded = rows * cols
            var cellsToInsert: [String] = []
            
            for i in 0..<totalCellsNeeded {
                let r = i / cols
                let c = i % cols
                if let oldCols = tableEditInitialCols != 0 ? tableEditInitialCols : nil {
                    let oldIndex = r * oldCols + c
                    if r < tableEditInitialRows && c < oldCols && oldIndex < currentTableCells.count {
                        let raw = currentTableCells[oldIndex]
                        let content = FormattingRegex.brackets.stringByReplacingMatches(in: raw, options: [], range: NSRange(0..<raw.utf16.count), withTemplate: "").trimmingCharacters(in: .whitespacesAndNewlines)
                        cellsToInsert.append(content.isEmpty ? " " : content)
                    } else {
                        cellsToInsert.append(" ")
                    }
                } else {
                    cellsToInsert.append(" ")
                }
            }
            
            for r in 0..<rows {
                var rowText = "|"
                for c in 0..<cols {
                    let index = r * cols + c
                    rowText += " \(cellsToInsert[index]) |"
                }
                mdSnippet += rowText + "\n"
            }
            
            let rangeToReplace = currentTableRange ?? selectedRange
            if rangeToReplace.location != NSNotFound {
                insertText(mdSnippet, replacementRange: rangeToReplace)
            } else {
                insertText(mdSnippet)
            }
            
            showTableEditor = false
            updateFormattingState()
            return
        }

        var snippet = "#table(\n"
        
        // Columns
        if !columnsString.isEmpty {
            snippet += "  columns: \(columnsString),\n"
        } else {
            snippet += "  columns: \(cols),\n"
        }
        
        // Inset
        if !inset.isEmpty {
            snippet += "  inset: \(inset),\n"
        }
        
        // Align
        if !align.isEmpty {
            snippet += "  align: \(align),\n"
        }
        
        // Header
        if useHeader {
            let headerCount = !columnsString.isEmpty ? 
                (Int(columnsString) ?? columnsString.split(separator: ",").count) : cols
            
            var effectiveHeaders = headerCells
            if effectiveHeaders.count > headerCount {
                effectiveHeaders = Array(effectiveHeaders.prefix(headerCount))
            } else {
                while effectiveHeaders.count < headerCount {
                    effectiveHeaders.append("[]")
                }
            }
            
            let headerContent = effectiveHeaders.map { ensureTypstContent($0) }.joined(separator: ", ")
            snippet += "  table.header(\n    \(headerContent)\n  ),\n"
        }
        
        // Preserve data from currentTableCells if we are editing
        let totalCellsNeeded = rows * cols
        var cellsToInsert: [String] = []
        
        for i in 0..<totalCellsNeeded {
            let r = i / cols
            let c = i % cols
            
            if let oldCols = tableEditInitialCols != 0 ? tableEditInitialCols : nil {
                let oldIndex = r * oldCols + c
                if r < tableEditInitialRows && c < oldCols && oldIndex < currentTableCells.count {
                    cellsToInsert.append(currentTableCells[oldIndex])
                } else {
                    cellsToInsert.append("[]")
                }
            } else {
                cellsToInsert.append("[]")
            }
        }
        
        for r in 0..<rows {
            var rowText = "  "
            for c in 0..<cols {
                let index = r * cols + c
                rowText += ensureTypstContent(cellsToInsert[index])
                if c < cols - 1 { rowText += ", " }
            }
            if r < rows - 1 { rowText += "," }
            snippet += rowText + "\n"
        }
        snippet += ")"
        
        let rangeToReplace = currentTableRange ?? selectedRange
        
        if rangeToReplace.location != NSNotFound {
            insertText(snippet, replacementRange: rangeToReplace)
        }
        
        // Clear state
        currentTableRange = nil
        currentTableCells = []
        tableEditInitialRows = 0
        tableEditInitialCols = 0
        tableColumnsString = ""
        tableInset = ""
        tableAlign = ""
        useTableHeader = false
        tableHeaderCells = []
        
        showTableEditor = false
    }
    
    func insertImageSnippet() {
        let range = selectedRange
        
        // Reset state
        self.pendingImagePath = ""
        self.imageWidth = "auto"
        self.imageHeight = "auto"
        self.imageAlt = ""
        self.imageFit = "contain"
        self.imageValidationError = nil
        self.selectedImageURL = nil
        self.currentImageRange = nil
        
        if let imageInfo = ImageDetector.parseImage(in: sourceCode, at: range.location) {
            setupImageEditor(with: imageInfo)
        }
        
        self.showImageEditor = true
    }
    
    func openImageEditor(at range: NSRange) {
        if let imageInfo = ImageDetector.parseImage(in: sourceCode, at: range.location) {
            setupImageEditor(with: imageInfo)
            self.showImageEditor = true
        }
    }
    
    private func setupImageEditor(with imageInfo: ImageInfo) {
        self.currentImageRange = imageInfo.range
        self.pendingImagePath = imageInfo.path
        self.imageWidth = imageInfo.width ?? "auto"
        self.imageHeight = imageInfo.height ?? "auto"
        self.imageAlt = imageInfo.alt ?? ""
        self.imageFit = imageInfo.fit ?? "contain"
        self.selectedImageURL = nil
        self.imageValidationError = nil
        self.imageValidationWarning = nil
    }
    
    func browseForImage() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.png, .jpeg, .tiff, .gif, .svg]
        panel.title = "Select Image"
        
        if panel.runModal() == .OK, let selectedURL = panel.url {
            self.selectedImageURL = selectedURL
            self.imageValidationError = nil
        }
    }
    
    private func handleImageSelection(selectedURL: URL, shouldCopy: Bool) -> String? {
        print("[DEBUG] handleImageSelection: shouldCopy=\(shouldCopy), projectRootURL=\(projectRootURL?.path ?? "nil"), currentFileURL=\(currentFileURL?.path ?? "nil")")
        
        var imagePath = selectedURL.path
        
        if shouldCopy, let root = projectRootURL {
            let fileName = selectedURL.lastPathComponent
            let destinationURL = root.appendingPathComponent(fileName)
            
            do {
                if FileManager.default.fileExists(atPath: destinationURL.path) {
                    let timestamp = Int(Date().timeIntervalSince1970)
                    let newFileName = "\(selectedURL.deletingPathExtension().lastPathComponent)_\(timestamp).\(selectedURL.pathExtension)"
                    let newDestinationURL = root.appendingPathComponent(newFileName)
                    try FileManager.default.copyItem(at: selectedURL, to: newDestinationURL)
                    imagePath = newFileName
                } else {
                    try FileManager.default.copyItem(at: selectedURL, to: destinationURL)
                    imagePath = fileName
                }
                
                NotificationCenter.default.post(name: .refreshProjectSidebar, object: projectRootURL ?? currentFileURL)
            } catch {
                print("[ERROR] Failed to copy image: \(error.localizedDescription)")
                if let currentFile = currentFileURL {
                     imagePath = relativePath(from: currentFile.deletingLastPathComponent(), to: selectedURL) ?? selectedURL.path
                }
            }
        } else if let currentFile = currentFileURL {
            let rel = relativePath(from: currentFile.deletingLastPathComponent(), to: selectedURL)
            imagePath = rel ?? selectedURL.path
        }
        
        return imagePath
    }
    
    func generateImageSnippet() -> String {
        var finalPath = pendingImagePath
        if let selectedURL = selectedImageURL {
            // This is a bit tricky for real-time preview since we don't want to copy the file yet.
            // For preview, we'll just show the filename or the original path.
            finalPath = selectedURL.lastPathComponent
        }
        
        if finalPath.isEmpty { return "" }
        
        var params: [String] = []
        params.append("\"\(finalPath)\"")
        
        if imageWidth != "auto" && !imageWidth.isEmpty {
            params.append("width: \(imageWidth)")
        }
        
        if imageHeight != "auto" && !imageHeight.isEmpty {
            params.append("height: \(imageHeight)")
        }
        
        if !imageAlt.isEmpty {
            params.append("alt: \"\(imageAlt)\"")
        }
        
        if imageFit != "contain" {
            params.append("fit: \"\(imageFit)\"")
        }
        
        return "#image(\(params.joined(separator: ", ")))"
    }
    
    func validateImageSettings() {
        imageValidationError = nil
        imageValidationWarning = nil
        
        if selectedImageURL == nil && pendingImagePath.isEmpty {
            imageValidationError = "Please select an image file."
            return
        }
        
        // Validate width
        if !imageWidth.isEmpty && imageWidth != "auto" {
            if !validateTypstLength(imageWidth) {
                imageValidationError = "Invalid width: '\(imageWidth)'. Use auto, %, pt, mm, cm, in."
            }
        }
        
        // Validate height
        if !imageHeight.isEmpty && imageHeight != "auto" {
            if !validateTypstLength(imageHeight) {
                imageValidationError = "Invalid height: '\(imageHeight)'. Use auto, %, pt, mm, cm, in."
            } else if imageHeight.hasSuffix("%") {
                // Layout conflict warning
                imageValidationWarning = "Tip: 100% height often collapses to zero height on pages with auto-size. Consider using fixed units or width: 100% instead."
            }
        }
    }
    
    private func validateTypstLength(_ length: String) -> Bool {
        let trimmed = length.trimmingCharacters(in: .whitespaces)
        if trimmed == "auto" { return true }
        
        // Regex for Typst length: optional number, followed by unit
        // Typst also supports things like 10pt + 50% but we'll stick to basic validation for now.
                let regex = FormattingRegex.typstLength
        let range = NSRange(location: 0, length: trimmed.utf16.count)
        return regex.firstMatch(in: trimmed, options: [], range: range) != nil
    }
    
    func saveImageSnippet() {
        validateImageSettings()
        if imageValidationError != nil { return }
        
        // Final processing (copying file)
         var finalPath = pendingImagePath
         if let selectedURL = selectedImageURL {
             if let path = handleImageSelection(selectedURL: selectedURL, shouldCopy: shouldCopyImages) {
                 finalPath = path
             } else {
                 imageValidationError = "Failed to copy image to project."
                 return
             }
         }
         
         // Re-generate final snippet with correct path
         var params: [String] = []
         params.append("\"\(finalPath)\"")
         
         if imageWidth != "auto" && !imageWidth.isEmpty {
             params.append("width: \(imageWidth)")
         }
         
         if imageHeight != "auto" && !imageHeight.isEmpty {
             params.append("height: \(imageHeight)")
         }
         
         if !imageAlt.isEmpty {
             params.append("alt: \"\(imageAlt)\"")
         }
         
         if imageFit != "contain" {
             params.append("fit: \"\(imageFit)\"")
         }
         
         let snippet: String
         if isMarkdownFile {
             snippet = "![\(imageAlt)](\(finalPath))"
         } else {
             let paramsString = params.joined(separator: ", ")
             snippet = "#image(\(paramsString))"
         }
        
        if let range = currentImageRange {
             insertText(snippet, replacementRange: range)
        } else {
             insertText(snippet)
        }
        
        // Reset state
        showImageEditor = false
        pendingImagePath = ""
        selectedImageURL = nil
        currentImageRange = nil
        imageWidth = "auto"
        imageHeight = "auto"
        imageAlt = ""
        imageFit = "contain"
        imageValidationError = nil
        imageValidationWarning = nil
    }
    
    private func relativePath(from base: URL, to target: URL) -> String? {
        let baseComponents = base.pathComponents
        let targetComponents = target.pathComponents
        
        var commonPrefixCount = 0
        for i in 0..<min(baseComponents.count, targetComponents.count) {
            if baseComponents[i] == targetComponents[i] {
                commonPrefixCount += 1
            } else {
                break
            }
        }
        
        var relComponents = Array(repeating: "..", count: baseComponents.count - commonPrefixCount)
        relComponents.append(contentsOf: targetComponents[commonPrefixCount...])
        
        return relComponents.joined(separator: "/")
    }
    

    
    func openLayoutEditor() {
        self.showLayoutEditor = true
    }

    // --- Outline Functions ---
    
    func openOutlineEditor() {
        let range = selectedRange
        
        // Reset state
        self.currentOutlineRange = nil
        self.outlineTitle = ""
        self.outlineTarget = "Heading"
        self.outlineDepthString = ""
        self.outlineIndent = false
        
        if let info = OutlineDetector.parseOutline(in: sourceCode, at: range.location) {
            self.currentOutlineRange = info.range
            self.outlineTitle = info.title ?? ""
            self.outlineTarget = info.target ?? "Heading"
            if let depth = info.depth {
                self.outlineDepthString = "\(depth)"
            }
            self.outlineIndent = info.indent ?? false
        }
        
        self.showOutlineEditor = true
    }
    
    func insertOutline(title: String, target: String, depth: Int?, indent: Bool?) {
        var params: [String] = []
        
        if !title.isEmpty {
            params.append("title: [\(title)]")
        }
        
        switch target {
        case "Heading":
            // default is heading, no param needed usually, but can be explicit
            // params.append("target: heading")
            break
        case "Figure":
            params.append("target: figure")
        case "Image":
            params.append("target: image")
        case "Custom":
            // If custom, user might want to edit manually, or we add selector logic later
            break
        default:
            break
        }
        
        if let depth = depth, depth > 0 {
            params.append("depth: \(depth)")
        }
        
        if let indent = indent {
            params.append("indent: \(indent)")
        }
        
        let snippet = "#outline(\(params.joined(separator: ", ")))"
        
        let rangeToReplace = currentOutlineRange ?? selectedRange
        
        if rangeToReplace.location != NSNotFound {
            insertText(snippet, replacementRange: rangeToReplace)
        } else {
            insertText(snippet)
        }
        
        showOutlineEditor = false
        updateFormattingState()
    }
    
    // --- Figure Functions ---
    
    func openFigureEditor() {
        let range = selectedRange
        
        // Reset state
        self.currentFigureContent = ""
        self.currentFigureCaption = ""
        self.currentFigureLabel = ""
        self.currentFigureKind = ""
        self.currentFigureSupplement = ""
        self.currentFigureRange = nil
        
        if let info = FormatDetector.parseFigure(in: sourceCode, at: range.location) {
            self.currentFigureRange = info.range
            self.currentFigureContent = info.content
            self.currentFigureCaption = info.caption
            self.currentFigureLabel = info.label
            self.currentFigureKind = info.kind ?? ""
            self.currentFigureSupplement = info.supplement ?? ""
        } else if range.length > 0 {
            if let r = Range(range, in: sourceCode) {
                currentFigureContent = String(sourceCode[r])
            }
        }
        
        self.showFigureEditor = true
    }
    
    func insertFigure(content: String, caption: String, label: String, kind: String?, supplement: String?) {
        if isMarkdownFile {
            let trimmedContent = content.trimmingCharacters(in: .whitespacesAndNewlines)
            var url = trimmedContent
            
            // Try to extract URL from image("...")
            if trimmedContent.hasPrefix("image(") {
                if let startQuote = trimmedContent.firstIndex(of: "\""), let endQuote = trimmedContent.lastIndex(of: "\""), startQuote < endQuote {
                    url = String(trimmedContent[trimmedContent.index(after: startQuote)..<endQuote])
                }
            }
            
            let mdSnippet = "![\(caption)](\(url))"
            let rangeToReplace = currentFigureRange ?? selectedRange
            if rangeToReplace.location != NSNotFound {
                insertText(mdSnippet, replacementRange: rangeToReplace)
            } else {
                insertText(mdSnippet)
            }
            showFigureEditor = false
            updateFormattingState()
            return
        }
        
        var params: [String] = []
        
        // Content: If it starts with a function call like image( or table(, don't wrap in []
        let trimmedContent = content.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedContent.hasPrefix("image(") || trimmedContent.hasPrefix("table(") || trimmedContent.hasPrefix("grid(") || trimmedContent.hasPrefix("[") {
            params.append(trimmedContent)
        } else {
            params.append("[\(trimmedContent)]")
        }
        
        if !caption.isEmpty {
            params.append("caption: [\(caption)]")
        }
        
        if let kind = kind, !kind.isEmpty {
             params.append("kind: \"\(kind)\"")
        }
        
        if let supplement = supplement, !supplement.isEmpty {
            params.append("supplement: [\(supplement)]")
        }
        
        var snippet = "#figure(\(params.joined(separator: ", ")))"
        
        if !label.isEmpty {
            snippet += " <\(label)>"
        }
        
        let rangeToReplace = currentFigureRange ?? selectedRange
        if rangeToReplace.location != NSNotFound {
             insertText(snippet, replacementRange: rangeToReplace)
        } else {
             insertText(snippet)
        }
        
        showFigureEditor = false
        updateFormattingState()
    }
    
    // --- External Data Functions ---
    
    func openExternalDataEditor() {
        self.showExternalDataEditor = true
    }
    
    // --- Block Functions ---
    
    func openBlockEditor() {
        let range = selectedRange
        
        // Reset state
        self.currentBlockRange = nil
        self.blockFill = ""
        self.blockInset = ""
        self.blockRadius = ""
        self.blockWidth = ""
        self.blockStroke = ""
        self.blockContent = ""
        
        if let info = FormatDetector.parseBlock(in: sourceCode, at: range.location) {
            self.currentBlockRange = info.range
            self.blockFill = info.fill ?? ""
            self.blockInset = info.inset ?? ""
            self.blockRadius = info.radius ?? ""
            self.blockWidth = info.width ?? ""
            self.blockStroke = info.stroke ?? ""
            self.blockContent = info.content
        } else if range.length > 0 {
            if let r = Range(range, in: sourceCode) {
                blockContent = String(sourceCode[r])
            }
        }
        
        self.showBlockEditor = true
    }
    
    func insertBlock(fill: String, inset: String, radius: String, width: String, stroke: String, content: String) {
        var params: [String] = []
        
        if !fill.isEmpty { params.append("fill: \(fill)") }
        if !inset.isEmpty { params.append("inset: \(inset)") }
        if !radius.isEmpty { params.append("radius: \(radius)") }
        if !width.isEmpty { params.append("width: \(width)") }
        if !stroke.isEmpty { params.append("stroke: \(stroke)") }
        
        let trimmedContent = content.trimmingCharacters(in: .whitespacesAndNewlines)
        let body = trimmedContent.isEmpty ? "[]" : (trimmedContent.hasPrefix("[") ? trimmedContent : "[\(trimmedContent)]")
        
        let paramStr = params.isEmpty ? "" : "(\(params.joined(separator: ", ")))"
        let snippet = "#block\(paramStr)\(body)"
        
        let rangeToReplace = currentBlockRange ?? selectedRange
        if rangeToReplace.location != NSNotFound {
            insertText(snippet, replacementRange: rangeToReplace)
        } else {
            insertText(snippet)
        }
        
        showBlockEditor = false
        updateFormattingState()
    }
    
    // --- Grid Functions ---
    
    func openGridEditor() {
        let range = selectedRange
        
        // Reset state
        self.currentGridRange = nil
        self.gridColumns = ""
        self.gridGutter = ""
        self.gridCells = []
        
        if let info = FormatDetector.parseGrid(in: sourceCode, at: range.location) {
            self.currentGridRange = info.range
            self.gridColumns = info.columns ?? ""
            self.gridGutter = info.gutter ?? ""
            self.gridCells = info.cells
        }
        
        self.showGridEditor = true
    }
    
    func insertGrid(columns: String, gutter: String, cells: [String]) {
        var params: [String] = []
        
        if !columns.isEmpty { params.append("columns: \(columns)") }
        if !gutter.isEmpty { params.append("gutter: \(gutter)") }
        
        let cellsContent = cells.map { cell in
            let trimmed = cell.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.hasPrefix("[") || trimmed.hasPrefix("#") ? trimmed : "[\(trimmed)]"
        }.joined(separator: ", ")
        
        let paramStr = params.isEmpty ? "" : "(\(params.joined(separator: ", ")))"
        let snippet = "#grid(\n  \(paramStr)\(paramStr.isEmpty ? "" : ",\n  ")\(cellsContent)\n)"
        
        let rangeToReplace = currentGridRange ?? selectedRange
        if rangeToReplace.location != NSNotFound {
            insertText(snippet, replacementRange: rangeToReplace)
        } else {
            insertText(snippet)
        }
        
        showGridEditor = false
        updateFormattingState()
    }
    
    func insertExternalData(filePath: String, type: String, variableName: String?) {
        // e.g. #let data = json("data.json")
        // type: json, csv, xml, yaml, toml
        // filePath: relative or absolute... we should try to make it relative if possible or just use what is given
        
        let pathStr: String
        // If we have a project root, try to make relative
        if let root = projectRootURL, let fileURL = URL(string: filePath) ?? URL(string: "file://" + filePath) {
             pathStr = relativePath(from: root, to: fileURL) ?? filePath
        } else {
             pathStr = filePath
        }
        
        let command = type.lowercased()
        let loadCmd = "\(command)(\"\(pathStr)\")"
        
        let snippet: String
        if let varName = variableName, !varName.isEmpty {
            snippet = "#let \(varName) = \(loadCmd)"
        } else {
            snippet = "#\(loadCmd)"
        }
        
        insertText(snippet)
        showExternalDataEditor = false
    }
    
    // --- List Functions ---
    
    enum ListType {
        case bullet, number, description
        
                private static let bulletRegex = try! NSRegularExpression(pattern: #"^([-*])\s+"#)
        private static let numberRegex = try! NSRegularExpression(pattern: #"^(?:\+|\d+\.)\s+"#)
        private static let descriptionRegex = try! NSRegularExpression(pattern: #"^/\s+"#)

        var targetRegex: NSRegularExpression {
            switch self {
            case .bullet: return Self.bulletRegex
            case .number: return Self.numberRegex
            case .description: return Self.descriptionRegex
            }
        }
        
        func defaultPrefix(isMarkdown: Bool) -> String {
            switch self {
            case .bullet: return "- "
            case .number: return isMarkdown ? "1. " : "+ "
            case .description: return "/ "
            }
        }
    }

    func toggleBulletList() {
        toggleListMode(.bullet)
    }
    
    func toggleNumberList() {
        toggleListMode(.number)
    }
    
    func toggleDescriptionList() {
        toggleListMode(.description)
    }
    
    /// Pure text transformation for toggling list mode on a block of text.
    /// Handles multiline selection, single-line with content, and list type conversion.
    /// Returns the original text unchanged if no effective lines are found.
    /// Pure text transformation for promoting or demoting Markdown/Typst headings.
    /// Handles multiline selection and single-line with content.
    nonisolated static func transformHeadingLevel(
        text: String,
        delta: Int,
        isMarkdown: Bool
    ) -> String {
        guard delta != 0, !text.isEmpty else { return text }

        // 1. Cache the regular expressions so they are only compiled once
        struct RegexCache {
            static let markdown = try! NSRegularExpression(pattern: #"^(\s*)(#+)(\s*)(.*)$"#, options: [])
            static let typst = try! NSRegularExpression(pattern: #"^(\s*)(=+)(\s*)(.*)$"#, options: [])
        }
        
        let marker = isMarkdown ? "#" : "="
        let headingRegex = isMarkdown ? RegexCache.markdown : RegexCache.typst
        
        let trailingNewline = text.hasSuffix("\n")
        var lines = text.components(separatedBy: .newlines)
        if trailingNewline { lines.removeLast() }

        var transformed: [String] = []
        
        for line in lines {
            let nsLine = line as NSString
            let fullRange = NSRange(location: 0, length: nsLine.length)
            
            if let match = headingRegex.firstMatch(in: line, options: [], range: fullRange) {
                let leadingWhitespace = nsLine.substring(with: match.range(at: 1))
                let existingMarker = nsLine.substring(with: match.range(at: 2))
                let spacing = nsLine.substring(with: match.range(at: 3))
                let content = nsLine.substring(with: match.range(at: 4))

                let currentLevel = existingMarker.count
                let nextLevel = currentLevel + delta

                if nextLevel <= 0 {
                    // Demoted below level 1: remove heading markers and spacing
                    transformed.append(leadingWhitespace + content)
                } else {
                    // Adjust marker count
                    let markerText = String(repeating: marker, count: nextLevel)
                    transformed.append(leadingWhitespace + markerText + spacing + content)
                }
            } else {
                // Line doesn't match a heading. 
                // Note: If you want to promote normal text to level 1, add logic here.
                transformed.append(line)
            }
        }

        var replacement = transformed.joined(separator: "\n")
        if trailingNewline { replacement += "\n" }
        
        return replacement
    }

    nonisolated static func transformListToggle(
        text: String,
        type: ListType,
        isMarkdown: Bool
    ) -> String {
        let targetPrefix = type.defaultPrefix(isMarkdown: isMarkdown)
                let targetRegex = type.targetRegex
        let allListRegex = FormattingRegex.allList
        let wsRegex = FormattingRegex.whitespace

        let hadTrailingNewline = text.hasSuffix("\n")
        var lineStrings = text.components(separatedBy: .newlines)
        if hadTrailingNewline { lineStrings.removeLast() }

        let headingRegex = FormattingRegex.heading

        struct LineInfo {
            let headingPrefix: String
            let leadingWhitespace: String
            let existingListPrefix: String?
            let contentAfterListPrefix: String
            let isTargetPrefix: Bool
            let isBlank: Bool
        }

        var infos: [LineInfo] = []
        for line in lineStrings {
            var headingPrefix = ""
            var leadingWS = ""
            var remaining = line

            if let match = headingRegex.firstMatch(in: remaining, options: [], range: NSRange(location: 0, length: remaining.utf16.count)) {
                headingPrefix = (remaining as NSString).substring(with: match.range)
                remaining = (remaining as NSString).substring(from: match.range.length)
            }

            let nsRemainingBeforeWS = remaining as NSString
            if let wsMatch = wsRegex.firstMatch(in: remaining, options: [], range: NSRange(location: 0, length: nsRemainingBeforeWS.length)) {
                leadingWS = nsRemainingBeforeWS.substring(with: wsMatch.range)
                remaining = nsRemainingBeforeWS.substring(from: wsMatch.range.length)
            }

            var existingPrefix: String? = nil
            var isTarget = false
            let nsRemaining = remaining as NSString
            if let match = allListRegex.firstMatch(in: remaining, options: [], range: NSRange(location: 0, length: nsRemaining.length)) {
                existingPrefix = nsRemaining.substring(with: match.range)
                remaining = nsRemaining.substring(from: match.range.length)

                if targetRegex.firstMatch(in: existingPrefix!, options: [], range: NSRange(location: 0, length: existingPrefix!.utf16.count)) != nil {
                    isTarget = true
                }
            }

            let isBlank = remaining.trimmingCharacters(in: .whitespaces).isEmpty
            infos.append(LineInfo(
                headingPrefix: headingPrefix,
                leadingWhitespace: leadingWS,
                existingListPrefix: existingPrefix,
                contentAfterListPrefix: remaining,
                isTargetPrefix: isTarget,
                isBlank: isBlank
            ))
        }

        // Lines with content OR an existing list prefix participate in toggle decisions.
        // Truly blank lines (no prefix, no content) are skipped.
        let effectiveInfos = infos.filter { !$0.isBlank || $0.existingListPrefix != nil }
        if effectiveInfos.isEmpty { return text }

        let allHaveTarget = effectiveInfos.allSatisfy { $0.isTargetPrefix }

        var newLines: [String] = []
        for info in infos {
            if info.isBlank && info.existingListPrefix == nil {
                newLines.append(info.headingPrefix + info.leadingWhitespace + info.contentAfterListPrefix)
                continue
            }

            var newLine = info.headingPrefix + info.leadingWhitespace
            if allHaveTarget {
                newLine += info.contentAfterListPrefix
            } else {
                newLine += targetPrefix + info.contentAfterListPrefix
            }
            newLines.append(newLine)
        }

        var replacement = newLines.joined(separator: "\n")
        if hadTrailingNewline { replacement += "\n" }
        return replacement
    }

    private func toggleListMode(_ type: ListType) {
        let range = selectedRange
        guard Range(range, in: sourceCode) != nil else { return }

        let targetPrefix = type.defaultPrefix(isMarkdown: isMarkdownFile)
                let targetRegex = type.targetRegex
        let allListRegex = FormattingRegex.allList
        let wsRegex = FormattingRegex.whitespace

        let nsText = sourceCode as NSString
        let lineRange = nsText.lineRange(for: range)
        let lineContent = nsText.substring(with: lineRange)

        let hadTrailingNewline = lineContent.hasSuffix("\n")
        let isSingleLineRepresentation = !lineContent.dropLast(hadTrailingNewline ? 1 : 0).contains("\n")
        let trimmed = lineContent.trimmingCharacters(in: .whitespacesAndNewlines)

        // Single-line cursor-positioning cases: empty line or prefix-only line.
        // Everything else (multiline, single-line with content) delegates to
        // transformListToggle which handles conversion, toggle-off, and indentation.
        if isSingleLineRepresentation {
            let nsContent = lineContent as NSString

            var leadingWS = ""
            if let wsMatch = wsRegex.firstMatch(in: lineContent, options: [], range: NSRange(location: 0, length: nsContent.length)) {
                leadingWS = nsContent.substring(with: wsMatch.range)
            }
            let afterWS = nsContent.substring(from: (leadingWS as NSString).length)
            let nsAfterWS = afterWS as NSString

            if let match = allListRegex.firstMatch(in: afterWS, options: [], range: NSRange(location: 0, length: nsAfterWS.length)) {
                let existingPrefix = nsAfterWS.substring(with: match.range)
                let textAfter = nsAfterWS.substring(from: match.range.length).trimmingCharacters(in: .whitespacesAndNewlines)

                if textAfter.isEmpty {
                    let wsLen = (leadingWS as NSString).length
                    if targetRegex.firstMatch(in: existingPrefix, options: [], range: NSRange(location: 0, length: existingPrefix.utf16.count)) != nil {
                        let newText = leadingWS + (hadTrailingNewline ? "\n" : "")
                        let newCursor = NSRange(location: lineRange.location + wsLen, length: 0)
                        insertText(newText, replacementRange: lineRange, newCursorRange: newCursor)
                    } else {
                        let newText = leadingWS + targetPrefix + (hadTrailingNewline ? "\n" : "")
                        let newCursor = NSRange(location: lineRange.location + wsLen + targetPrefix.utf16.count, length: 0)
                        insertText(newText, replacementRange: lineRange, newCursorRange: newCursor)
                    }
                    updateFormattingState()
                    return
                }
            } else if trimmed.isEmpty {
                let newText = targetPrefix + (hadTrailingNewline ? "\n" : "")
                let newCursor = NSRange(location: lineRange.location + targetPrefix.utf16.count, length: 0)
                insertText(newText, replacementRange: lineRange, newCursorRange: newCursor)
                updateFormattingState()
                return
            }
        }

        let replacement = Self.transformListToggle(
            text: lineContent,
            type: type,
            isMarkdown: isMarkdownFile
        )
        insertText(replacement, replacementRange: lineRange)
        updateFormattingState()
    }

    func showFindPanel() {
        // 1. Pre-populate find text from selection
        let selectedText = (sourceCode as NSString).substring(with: selectedRange)
        if !selectedText.isEmpty && !selectedText.contains("\n") {
             editorState.findText = selectedText
        }

        // 2. Show the native panel
        editorState.findPanelVisible = true
    }

    /// Reveals a file-and-line once that file's content has loaded. Used by
    /// Find in Project: the caller sets the sidebar selection (which starts
    /// the load), and the reveal must wait for the loaded text or it would
    /// scroll an old document.
    ///
    /// When `url` is already open, the reveal happens immediately.
    func openFileAtLine(_ url: URL, line: Int) {
        pendingRevealLine = (url.resolvingSymlinksInPath().standardizedFileURL, line)
        if currentFileURL?.resolvingSymlinksInPath().standardizedFileURL
            == url.resolvingSymlinksInPath().standardizedFileURL,
           !hasUnsavedChanges {
            revealPendingLine()
        }
    }

    /// A request to open the Find in Project panel, posted to the sidebar
    /// view (which owns the panel's state) via the same route the sidebar's
    /// own button uses. The notification pattern keeps the controller free
    /// of a reference into the view tree.
    @Published var findInProjectRequested = false

    /// Marks Find in Project as requested: the sidebar view observes this
    /// and shows the panel (and focuses its field).
    func requestFindInProject() {
        findInProjectRequested.toggle()
    }

    /// A file-and-line to reveal once that file's content has loaded.
    private var pendingRevealLine: (url: URL, line: Int)?

    /// Reveals the pending line when its file is loaded; harmless no-op
    /// otherwise. Called after `loadFile` updates `sourceCode`.
    func revealPendingLine() {
        guard let pending = pendingRevealLine,
              let current = currentFileURL,
              current.resolvingSymlinksInPath().standardizedFileURL == pending.url else { return }
        pendingRevealLine = nil
        goToLine(max(pending.line, 1))
    }

    
    /// Helper to unwrap optional values inside Any
    private func unwrap(_ any: Any) -> Any? {
        let mirror = Mirror(reflecting: any)
        if mirror.displayStyle != .optional {
            return any
        }
        
        if mirror.children.count == 0 { return nil }
        return mirror.children.first!.value
    }
    
    func wrapSelection(prefix: String, suffix: String) {
        let range = selectedRange

        if range.length == 0 {
            // Insert markers and place cursor in between. Use UTF-16 offset for the cursor
            // (NSRange uses UTF-16), clamped to document length to stay valid.
            let cursorLoc = max(0, min(range.location + (prefix as NSString).length, (sourceCode as NSString).length))
            let newCursor = NSRange(location: cursorLoc, length: 0)
            insertText(prefix + suffix, replacementRange: range, newCursorRange: newCursor)
        } else {
            // Surround selection
            let nsText = sourceCode as NSString
            if range.location != NSNotFound && range.location + range.length <= nsText.length {
                let selectedText = nsText.substring(with: range)
                let newText = prefix + selectedText + suffix
                insertText(newText, replacementRange: range)
            }
        }
    }
    
    /// Assigns a `@Published` property only when its value actually changes, so we
    /// don't fire `objectWillChange` (which invalidates every observing SwiftUI
    /// view, e.g. the large ContentView) when the formatting state is unchanged.
    private func publishIfChanged<T: Equatable>(_ keyPath: ReferenceWritableKeyPath<EditorController, T>, _ newValue: T) {
        if self[keyPath: keyPath] != newValue {
            self[keyPath: keyPath] = newValue
        }
    }

    func updateFormattingState() {
        let range = selectedRange
        let text = sourceCode
        let isMarkdown = self.isMarkdownFile

        // Defer publishing off the current view-update cycle ("Publishing changes
        // from within view updates is not allowed"). Each property is only written
        // when it actually changed (publishIfChanged) to avoid needless SwiftUI
        // invalidation on every cursor move.
        DispatchQueue.main.async {
            self.publishIfChanged(\.isBoldActive, FormatDetector.findBoldRange(in: text, at: range.location, isMarkdown: isMarkdown) != nil)
            self.publishIfChanged(\.isItalicActive, FormatDetector.findItalicRange(in: text, at: range.location, isMarkdown: isMarkdown) != nil)
            self.publishIfChanged(\.isUnderlineActive, FormatDetector.findUnderlineRange(in: text, at: range.location) != nil)
            self.publishIfChanged(\.isHighlightActive, FormatDetector.findHighlightRange(in: text, at: range.location) != nil)
            self.publishIfChanged(\.isStrikeActive, FormatDetector.findStrikeRange(in: text, at: range.location) != nil)
            self.publishIfChanged(\.isTextColorActive, FormatDetector.findTextColorRange(in: text, at: range.location) != nil)
            self.publishIfChanged(\.isCodeActive, FormatDetector.findCodeRange(in: text, at: range.location) != nil)
            self.publishIfChanged(\.isLinkActive, FormatDetector.findLinkRange(in: text, at: range.location) != nil)
            self.publishIfChanged(\.isQuoteActive, FormatDetector.findQuoteRange(in: text, at: range.location) != nil)
            self.publishIfChanged(\.isCodeBlockActive, FormatDetector.findCodeBlockRange(in: text, at: range.location) != nil)
            self.publishIfChanged(\.isSubscriptActive, FormatDetector.findSubscriptRange(in: text, at: range.location) != nil)
            self.publishIfChanged(\.isSuperscriptActive, FormatDetector.findSuperscriptRange(in: text, at: range.location) != nil)

            self.publishIfChanged(\.isTitleActive, FormatDetector.detectIsTitle(in: text, at: range.location))
            self.publishIfChanged(\.currentHeadingLevel, FormatDetector.detectHeadingLevel(in: text, at: range.location))

            self.publishIfChanged(\.isEquationActive, EquationDetector.findEquationRange(in: text, at: range.location) != nil)
            self.publishIfChanged(\.isTableActive, TableDetector.findTableRange(in: text, at: range.location) != nil)
            self.publishIfChanged(\.isImageActive, ImageDetector.findImageRange(in: text, at: range.location) != nil)
            self.publishIfChanged(\.isBibliographyActive, BibliographyDetector.findBibliographyRange(in: text, at: range.location) != nil)
            self.publishIfChanged(\.isOutlineActive, OutlineDetector.findOutlineRange(in: text, at: range.location) != nil)

            self.publishIfChanged(\.isBulletListActive, FormatDetector.isBulletListActive(in: text, at: range.location))
            self.publishIfChanged(\.isNumberListActive, FormatDetector.isNumberListActive(in: text, at: range.location))
            self.publishIfChanged(\.isDescriptionListActive, FormatDetector.isDescriptionListActive(in: text, at: range.location))
            self.publishIfChanged(\.isFootnoteActive, FormatDetector.findFootnoteRange(in: text, at: range.location) != nil)
            self.publishIfChanged(\.isPageBreakActive, FormatDetector.findPageBreakRange(in: text, at: range.location) != nil)
            self.publishIfChanged(\.isHorizontalLineActive, FormatDetector.findHorizontalLineRange(in: text, at: range.location) != nil)
            self.publishIfChanged(\.isFigureActive, FormatDetector.findFigureRange(in: text, at: range.location) != nil)
            self.publishIfChanged(\.isScopedBlockActive, FormatDetector.findScopedBlockRange(in: text, at: range.location) != nil)
            self.publishIfChanged(\.isBlockActive, FormatDetector.findBlockRange(in: text, at: range.location) != nil)
            self.publishIfChanged(\.isGridActive, FormatDetector.findGridRange(in: text, at: range.location) != nil)
            self.publishIfChanged(\.isTagActive, FormatDetector.findTagRange(in: text, at: range.location) != nil)
        }
    }

    /// Debounced entry point used by the high-frequency selection-change callback.
    /// Coalesces rapid cursor movements so `updateFormattingState` runs at most
    /// once the caret has settled for 150ms instead of on every selection change, so
    /// it stays out of the way while typing. Discrete programmatic edits still call
    /// `updateFormattingState` directly for immediate toolbar state.
    private var formattingUpdateWorkItem: DispatchWorkItem?
    func scheduleFormattingUpdate() {
        formattingUpdateWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.updateFormattingState()
        }
        formattingUpdateWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: item)
    }
    
    // --- Smart Text Selection ---
    
    private var smartSelectionWorkItem: DispatchWorkItem?
    private var smartSelectionTimer: Timer?
    private var smartSelectionProgressLayer: CAShapeLayer?
    
    func scheduleSmartSelection() {
        smartSelectionWorkItem?.cancel()
        smartSelectionTimer?.invalidate()
        smartSelectionProgressLayer?.removeFromSuperlayer()
        smartSelectionProgressLayer = nil

        // Skip while a programmatic change is in flight — otherwise every paste or
        // snippet insert would arm the expansion countdown against the edit's
        // post-insert selection.
        guard !isApplyingProgrammaticChange else { return }

        let range = selectedRange
        guard range.length > 0 else { return }

        let nsText = sourceCode as NSString
        guard range.isValid(inDocumentOfLength: nsText.length) else { return }

        var expandedRange = range

        let searchRangeStart = max(0, range.location - 100)
        let searchRangeEnd = min(nsText.length, NSMaxRange(range) + 100)
        let searchRange = NSRange(location: searchRangeStart, length: searchRangeEnd - searchRangeStart)
            .clampedToDocument(nsText.length)
        guard searchRange.length > 0 else { return }

        nsText.enumerateSubstrings(in: searchRange, options: .byWords) { _, wordRange, _, _ in
            if NSIntersectionRange(range, wordRange).length > 0 {
                // Check start boundary intersection
                if range.location > wordRange.location && range.location < NSMaxRange(wordRange) {
                    let overlap = NSMaxRange(wordRange) - range.location
                    let percent = Double(overlap) / Double(wordRange.length)
                    let shouldExpand = (wordRange.length <= 3 && (wordRange.length - overlap) <= 1) || percent > 0.70
                    if shouldExpand {
                        expandedRange.location = min(expandedRange.location, wordRange.location)
                        expandedRange.length = NSMaxRange(range) - expandedRange.location
                    }
                }

                // Check end boundary intersection
                let currentMax = NSMaxRange(range)
                if currentMax > wordRange.location && currentMax < NSMaxRange(wordRange) {
                    let overlap = currentMax - wordRange.location
                    let percent = Double(overlap) / Double(wordRange.length)
                    let shouldExpand = (wordRange.length <= 3 && (wordRange.length - overlap) <= 1) || percent > 0.70
                    if shouldExpand {
                        expandedRange.length = NSMaxRange(wordRange) - expandedRange.location
                    }
                }
            }
        }

        guard expandedRange != range else { return }

        // Wait for the selection to settle before arming the ring + countdown.
        // This callback fires on every selection change (~60Hz while dragging out a
        // selection), and the previous implementation started the 50Hz animation
        // timer immediately each time — tearing down and recreating the timer and
        // progress layer on every mouse move. Debouncing means the ring only appears
        // once the user has paused with a stable selection. Any selection change
        // re-enters this function, whose teardown at the top cancels the pending
        // work item and any running countdown.
        let workItem = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            // Re-check the selection is still exactly what we computed against.
            guard self.selectedRange == range else { return }
            self.armSmartSelectionRing(from: range, expandingTo: expandedRange)
        }
        smartSelectionWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: workItem)
    }

    /// Draws the progress ring and starts the countdown that expands the selection.
    private func armSmartSelectionRing(from range: NSRange, expandingTo expandedRange: NSRange) {
        // Draw the progress ring
        if let tvc = textViewController, let layout = tvc.textView.layoutManager {
            if let rect = layout.rectForOffset(NSMaxRange(range)) {
                let shape = CAShapeLayer()
                let radius: CGFloat = 6.0
                let center = CGPoint(x: rect.maxX + radius + 4, y: rect.midY)

                let path = CGMutablePath()
                path.addArc(center: center, radius: radius, startAngle: -.pi/2, endAngle: .pi * 1.5, clockwise: false)
                shape.path = path

                shape.strokeColor = NSColor.controlAccentColor.cgColor
                shape.fillColor = NSColor.clear.cgColor
                shape.lineWidth = 2.0
                shape.strokeEnd = 0.0

                tvc.textView.layer?.addSublayer(shape)
                smartSelectionProgressLayer = shape
            }
        }

        let duration = 0.8
        let interval = 0.02
        var elapsed = 0.0

        smartSelectionTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] t in
            guard let self = self else { t.invalidate(); return }
            elapsed += interval

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            self.smartSelectionProgressLayer?.strokeEnd = CGFloat(min(elapsed / duration, 1.0))
            CATransaction.commit()

            if elapsed >= duration {
                t.invalidate()
                self.smartSelectionProgressLayer?.removeFromSuperlayer()
                self.smartSelectionProgressLayer = nil
                self.performSmartSelectionExpansion(to: expandedRange)
            }
        }
    }
    
    private func performSmartSelectionExpansion(to expandedRange: NSRange) {
        guard let textView = textViewController?.textView else { return }
        let currentRange = textView.selectedRange()
        
        if expandedRange != currentRange {
            textViewController?.setCursorPositions([.init(range: expandedRange)], scrollToVisible: false)
            textView.selectionManager.setSelectedRange(expandedRange)
        }
    }
    
    // --- Tag Editor Functions ---
    
    func openTagEditor() {
        let range = selectedRange
        
        // Reset state
        self.tagLabel = ""
        self.currentTagRange = nil
        
        if let tagRange = FormatDetector.findTagRange(in: sourceCode, at: range.location) {
            self.currentTagRange = tagRange
            let nsString = sourceCode as NSString
            let fullTag = nsString.substring(with: tagRange)
            if fullTag.hasPrefix("<") && fullTag.hasSuffix(">") {
                self.tagLabel = String(fullTag.dropFirst().dropLast())
            }
        }
        
        self.showTagEditor = true
    }
    
    func insertTag(label: String) {
        let newLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !newLabel.isEmpty else { return }
        
        let newContent = "<\(newLabel)>"
        insertText(newContent, replacementRange: currentTagRange)
    }
    
    // --- Footnote Editor Functions ---
    
    func openFootnoteEditor() {
        let range = selectedRange
        
        // Reset state
        self.footnoteBody = ""
        self.footnoteNumbering = "1"
        self.currentFootnoteRange = nil
        
        if let info = FormatDetector.parseFootnote(in: sourceCode, at: range.location) {
            self.currentFootnoteRange = info.range
            self.footnoteBody = info.body
            self.footnoteNumbering = info.numbering ?? "1"
        }
        
        self.showFootnoteEditor = true
    }
    
    func insertFootnote(body: String, numbering: String? = nil) {
        var params: [String] = []
        if let numbering = numbering, !numbering.isEmpty, numbering != "1" {
            params.append("numbering: \"\(numbering)\"")
        }
        
        let paramPart = params.isEmpty ? "" : "(\(params.joined(separator: ", ")))"
        let snippet = "#footnote\(paramPart)[\(body)]"
        
        let rangeToReplace = currentFootnoteRange ?? selectedRange
        
        if rangeToReplace.location != NSNotFound {
            insertText(snippet, replacementRange: rangeToReplace)
        } else {
            insertText(snippet)
        }
        
        showFootnoteEditor = false
        updateFormattingState()
    }
    
    // --- Heading Actions ---
    func setHeadingLevel(_ level: Int) {
        let range = selectedRange
        let nsText = sourceCode as NSString
        let lineRange = nsText.lineRange(for: range)
        let lineContent = nsText.substring(with: lineRange)
        
        let hadTrailingNewline = lineContent.hasSuffix("\n")
        let isSingleLineRepresentation = (lineRange.length > 0)
        
        let markerChar = isMarkdownFile ? "#" : "="
        
        let isMarkerOnly = FormattingRegex.markerOnly.firstMatch(in: lineContent, options: [], range: NSRange(0..<lineContent.utf16.count)) != nil
        let isEmptyLine = lineContent.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines).isEmpty
        
        if isSingleLineRepresentation && (isEmptyLine || isMarkerOnly) {
            if level > 0 {
                // ✅ FIXED: Use markerChar instead of "="
                let prefix = String(repeating: markerChar, count: level) + " "
                let newText = prefix + (hadTrailingNewline ? "\n" : "")
                let newCursor = NSRange(location: lineRange.location + prefix.utf16.count, length: 0)
                insertText(newText, replacementRange: lineRange, newCursorRange: newCursor)
            } else {
                // Remove heading marker/Body mode
                let newText = hadTrailingNewline ? "\n" : ""
                let newCursor = NSRange(location: lineRange.location, length: 0)
                insertText(newText, replacementRange: lineRange, newCursorRange: newCursor)
            }
            updateFormattingState()
            return
        }
        
        // --- Multiline selection or non-empty line ---
        var lines = lineContent.components(separatedBy: CharacterSet.newlines)
        if hadTrailingNewline { lines.removeLast() }
        
        let regex = FormattingRegex.heading
        
        var newLines: [String] = []
        
        // Check if we need to remove existing heading markers from ALL lines (if toggle off or changing level)
        // We strip any leading prefix from all lines, then add new level if > 0
        for line in lines {
            // Skip purely blank lines within a selection
            if line.trimmingCharacters(in: CharacterSet.whitespaces).isEmpty {
                newLines.append(line)
                continue
            }
            
            var content = line
            // Remove existing prefix if any
            if let match = regex.firstMatch(in: line, options: [], range: NSRange(location: 0, length: line.utf16.count)) {
                content = String(line.dropFirst(match.range.length))
            }
            
            // Remove title if existing
            if let match = FormattingRegex.title.firstMatch(in: content, options: [], range: NSRange(location: 0, length: content.utf16.count)) {
                if let r = Range(match.range(at: 1), in: content) {
                    content = String(content[r])
                }
            }
            
            if level > 0 {
                let prefix = String(repeating: markerChar, count: level) + " "
                newLines.append(prefix + content)
            } else {
                newLines.append(content)
            }
        }
        
        var replacement = newLines.joined(separator: "\n")
        if hadTrailingNewline { replacement += "\n" }
        
        insertText(replacement, replacementRange: lineRange)
        updateFormattingState()
    }
    
    func promoteHeadingSelection() {
        let range = selectedRange
        let nsText = sourceCode as NSString
        let lineRange = nsText.lineRange(for: range)
        let lineContent = nsText.substring(with: lineRange)
        let replacement = Self.transformHeadingLevel(text: lineContent, delta: 1, isMarkdown: isMarkdownFile)
        insertText(replacement, replacementRange: lineRange)
        updateFormattingState()
    }

    func demoteHeadingSelection() {
        let range = selectedRange
        let nsText = sourceCode as NSString
        let lineRange = nsText.lineRange(for: range)
        let lineContent = nsText.substring(with: lineRange)
        let replacement = Self.transformHeadingLevel(text: lineContent, delta: -1, isMarkdown: isMarkdownFile)
        insertText(replacement, replacementRange: lineRange)
        updateFormattingState()
    }

    func setTitle() {
        let range = selectedRange
        let nsText = sourceCode as NSString
        let lineRange = nsText.lineRange(for: range)
        let lineContent = nsText.substring(with: lineRange)
        
        let hadTrailingNewline = lineContent.hasSuffix("\n")
        var content = lineContent.trimmingCharacters(in: .whitespacesAndNewlines)
        
        if content.isEmpty {
            let snippet = "#title[]" + (hadTrailingNewline ? "\n" : "")
            let newCursor = NSRange(location: lineRange.location + 7, length: 0)
            insertText(snippet, replacementRange: lineRange, newCursorRange: newCursor)
            updateFormattingState()
            return
        }
        
        // If already a title, remove it (toggle)
        if let titleRange = FormatDetector.findTitleRange(in: sourceCode, at: range.location) {
            // Basic unwrapping: find text inside []
            let fullSnippet = nsText.substring(with: titleRange)
            if let start = fullSnippet.firstIndex(of: "["), let end = fullSnippet.lastIndex(of: "]") {
                let inside = String(fullSnippet[fullSnippet.index(after: start)..<end])
                insertText(inside, replacementRange: titleRange)
            }
            updateFormattingState()
            return
        }
        
        // If it's a heading, strip the marker
        if let match = FormattingRegex.heading.firstMatch(in: content, options: [], range: NSRange(location: 0, length: content.utf16.count)) {
            content = String(content.dropFirst(match.range.length))
        }
        
        let snippet = "#title[\(content)]" + (hadTrailingNewline ? "\n" : "")
        insertText(snippet, replacementRange: lineRange)
        updateFormattingState()
    }
    
    // --- Formatting Actions ---
     
    func toggleBold() {
        let range = selectedRange
        if let boldRange = FormatDetector.findBoldRange(in: sourceCode, at: range.location, isMarkdown: isMarkdownFile) {
            let nsText = sourceCode as NSString
            if boldRange.location + boldRange.length <= nsText.length {
                let snippet = nsText.substring(with: boldRange)
                let prefixLen = (snippet.hasPrefix("**") || snippet.hasPrefix("__")) ? 2 : 1
                
                unwrapFormatting(range: boldRange, prefixLen: prefixLen, suffixLen: prefixLen)
                showStatus("Removed Bold")
                updateFormattingState()
                return
            }
        }
        
        let marker = isMarkdownFile ? "**" : "*"
        wrapSelection(prefix: marker, suffix: marker)
        showStatus("Applied Bold")
        updateFormattingState()
    }
    
    func toggleItalic() {
        let range = selectedRange
        if let italicRange = FormatDetector.findItalicRange(in: sourceCode, at: range.location, isMarkdown: isMarkdownFile) {
            let nsText = sourceCode as NSString
            if italicRange.location + italicRange.length <= nsText.length {
                let prefixLen = 1 // Both Markdown (*) and Typst (_) use 1 character
                
                unwrapFormatting(range: italicRange, prefixLen: prefixLen, suffixLen: prefixLen)
                showStatus("Removed Italic")
                updateFormattingState()
                return
            }
        }
        
        let marker = isMarkdownFile ? "*" : "_"
        wrapSelection(prefix: marker, suffix: marker)
        showStatus("Applied Italic")
        updateFormattingState()
    }
    
    func toggleUnderline() {
        let range = selectedRange
        if let underlineRange = FormatDetector.findUnderlineRange(in: sourceCode, at: range.location) {
            let snippet = (sourceCode as NSString).substring(with: underlineRange)
            if snippet.hasPrefix("<u>") {
                unwrapFormatting(range: underlineRange, prefixLen: 3, suffixLen: 4)
            } else {
                unwrapBracketedFormatting(range: underlineRange, prefixRegex: FormattingRegex.unwrapUnderline)
            }
        } else {
            if isMarkdownFile {
                wrapSelection(prefix: "<u>", suffix: "</u>")
            } else {
                wrapSelection(prefix: "#underline[", suffix: "]")
            }
        }
        updateFormattingState()
    }
    
    func toggleHighlight() {
        let range = selectedRange
        if let highlightRange = FormatDetector.findHighlightRange(in: sourceCode, at: range.location) {
            let snippet = (sourceCode as NSString).substring(with: highlightRange)
            if snippet.hasPrefix("<mark>") {
                unwrapFormatting(range: highlightRange, prefixLen: 6, suffixLen: 7)
            } else if snippet.hasPrefix("==") {
                unwrapFormatting(range: highlightRange, prefixLen: 2, suffixLen: 2)
            } else {
                unwrapBracketedFormatting(range: highlightRange, prefixRegex: FormattingRegex.unwrapHighlight)
            }
        } else {
            if isMarkdownFile {
                wrapSelection(prefix: "==", suffix: "==")
            } else {
                wrapSelection(prefix: "#highlight[", suffix: "]")
            }
        }
        updateFormattingState()
    }
    
    func toggleStrike() {
        let range = selectedRange
        
        if let strikeRange = FormatDetector.findStrikeRange(in: sourceCode, at: range.location) {
            let snippet = (sourceCode as NSString).substring(with: strikeRange)
            if snippet.hasPrefix("~~") {
                unwrapFormatting(range: strikeRange, prefixLen: 2, suffixLen: 2)
            } else {
                unwrapBracketedFormatting(range: strikeRange, prefixRegex: FormattingRegex.unwrapStrike)
            }
            showStatus("Removed Strikethrough")
        } else {
            if isMarkdownFile {
                wrapSelection(prefix: "~~", suffix: "~~")
            } else {
                wrapSelection(prefix: "#strike[", suffix: "]")
            }
            showStatus("Applied Strikethrough")
        }
        updateFormattingState()
    }
    
    func toggleSubscript() {
        let range = selectedRange
        if let subRange = FormatDetector.findSubscriptRange(in: sourceCode, at: range.location) {
            let snippet = (sourceCode as NSString).substring(with: subRange)
            if snippet.hasPrefix("<sub>") {
                unwrapFormatting(range: subRange, prefixLen: 5, suffixLen: 6)
            } else {
                unwrapBracketedFormatting(range: subRange, prefixRegex: FormattingRegex.unwrapSub)
            }
        } else {
            if isMarkdownFile {
                wrapSelection(prefix: "<sub>", suffix: "</sub>")
            } else {
                wrapSelection(prefix: "#sub[", suffix: "]")
            }
        }
        updateFormattingState()
    }
    
    func toggleSuperscript() {
        let range = selectedRange
        if let supRange = FormatDetector.findSuperscriptRange(in: sourceCode, at: range.location) {
            let snippet = (sourceCode as NSString).substring(with: supRange)
            if snippet.hasPrefix("<sup>") {
                unwrapFormatting(range: supRange, prefixLen: 5, suffixLen: 6)
            } else {
                unwrapBracketedFormatting(range: supRange, prefixRegex: FormattingRegex.unwrapSuper)
            }
        } else {
            if isMarkdownFile {
                wrapSelection(prefix: "<sup>", suffix: "</sup>")
            } else {
                wrapSelection(prefix: "#super[", suffix: "]")
            }
        }
        updateFormattingState()
    }
    
    private func unwrapBracketedFormatting(range: NSRange, prefixRegex: NSRegularExpression) {
        let text = sourceCode as NSString
        let snippet = text.substring(with: range)
        
        if let openerMatch = prefixRegex.firstMatch(in: snippet, options: [], range: NSRange(0..<snippet.utf16.count)) {
            let prefixLen = openerMatch.range.length
            unwrapFormatting(range: range, prefixLen: prefixLen, suffixLen: 1)
        } else {
            // Fallback: search for first [ or (
            if let startParen = snippet.firstIndex(where: { $0 == "[" || $0 == "(" }) {
                let prefixLen = snippet.distance(from: snippet.startIndex, to: startParen) + 1
                unwrapFormatting(range: range, prefixLen: prefixLen, suffixLen: 1)
            }
        }
    }
    
    private func unwrapFormatting(range: NSRange, prefixLen: Int, suffixLen: Int) {
        let nsText = sourceCode as NSString
        // Guard the range against the current string length (can shrink between detection and edit).
        guard range.location != NSNotFound,
              range.location + range.length <= nsText.length else {
            print("[EditorController] unwrapFormatting skipped: invalid range \(range) for len \(nsText.length)")
            return
        }
        let fullSnippet = nsText.substring(with: range)

        // Validate offsets BEFORE String.index(offsetBy:), which otherwise traps with
        // "index out of range" (the crash behind the "random text loses display" bug).
        let snippetLen = fullSnippet.count
        guard prefixLen >= 0, suffixLen >= 0, prefixLen + suffixLen <= snippetLen else {
            print("[EditorController] unwrapFormatting skipped: prefixLen=\(prefixLen) suffixLen=\(suffixLen) snippetLen=\(snippetLen)")
            return
        }
        let contentStart = fullSnippet.index(fullSnippet.startIndex, offsetBy: prefixLen)
        let contentEnd = fullSnippet.index(fullSnippet.endIndex, offsetBy: -suffixLen)
        guard contentStart <= contentEnd else { return }
        let innerContent = String(fullSnippet[contentStart..<contentEnd])
        
        insertText(innerContent, replacementRange: range)
    }
    
    func toggleCode() {
        if isCodeActive {
            if let range = FormatDetector.findCodeRange(in: sourceCode, at: selectedRange.location) {
                unwrapFormatting(range: range, prefixLen: 1, suffixLen: 1)
                showStatus("Removed Inline Code")
            }
        } else {
            wrapSelection(prefix: "`", suffix: "`")
            showStatus("Applied Inline Code")
        }
        updateFormattingState()
    }
    
    func deleteCodeBlock() {
        let range = selectedRange
        if let codeRange = FormatDetector.findCodeRange(in: sourceCode, at: range.location) {
             insertText("", replacementRange: codeRange)
             updateFormattingState()
        }
    }
    
    func insertMath() {
        if isEquationActive {
            showDeleteEquationAlert = true
        } else {
            wrapSelection(prefix: "$", suffix: "$")
        }
    }
    
    func deleteEquation() {
        let range = selectedRange
        if let equationRange = EquationDetector.findEquationRange(in: sourceCode, at: range.location) {
             insertText("", replacementRange: equationRange)
             updateFormattingState()
        }
    }
    
    // --- Commenting Actions ---

    /// The line-comment prefix for the current document, taken from
    /// `EditorFileTypes` (which knows Markdown's comment is `<!-- -->`,
    /// Python's is `#`, SQL's is `--`, …). `nil` when the language has none.
    private var lineCommentPrefix: String? {
        EditorFileTypes.lineCommentPrefix(for: currentFileURL)
    }

    /// The block-comment delimiters for the current document, or `nil` when
    /// the grammar has none (Python has no block comment).
    private var blockCommentDelimiters: (open: String, close: String)? {
        EditorFileTypes.blockCommentDelimiters(for: currentFileURL)
    }

    func toggleLineComment() {
        // Grammars without a line comment (HTML, XML, Markdown) toggle their
        // block delimiter instead — inserting `//` there would be plain text.
        guard let prefix = lineCommentPrefix else {
            if blockCommentDelimiters != nil {
                toggleBlockComment()
            } else {
                showStatus("\(currentSyntaxName) has no comment syntax")
            }
            return
        }

        let nsString = sourceCode as NSString
        let range = selectedRange
        let lineRange = nsString.lineRange(for: range)
        let selectedLinesText = nsString.substring(with: lineRange)
        
        let lines = selectedLinesText.components(separatedBy: .newlines)
        var newLines: [String] = []
        
        // If all non-empty lines start with the prefix, remove one; otherwise
        // add it. Leading indentation is preserved.
        let normalize: (String) -> String = { $0.trimmingCharacters(in: .whitespaces) }
        let nonEmptyLines = lines.filter { !normalize($0).isEmpty }
        let areAllCommented = !nonEmptyLines.isEmpty
            && nonEmptyLines.allSatisfy { normalize($0).hasPrefix(prefix) }
        
        for line in lines {
            if areAllCommented {
                if let prefixRange = line.range(of: prefix) {
                    var newLine = line
                    newLine.removeSubrange(prefixRange)
                    // Drop the single space added on insert, when present.
                    if newLine.hasPrefix(" ") { newLine.removeFirst() }
                    newLines.append(newLine)
                } else {
                    newLines.append(line)
                }
            } else {
                // Insert after the indentation, not before it.
                let indent = line.prefix { $0 == " " || $0 == "\t" }
                let rest = line.dropFirst(indent.count)
                newLines.append("\(indent)\(prefix) \(rest)")
            }
        }
        
        let replacement = newLines.joined(separator: "\n")
        insertText(replacement, replacementRange: lineRange)
    }
    
    func toggleBlockComment() {
        guard let delimiters = blockCommentDelimiters else {
            showStatus("\(currentSyntaxName) has no block comment")
            return
        }
        let range = selectedRange
        let nsString = sourceCode as NSString
        let selectedText = nsString.substring(with: range)
        
        if selectedText.hasPrefix(delimiters.open) && selectedText.hasSuffix(delimiters.close) {
            let inner = String(selectedText.dropFirst(delimiters.open.count).dropLast(delimiters.close.count))
            insertText(inner, replacementRange: range)
        } else {
            insertText("\(delimiters.open) \(selectedText) \(delimiters.close)", replacementRange: range)
        }
    }

    func formatDocument() {
        let original = sourceCode
        let formatted = DocumentFormatter.format(original, url: currentFileURL)
        guard formatted != original else {
            showStatus("Document already formatted", duration: 2)
            return
        }

        let currentCursor = selectedRange.location
        let remappedCursor = DocumentFormatter.remappedCursorOffset(
            in: original,
            formatted: formatted,
            cursorUTF16: currentCursor
        )
        let fullRange = NSRange(location: 0, length: (original as NSString).length)
        let newCursorRange = NSRange(location: remappedCursor, length: 0)
        insertText(formatted, replacementRange: fullRange, newCursorRange: newCursorRange)
        showStatus("Formatted document", duration: 2)
    }
    
    func toggleQuote() {
        let range = selectedRange
        
        // Reset state
        currentQuoteRange = nil
        currentQuoteContent = ""
        currentQuoteAttribution = ""
        isQuoteBlock = true
        
        // If cursor is inside a quote, parse it
        if let quoteInfo = FormatDetector.parseQuote(in: sourceCode, at: range.location) {
            currentQuoteRange = quoteInfo.range
            currentQuoteContent = quoteInfo.content
            currentQuoteAttribution = quoteInfo.attribution
            isQuoteBlock = quoteInfo.isBlock
        } else if range.length > 0 {
            // If text is selected but not a quote, use it as initial content
            let nsString = sourceCode as NSString
            currentQuoteContent = nsString.substring(with: range)
        }
        
        showQuoteEditor = true
    }
    
   func insertQuote(text: String, attribution: String, isBlock: Bool) {
        let snippet: String
        
        if isMarkdownFile {
            let quotedText = text.components(separatedBy: .newlines).map { "> \($0)" }.joined(separator: "\n")
            snippet = attribution.isEmpty ? quotedText : "\(quotedText)\n> — *\(attribution)*"
        } else {
            var params: [String] = []
            if isBlock { params.append("block: true") }
            if !attribution.isEmpty { params.append("attribution: \"\(attribution)\"") }
            
            let paramStr = params.isEmpty ? "" : "(\(params.joined(separator: ", ")))"
            snippet = "#quote\(paramStr)[\(text)]"
        }
        
        let rangeToReplace = currentQuoteRange ?? selectedRange
        insertText(snippet, replacementRange: rangeToReplace)
        showQuoteEditor = false
    }
    
    func toggleCodeBlock() {
        if isCodeBlockActive {
            if let range = FormatDetector.findCodeBlockRange(in: sourceCode, at: selectedRange.location) {
                unwrapFormatting(range: range, prefixLen: 4, suffixLen: 4) // ```\n and \n```
                showStatus("Removed Code Block")
            }
        } else {
            wrapSelection(prefix: "```\n", suffix: "\n```")
            showStatus("Applied Code Block")
        }
        updateFormattingState()
    }

    func toggleScopedBlock() {
        if isScopedBlockActive {
            if let range = FormatDetector.findScopedBlockRange(in: sourceCode, at: selectedRange.location) {
                unwrapFormatting(range: range, prefixLen: 2, suffixLen: 1) // #[ and ]
                showStatus("Removed Scoped Block")
            }
        } else {
            wrapSelection(prefix: "#[", suffix: "]")
            showStatus("Applied Scoped Block")
        }
        updateFormattingState()
    }
    
    func insertPageBreak() {
        let range = selectedRange
        if let existingRange = FormatDetector.findPageBreakRange(in: sourceCode, at: range.location) {
            insertText("", replacementRange: existingRange)
        } else {
            let snippet = isMarkdownFile ? "<div style=\"page-break-after: always;\"></div>\n" : "#pagebreak()\n"
            insertText(snippet, replacementRange: range)
        }
        updateFormattingState()
    }
    
    func insertHorizontalLine() {
        let range = selectedRange
        if let existingRange = FormatDetector.findHorizontalLineRange(in: sourceCode, at: range.location) {
            insertText("", replacementRange: existingRange)
        } else {
            let snippet = isMarkdownFile ? "---\n" : "#line(length: 100%)\n"
            insertText(snippet, replacementRange: range)
        }
        updateFormattingState()
    }
    
    func insertFootnote() {
        wrapSelection(prefix: "#footnote[", suffix: "]")
    }
    
    func toggleBibliography() {
        let range = selectedRange
        
        // Reset state
        currentBibliographyRange = nil
        bibSources = ""
        bibTitle = ""
        bibFull = false
        bibStyle = "apa"
        
        if let info = BibliographyDetector.parseBibliography(in: sourceCode, at: range.location) {
            currentBibliographyRange = info.range
            bibSources = info.sources
            bibTitle = info.title ?? ""
            bibFull = info.full
            bibStyle = info.style ?? "apa"
        }
        
        showBibliographyEditor = true
    }
    
    func insertBibliography(sources: String, title: String, full: Bool, style: String) {
        var params: [String] = []
        // sources is positional, but we can also use sources: if it's cleaner or needed
        // For Typst, it's usually #bibliography("sources") or #bibliography(("src1", "src2"))
        
        let cleanedSources: String
        if sources.contains(",") {
            let split = sources.components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            cleanedSources = "(" + split.map { "\"\($0)\"" }.joined(separator: ", ") + ")"
        } else {
            cleanedSources = "\"\(sources)\""
        }
        
        if !title.isEmpty { params.append("title: \"\(title)\"") }
        if full { params.append("full: true") }
        if !style.isEmpty && style != "apa" { params.append("style: \"\(style)\"") }
        
        let paramStr = params.isEmpty ? "" : ", " + params.joined(separator: ", ")
        let snippet = "#bibliography(\(cleanedSources)\(paramStr))"
        
        let rangeToReplace = currentBibliographyRange ?? selectedRange
        insertText(snippet, replacementRange: rangeToReplace)
        showBibliographyEditor = false
        updateFormattingState()
    }
    
    func applyTextColor(_ color: String) {
        let range = selectedRange
        if let colorRange = FormatDetector.findTextColorRange(in: sourceCode, at: range.location) {
            // Replace the existing color inside the tag
            let nsText = sourceCode as NSString
            let snippet = nsText.substring(with: colorRange)
            
            // Regex captures the prefix (group 1) and the suffix (group 2), discarding the old color
            let regex = FormattingRegex.textColor
            let newSnippet = regex.stringByReplacingMatches(
                in: snippet,
                range: NSRange(location: 0, length: snippet.utf16.count),
                withTemplate: "$1\(color)$2"
            )
            insertText(newSnippet, replacementRange: colorRange)
            showStatus("Changed Text Color")
        } else {
            // Apply new color wrapper
            wrapSelection(prefix: "#text(fill: \(color))[", suffix: "]")
            showStatus("Applied Text Color")
        }
        updateFormattingState()
    }

    func removeTextColor() {
        let range = selectedRange
        if let colorRange = FormatDetector.findTextColorRange(in: sourceCode, at: range.location) {
            // Unwrap the #text(fill: ...)[...] block completely
            unwrapBracketedFormatting(
                range: colorRange, 
                prefixRegex: FormattingRegex.unwrapTextColor
            )
            showStatus("Removed Text Color")
            updateFormattingState()
        }
    }
    
    // MARK: - Live Markdown Auto-Translation

    /// Pre-compiled patterns for `handleMarkdownAutoformat`. This runs on every text
    /// change, so compiling the expressions inline was a measurable per-keystroke cost.
    private static let autoformatHeadingRegex: NSRegularExpression? = FormattingRegex.autoformatHeading
    private static let autoformatImageRegex: NSRegularExpression? = FormattingRegex.autoformatImage
    private static let autoformatLinkRegex: NSRegularExpression? = FormattingRegex.autoformatLink
    private static let autoformatBoldRegex: NSRegularExpression? = FormattingRegex.autoformatBold

    /// Detects Markdown syntax on the current line in a `.typ` file and
    /// auto-replaces it with the equivalent Typst syntax in real-time.
    func handleMarkdownAutoformat() {
        guard !isApplyingProgrammaticChange else { return }
        // Only auto-translate when editing a Typst file
        guard currentFileType == .typst else { return }
        
        // Disable entirely for .note files — they support hybrid Typst/Markdown natively
        // and auto-conversion would be disruptive and unexpected
        if currentFileURL?.pathExtension.lowercased() == "note" { return }
        
        let nsText = sourceCode as NSString
        let cursorLocation = max(0, min(selectedRange.location, nsText.length))
        guard cursorLocation <= nsText.length else { return }
        
        let lineRange = nsText.lineRange(for: NSRange(location: cursorLocation, length: 0))
        let lineContent = nsText.substring(with: lineRange)
        
        // --- 1. Headings: ^#{1,6} (\s) -> Typst = equivalents ---
        // Only fires when the ENTIRE line content before the space is solely # characters
        // (i.e. "# Title" → "= Title"), but NOT for "#functionCall" or "#import" etc.
        // The space must immediately follow the hashes with nothing else on the line before it.
        if let headingRegex = Self.autoformatHeadingRegex {
            let nsLine = lineContent as NSString
            if let match = headingRegex.firstMatch(in: lineContent, options: [], range: NSRange(location: 0, length: nsLine.length)) {
                
                let hashCount = match.range(at: 1).length
                let spaceStr = nsLine.substring(with: match.range(at: 2))
                
                // Explicitly bundle the space into the replacement
                let replacementStr = String(repeating: "=", count: hashCount) + spaceStr
                
                // Replace the entire sequence (hashes + space)
                let absoluteRange = NSRange(location: lineRange.location + match.range.location, length: match.range.length)
                
                // Snap cursor exactly to the end of the new replacement block
                let newCursor = NSRange(location: absoluteRange.location + replacementStr.utf16.count, length: 0)
                
                insertText(replacementStr, replacementRange: absoluteRange, newCursorRange: newCursor)
                return
            }
        }
        
        // --- 2. Images: ![alt](url "title") -> #image("url", alt: "alt") ---
        if let imgRegex = Self.autoformatImageRegex {
            if let match = imgRegex.firstMatch(in: lineContent, options: [], range: NSRange(location: 0, length: lineContent.utf16.count)) {
                let nsLine = lineContent as NSString
                let altText = nsLine.substring(with: match.range(at: 1))
                let urlText = nsLine.substring(with: match.range(at: 2)) // Group 2 safely ignores the title
                
                let formattedUrl = urlText.lowercased().hasPrefix("http") || urlText.hasPrefix("/") || urlText.hasPrefix("data:") ? urlText : "/\(urlText)"
                let replacement = "#image(\"\(formattedUrl)\", alt: \"\(altText)\")"
                
                let absoluteRange = NSRange(location: lineRange.location + match.range.location, length: match.range.length)
                let lengthDifference = replacement.utf16.count - match.range.length
                let newCursorLoc = max(absoluteRange.location, cursorLocation + lengthDifference)
                
                insertText(replacement, replacementRange: absoluteRange, newCursorRange: NSRange(location: newCursorLoc, length: 0))
                return
            }
        }
        
        // --- 3. Links: [text](url "title") -> #link("url")[text] ---
        if let linkRegex = Self.autoformatLinkRegex {
            if let match = linkRegex.firstMatch(in: lineContent, options: [], range: NSRange(location: 0, length: lineContent.utf16.count)) {
                let nsLine = lineContent as NSString
                let linkText = nsLine.substring(with: match.range(at: 1))
                let urlText = nsLine.substring(with: match.range(at: 2)) // Group 2 safely ignores the title
                let replacement = "#link(\"\(urlText)\")[\(linkText)]"
                
                let absoluteRange = NSRange(location: lineRange.location + match.range.location, length: match.range.length)
                let lengthDifference = replacement.utf16.count - match.range.length
                let newCursorLoc = max(absoluteRange.location, cursorLocation + lengthDifference)
                
                insertText(replacement, replacementRange: absoluteRange, newCursorRange: NSRange(location: newCursorLoc, length: 0))
                return
            }
        }
        
        // --- 4. Bold: **text** -> *text* ---
        if let boldRegex = Self.autoformatBoldRegex {
            if let match = boldRegex.firstMatch(in: lineContent, options: [], range: NSRange(location: 0, length: lineContent.utf16.count)) {
                let nsLine = lineContent as NSString
                let innerText = nsLine.substring(with: match.range(at: 1))
                let replacement = "*\(innerText)*"
                
                let absoluteRange = NSRange(location: lineRange.location + match.range.location, length: match.range.length)
                let lengthDifference = replacement.utf16.count - match.range.length
                let newCursorLoc = max(absoluteRange.location, cursorLocation + lengthDifference)
                
                insertText(replacement, replacementRange: absoluteRange, newCursorRange: NSRange(location: newCursorLoc, length: 0))
                return
            }
        }
    }
    
    // --- Zoom Actions ---
    func zoomIn() {
        zoomLevel += 0.1
    }
    
    func zoomOut() {
        zoomLevel = max(0.5, zoomLevel - 0.1)
    }
    
    func selectAll() {
        if forwardActionIfNotFirstResponder(#selector(NSText.selectAll(_:))) { return }
        // Derive the full range from the TEXT VIEW's actual storage length first, falling back to
        // sourceCode. TextSelectionManager.setSelectedRanges silently drops any range whose max
        // exceeds textStorage.length, so a mismatch between sourceCode and the view (the root cause
        // of these editor bugs) would otherwise make Cmd+A select nothing.
        var length = (textViewController?.textView.string as NSString?)?.length ?? 0
        if length == 0 {
            length = (sourceCode as NSString).length
        }
        let fullRange = NSRange(location: 0, length: length)

        // Set state (drives the SwiftUI binding + updateFormattingState).
        editorState.cursorPositions = [.init(range: fullRange)]

        // And apply the selection directly on the text view for reliable visual feedback
        // (setCursorPositions alone can be dropped under divergence).
        if let tvc = textViewController {
            tvc.setCursorPositions([.init(range: fullRange)], scrollToVisible: false)
            tvc.textView.selectionManager.setSelectedRange(fullRange)
        }
    }
    
    // Opens the visual equation editor for a new equation at the cursor
    func openNewEquationEditor() {
        let range = selectedRange
        
        // Priority: Check if cursor or selection is inside an existing equation
        if let equationRange = EquationDetector.findEquationRange(in: sourceCode, at: range.location) {
            let fullText = sourceCode as NSString
            let content = fullText.substring(with: equationRange)
            var innerContent = content
            
            if content.hasPrefix("$$") && content.hasSuffix("$$") && content.count >= 4 {
                innerContent = String(content.dropFirst(2).dropLast(2))
            } else if content.hasPrefix("$") && content.hasSuffix("$") && content.count >= 2 {
                innerContent = String(content.dropFirst(1).dropLast(1))
            }
            
            currentEquationRange = equationRange
            currentEquationContent = innerContent
            showEquationEditor = true
            return
        }
        
        // Fallback: If there is a selection, use it as initial content (stripping $ if present)
        var initialContent = ""
        if range.length > 0 {
             let selectedText = (sourceCode as NSString).substring(with: range)
             // Simple strip of surrounding $
             initialContent = selectedText.trimmingCharacters(in: CharacterSet(charactersIn: "$"))
        }
        
        currentEquationRange = range
        currentEquationContent = initialContent
        showEquationEditor = true
    }
    
    // --- Navigation ---
    
    @MainActor
    func goToLine(_ lineNumber: Int) {
        let text = sourceCode as NSString
        var currentLine = 1
        var charIndex = 0
        
        while currentLine < lineNumber && charIndex < text.length {
            if text.character(at: charIndex) == 10 { // newline
                currentLine += 1
            }
            charIndex += 1
        }
        
        reveal(range: NSRange(location: charIndex, length: 0))
    }

    /// Selects `range` and scrolls it to the middle of the viewport.
    @MainActor
    func reveal(range: NSRange) {
        let charIndex = range.location
        self.selectedRange = range
        
        // Explicitly scroll to the new position
        DispatchQueue.main.async {
            guard let tvc = self.textViewController else { return }
            
            // 1. Set Cursor
            let newPos = CursorPosition(range: range)
            tvc.setCursorPositions([newPos], scrollToVisible: false) // We handle scroll manually
            
            // 2. Calculate Scroll Position
            if let layoutManager = tvc.textView.layoutManager,
               let rect = layoutManager.rectForOffset(charIndex) {
                   
                if let scrollView = tvc.scrollView {
                    let clipView = scrollView.contentView
                    let viewportHeight = clipView.bounds.height
                    // Center the line
                    let targetY = max(0, rect.origin.y - (viewportHeight / 2) + (rect.height / 2))
                    let targetPoint = CGPoint(x: 0, y: targetY)
                    
                    clipView.scroll(to: targetPoint)
                    scrollView.reflectScrolledClipView(clipView)
                }
            } else {
                 // Fallback if layout not ready?
                 tvc.setCursorPositions([newPos], scrollToVisible: true)
            }
        }
    }
    
    func toggleLink() {
        let range = selectedRange
        let text = sourceCode
        let nsText = text as NSString
        
        if let linkRange = FormatDetector.findLinkRange(in: text, at: range.location) {
            // Edit existing
            self.currentLinkRange = linkRange
            let linkSnippet = nsText.substring(with: linkRange)
            
            if let match = FormattingRegex.linkURL.firstMatch(in: linkSnippet, options: [], range: NSRange(0..<linkSnippet.utf16.count)),
               let r = Range(match.range, in: linkSnippet) {
                self.currentLinkURL = String(linkSnippet[r])
            } else {
                self.currentLinkURL = ""
            }
            
            if let match = FormattingRegex.linkText.firstMatch(in: linkSnippet, options: [], range: NSRange(0..<linkSnippet.utf16.count)),
               let r = Range(match.range, in: linkSnippet) {
                self.currentLinkText = String(linkSnippet[r])
            } else {
                self.currentLinkText = ""
            }
        } else {
            // New link
            self.currentLinkRange = nil
            self.currentLinkURL = ""
            if range.length > 0 {
                self.currentLinkText = nsText.substring(with: range)
            } else {
                self.currentLinkText = ""
            }
        }
        
        self.showLinkEditor = true
    }
    
    func insertLink(url: String, text: String) {
        var snippet = ""
        
        if isMarkdownFile {
            snippet = text.isEmpty ? "[\(url)](\(url))" : "[\(text)](\(url))"
        } else {
            snippet = text.isEmpty ? "#link(\"\(url)\")" : "#link(\"\(url)\")[\(text)]"
        }
        
        let rangeToReplace = currentLinkRange ?? selectedRange
        insertText(snippet, replacementRange: rangeToReplace)
        
        showLinkEditor = false
        updateFormattingState()
    }
    
    // --- Context-Aware Editor ---
    
    /// Opens the appropriate editor based on what's at the cursor position
    func openContextualEditor() {
        let range = selectedRange
        let text = sourceCode
        
        // Check in order of priority:
        // 1. Equation
        if EquationDetector.findEquationRange(in: text, at: range.location) != nil {
            openNewEquationEditor()
            return
        }
        
        // 2. Image
        if ImageDetector.findImageRange(in: text, at: range.location) != nil {
            if let imageInfo = ImageDetector.parseImage(in: text, at: range.location) {
                currentImageRange = imageInfo.range
                pendingImagePath = imageInfo.path
                imageWidth = imageInfo.width ?? "auto"
                imageHeight = imageInfo.height ?? "auto"
                imageAlt = imageInfo.alt ?? ""
                imageFit = imageInfo.fit ?? "contain"
                showImageEditor = true
            }
            return
        }
        
        // 3. Table
        if TableDetector.findTableRange(in: text, at: range.location) != nil {
            openTableEditor(at: range)
            return
        }
        
        // 4. Figure
        if FormatDetector.findFigureRange(in: text, at: range.location) != nil {
            openFigureEditor()
            return
        }
        
        // 5. Link
        if FormatDetector.findLinkRange(in: text, at: range.location) != nil {
            toggleLink()
            return
        }
        
        // 6. Bibliography
        if BibliographyDetector.findBibliographyRange(in: text, at: range.location) != nil {
            toggleBibliography()
            return
        }
        
        // 7. Outline
        if OutlineDetector.findOutlineRange(in: text, at: range.location) != nil {
            openOutlineEditor()
            return
        }
        
        // 8. Footnote
        if FormatDetector.findFootnoteRange(in: text, at: range.location) != nil {
            openFootnoteEditor()
            return
        }
        
        // 9. Block
        if FormatDetector.findBlockRange(in: text, at: range.location) != nil {
            openBlockEditor()
            return
        }
        
        // 10. Grid
        if FormatDetector.findGridRange(in: text, at: range.location) != nil {
            openGridEditor()
            return
        }
        
        // 11. Tag
        if FormatDetector.findTagRange(in: text, at: range.location) != nil {
            openTagEditor()
            return
        }
        
        // If nothing is detected, show status message
        showStatus("No editable element at cursor")
    }
    
    /// Generates a clean PDF (no dark mode, no filters) for Print or Share.
    func generateCleanPDF(compiler: TypstCompiler, fileURL: URL?, fallbackPreviewURL: URL? = nil) async -> URL? {
        showStatus("Preparing clean PDF...")
        let ext = fileURL?.pathExtension.lowercased()
        let result = await compiler.compileClean(content: sourceCode, fileExtension: ext, originalFileURL: fileURL, projectRoot: projectRootURL)
        
        if result.success, let url = result.pdfURL {
            self.cleanPDFURL = url
            return url
        } else if let fallback = fallbackPreviewURL ?? compiler.currentShadowPDFURL, FileManager.default.fileExists(atPath: fallback.path) {
            self.cleanPDFURL = fallback
            showStatus("PDF ready from preview")
            return fallback
        } else {
            showStatus("Failed to generate clean PDF: \(result.error ?? "Unknown error")")
            return nil
        }
    }
    
    /// Shows a temporary status message to the user
    func showStatus(_ message: String, duration: TimeInterval = 2.0) {
        statusMessage = message
        showStatusMessage = true
        
        // Auto-hide after duration (slightly longer for success messages)
        DispatchQueue.main.asyncAfter(deadline: .now() + duration) {
            // Only hide if the message hasn't been changed in the meantime
            if self.statusMessage == message {
                self.showStatusMessage = false
            }
        }
    }
    
    @MainActor
    private func setupScrollNotification() {
        // Scroll notification is handled differently with CodeEditSourceEditor or not needed in the same way.
        // For now, we stub it.
    }
    
    // MARK: - AI Prompt Logic
    
    func openAIPromptEditor() {
        self.aiPromptText = ""
        self.aiToolActivityLog = []
        // Seed from this project's defaults (falls back to nothing selected
        // in standalone mode, or when the project has never set defaults).
        let defaults = projectSettings?.config
        self.selectedSkillIDs = Set(defaults?.enabledSkillIDs ?? [])
        self.selectedMCPServerIDs = Set(defaults?.enabledMCPServerIDs ?? [])
        self.showAIPromptEditor = true
    }

    func openFoundationEditor() {
        self.showFoundationEditor = true
    }
    
    /// - Parameter forceTypstConversion: When true, the generated content is
    ///   run through the Markdown→Typst converter regardless of the current
    ///   file type, so any markdown or plain text the model produces is
    ///   inserted as Typst.
    func generateAIContent(from prompt: String, forceTypstConversion: Bool = false) async throws -> String {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        
        var finalPrompt = trimmed
        
        if self.useMCPForPrompt {
            // Enrich with project context and guidelines from AIContextManager
           let context = await AIContextManager.shared.generateContext(
                userPrompt: trimmed,
                text: self.sourceCode,
                cursorIndex: self.selectedRange.location,
                fileURL: self.currentFileURL,
                errors: self.errors,
                rag: self.projectContext.rag
            )
            finalPrompt = "\(context)\n\nUSER REQUEST: \(trimmed)"
        }

        // Fold in any skills the user enabled for this request: their full
        // body (not just the description) becomes part of the system prompt,
        // same spirit as Agent Skills — cheap to list, only loaded when used.
        let activeSkills = projectContext.skills.allSkills.filter { selectedSkillIDs.contains($0.id) }
        
        let isMd = self.isMarkdownFile
        
        var systemPrompt = isMd ? """
        You are an expert Markdown editor and general writing assistant.
        Generate the requested content or code based on the user's prompt. 
        If the user asks for prose, annotations, or text, write the text. If they ask for code, write the code.
        IMPORTANT: Output ONLY the raw Markdown content to be inserted into the document. Do not include conversational filler like "Here is the text:" and do not wrap the response in markdown code blocks unless explicitly requested.
        """ : """
        You are an expert Typst editor and general writing assistant.
        Generate the requested content or code based on the user's prompt. 
        If the user asks for prose, annotations, or text, write the text. If they ask for code, write the code.
        IMPORTANT: Output ONLY the raw content to be inserted into the document. Do not include conversational filler like "Here is the text:" and do not wrap the response in markdown code blocks unless explicitly requested.
        """

        if !activeSkills.isEmpty {
            systemPrompt += "\n\n" + activeSkills.map { "SKILL: \($0.name)\n\($0.body)" }.joined(separator: "\n\n---\n\n")
        }

        // MCP tools: start every selected server and gather its tools. If
        // none are selected (the common case), this is a no-op and the
        // request goes through the plain, pre-existing chat path unchanged.
        let scopedServers = projectContext.mcp.allServers.filter { selectedMCPServerIDs.contains($0.id) }
        let tools = await projectContext.mcp.availableTools(for: scopedServers)

        self.aiToolActivityLog = []

        // The saved model picked for AI Prompt (Settings, or the model menu
        // in the prompt sheet); the default Chat & Actions model otherwise.
        let promptModel = AISettingsManager.shared.modelContext(for: .prompt)

        let result: String
        if tools.isEmpty {
            result = try await AICompletionService.shared.fetchCompletion(
                prompt: finalPrompt,
                systemPrompt: systemPrompt,
                maxTokens: AISettingsManager.shared.maxTokens,
                model: promptModel
            )
        } else {
            result = try await AICompletionService.shared.fetchCompletionWithTools(
                systemPrompt: systemPrompt,
                prompt: finalPrompt,
                maxTokens: AISettingsManager.shared.maxTokens,
                tools: tools,
                onToolCall: { [weak self] qualifiedName, argumentsJSON in
                    guard let self else { return }
                    // The arc of a prompt is a few dozen calls; a runaway loop
                    // must not grow this trace without bound. One long line
                    // carries no extra value over its first kilobyte.
                    let line = "Called \(qualifiedName.replacingOccurrences(of: "__", with: " → ")) with \(argumentsJSON.prefix(1_024))"
                    self.aiToolActivityLog.append(line)
                    if self.aiToolActivityLog.count > 500 {
                        self.aiToolActivityLog.removeFirst(self.aiToolActivityLog.count - 500)
                    }
                },
                model: promptModel,
                executeTool: { qualifiedName, argumentsJSON in
                    guard let separatorRange = qualifiedName.range(of: "__") else {
                        throw MCPError.toolNotFound(qualifiedName)
                    }
                    let serverName = String(qualifiedName[..<separatorRange.lowerBound])
                    let toolName = String(qualifiedName[separatorRange.upperBound...])
                    let argumentsData = Data(argumentsJSON.utf8)
                    let arguments = (try? JSONSerialization.jsonObject(with: argumentsData)) as? [String: Any] ?? [:]
                    return try await self.projectContext.mcp.callTool(serverName: serverName, toolName: toolName, arguments: arguments)
                }
            )
        }
        
        if !isMd || forceTypstConversion {
            return AICompletionService.shared.sanitizeMarkdownToTypst(result)
        }
        return result
    }
    
    func requestAIFix(for error: TypstError) {
        // Construct a prompt for the fix
        let range = error.line.flatMap { getRangeForLine($0) }
        var contextCode = ""
        if let range = range, let r = Range(range, in: sourceCode) {
            contextCode = String(sourceCode[r])
        }
        
        // The full diagnostic (location, caret, Typst hints, call trace and the
        // panel's "how to fix" note) gives the model far more to go on than the
        // one-line message.
        let report = error.reportText(documentName: currentFileURL?.lastPathComponent)
        let codeSection: String
        if let line = error.line, !contextCode.isEmpty {
            codeSection = """
            Code at line \(line):
            ```typ
            \(contextCode)
            ```
            """
        } else {
            codeSection = "This error has no single line in the open document."
        }
        
        let prompt = """
        I have a Typst compilation error:
        \(report)
        \(codeSection)
        
        Please provide a corrected version of this line or block to fix the error.
        """
        
        // Open AI Prompt Editor with this prompt pre-filled
        self.aiPromptText = prompt
        self.aiReplacementRange = range
        self.showAIPromptEditor = true
        
        // Select the range to visually indicate what will be replaced
        if let range = range {
            self.selectedRange = range
            self.textViewController?.setCursorPositions([CursorPosition(range: range)], scrollToVisible: true)
        }
    }
    
    // Store range to replace
    var aiReplacementRange: NSRange? = nil
    
    func applyAIFix(_ text: String) {
        if let range = aiReplacementRange {
            insertText(text, replacementRange: range)
        } else {
            insertText(text)
        }
        aiReplacementRange = nil // Reset
        showAIPromptEditor = false
        showStatus("AI Fix Applied")
    }
    
    // MARK: - AI Refine / Grammar
    
    enum AIRefineAction {
        case refine
        case grammar
    }
    
    /// Starts an AI refinement of the currently selected text.
    /// The selected text is sent to the AI with an appropriate prompt, and the
    /// result is shown in a preview sheet where the user can accept or reject it.
    func refineSelection(_ action: AIRefineAction) {
        let settings = AISettingsManager.shared
        let ctx = settings.modelContext(for: .refine)
        if !ctx.isLocal && ctx.apiKey.isEmpty {
            showStatus("Configure AI in Settings to use this feature")
            return
        }
        
        let range = selectedRange
        guard range.length > 0, let r = Range(range, in: sourceCode) else {
            showStatus("Select some text first")
            return
        }
        
        let selectedText = String(sourceCode[r])
        aiRefineOriginalText = selectedText
        aiRefineRange = range
        aiRefineResultText = ""
        aiRefineError = nil
        isAIRefining = true
        showAIRefinePreview = true
        
        let isMd = isMarkdownFile
        
        let systemPrompt: String
        let userPrompt: String
        
        switch action {
        case .refine:
            systemPrompt = isMd ? """
            You are an expert writing editor. Refine the following Markdown text for clarity, flow, and style.
            Preserve all Markdown markup (like **bold**, *italic*, [links](url), `code`, # headings, lists).
            Preserve the original meaning and tone. Output ONLY the refined text, no explanations or code fences.
            """ : """
            You are an expert writing editor working with Typst markup. Refine the following text for clarity, flow, and style.
            Preserve all Typst markup (like *bold*, _italic_, #functions[], $math$, = headings, - lists, @references).
            Preserve the original meaning and tone. Output ONLY the refined text, no explanations or code fences.
            """
            userPrompt = "Refine this text:\n\n\(selectedText)"
        case .grammar:
            systemPrompt = isMd ? """
            You are an expert grammar editor. Fix any grammar, spelling, or punctuation errors in the following Markdown text.
            Preserve all Markdown markup (like **bold**, *italic*, [links](url), `code`, # headings, lists).
            Preserve the original meaning and tone. Output ONLY the corrected text, no explanations or code fences.
            """ : """
            You are an expert grammar editor working with Typst markup. Fix any grammar, spelling, or punctuation errors in the following text.
            Preserve all Typst markup (like *bold*, _italic_, #functions[], $math$, = headings, - lists, @references).
            Preserve the original meaning and tone. Output ONLY the corrected text, no explanations or code fences.
            """
            userPrompt = "Fix the grammar of this text:\n\n\(selectedText)"
        }
        
        // Estimate tokens: ~4 chars per token, with a 1.5x buffer for expansion.
        let estimatedTokens = max(256, Int(Double(selectedText.count) / 4.0 * 1.5))
        let maxTokens = max(AISettingsManager.shared.maxTokens, min(estimatedTokens, 4096))
        
        Task {
            do {
                let result = try await AICompletionService.shared.fetchCompletion(
                    prompt: userPrompt,
                    systemPrompt: systemPrompt,
                    maxTokens: maxTokens,
                    model: ctx
                )
                await MainActor.run {
                    self.aiRefineResultText = result
                    self.isAIRefining = false
                }
            } catch {
                await MainActor.run {
                    self.aiRefineError = error.localizedDescription
                    self.isAIRefining = false
                }
            }
        }
    }
    
    /// Replaces the original selection with the AI-refined text.
    func acceptAIRefine(with text: String) {
        guard let range = aiRefineRange,
              range.location + range.length <= (sourceCode as NSString).length else {
            showStatus("Original text range is no longer valid")
            showAIRefinePreview = false
            aiRefineRange = nil
            return
        }
        insertText(text, replacementRange: range)
        showAIRefinePreview = false
        aiRefineRange = nil
        aiRefineResultText = ""
        aiRefineOriginalText = ""
        aiRefineError = nil
        showStatus("AI Refinement Applied")
    }
    
    /// Discards the AI-refined text and closes the preview.
    func rejectAIRefine() {
        showAIRefinePreview = false
        aiRefineRange = nil
        aiRefineResultText = ""
        aiRefineOriginalText = ""
        aiRefineError = nil
        isAIRefining = false
    }
    
    func buildContextMenu(for event: NSEvent, in controller: TextViewController) -> NSMenu? {
        let point = controller.textView.convert(event.locationInWindow, from: nil)
        
        guard let index = controller.textView.layoutManager.textOffsetAtPoint(point) else { return nil }
        
        // Build the base edit actions menu that always appears
        let baseMenu = NSMenu()
        
        let cutItem = NSMenuItem(title: "Cut", action: #selector(contextMenuCut(_:)), keyEquivalent: "")
        cutItem.target = self
        cutItem.isEnabled = selectedRange.length > 0
        baseMenu.addItem(cutItem)
        
        let copyItem = NSMenuItem(title: "Copy", action: #selector(contextMenuCopy(_:)), keyEquivalent: "")
        copyItem.target = self
        copyItem.isEnabled = selectedRange.length > 0
        baseMenu.addItem(copyItem)

        let copyMarkdownItem = NSMenuItem(title: "Copy as Markdown", action: #selector(contextMenuCopyAsMarkdown(_:)), keyEquivalent: "")
        copyMarkdownItem.target = self
        copyMarkdownItem.isEnabled = selectedRange.length > 0 && (isTypstFile || isMarkdownFile)
        baseMenu.addItem(copyMarkdownItem)

        let pasteItem = NSMenuItem(title: "Paste", action: #selector(contextMenuPaste(_:)), keyEquivalent: "")
        pasteItem.target = self
        pasteItem.isEnabled = NSPasteboard.general.canReadItem(withDataConformingToTypes: [NSPasteboard.PasteboardType.string.rawValue])
        baseMenu.addItem(pasteItem)
        
        let pastePlainItem = NSMenuItem(title: "Paste as Plain Text", action: #selector(contextMenuPasteAsPlainText(_:)), keyEquivalent: "")
        pastePlainItem.target = self
        pastePlainItem.isEnabled = NSPasteboard.general.canReadItem(withDataConformingToTypes: [NSPasteboard.PasteboardType.string.rawValue])
        baseMenu.addItem(pastePlainItem)

        let pasteConvertItem = NSMenuItem(title: "Paste and Convert to Typst", action: #selector(contextMenuPasteForceTypst(_:)), keyEquivalent: "")
        pasteConvertItem.target = self
        pasteConvertItem.isEnabled = isProseFile
            && NSPasteboard.general.canReadItem(withDataConformingToTypes: [NSPasteboard.PasteboardType.string.rawValue])
        baseMenu.addItem(pasteConvertItem)

        baseMenu.addItem(NSMenuItem.separator())

        // Markup-only helpers. Heading promotion and Typst conversion write
        // document syntax, so they are disabled in source files.
        let promoteHeadingItem = NSMenuItem(title: "Promote Heading", action: #selector(contextMenuPromoteHeading(_:)), keyEquivalent: "")
        promoteHeadingItem.target = self
        promoteHeadingItem.isEnabled = isProseFile
        baseMenu.addItem(promoteHeadingItem)

        let demoteHeadingItem = NSMenuItem(title: "Demote Heading", action: #selector(contextMenuDemoteHeading(_:)), keyEquivalent: "")
        demoteHeadingItem.target = self
        demoteHeadingItem.isEnabled = isProseFile
        baseMenu.addItem(demoteHeadingItem)

        // Commenting works in any text file, with the language's own prefix.
        let commentItem = NSMenuItem(title: "Toggle Line Comment", action: #selector(contextMenuToggleLineComment(_:)), keyEquivalent: "")
        commentItem.target = self
        baseMenu.addItem(commentItem)

        let formatItem = NSMenuItem(title: "Format Document", action: #selector(contextMenuFormatDocument(_:)), keyEquivalent: "")
        formatItem.target = self
        baseMenu.addItem(formatItem)

        // Send to Calculator — offered when the right-click lands inside a
        // `$ … $` math region of a Typst-capable document.
        if GeneralSettingsManager.shared.showCalculator, isTypstFile,
           let equationRange = EquationDetector.findEquationRange(in: sourceCode, at: index) {
            let sendItem = NSMenuItem(title: "Send to Calculator", action: #selector(contextMenuSendToCalculator(_:)), keyEquivalent: "")
            sendItem.target = self
            sendItem.representedObject = NSValue(range: equationRange)
            baseMenu.addItem(NSMenuItem.separator())
            baseMenu.addItem(sendItem)
        }
        
        // AI Refine / Grammar — only when the user has selected text and AI
        // features are enabled in settings.
        if selectedRange.length > 0, AISettingsManager.shared.assistantEnabled {
            baseMenu.addItem(NSMenuItem.separator())

            let refineItem = NSMenuItem(title: "✨ Refine Writing", action: #selector(contextMenuRefineWriting(_:)), keyEquivalent: "")
            refineItem.target = self
            baseMenu.addItem(refineItem)

            let grammarItem = NSMenuItem(title: "✓ Fix Grammar", action: #selector(contextMenuFixGrammar(_:)), keyEquivalent: "")
            grammarItem.target = self
            baseMenu.addItem(grammarItem)
        }
        
        for error in self.errors {
            // Check if click is on the error line
            if let line = error.line, let range = getRangeForLine(line), NSLocationInRange(index, range) {
                baseMenu.addItem(NSMenuItem.separator())
                
                // Static Fixes
                let fixes = quickFixes(for: error)
                if !fixes.isEmpty {
                    let headerItem = NSMenuItem(title: "Quick Fixes", action: nil, keyEquivalent: "")
                    headerItem.isEnabled = false
                    baseMenu.addItem(headerItem)
                    
                    for fix in fixes {
                         let item = NSMenuItem(title: fix.title, action: #selector(applyStaticFix(_:)), keyEquivalent: "")
                         item.target = self
                         item.representedObject = fix
                         baseMenu.addItem(item)
                    }
                    baseMenu.addItem(NSMenuItem.separator())
                }
                
                // AI Fix — only when AI features are enabled in settings.
                if AISettingsManager.shared.assistantEnabled {
                    let item = NSMenuItem(title: "✨ Fix with AI", action: #selector(fixErrorWithAI(_:)), keyEquivalent: "")
                    item.target = self
                    item.representedObject = error
                    baseMenu.addItem(item)
                }

                // The static-fix separator assumes the AI fix follows it; when
                // that item is gated off, drop the separator instead of
                // leaving a dangling line at the menu's end.
                if let last = baseMenu.items.last, last.isSeparatorItem {
                    baseMenu.removeItem(last)
                }

                return baseMenu
            }
        }
        return baseMenu
    }
    
    @objc func contextMenuCut(_ sender: NSMenuItem) {
        cutSelection()
    }
    
    @objc func contextMenuCopy(_ sender: NSMenuItem) {
        copySelection()
    }

    @objc func contextMenuCopyAsMarkdown(_ sender: NSMenuItem) {
        copyAsMarkdown()
    }


    @objc func contextMenuPaste(_ sender: NSMenuItem) {
        pasteSelection()
    }
    
    @objc func contextMenuPasteAsPlainText(_ sender: NSMenuItem) {
        pasteAsPlainText()
    }

    @objc func contextMenuPasteForceTypst(_ sender: NSMenuItem) {
        pasteForceConvertToTypst()
    }

    @objc func contextMenuPromoteHeading(_ sender: NSMenuItem) {
        promoteHeadingSelection()
    }

    @objc func contextMenuDemoteHeading(_ sender: NSMenuItem) {
        demoteHeadingSelection()
    }

    @objc func contextMenuToggleLineComment(_ sender: NSMenuItem) {
        toggleLineComment()
    }

    @objc func contextMenuFormatDocument(_ sender: NSMenuItem) {
        formatDocument()
    }

    @objc func contextMenuSendToCalculator(_ sender: NSMenuItem) {
        let range = (sender.representedObject as? NSValue)?.rangeValue
        sendEquationToCalculator(at: range)
    }
    
    @objc func applyStaticFix(_ sender: NSMenuItem) {
        guard let fix = sender.representedObject as? TypstFix else { return }
        applyQuickFix(fix)
    }
    
    @objc func fixErrorWithAI(_ sender: NSMenuItem) {
        guard let error = sender.representedObject as? TypstError else { return }
        self.requestAIFix(for: error)
    }
    
    @objc func contextMenuRefineWriting(_ sender: NSMenuItem) {
        self.refineSelection(.refine)
    }
    
    @objc func contextMenuFixGrammar(_ sender: NSMenuItem) {
        self.refineSelection(.grammar)
    }
}

/// A bridge between the EditorController and the SourceEditor's underlying TextViewController.
/// This allows for programmatic text updates which are not supported by the SourceEditor binding directly.
@MainActor
class SourceEditorBridge: TextViewCoordinator {
    weak var controller: EditorController?
    
    init(controller: EditorController) {
        self.controller = controller
    }
    
    nonisolated func prepareCoordinator(controller: TextViewController) {
        let ptr = ObjectIdentifier(controller)
        print("[SourceEditorBridge] prepareCoordinator for \(ptr)")
        MainActor.assumeIsolated {
            // A rebuild of the same document (a reload from disk after the AI
            // wrote it, a preview refresh) replaces the hosted view and drops
            // keyboard focus. Remember whether the caret was in the editor so
            // it can be handed back once the new view is installed — never
            // for a file *switch*, where the user is not typing, and never
            // for a background window.
            let ctrl = self.controller
            let shouldRestoreFocus = ctrl?.isEditorFirstResponder ?? false
            self.controller?.textViewController = controller
            // Delay to allow component to finish its own internal setup before we override
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                self.controller?.setupDefaultConfiguration()
                if shouldRestoreFocus {
                    self.controller?.restoreEditorFocusAfterRebuild()
                }
            }
        }
    }
    
    nonisolated func destroy() {
        print("[SourceEditorBridge] destroy")
        // NOTE: We don't set self.controller?.textViewController = nil here
        // because SwiftUI may destroy the old coordinator AFTER creating the new one
        // when switching files, causing a race condition where the new valid ref is cleared.
    }
    
    nonisolated func textViewDidChangeText(controller: TextViewController) {
        // Sync back to EditorController if needed (usually handled by binding, but as a backup)
        // Guard against infinite loops if we are already in an update
        MainActor.assumeIsolated {
            guard let ctrl = self.controller else { return }
            // A stale editor (not active, not focused) must not write its text into the model.
            guard ctrl.adoptTextViewControllerIfFocused(controller) else { return }
            // `sourceCode.didSet` skips equal values, so no separate full-text compare here.
            let text = controller.text
            ctrl.syncFromTextView { ctrl.sourceCode = text }
            // Skip side effects while we are the ones driving the text view, or during undo/redo operations.
            // These would otherwise re-enter `insertText` (markdown autoformat) and thrash layout (wrap re-apply)
            // mid-edit, which corrupts text state or causes re-entrant crashes.
            guard !ctrl.isApplyingProgrammaticChange,
                  !(controller.textView.undoManager?.isUndoing ?? false),
                  !(controller.textView.undoManager?.isRedoing ?? false) else { return }
            // Aggressively re-apply wrapping settings
            ctrl.updateTextViewWrapping()
            
            // Live Markdown auto-translation (converts MD syntax to Typst in .typ files)
            ctrl.handleMarkdownAutoformat()
        }
    }

    nonisolated func textViewDidChangeSelection(controller: TextViewController, newPositions: [CursorPosition]) {
        MainActor.assumeIsolated {
            guard let ctrl = self.controller else { return }
            // The selection changes before `textDidChange` is posted, so this adopts the
            // focused editor before its coordinator writes the text binding.
            guard ctrl.adoptTextViewControllerIfFocused(controller) else { return }
            // Update formatting state (bold/italic detection). Debounced so rapid
            // cursor movement doesn't re-scan the document on every selection change.
            ctrl.scheduleFormattingUpdate()
            ctrl.scheduleSmartSelection()
        }
    }
    
    @MainActor
    func menu(for event: NSEvent, in controller: TextViewController) -> NSMenu? {
        return self.controller?.buildContextMenu(for: event, in: controller)
    }
}