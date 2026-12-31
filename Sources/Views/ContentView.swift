import SwiftUI
import Combine
import UniformTypeIdentifiers
import PDFKit
import CodeEditSourceEditor
import AppKit

struct ContentView: View {
    @Binding var selectedFile: URL?
    @ObservedObject var editorController: EditorController
    @ObservedObject private var aiService = AICompletionService.shared
    @ObservedObject private var aiSettings = AISettingsManager.shared
    @ObservedObject private var typstUpdater = TypstUpdater.shared
    @ObservedObject private var generalSettings = GeneralSettingsManager.shared
    
    @StateObject private var compiler = TypstCompiler()
    @StateObject private var fileSystem = FileSystemModel()
    @StateObject private var sourceControl = SourceControlManager()

    /// This window's Python pane shell. One per window, so each window keeps
    /// its own scrollback and working directory, and switching to another
    /// document does not kill a running script.
    @StateObject private var pythonTerminal = PythonTerminalModel()
    
    @Environment(\.colorScheme) var colorScheme
    
    // Legacy local state removed, using editorController.sourceCode
    @State private var currentPDFURL: URL?

    @State private var exportedPDFURL: URL?
    
    // Debounce timer
    /// Compile debounce state. A reference type, so updating it on every keystroke does not
    /// invalidate this view the way `@State` values do.
    private final class CompileDebounce {
        var workItem: DispatchWorkItem?
        var pendingIsForced = false
    }
    @State private var compileDebounce = CompileDebounce()

    /// Which window this view is in, and whether that window is a duplicate
    /// main window SwiftUI re-created (see `AppDelegate.registerMainWindow`).
    /// A reference type so the debounced compile closure reads the current
    /// value, not the one captured when it was scheduled.
    private final class WindowRole {
        weak var window: NSWindow?
        var isDuplicate = false
    }
    @State private var windowRole = WindowRole()
    
    @State private var reloadToken: UUID = UUID()
    @State private var lastSaved: Date?
    @State private var showSavePopup: Bool = false

    @State private var showRenameAlert: Bool = false
    @State private var renameTargetURL: URL?
    @State private var newFileName: String = ""
    /// Whether the rename target is a folder — folders have no extension,
    /// so the extension-change warning does not apply to them.
    @State private var renameTargetIsFolder: Bool = false
    @State private var showFileOperationErrorAlert: Bool = false
    @State private var fileOperationErrorMessage: String = ""
    @State private var currentLoadID: UUID = UUID()
    @State private var isInternalSelectionChange: Bool = false
    @State private var showRecoveryAlert: Bool = false
    /// Set while `.aiChatModifiedFile` is waiting on the "discard unsaved
    /// edits?" alert for the currently open file.
    @State private var externalChangeURL: URL?
    /// The NSWindow hosting this ContentView. Used to ensure only the key
    /// window reacts to broadcast `.menuCommand` notifications (see
    /// `shouldHandleMenuCommand`).
    @State private var hostingWindow: NSWindow?
    /// Keeps the welcome screen up while the window animates from its size to
    /// the full work area for the first document being opened (see
    /// `isShowingWelcome`), so the document is laid out once, at its final
    /// size, instead of snapping from small to large.
    ///
    /// A reference type, like `WindowRole`: the animation-completion and
    /// deadline closures that end the hold must act on the live value, not on
    /// a copy of this view captured when they were scheduled. A copy that
    /// never saw the hold end left the welcome screen up over the already
    /// open document, with every button seemingly dead.
    @MainActor
    private final class StretchHold: ObservableObject {
        @Published private(set) var isActive = false
        private var deadline: DispatchWorkItem?

        /// Starts the hold. It ends by itself after `maxDuration` whatever
        /// happens to the animation, so it can never outlive that.
        func begin(maxDuration: TimeInterval) {
            deadline?.cancel()
            isActive = true
            let item = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated { self?.end() }
            }
            deadline = item
            DispatchQueue.main.asyncAfter(deadline: .now() + maxDuration, execute: item)
        }

        /// Ends the hold; the welcome screen crossfades into the document.
        func end() {
            deadline?.cancel()
            deadline = nil
            guard isActive else { return }
            withAnimation(.easeInOut(duration: 0.2)) { isActive = false }
        }
    }
    @StateObject private var stretchHold = StretchHold()
    @State private var recoveryContentToRestore: String?
    @EnvironmentObject var themeManager: ThemeManager

    // MARK: - Editor State
    // MARK: - Editor State
    // editorState moved to EditorController

    
    // MARK: - Body
    
    var body: some View {
        applyThemeModifiers(to:
            applyFileModifiers(to:
                applyNotificationModifiers(to:
                    ZStack {
                        VisualEffectView(material: .hudWindow, blendingMode: .withinWindow, state: .active, emphasized: false)
                            .ignoresSafeArea()
                        
                        themeManager.windowTint.ignoresSafeArea()
                        themeManager.mainBackground.ignoresSafeArea()
                        
                        mainLayout
                        
                        savePopup
                    }
                    .frame(minWidth: 300, maxWidth: .infinity, maxHeight: .infinity)
                    .cornerRadius(12)
                    .shadow(color: themeManager.shadowColor, radius: themeManager.shadowRadius, x: 0, y: 5)
                    .padding(.vertical, 12)
                    .background(WindowAccessor { window in self.hostingWindow = window })
                    // Extra document windows are AppKit NSWindows; SwiftUI
                    // never bridges `.toolbar` into those at the macOS 13
                    // deployment target, so they get a real NSToolbar hosting
                    // the same controls instead. The host no-ops for the
                    // SwiftUI main window, and stays out of the welcome
                    // screen, where the main window shows no toolbar either.
                    .background {
                        if !isShowingWelcome {
                            DocumentWindowToolbar(
                                left: titleBarUndoRedo,
                                title: titleBarDocumentTitle,
                                right: titleBarActions
                            )
                        }
                    }
                )
            )
        )
    }
    
   @ViewBuilder
    private func applyNotificationModifiers(to content: some View) -> some View {
        content
            .onReceive(NotificationCenter.default.publisher(for: .insertSnippet)) { notification in handleSnippetInsertion(notification: notification) }
            .onReceive(NotificationCenter.default.publisher(for: .backupProject)) { _ in handleBackup() }
            .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("insertLink"))) { _ in editorController.toggleLink() }
            .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("insertTable"))) { _ in editorController.insertTableSnippet() }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { notification in
                guard let window = notification.object as? NSWindow, window === hostingWindow else { return }
                ActiveProjectContext.shared.activate(editorController)
            }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { notification in
                // The pane's shell belongs to this window. Closing the window
                // must end it here, not wait for the app to quit; twice-closed
                // windows would otherwise leave shells running invisibly.
                guard let window = notification.object as? NSWindow, window === hostingWindow else { return }
                pythonTerminal.stop()
            }
            .onReceive(NotificationCenter.default.publisher(for: .menuCommand)) { notification in
                guard shouldHandleMenuCommand() else { return }
                if let command = notification.object as? String { handleMenuCommand(command) }
            }
            .onReceive(NotificationCenter.default.publisher(for: .pdfDidUpdate, object: compiler)) { notification in
                if let url = notification.userInfo?["url"] as? URL {
                    self.currentPDFURL = url
                    self.reloadToken = UUID()
                    if self.editorController.isNoteFile {
                        self.editorController.previewStale = false
                    }
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .requestSave)) { notification in 
                if let dict = notification.object as? [String: Any], let target = dict["target"] as? EditorController {
                    guard target === self.editorController else { return }
                    saveFile(to: dict["url"] as? URL)
                } else {
                    saveFile(to: notification.object as? URL) 
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .resetToWelcome)) { notification in
                guard targetedPayload(notification) != nil else { return }
                resetToWelcomeState()
            }
            .onReceive(NotificationCenter.default.publisher(for: .stopPreviewCompiler)) { notification in
                guard targetedPayload(notification) != nil else { return }
                compiler.cleanUp()
            }
            .background(WindowAccessor { window in adoptWindow(window) })
            .onReceive(NotificationCenter.default.publisher(for: .duplicateMainWindowRejected)) { notification in
                guard let window = notification.object as? NSWindow,
                      window === windowRole.window else { return }
                becomeDuplicate()
            }
            .onReceive(NotificationCenter.default.publisher(for: .reclaimPreviewCompiler)) { notification in
                guard targetedPayload(notification) != nil, !windowRole.isDuplicate else { return }
                // A duplicate's appearance pointed the shared controller's
                // diagnostics at its own compiler; point them back here.
                editorController.observeCompiler(compiler)
                // If the duplicate got as far as starting a watch, it evicted
                // this window's; bring the preview back.
                if !compiler.isWatching { scheduleCompilation(force: true) }
            }
    }

    /// Window-specific notifications carry `["target": EditorController, …]`.
    /// Returns the payload when it is meant for this window, else `nil`.
    private func targetedPayload(_ notification: Notification) -> [String: Any]? {
        guard let payload = notification.object as? [String: Any],
              let target = payload["target"] as? EditorController,
              target === editorController else { return nil }
        // Only the window registered for this controller acts, never a
        // duplicate view of the same controller.
        if let hostingWindow, let owner = AppDelegate.shared?.window(for: editorController),
           owner !== hostingWindow {
            return nil
        }
        return payload
    }

    /// Opens the rename alert for a file or folder from the project tree
    /// (context menu) or for the selected file (File menu). The field starts
    /// out with the full name including its extension, and the alert carries
    /// a warning whenever the typed name changes or drops the extension.
    @MainActor
    func beginRename(of url: URL) {
        var isDirectory: ObjCBool = false
        FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
        renameTargetURL = url
        renameTargetIsFolder = isDirectory.boolValue
        newFileName = url.lastPathComponent
        showRenameAlert = true
    }

    /// True when the typed name changes or drops the file's extension.
    /// Compared case-insensitively; folders have no extension to preserve.
    private var renameChangesExtension: Bool {
        guard let url = renameTargetURL, !renameTargetIsFolder else { return false }
        let newExtension = (newFileName as NSString).pathExtension
        return newExtension.caseInsensitiveCompare(url.pathExtension) != .orderedSame
    }

    private var renameAlertMessage: String {
        guard let url = renameTargetURL else { return "" }
        if renameTargetIsFolder {
            return "Enter a new name for this folder."
        }
        if renameChangesExtension {
            let newExtension = (newFileName as NSString).pathExtension
            if newExtension.isEmpty {
                return "Warning: removing the “.\(url.pathExtension)” extension may change how TypstEdit opens this file."
            }
            if url.pathExtension.isEmpty {
                return "Warning: adding the “.\(newExtension)” extension may change how TypstEdit opens this file."
            }
            return "Warning: changing the extension from “.\(url.pathExtension)” to “.\(newExtension)” may change how TypstEdit opens this file."
        }
        return "Enter a new name, including the extension."
    }

    /// Records the window this view lives in. The window can be reported
    /// before or after `AppDelegate` turns it away, so check here as well as
    /// on the rejection notification.
    private func adoptWindow(_ window: NSWindow) {
        guard windowRole.window !== window else { return }
        windowRole.window = window
        if AppDelegate.shared?.isRejectedDuplicate(window) == true {
            becomeDuplicate()
        }
    }

    /// This view is in a duplicate main window: stop its `typst watch`, drop
    /// any pending compile, and hand the shared controller back to the real
    /// window. From now on `scheduleCompilation` does nothing here.
    private func becomeDuplicate() {
        guard !windowRole.isDuplicate else { return }
        windowRole.isDuplicate = true
        compileDebounce.workItem?.cancel()
        compileDebounce.workItem = nil
        compiler.cleanUp()
        NotificationCenter.default.post(name: .reclaimPreviewCompiler, object: ["target": editorController])
    }

    /// Clears all document state so the welcome screen shows. Shared by the
    /// `.resetToWelcome` notification and the Dock-click reopen path.
    private func resetToWelcomeState() {
        // Clear the controller's document state first so that the
        // `onChange(of: selectedFile)` handler (fired by the `selectedFile = nil`
        // below) sees a nil `currentFileURL` and no unsaved changes, and returns
        // early instead of triggering a load or a save warning.
        // No document is shown on the welcome screen, and closing the window
        // also deletes its temp folder: stop the preview's `typst watch`.
        self.compiler.cleanUp()
        self.editorController.currentFileURL = nil
        self.editorController.syncSavedContent("")
        self.editorController.projectRootURL = nil
        self.editorController.sourceCode = ""
        self.selectedFile = nil
        self.fileSystem.currentFolder = nil
        self.fileSystem.isNewUnsavedFile = false
        self.currentPDFURL = nil
        self.editorController.isSidebarVisible = false
        // Invalidate any in-flight load so a stale background read can't
        // re-populate the editor after we've cleared it.
        self.currentLoadID = UUID()
    }

    private func handleStandaloneLoad(url: URL) {
        let apply = {
            // Load directly and keep `onChange(of: selectedFile)` from
            // starting a second load (or a second save prompt).
            if self.selectedFile != url { self.isInternalSelectionChange = true }
            // Leave the project *before* loading: the load records the file in
            // Open Recent from the window's state, and a standalone file must
            // be recorded as standalone, not as a member of the project this
            // window is leaving.
            self.fileSystem.currentFolder = nil
            self.fileSystem.rootNodes = []
            self.fileSystem.isNewUnsavedFile = false
            self.editorController.projectRootURL = nil
            self.editorController.isSidebarVisible = false
            self.selectedFile = url
            self.loadFile(url: url)
        }
        // Ask before replacing unsaved edits; the old code loaded first and
        // asked afterwards, so "Save" could write the new file's text over
        // the old file.
        if editorController.hasUnsavedChanges, let appDelegate = AppDelegate.shared {
            appDelegate.showSaveWarningAsync(for: editorController) { proceed in
                if proceed { apply() }
            }
        } else {
            apply()
        }
    }

    /// Clears the open document without a prompt (the caller already dealt
    /// with unsaved edits). Keeps the window and any project folder.
    private func closeCurrentDocument() {
        currentLoadID = UUID()
        editorController.closeDocument()
        currentPDFURL = nil
        externalChangeURL = nil
    }

    /// Keeps the window title, proxy icon and close-button "edited" dot in
    /// step with the document, so the Window menu lists every file.
    private func syncWindowDocumentState() {
        guard let window = hostingWindow else { return }
        let url = editorController.currentFileURL
        let title = url?.lastPathComponent ?? (fileSystem.isNewUnsavedFile ? "Untitled" : "TypstEdit")
        if window.title != title { window.title = title }
        // Tells project windows apart (also in the Window menu's tooltips).
        let subtitle = editorController.projectRootURL?.lastPathComponent ?? ""
        if window.subtitle != subtitle { window.subtitle = subtitle }
        let represented = editorController.isFileDeletedOnDisk ? nil : url
        if window.representedURL != represented { window.representedURL = represented }
        if window.isDocumentEdited != editorController.hasUnsavedChanges {
            window.isDocumentEdited = editorController.hasUnsavedChanges
        }
    }

    /// A window lands on the welcome screen at that screen's small natural
    /// size, and SwiftUI keeps that frame when the first document replaces
    /// the welcome layout. Stretch the window to the screen's visible frame
    /// first — the green zoom button's resize, not native full screen — and
    /// only then let the document appear, so it is laid out once, at its final
    /// size, instead of snapping from small to large.
    ///
    /// The resize animates over the welcome screen, which is light enough to
    /// re-layout every frame without stutter; `stretchHold` keeps that screen
    /// up until the animation ends, or its deadline passes (see
    /// `isShowingWelcome`). A window that already fills (or overflows) the
    /// screen keeps its frame and shows the document straight away.
    private func stretchWindowToScreen() {
        guard !windowRole.isDuplicate,
              let window = hostingWindow,
              AppDelegate.shared?.isRejectedDuplicate(window) != true,
              !window.styleMask.contains(.fullScreen),
              let screen = window.screen ?? NSScreen.main else { return }
        let target = screen.visibleFrame
        guard window.frame.width < target.width || window.frame.height < target.height else { return }
        // Off screen (hidden, miniaturized): nothing to animate over.
        guard window.isVisible else {
            window.setFrame(target, display: false, animate: false)
            return
        }

        let duration: TimeInterval = 0.3
        let hold = stretchHold
        hold.begin(maxDuration: duration + 0.3)
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = duration
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            window.animator().setFrame(target, display: true)
        }, completionHandler: {
            // AppKit calls this on the main thread once the frame animation ends.
            MainActor.assumeIsolated { hold.end() }
        })
    }

    @ViewBuilder
    private func applyFileModifiers(to content: some View) -> some View {
        content
            .onChange(of: selectedFile) { newValue in handleFileSelectionChange(newValue: newValue) }
            .onChange(of: isWelcomeScreen) { isWelcome in
                // The first document is replacing the welcome screen: grow
                // the window to the full work area first, over the welcome
                // screen, then reveal the document (see `stretchWindowToScreen`).
                if isWelcome {
                    stretchHold.end()
                } else {
                    stretchWindowToScreen()
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .openStandaloneFile)) { notification in
                let isMain = (self.editorController === AppDelegate.shared?.editorController)
                if let dict = notification.object as? [String: Any], let target = dict["target"] as? EditorController {
                    // Directed specific load instruction
                    guard target === self.editorController else { return }
                    if let url = dict["url"] as? URL { self.handleStandaloneLoad(url: url) }
                } else if let url = notification.object as? URL {
                    // Legacy un-targeted request: let the app pick the window
                    // (an already-open copy, an idle window, or a new one).
                    guard isMain else { return }
                    if let appDelegate = AppDelegate.shared {
                        appDelegate.openDocuments([url])
                    } else {
                        self.handleStandaloneLoad(url: url)
                    }
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .openProjectAndFile)) { notification in
                guard let payload = targetedPayload(notification), let url = payload["url"] as? URL else { return }
                // The window already shows the project when the file is one
                // of its own; only a different folder is (re)loaded. Do this
                // *before* the load: the load records the file in Open Recent
                // from the window's project, and it must not be recorded
                // against the folder this window is leaving.
                let folder = (payload["root"] as? URL) ?? fileSystem.currentFolder.flatMap { root in
                    url.standardizedFileURL.path.hasPrefix(root.standardizedFileURL.path + "/") ? root : nil
                } ?? url.deletingLastPathComponent()
                if fileSystem.currentFolder.map({ !ProjectWindowRouter.isSameFolder($0, folder) }) ?? true {
                    fileSystem.currentFolder = folder
                    fileSystem.loadFiles()
                }
                fileSystem.isNewUnsavedFile = false
                editorController.isSidebarVisible = true
                self.selectedFile = url
                self.loadFile(url: url)
            }
            .onReceive(NotificationCenter.default.publisher(for: .openNotebooks)) { notification in
                guard let payload = targetedPayload(notification) else { return }
                fileSystem.currentFolder = NotebookManager.shared.rootDirectory
                NotebookManager.shared.loadNotebooks()
                fileSystem.isNewUnsavedFile = false
                fileSystem.rootNodes = []
                editorController.isSidebarVisible = true
                if let note = payload["file"] as? URL {
                    self.selectedFile = note
                    self.loadFile(url: note)
                } else {
                    self.selectedFile = nil
                    self.editorController.currentFileURL = nil
                    self.editorController.sourceCode = ""
                    self.currentPDFURL = nil
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .openProjectFolder)) { notification in
                guard let payload = targetedPayload(notification), let url = payload["url"] as? URL else { return }
                fileSystem.currentFolder = url
                fileSystem.isNewUnsavedFile = false
                fileSystem.loadFiles()
                editorController.isSidebarVisible = true

                let mainFile = url.appendingPathComponent("main.typ")
                let fileToOpen = (payload["file"] as? URL)
                    ?? (FileManager.default.fileExists(atPath: mainFile.path) ? mainFile : nil)
                if let fileToOpen {
                    self.selectedFile = fileToOpen
                    self.loadFile(url: fileToOpen)
                } else {
                    self.selectedFile = nil
                    self.editorController.currentFileURL = nil
                    self.editorController.sourceCode = ""
                    self.currentPDFURL = nil
                    // No file to record, so record the project itself: it can
                    // then be reopened from Open Recent (a notebook under Git
                    // opened with "Open as Project", for one).
                    RecentFilesManager.shared.addProjectFolder(url)
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .fileDidCreate)) { notification in
                // Directed at one window: a file to show, or (no "url") a
                // new untitled buffer.
                guard let payload = targetedPayload(notification) else { return }
                if let url = payload["url"] as? URL {
                    self.selectedFile = url
                    fileSystem.isNewUnsavedFile = false
                } else {
                    self.closeCurrentDocument()
                    self.selectedFile = nil
                    fileSystem.isNewUnsavedFile = true
                    self.editorController.isSidebarVisible = false
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .requestRename)) { notification in
                guard let url = targetedPayload(notification)?["url"] as? URL else { return }
                self.beginRename(of: url)
            }
            .onReceive(NotificationCenter.default.publisher(for: .fileOperationDidFail)) { notification in
                guard let message = targetedPayload(notification)?["message"] as? String else { return }
                self.fileOperationErrorMessage = message
                self.showFileOperationErrorAlert = true
            }
            .onReceive(NotificationCenter.default.publisher(for: .fileDidRename)) { notification in
                guard let newURL = targetedPayload(notification)?["new"] as? URL else { return }
                self.selectedFile = newURL
            }
            .onReceive(NotificationCenter.default.publisher(for: .aiChatModifiedFile)) { notification in
                // Every window's ContentView gets this (not just the main
                // one) — whichever one actually has the changed file open
                // reacts, the rest ignore it.
                guard let changedURL = notification.object as? URL,
                      let openURL = self.editorController.currentFileURL,
                      changedURL.resolvingSymlinksInPath().path == openURL.resolvingSymlinksInPath().path else { return }
                self.handleExternalDiskChange(at: changedURL, userInitiated: false)
            }
            .onReceive(NotificationCenter.default.publisher(for: .gitWorkingTreeDidChange)) { notification in
                // Pull, checkout, stash, merge and similar Git actions can
                // rewrite any file in the repository. Every window examines
                // its own open file: a clean buffer reloads at once, and a
                // buffer with unsaved edits only shows the reload badge.
                guard let root = notification.object as? URL,
                      let openURL = self.editorController.currentFileURL else { return }
                let rootPath = root.resolvingSymlinksInPath().standardizedFileURL.path
                let filePath = openURL.resolvingSymlinksInPath().standardizedFileURL.path
                guard filePath.hasPrefix(rootPath + "/") else { return }
                guard FileManager.default.fileExists(atPath: openURL.path) else {
                    // The file is not on this branch, or Git removed it. Keep
                    // the buffer instead of a "file not found" alert.
                    editorController.isFileDeletedOnDisk = true
                    editorController.showStatus("\(openURL.lastPathComponent) no longer exists in the working tree", duration: 4.0)
                    return
                }
                self.handleExternalDiskChange(at: openURL, userInitiated: false)
            }
            .onReceive(NotificationCenter.default.publisher(for: FileSystemModel.projectFilesDidChange)) { notification in
                // A write landed anywhere in the open project. The project
                // watcher saw it the moment it happened, so the open document
                // can refresh without waiting for the poll below. Writes this
                // app makes itself are filtered by the disk-state check in
                // `handleExternalDiskChange`.
                if let urls = notification.object as? [URL] {
                    self.handleProjectFileChanges(urls)
                }
            }
            .onChange(of: editorController.currentFileURL) { _ in syncWindowDocumentState() }
            .onChange(of: editorController.projectRootURL) { _ in syncWindowDocumentState() }
            // Window level, not on the sidebar: the sidebar is not in the view
            // tree while hidden, and window routing relies on this root.
            .onChange(of: fileSystem.currentFolder) { newFolder in editorController.projectRootURL = newFolder }
            .onChange(of: editorController.hasUnsavedChanges) { _ in syncWindowDocumentState() }
            .onChange(of: editorController.isFileDeletedOnDisk) { _ in syncWindowDocumentState() }
            .onChange(of: fileSystem.isNewUnsavedFile) { _ in syncWindowDocumentState() }
            .onChange(of: hostingWindow) { _ in syncWindowDocumentState() }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                // Catches edits made in another app while this one was in the
                // background — snappier than waiting for the next poll tick.
                self.checkForExternalDiskChange()
            }
            .task {
                // Backstop only: the project watcher (see SidebarView) catches
                // every write in the open project the moment it lands, and
                // AI Chat's edits arrive as notifications. This slow stat
                // covers the cases the watcher cannot see — a standalone file
                // with no project open, a sync tool touching only the open
                // document. It is deliberately cheap: one `stat` per tick.
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                    self.checkForExternalDiskChange()
                }
            }
    }

    /// Handles a batch of changed paths from the project watcher. Only the
    /// document this window is showing matters here; the rest of the batch is
    /// the sidebar's business (and the index's).
    /// Files a Typst document can pull in (`#import`/`#include`, `image`,
    /// `bibliography`, data loaders). A change to one of these must refresh a
    /// preview whose `typst watch` was stopped for being idle.
    private static let compileDependencyExtensions: Set<String> = [
        "typ", "bib", "yml", "yaml", "json", "toml", "csv", "xml", "txt", "md",
        "png", "jpg", "jpeg", "gif", "svg", "webp", "pdf", "wasm", "otf", "ttf",
    ]

    /// While the watch runs it notices changed dependencies itself; once it
    /// was stopped for idleness nothing does, so restart it here.
    private func restartIdlePreviewIfDependencyChanged(_ urls: [URL], openPath: String) {
        guard compiler.isIdleStopped, !windowRole.isDuplicate else { return }
        let relevant = urls.contains { url in
            let path = url.resolvingSymlinksInPath().standardizedFileURL.path
            guard path != openPath else { return false }
            // Our own scratch output must never wake the compiler, or the
            // fresh PDF would trigger the next compile forever.
            let components = Set(url.pathComponents)
            guard components.isDisjoint(with: ["temp", "backups", "vectorcaches", ProjectSettingsManager.dotFolderName]) else { return false }
            return Self.compileDependencyExtensions.contains(url.pathExtension.lowercased())
        }
        if relevant { scheduleCompilation(force: true) }
    }

    private func handleProjectFileChanges(_ urls: [URL]) {
        guard let openURL = editorController.currentFileURL else { return }
        let openPath = openURL.resolvingSymlinksInPath().standardizedFileURL.path
        restartIdlePreviewIfDependencyChanged(urls, openPath: openPath)
        // An atomic save writes a temp file and renames it over the target, so
        // the batch can name the file itself or its folder; comparing both
        // covers the rename form as well as an in-place rewrite.
        for url in urls {
            let changed = url.resolvingSymlinksInPath().standardizedFileURL.path
            if changed == openPath {
                checkForExternalDiskChange()
                return
            }
        }
    }

    /// Stats the open file and flags `externalDiskChangeAvailable` if its
    /// on-disk modification date has moved past what we last loaded/saved as.
    /// Never reloads by itself — only `handleExternalDiskChange` decides what
    /// to do with that, and only once there's actually somewhere to look.
    private func checkForExternalDiskChange() {
        guard let url = editorController.currentFileURL else { return }
        let exists = FileManager.default.fileExists(atPath: url.path)
        if !exists {
            if !editorController.isFileDeletedOnDisk {
                editorController.isFileDeletedOnDisk = true
                editorController.externalDiskChangeAvailable = false
                editorController.showStatus("“\(url.lastPathComponent)” was deleted or moved on disk", duration: 4.0)
            }
            return
        }
        if editorController.isFileDeletedOnDisk {
            // The file came back (Git branch switch, undo in Finder, ...).
            editorController.isFileDeletedOnDisk = false
            handleExternalDiskChange(at: url, userInitiated: false)
            return
        }
        guard let known = editorController.knownDiskModificationDate,
              let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let mtime = attrs[.modificationDate] as? Date,
              mtime > known else { return }
        handleExternalDiskChange(at: url, userInitiated: false)
    }

    /// The single place that decides what an externally-changed file means
    /// for the editor right now — shared by the instant AI Chat notification,
    /// the background poll/refocus check, and the toolbar reload
    /// button/badge.
    ///
    /// - A clean document (no unsaved edits) is always safe to refresh, so it
    ///   just happens — automatically when detected, or on demand.
    /// - Unsaved edits make a silent reload destructive, so this only lights
    ///   up the badge/button; the confirmation to actually discard those
    ///   edits is shown only when `userInitiated` is true, i.e. the person
    ///   chose to act on it rather than the app interrupting them mid-edit.
    private func handleExternalDiskChange(at url: URL, userInitiated: Bool) {
        guard editorController.hasUnsavedChanges else {
            // If the bytes on disk are exactly what the editor already shows
            // (e.g. our own auto-save bumped the mtime without re-baselining),
            // reloading would be a no-op that still tears down and rebuilds
            // the preview — the "viewer never stays open" loop. Just adopt the
            // new disk state instead.
            if editorController.currentFileType == .binary {
                if let diskSize = try? BinaryFileStream.fileSize(at: url),
                   diskSize == editorController.binaryFileSize,
                   let diskChunk = try? BinaryFileStream.readChunk(
                       from: url,
                       offset: editorController.binaryWindowOffset,
                       length: editorController.binaryPageSize
                   ),
                   diskChunk == editorController.binaryData {
                    editorController.noteDiskState(for: url)
                    return
                }
            } else if let disk = try? String(contentsOf: url, encoding: .utf8),
                      disk == editorController.sourceCode {
                editorController.noteDiskState(for: url)
                return
            }
            loadFile(url: url, recordInRecents: false)
            editorController.showStatus("Reloaded \(url.lastPathComponent) from disk", duration: 2.0)
            return
        }

        externalChangeURL = url
        editorController.externalChangeFileName = url.lastPathComponent
        editorController.externalDiskChangeAvailable = true
        if userInitiated {
            editorController.showExternalChangeAlert = true
        }
    }

    /// The editor toolbar's reload button and the "changed on disk" badge
    /// both call this — a manual, always-available version of the same
    /// check, regardless of whether anything was actually detected yet.
    private func reloadCurrentFileFromDisk() {
        guard let url = editorController.currentFileURL else { return }
        handleExternalDiskChange(at: url, userInitiated: true)
    }

    @ViewBuilder
    private func applyThemeModifiers(to content: some View) -> some View {
        content
            .onReceive(editorController.sourceCodeDidChange) { newValue in
                editorController.checkUnsavedChanges(currentContent: newValue)
                let isProgrammatic = editorController.isApplyingProgrammaticChange
                if editorController.isNoteFile && editorController.hasUnsavedChanges,
                   editorController.previewStale != !isProgrammatic {
                    editorController.previewStale = !isProgrammatic
                }
                scheduleCompilation(with: newValue, force: isProgrammatic)
            }
            .onChange(of: editorController.viewMode) { _ in
                if editorController.viewMode != .editorOnly,
                   editorController.isNoteFile,
                   currentPDFURL == nil {
                    scheduleCompilation(force: true)
                }
            }
            .preferredColorScheme(themeManager.appTheme.colorScheme)
            .onAppear {
                fileSystem.documentController = editorController
                // This window's compiler and scratch files are its own.
                compiler.scratchNamespace = editorController.projectContext.instanceID
                editorController.observeCompiler(compiler)
                ActiveProjectContext.shared.activate(editorController)
                if editorController.pendingWelcomeReset {
                    // Dock-click reopen: land on the welcome screen, not the
                    // last file (whose URL lingers in `selectedFile`).
                    editorController.pendingWelcomeReset = false
                    resetToWelcomeState()
                } else if let file = selectedFile {
                    // Re-showing the file the window already had, not an
                    // open: SwiftUI re-creates the main window (with fresh,
                    // project-less state), which must not rewrite its entry.
                    loadFile(url: file, recordInRecents: false)
                }
                applyAppKitAppearance(themeManager.appTheme)
                editorController.applyTheme()
                syncPreviewTheme()
                typstUpdater.checkOnLaunchIfNeeded()
            }
            .onChange(of: themeManager.appTheme) { newTheme in 
                editorController.setupDefaultConfiguration()
                applyAppKitAppearance(newTheme)
                editorController.applyTheme() 
                syncPreviewTheme()
            }
            .onChange(of: colorScheme) { _ in 
                editorController.setupDefaultConfiguration()
                editorController.applyTheme() 
                syncPreviewTheme()
            }
            .onChange(of: typstUpdater.isUpdating) { isUpdating in
                if !isUpdating && typstUpdater.lastError == nil && typstUpdater.progress >= 1.0 {
                    editorController.showStatus(typstUpdater.status, duration: 4.0)
                }
            }
    }
    
    // MARK: - Subviews
    
    private var mainLayout: some View {
        VStack(spacing: 0) {
            Group {
                if isShowingWelcome {
                    WelcomeView(model: fileSystem, onOpen: { file in
                        AppDelegate.shared?.openRecent(file, preferring: editorController)
                    })
                    .background(themeManager.mainBackground)
                } else {
                    documentLayout
                }
            }
            // The content takes every pixel the status bar does not, so the
            // bar stays pinned to the bottom edge instead of floating mid-window.
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .layoutPriority(1)

            statusBar
        }
    }

    /// Everything below the window's status bar: sidebar, editor and preview.
    /// Kept separate from `mainLayout` so the status bar can sit outside the
    /// sidebar (full window width) and stay put across every layout.
    private var documentLayout: some View {
        VStack(spacing: 0) {
            // Sidebar defaults to a narrow, explorer-style fixed width
            // (like VS Code's side bar); the editor + preview fill the
            // rest and split it evenly. Still drag-resizable.
            FractionalSplitView(
                // No visible feature means no empty sidebar pane.
                showLeft: editorController.isSidebarVisible && !sidebarVisibility.panels.isEmpty,
                initialLeftWidth: 252
            ) {
                sidebarPanel
            } right: {
                Group {
                    if selectedFile != nil || fileSystem.isNewUnsavedFile {
                        editorPreviewArea
                    } else {
                        emptyStateView
                    }
                }
            }
        }
        .onChange(of: editorController.isPreviewDarkMode) { newValue in
            compiler.isDarkMode = newValue
            scheduleCompilation()
        }
        .onChange(of: generalSettings.keepWithNextHeadings) { _ in
            // The preamble injected into the shadow source changes,
            // so the preview must be recompiled to match.
            scheduleCompilation()
        }
        .toolbar { appToolbar }
        .onChange(of: compiler.errors) { newErrors in
            editorController.errors = newErrors
            editorController.needsRedraw()
        }
    }

    /// The welcome screen is the one window state with no document, no project
    /// and no sidebar — the status bar hides its document readouts there but
    /// still spans the window.
    private var isWelcomeScreen: Bool {
        fileSystem.currentFolder == nil && !fileSystem.isNewUnsavedFile && selectedFile == nil
    }

    /// What the window shows as its welcome screen: the real one, or the one
    /// held up while the window stretches to full size for the document that
    /// is already loading behind it (see `stretchWindowToScreen`).
    private var isShowingWelcome: Bool {
        isWelcomeScreen || stretchHold.isActive
    }

    /// A document (saved or unsaved) is open in the editor/preview area.
    private var hasOpenDocument: Bool {
        selectedFile != nil || fileSystem.isNewUnsavedFile
    }

    /// View-mode buttons only mean something when there are two panes to
    /// arrange: the PDF preview for Typst/Markdown, the terminal for Python.
    private var showsViewModeControls: Bool {
        hasOpenDocument
            && (editorController.isTypstFile || editorController.isMarkdownFile || editorController.isPythonFile)
    }
    
    private var sidebarVisibility: SidebarVisibility {
        generalSettings.sidebarVisibility(chatEnabled: aiSettings.chatEnabled)
    }

    private var sidebarTabs: [AccessibleTab<EditorController.SidebarContent>] {
        let tabs = [
            AccessibleTab(EditorController.SidebarContent.files, title: "Files", systemImage: "doc.text", selectedSystemImage: "doc.text.fill", color: themeManager.tabColor(.blue)),
            AccessibleTab(EditorController.SidebarContent.aiChat, title: "AI Chat", systemImage: "bubble.left.and.text.bubble.right", selectedSystemImage: "bubble.left.and.text.bubble.right.fill", color: themeManager.tabColor(.purple)),
            AccessibleTab(EditorController.SidebarContent.calculator, title: "Calculator", systemImage: "function", selectedSystemImage: "function", color: themeManager.tabColor(.green)),
        ]
        return tabs.filter { sidebarVisibility.panels.contains($0.value) }
    }

    /// Only visible features participate in the tabs or the active panel.
    private var sidebarPanel: some View {
        VStack(spacing: 0) {
            if !sidebarTabs.isEmpty {
                AccessibleTabStrip(tabs: sidebarTabs, selection: $editorController.sidebarContent)
                    .padding(.horizontal, 8)
                    .padding(.top, 8)
            }

            switch sidebarVisibility.resolvedPanel(editorController.sidebarContent) {
            case .files:
                SidebarView(model: fileSystem, selectedFile: $selectedFile, compiler: compiler, editorController: editorController,
                            sourceControl: sourceControl, ragManager: editorController.projectContext.rag)
            case .aiChat:
                AIChatPanel(controller: editorController, store: editorController.projectContext.chat)
            case .calculator:
                CalculatorView(session: editorController.calculatorSession, editorController: editorController)
            case nil:
                // Not reached: the split view hides the pane in this state.
                EmptyView()
            }
        }
        .background(themeManager.sidebarBackground.ignoresSafeArea())
        .onAppear {
            editorController.projectRootURL = fileSystem.currentFolder
            reconcileSidebarSelection()
        }
        .onChange(of: sidebarVisibility) { _ in reconcileSidebarSelection() }
        .onChange(of: editorController.sidebarContent) { _ in reconcileSidebarSelection() }
    }

    private func reconcileSidebarSelection() {
        if let panel = sidebarVisibility.resolvedPanel(editorController.sidebarContent),
           panel != editorController.sidebarContent {
            editorController.sidebarContent = panel
        }
    }

    private var editorPreviewArea: some View {
        ZStack {
            themeManager.contentOverlay.ignoresSafeArea()
            themeManager.mainBackground.ignoresSafeArea()

            let isTypst = editorController.currentFileType == .typst
            let isCompilable = isTypst || editorController.isMarkdownFile
            let isPython = editorController.isPythonFile

            if isCompilable {
                if editorController.viewMode == .editorOnly {
                    editorBox.padding(.horizontal, 12)
                } else if editorController.viewMode == .previewOnly {
                    pdfBox.padding(.leading, 12)
                } else {
                    ResizableSplitView(isVertical: editorController.isVerticalSplit) {
                        editorBox.padding(.leading, 12)
                    } right: {
                        pdfBox
                    }
                }
            } else if isPython {
                // A Python file has nothing to render, so the right pane is
                // a terminal that runs it instead of an empty PDF preview.
                if editorController.viewMode == .editorOnly {
                    editorBox.padding(.horizontal, 12)
                } else if editorController.viewMode == .previewOnly {
                    pythonTerminalBox.padding(.leading, 12)
                } else {
                    ResizableSplitView(isVertical: editorController.isVerticalSplit) {
                        editorBox.padding(.leading, 12)
                    } right: {
                        pythonTerminalBox
                    }
                }
            } else {
                editorBox.padding(.horizontal, 12)
            }
        }
        .layoutPriority(1)
    }
    
    /// The window's status bar. It sits below every layout — the welcome
    /// screen, "Select a file", all three editor layouts, image/PDF previews
    /// and the calculator panel — so the sidebar, panels and layout controls
    /// are always reachable, even when no document can give the editor focus.
    ///
    /// Document readouts (word count, syntax, view-mode buttons, Run) appear
    /// only when there is a document whose values mean something; the window
    /// and panel controls are always here.
    private var statusBar: some View {
        HStack(spacing: 8) {
            // Sidebar and its panels belong to the document workspace, which
            // the welcome screen replaces with recent files. Hide them there
            // rather than show toggles that would have nothing to reveal.
            if !isShowingWelcome {
                Button(action: {
                    withAnimation {
                        editorController.isSidebarVisible.toggle()
                    }
                }) {
                    Image(systemName: "sidebar.left")
                        .font(.system(size: 11))
                        .foregroundColor(editorController.isSidebarVisible ? .accentColor : themeManager.textColor.opacity(0.7))
                }
                .buttonStyle(.plain)
                .disabled(sidebarVisibility.panels.isEmpty)
                .help(sidebarVisibility.panels.isEmpty
                      ? "All sidebar features are hidden. Show them in View → Sidebar Features."
                      : "Toggle Sidebar")

                Divider().frame(height: 12).padding(.horizontal, 4)
            }

            // Active Typst compiler version
            if let typstVersion = typstUpdater.currentVersion {
                Text("Typst \(typstVersion)")
                    .font(.caption)
                    .monospacedDigit()
                    .lineLimit(1)
                    .foregroundColor(themeManager.textColor)
                    .help("Typst compiler version")

                Divider().frame(height: 12).padding(.horizontal, 4)
            }

            // Word count is a property of a Typst document's rendered text, so
            // there is nothing to show on the welcome screen or for non-Typst
            // files (whose count would be the previous document's).
            if hasOpenDocument && editorController.isTypstFile {
                Text("Words: \(editorController.wordCount.formatted())")
                    .font(.caption)
                    .monospacedDigit()
                    .lineLimit(1)
                    .foregroundColor(themeManager.textColor)

                Divider().frame(height: 12).padding(.horizontal, 4)
            }

            // Working on code or plain text instead of a Typst document?
            // Name the syntax so it is obvious which grammar is coloring
            // the file, and keep the view-mode buttons below hidden — there
            // is no preview to split (Python is the exception: its pane is
            // the terminal, so it does have a right-hand pane to show).
            if hasOpenDocument && editorController.currentFileType.isTextual
                && !editorController.isTypstFile && !editorController.isMarkdownFile {
                Text(editorController.currentSyntaxName)
                    .font(.caption2.weight(.semibold))
                    .lineLimit(1)
                    .foregroundColor(themeManager.textColor.opacity(0.8))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.primary.opacity(0.08))
                    .clipShape(Capsule())
                    .help("Syntax highlighting: \(editorController.currentSyntaxName)")

                Divider().frame(height: 12).padding(.horizontal, 4)
            }

            // View Mode Options — Typst and Markdown documents get the
            // PDF preview; Python files get the terminal in the same
            // right-hand slot, so the same three layouts apply to both.
            if showsViewModeControls {
                viewModeControls
            }

            // Python files: one-click Run. The pane header has the same
            // button; this one is where a user looks first.
            if hasOpenDocument && editorController.isPythonFile {
                Button(action: runPythonFile) {
                    HStack(spacing: 3) {
                        Image(systemName: "play.fill")
                            .font(.system(size: 10))
                        Text("Run")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .foregroundColor(themeManager.textColor.opacity(0.85))
                }
                .buttonStyle(.plain)
                .help("Run this Python file in the terminal (Cmd+Option+R)")
            }

            // AI Chat and Calculator are sidebar panels, not document views:
            // they stay reachable whatever the editor is showing.
            if !isShowingWelcome {
                if aiSettings.chatEnabled {
                    Button(action: {
                        withAnimation { editorController.toggleAIChatPanel() }
                    }) {
                        Image(systemName: "bubble.left.and.text.bubble.right")
                            .font(.system(size: 11))
                            .foregroundColor(editorController.isSidebarVisible && editorController.sidebarContent == .aiChat ? .accentColor : themeManager.textColor.opacity(0.7))
                    }
                    .buttonStyle(.plain)
                    .help("Toggle AI Chat")
                }

                if generalSettings.showCalculator {
                    Button(action: {
                        withAnimation { editorController.toggleCalculatorPanel() }
                    }) {
                        Image(systemName: "function")
                            .font(.system(size: 11))
                            .foregroundColor(editorController.isSidebarVisible && editorController.sidebarContent == .calculator ? .accentColor : themeManager.textColor.opacity(0.7))
                    }
                    .buttonStyle(.plain)
                    .help("Toggle Calculator")
                }

                Divider().frame(height: 12).padding(.horizontal, 4)
            }

            Button(action: {
                toggleWindowMaximize()
            }) {
                Image(systemName: "macwindow")
                    .font(.system(size: 11))
                    .foregroundColor(themeManager.textColor.opacity(0.7))
            }
            .buttonStyle(.plain)
            .help("Toggle Maximize / Window")

            Spacer(minLength: 8)

            HStack(spacing: 8) {
                // AI / Intellisense Status Indicator
                if aiService.isFetching || aiSettings.intellisenseEnabled || aiSettings.isEnabled {
                    HStack(spacing: 4) {
                        if aiService.isFetching {
                            ProgressView()
                                .controlSize(.small)
                                .scaleEffect(0.6)
                            Text("AI")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundColor(.blue)
                        } else if aiSettings.intellisenseEnabled {
                            Text("Intellisense")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundColor(.green)
                        } else if aiSettings.isEnabled {
                            Text("AI")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundColor(.blue.opacity(0.7))
                        }
                    }
                }

                // Typst Update Status Indicator
                if typstUpdater.isUpdating {
                    HStack(spacing: 6) {
                        ProgressView(value: typstUpdater.progress)
                            .progressViewStyle(.linear)
                            .frame(width: 50)
                        Text(typstUpdater.status)
                            .font(.caption2)
                            .lineLimit(1)
                            .foregroundColor(.secondary)
                    }
                } else if typstUpdater.showResult {
                    // Lingers after the update ends so the outcome is visible
                    HStack(spacing: 4) {
                        Image(systemName: typstUpdater.resultIsSuccess ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                            .font(.system(size: 10))
                            .foregroundColor(typstUpdater.resultIsSuccess ? .green : .orange)
                        Text(typstUpdater.status)
                            .font(.caption2)
                            .lineLimit(1)
                            .foregroundColor(.secondary)
                    }
                    .transition(.opacity)
                    .help(typstUpdater.lastError ?? typstUpdater.status)
                }

                // Editor Status Message (e.g., "File Saved")
                if editorController.showStatusMessage {
                    Text(editorController.statusMessage)
                        .font(.caption)
                        .lineLimit(1)
                        .foregroundColor(.secondary)
                        .transition(.opacity)
                }

                // Non-portable Typst badge: shown while the document uses
                // TypstEdit calculator features (#calc, calc-param, plot,
                // BesselJ …). Notes are exempt — they are TypstEdit-native.
                if compiler.usesNonPortableCalcFeatures {
                    HStack(spacing: 4) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 10))
                        Text("Non-portable Typst")
                            .font(.system(size: 10, weight: .semibold))
                    }
                    .foregroundColor(.orange)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.orange.opacity(0.12))
                    .clipShape(Capsule())
                    .help(compiler.calcFeatureSummaryText.map {
                        "Uses TypstEdit calculator features (\($0)). This document will not compile in standard Typst. Notes are exempt."
                    } ?? "Uses TypstEdit calculator features that standard Typst does not have.")
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
        .background(Color.primary.opacity(0.3))
        .overlay(Rectangle().fill(Color.gray.opacity(0.2)).frame(height: 1), alignment: .top)
    }

    /// The four layout buttons. Kept in one place so the status bar stays
    /// readable and the active layout is highlighted the same way everywhere.
    private var viewModeControls: some View {
        HStack(spacing: 8) {
            Button(action: {
                editorController.viewMode = .editorOnly
            }) {
                Image(systemName: "doc.text")
                    .font(.system(size: 11))
                    .foregroundColor(editorController.viewMode == .editorOnly ? .accentColor : themeManager.textColor.opacity(0.7))
            }
            .buttonStyle(.plain)
            .help("Only Show Editor")

            Button(action: {
                editorController.viewMode = .previewOnly
            }) {
                Image(systemName: editorController.isPythonFile ? "terminal" : "doc.richtext")
                    .font(.system(size: 11))
                    .foregroundColor(editorController.viewMode == .previewOnly ? .accentColor : themeManager.textColor.opacity(0.7))
            }
            .buttonStyle(.plain)
            .help(editorController.isPythonFile ? "Only Show Terminal" : "Preview Only")

            Button(action: {
                editorController.viewMode = .both
                editorController.isVerticalSplit = true
            }) {
                Image(systemName: "square.split.2x1")
                    .font(.system(size: 11))
                    .foregroundColor(editorController.viewMode == .both && editorController.isVerticalSplit ? .accentColor : themeManager.textColor.opacity(0.7))
            }
            .buttonStyle(.plain)
            .help("Split Vertically")

            Button(action: {
                editorController.viewMode = .both
                editorController.isVerticalSplit = false
            }) {
                Image(systemName: "square.split.1x2")
                    .font(.system(size: 11))
                    .foregroundColor(editorController.viewMode == .both && !editorController.isVerticalSplit ? .accentColor : themeManager.textColor.opacity(0.7))
            }
            .buttonStyle(.plain)
            .help("Split Horizontally")
        }
    }

    private var pdfBox: some View {
        ZStack {
            themeManager.pdfBackground
                .contentShape(Rectangle())
                .onTapGesture(count: 2) { toggleWindowMaximize() }
            PreviewView(
                url: currentPDFURL,
                reloadToken: reloadToken,
                colorBlindnessMode: editorController.colorBlindnessMode,
                isPreviewDarkMode: editorController.isPreviewDarkMode,
                zoomScale: CGFloat(editorController.pdfZoomFactor),
                onZoomScaleChange: { newZoom in
                    DispatchQueue.main.async {
                        editorController.pdfZoomFactor = Double(newZoom)
                    }
                },
                onEffectiveScaleChange: { scale in
                    DispatchQueue.main.async {
                        editorController.pdfEffectiveScale = scale
                    }
                },
                onWordCountChange: { count in DispatchQueue.main.async { editorController.wordCount = count } }
            )
            .padding(20)
            
            if compiler.isCompiling {
                ProgressView()
                    .controlSize(.large)
                    .padding()
                    .background(.ultraThinMaterial)
                    .cornerRadius(10)
            }
        }
        .overlay(alignment: .topLeading) {
            // Notes only refresh their PDF on explicit Save. While the user is still
            // editing, surface a low-profile badge on the preview so it's obvious the
            // rendered PDF is behind the text. Tapping it save+recompiles immediately.
            if editorController.isNoteFile,
               editorController.previewStale,
               !compiler.isCompiling,
               currentPDFURL != nil {
                Button(action: { scheduleCompilation(force: true) }) {
                    HStack(spacing: 5) {
                        Image(systemName: "clock.arrow.circlepath")
                            .font(.system(size: 10, weight: .semibold))
                        Text("Stale preview — tap to update")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .foregroundColor(.white.opacity(0.95))
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(Color.orange.opacity(0.9))
                    .clipShape(Capsule())
                    .overlay(Capsule().stroke(Color.white.opacity(0.25), lineWidth: 0.5))
                }
                .buttonStyle(.plain)
                .help("Notes update their preview on Save. Click to save and rebuild now.")
                .padding(10)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if currentPDFURL != nil || editorController.isTypstFile {
                pdfZoomControls
                    .padding(14)
            }
        }
        .cornerRadius(12)
        .shadow(color: themeManager.shadowColor, radius: themeManager.shadowRadius, x: 0, y: 5)
        .padding(.vertical, 12)
        .padding(.trailing, 12)
    }

    private var pdfZoomControls: some View {
        HStack(spacing: 2) {
            zoomButton(icon: "minus") { editorController.pdfZoomOut() }

            Text(zoomLabel)
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .frame(width: 46)
                .foregroundColor(themeManager.textColor)
                .help("Current zoom")
                .contentShape(Rectangle())
                .onTapGesture(count: 2) { editorController.fitPDFToWindow() }

            zoomButton(icon: "plus") { editorController.pdfZoomIn() }

            Divider()
                .frame(height: 14)
                .padding(.horizontal, 2)

            zoomButton(icon: "arrow.up.left.and.arrow.down.right") {
                editorController.fitPDFToWindow()
            }

            Divider()
                .frame(height: 14)
                .padding(.horizontal, 2)

            zoomButton(icon: "arrow.clockwise") {
                scheduleCompilation(with: editorController.sourceCode, force: true)
                reloadToken = UUID()
            }
            .help("Refresh Preview (Cmd+R)")
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.primary.opacity(0.1), lineWidth: 1))
    }

    private var zoomLabel: String {
        editorController.pdfZoomFactor > 0
            ? "\(Int(editorController.pdfZoomFactor * 100))%"
            : "Fit"
    }

    private func zoomButton(icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 12, weight: .semibold))
                .frame(width: 22, height: 22)
                .foregroundColor(themeManager.textColor)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(icon == "minus" ? "Zoom Out (Cmd−)" : icon == "plus" ? "Zoom In (Cmd+)" : "Fit to Window")
    }

    // MARK: - Python pane

    /// The right pane for a Python file: this window's terminal, started in the
    /// file's folder. Everything else (Run, Ctrl-C, Restart) lives in the pane.
    private var pythonTerminalBox: some View {
        PythonTerminalPane(
            model: pythonTerminal,
            editorController: editorController,
            directory: pythonWorkingDirectory,
            onRun: runPythonFile,
            hasUnsavedChanges: editorController.hasUnsavedChanges
        )
        .padding(.vertical, 12)
        .padding(.trailing, 12)
        .onAppear { pythonTerminal.adopt(directory: pythonWorkingDirectory) }
        .onChange(of: pythonWorkingDirectory) { newDirectory in
            pythonTerminal.adopt(directory: newDirectory)
        }
    }

    /// Where a shell for the current Python file starts: the file's folder
    /// when it has been saved, the project root otherwise.
    private var pythonWorkingDirectory: URL {
        if let url = editorController.currentFileURL {
            return url.deletingLastPathComponent()
        }
        if let root = editorController.projectRootURL ?? fileSystem.currentFolder {
            return root
        }
        return FileManager.default.homeDirectoryForCurrentUser
    }

    /// Saves the unsaved buffer (so `python3 file.py` runs what is on screen),
    /// then types the run command into the pane's shell.
    private func runPythonFile() {
        guard let url = editorController.currentFileURL,
              EditorFileTypes.isPythonFile(url) else { return }

        // Run reads the file from disk, so unsaved edits would be invisible.
        if editorController.hasUnsavedChanges || fileSystem.isNewUnsavedFile {
            guard performSave(to: url) else { return }
        }

        pythonTerminal.runPythonFile(url)
        pythonTerminal.focusInput()
    }

    private var emptyStateView: some View {
        ZStack {
            themeManager.contentOverlay.ignoresSafeArea()
            Text("Select a file").foregroundColor(themeManager.textColor)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { toggleWindowMaximize() }
        .layoutPriority(1)
    }
    
    private var savePopup: some View {
        Group {
            if showSavePopup {
                VStack {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 40))
                        .foregroundColor(.green)
                    Text("Saved!").font(.headline).foregroundColor(.white)
                }
                .padding(20)
                .background(Color.primary.opacity(0.8))
                .cornerRadius(12)
                .transition(.scale.combined(with: .opacity))
                .zIndex(100)
            }
        }
    }
    
    // MARK: - Title bar controls
    //
    // These are shared by SwiftUI's `.toolbar` (the main window) and by the
    // `NSToolbar` that `DocumentWindowToolbar` installs in every other window.
    // SwiftUI does not bridge `.toolbar` into the plain `NSWindow`s that extra
    // document windows use when the app is built for macOS 13, so those windows
    // showed an empty title bar with no search/save/print/share buttons; the
    // installed toolbar renders the same controls there.

    private var titleBarUndoRedo: some View {
        HStack(spacing: 8) {
            Button(action: editorController.undo) {
                Image(systemName: "arrow.uturn.backward").foregroundColor(themeManager.textColor)
                    .padding(6).background(themeManager.toolbarButtonBackground).cornerRadius(8)
            }
            .help("Undo (Cmd+Z)").buttonStyle(.plain)

            Button(action: editorController.redo) {
                Image(systemName: "arrow.uturn.forward").foregroundColor(themeManager.textColor)
                    .padding(6).background(themeManager.toolbarButtonBackground).cornerRadius(8)
            }
            .help("Redo (Cmd+Shift+Z)").buttonStyle(.plain)
        }
    }

    private var titleBarDocumentTitle: some View {
        // An untitled buffer shows a chip like any other document; an empty
        // chip would leave the title bar looking broken and, in the installed
        // NSToolbar, collapse the centred group.
        let name = selectedFile?.lastPathComponent
            ?? (fileSystem.isNewUnsavedFile ? "Untitled" : "")
        return Text("\(name)\(editorController.hasUnsavedChanges && !name.isEmpty ? "*" : "")")
            .font(.system(size: 13, weight: .medium, design: .rounded))
            .foregroundColor(themeManager.textColor)
            .padding(.horizontal, 10).padding(.vertical, 4)
            .background(themeManager.toolbarChipBackground).cornerRadius(8)
    }

    private var titleBarActions: some View {
        HStack(spacing: 8) {
            Button(action: { editorController.showFindPanel() }) {
                Image(systemName: "magnifyingglass").foregroundColor(themeManager.textColor)
                    .padding(6).background(themeManager.toolbarButtonBackground).cornerRadius(8)
            }
            .help("Search (Cmd+F)").buttonStyle(.plain)

            Rectangle().fill(themeManager.toolbarSeparator).frame(width: 1, height: 16)
            HStack(spacing: 8) {
                Button(action: { saveFile() }) {
                    Image(systemName: "square.and.arrow.down").foregroundColor(themeManager.textColor)
                        .padding(6).background(themeManager.toolbarButtonBackground).cornerRadius(8)
                }
                .help("Save (Cmd+S)").keyboardShortcut("s", modifiers: .command).buttonStyle(.plain)

                // Markdown files compile to PDF exactly like Typst files (the
                // preview pipeline converts them), so they get Print/Share too.
                if editorController.isTypstFile || editorController.isMarkdownFile {
                    Button(action: { Task { await printPDF() } }) {
                        Image(systemName: "printer").foregroundColor(themeManager.textColor)
                            .padding(6).background(themeManager.toolbarButtonBackground).cornerRadius(8)
                    }
                    .help("Print").buttonStyle(.plain)

                    ShareButton(fileURL: editorController.cleanPDFURL ?? exportedPDFURL ?? currentPDFURL ?? compiler.currentShadowPDFURL).frame(width: 28, height: 28)
                        .padding(4).background(themeManager.toolbarChipBackground).cornerRadius(8).help("Share")
                        .onHover { inside in
                            if inside && editorController.cleanPDFURL == nil {
                                Task { await editorController.generateCleanPDF(compiler: compiler, fileURL: selectedFile, fallbackPreviewURL: currentPDFURL) }
                            }
                        }
                }
            }
            if let lastSaved = lastSaved {
                Text("Last saved: \(lastSaved.formatted(date: .omitted, time: .shortened))")
                    .font(.caption).foregroundColor(.secondary)
            }
        }
    }

    @ToolbarContentBuilder
    private var appToolbar: some ToolbarContent {
        ToolbarItem(placement: .navigation) { titleBarUndoRedo }
        ToolbarItem(placement: .principal) { titleBarDocumentTitle }
        ToolbarItem(placement: .primaryAction) { titleBarActions }
    }
    
    // Custom search bar removed in favor of native panel    
    private var toolbarArea: some View {
        Group {
            if editorController.currentFileType == .typst || editorController.isMarkdownFile{
                HStack {
                    ToolbarView(controller: editorController).padding(.leading, 44)
                    Spacer()
                    reloadFromDiskButton
                }
               .padding(.horizontal, 12).padding(.vertical, 4)
               .background(Color(NSColor.controlBackgroundColor))
               .contentShape(Rectangle()) 
               .onTapGesture(count: 2) { toggleWindowMaximize() }
               .overlay(Divider(), alignment: .top) 
            } else if editorController.currentFileType.isTextual {
                // Code and plain text files have no Typst ribbon — none of its
                // actions apply. A slim header keeps the file's syntax visible
                // and leaves the reload button reachable.
                HStack(spacing: 8) {
                    Image(systemName: "chevron.left.forwardslash.chevron.right")
                        .font(.system(size: 11))
                        .foregroundColor(themeManager.textColor.opacity(0.7))
                    Text(editorController.currentSyntaxName)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(themeManager.textColor.opacity(0.85))
                    Spacer()
                    reloadFromDiskButton
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 6)
                .background(Color(NSColor.controlBackgroundColor))
                .contentShape(Rectangle())
                .onTapGesture(count: 2) { toggleWindowMaximize() }
                .overlay(Divider(), alignment: .top)
                .help("\(editorController.currentSyntaxName) — plain text editing with syntax highlighting")
            }
        }
    }

    /// Manual, always-available reload — the editor-side equivalent of the
    /// PDF preview's refresh button. Highlights once something (AI Chat,
    /// another program, a sync tool) is known to have changed the file on
    /// disk while there were unsaved edits in the way; a plain click at any
    /// other time just re-reads the file, harmlessly, same as the preview's.
    private var reloadFromDiskButton: some View {
        Button(action: reloadCurrentFileFromDisk) {
            Image(systemName: "arrow.clockwise")
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(editorController.externalDiskChangeAvailable ? .orange : themeManager.textColor.opacity(0.7))
        }
        .buttonStyle(.plain)
        .help(editorController.externalDiskChangeAvailable
              ? "'\(editorController.externalChangeFileName)' changed on disk — click to reload"
              : "Reload from disk")
    }

    private var editorContent: some View {
        Group {
            if editorController.currentFileType == .binary, let url = selectedFile {
                BinaryEditorView(fileURL: url, editorController: editorController)
                    .environmentObject(themeManager)
            } else if editorController.currentFileType.isTextual {
                SourceEditor(
                    editorController.sourceCodeBinding,
                    // The grammar follows the file: Typst for `.typ`,
                    // Markdown for `.md`, a Markdown+Typst hybrid for `.note`,
                    // and the file's own language for code (Python, JSON, XML,
                    // YAML, …). Plain text gets the no-grammar language.
                    language: editorController.highlightLanguage,
                    configuration: editorController.editorConfiguration,
                    state: editorController.editorStateBinding,
                    coordinators: [editorController.sourceEditorBridge],
                    completionDelegate: editorController.aiCompletionProvider
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .id(editorController.currentFileURL?.absoluteString ?? "none")
                .clipShape(Rectangle())
            } else if let url = selectedFile {
                FilePreviewView(fileURL: url, fileType: editorController.currentFileType)
                    .environmentObject(themeManager)
            }
        }
    }
    private var editorBox: some View {
        ZStack {
            themeManager.editorBackground
            
            VStack(spacing: 0) {
                toolbarArea
                editorContent
                
                .sheet(isPresented: $editorController.showEquationEditor) {
                    VisualEquationEditor(initialEquation: $editorController.currentEquationContent, onSave: { editorController.saveEquation($0) }, onCancel: { editorController.showEquationEditor = false }).frame(width: 900, height: 500)
                }
                .sheet(isPresented: $editorController.showLinkEditor) {
                    LinkEditorView(controller: editorController, onInsert: { u, t in editorController.insertLink(url: u, text: t) }, onCancel: { editorController.showLinkEditor = false })
                }
                .sheet(isPresented: $editorController.showTableEditor) {
                    TableEditorView(controller: editorController, onInsert: { r, c in editorController.insertTable(rows: r, cols: c, columnsString: editorController.tableColumnsString, inset: editorController.tableInset, align: editorController.tableAlign, useHeader: editorController.useTableHeader, headerCells: editorController.tableHeaderCells) }, onCancel: { editorController.showTableEditor = false })
                }
                .sheet(isPresented: $editorController.showImageEditor) {
                    ImageEditorView(controller: editorController, onInsert: { editorController.saveImageSnippet() }, onCancel: { editorController.showImageEditor = false })
                }
                .sheet(isPresented: $editorController.showSymbolPicker) { SymbolPickerView(controller: editorController) }
                .sheet(isPresented: $editorController.showAIPromptEditor) { AIPromptView(controller: editorController, skillsManager: editorController.projectContext.skills, mcpManager: editorController.projectContext.mcp).environmentObject(themeManager) }
                .sheet(isPresented: $editorController.showProjectSettings) { ProjectSettingsView(controller: editorController, skillsManager: editorController.projectContext.skills, mcpManager: editorController.projectContext.mcp) }
                .sheet(isPresented: $editorController.showAIRefinePreview) { AIRefinePreviewView(controller: editorController).environmentObject(themeManager) }
                .sheet(isPresented: $editorController.showQuoteEditor) {
                    QuoteEditorView(controller: editorController, onInsert: { t, a, b in editorController.insertQuote(text: t, attribution: a, isBlock: b) }, onCancel: { editorController.showQuoteEditor = false })
                }
                .sheet(isPresented: $editorController.showBibliographyEditor) { BibliographyEditorView(controller: editorController) }
                .sheet(isPresented: $editorController.showLayoutEditor) { LayoutEditorView(controller: editorController, isPresented: $editorController.showLayoutEditor) }
                .sheet(isPresented: $editorController.showHelp) { HelpView().environmentObject(themeManager) }
                .sheet(isPresented: $editorController.showOutlineEditor) { OutlineEditorView(controller: editorController) }
                .sheet(isPresented: $editorController.showFigureEditor) { FigureEditorView(controller: editorController) }
                .sheet(isPresented: $editorController.showExternalDataEditor) { ExternalDataEditorView(controller: editorController) }
                .sheet(isPresented: $editorController.showFootnoteEditor) { FootnoteEditorView(controller: editorController) }
                .sheet(isPresented: $editorController.showTagEditor) { TagEditorView(controller: editorController) }
                .sheet(isPresented: $editorController.showFoundationEditor) { FoundationEditorView(controller: editorController) }
                .sheet(isPresented: $editorController.showBlockEditor) {
                    BlockEditorView(controller: editorController, onCancel: { editorController.showBlockEditor = false })
                }
                .sheet(isPresented: $editorController.showGridEditor) {
                    GridEditorView(controller: editorController, onCancel: { editorController.showGridEditor = false })
                }              
                .alert("Delete Equation?", isPresented: $editorController.showDeleteEquationAlert) {
                    Button("Delete", role: .destructive) { editorController.deleteEquation() }
                    Button("Cancel", role: .cancel) { }
                } message: { Text("Are you sure you want to remove this equation?") }
                .alert("Delete Code Block?", isPresented: $editorController.showDeleteCodeAlert) {
                    Button("Delete", role: .destructive) { editorController.deleteCodeBlock() }
                    Button("Cancel", role: .cancel) { }
                } message: { Text("Are you sure you want to remove this code block?") }
                .alert("Go to Line", isPresented: $editorController.showGoToLineAlert) {
                    TextField("Line Number", text: $editorController.targetLineNumber)
                    Button("Go") { if let line = Int(editorController.targetLineNumber) { editorController.goToLine(line) } }
                    Button("Cancel", role: .cancel) { }
                }
                .alert("Rename", isPresented: $showRenameAlert) {
                    TextField("New Name", text: $newFileName)
                    Button("Rename") {
                        guard let url = renameTargetURL else { return }
                        fileSystem.performRename(from: url, to: newFileName)
                    }
                    Button("Cancel", role: .cancel) { }
                } message: {
                    Text(renameAlertMessage)
                }
                .alert("Rename Failed", isPresented: $showFileOperationErrorAlert) {
                    Button("OK", role: .cancel) { }
                } message: {
                    Text(fileOperationErrorMessage)
                }
                .alert("Export Error", isPresented: $editorController.showExportErrorAlert) {
                    Button("OK", role: .cancel) { }
                } message: { Text(editorController.lastExportError) }
                .alert("File Not Found", isPresented: $editorController.showFileNotFoundAlert) {
                    Button("OK", role: .cancel) { }
                } message: { Text("The file '\(editorController.missingFileName)' could not be found. It may have been moved or deleted.") }
                .alert("File Changed on Disk", isPresented: $editorController.showExternalChangeAlert) {
                    Button("Reload from Disk", role: .destructive) {
                        if let url = externalChangeURL { self.loadFile(url: url, recordInRecents: false) }
                        externalChangeURL = nil
                    }
                    Button("Keep My Version", role: .cancel) { }
                } message: {
                    Text("'\(editorController.externalChangeFileName)' changed on disk — likely AI Chat or another program — but you have unsaved edits open here. Reload to see that version (discarding your unsaved edits), or keep editing yours; the badge stays until you do either, and saving will overwrite what's on disk.")
                }
                .alert("Recover Unsaved Changes?", isPresented: $showRecoveryAlert) {
                    Button("Recover") {
                        if let content = recoveryContentToRestore {
                            editorController.restoreContent(content)
                            editorController.showStatus("Recovered unsaved changes")
                        }
                    }
                    Button("Discard", role: .destructive) {
                        if let url = selectedFile {
                            AutoRecoveryManager.shared.clearRecovery(for: url)
                        }
                    }
                } message: {
                    Text("Unsaved changes were found for this file. Do you want to recover them?")
                }
                .alert("New Typst Engine Available", isPresented: $typstUpdater.showUpdatePrompt) {
                    Button("Update Now") {
                        typstUpdater.update(fromPrompt: true)
                    }
                    Button("Later", role: .cancel) { }
                    Button("Don't Ask Again") {
                        GeneralSettingsManager.shared.checkForTypstUpdatesOnLaunch = false
                    }
                } message: {
                    if let release = typstUpdater.availableRelease {
                        Text("A new stable version of the Typst compiler (\(release.tag_name)) is available.\n\nCurrent version: \(typstUpdater.displayVersion)\nLatest version: \(release.tag_name)\n\nWould you like to download and use this updated version?")
                    } else {
                        Text("A new stable version of the Typst engine is available. Would you like to update?")
                    }
                }
                .alert("Update Complete", isPresented: $typstUpdater.showSuccessAlert) {
                    Button("OK", role: .cancel) { }
                } message: {
                    Text("Typst was successfully updated\(typstUpdater.completedVersion.map { " to \($0)" } ?? ""). Your documents will be compiled with this version from now on.")
                }
            }
        }
        .overlay(alignment: .topLeading) {
            // Non-modal counterpart to the toolbar's reload button: appears
            // only once there's actually something to decide (an external
            // change AND unsaved edits in the way — a clean file already
            // reloaded itself silently). Mirrors the PDF preview's
            // "Stale preview" badge one panel over.
            if editorController.isFileDeletedOnDisk {
                Button(action: { saveFile() }) {
                    HStack(spacing: 5) {
                        Image(systemName: "trash")
                            .font(.system(size: 10, weight: .semibold))
                        Text(editorController.hasUnsavedChanges
                             ? "Deleted on disk — Save to keep your changes"
                             : "Deleted on disk")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .foregroundColor(.white.opacity(0.95))
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(Color.red.opacity(0.85))
                    .clipShape(Capsule())
                    .overlay(Capsule().stroke(Color.white.opacity(0.25), lineWidth: 0.5))
                }
                .buttonStyle(.plain)
                .help("This file no longer exists on disk. Click to save it again.")
                .padding(10)
                .transition(.opacity.combined(with: .move(edge: .top)))
            } else if editorController.externalDiskChangeAvailable {
                Button(action: reloadCurrentFileFromDisk) {
                    HStack(spacing: 5) {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .font(.system(size: 10, weight: .semibold))
                        Text("Changed on disk — tap to reload")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .foregroundColor(.white.opacity(0.95))
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(Color.orange.opacity(0.9))
                    .clipShape(Capsule())
                    .overlay(Capsule().stroke(Color.white.opacity(0.25), lineWidth: 0.5))
                }
                .buttonStyle(.plain)
                .help("'\(editorController.externalChangeFileName)' changed on disk while you had unsaved edits. Click to review before it's overwritten.")
                .padding(10)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .frame(minWidth: 300, maxWidth: .infinity, maxHeight: .infinity)
        .cornerRadius(12)
        .shadow(color: themeManager.shadowColor, radius: themeManager.shadowRadius, x: 0, y: 5)
        .padding(.vertical, 12)
    }
    
    // MARK: - Handlers
    // MARK: - Handlers
    
    private func handleOpenURL(_ url: URL) {
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) {
            if isDirectory.boolValue {
                // 1. A folder opens as a project in this window, unless it is
                // already open in another one (that window comes forward).
                AppDelegate.shared?.openProject(at: url, preferring: editorController)

            } else {
                // 2. Any single file (typ, note, md, …) opens in standalone mode:
                // no parent folder as project, no sidebar, no RAG indexing — so
                // opening a lone file never scatters vectorcaches/ into its folder.
                AppDelegate.shared?.openDocuments([url])
            }
        }
    }

    private func handleFileSelectionChange(newValue: URL?) {
        if self.isInternalSelectionChange { self.isInternalSelectionChange = false; return }
        
        let currentlyLoadedFile = self.editorController.currentFileURL
        if newValue == currentlyLoadedFile { return }
        // Reject before the unsaved-changes prompt: nothing will be opened.
        if let newValue, rejectHiddenCalculatorFile(newValue) { return }
        // A missing file will not open, so don't ask about the current
        // document first: loadFile reports it and restores the selection.
        if let newValue, !FileManager.default.fileExists(atPath: newValue.path) {
            loadFile(url: newValue)
            return
        }
        
        if self.editorController.hasUnsavedChanges, let prev = currentlyLoadedFile {
           if let appDelegate = AppDelegate.shared {
                appDelegate.showSaveWarningAsync(for: self.editorController, url: prev) { proceed in
                    if proceed {
                        self.openSelection(newValue)
                    } else {
                        if self.selectedFile != prev { self.isInternalSelectionChange = true }
                        self.selectedFile = prev
                    }
                }
                return
            }
        }
        self.openSelection(newValue)
    }

    /// Loads the newly selected file, or closes the document when the
    /// selection was cleared (e.g. the open file was deleted in the
    /// sidebar). Leaving the old document loaded behind an empty selection
    /// made every later close, quit, or file switch ask to save it again.
    private func openSelection(_ url: URL?) {
        if let url {
            loadFile(url: url)
        } else if editorController.currentFileURL != nil {
            closeCurrentDocument()
        }
    }
    
    /// A `.tcalc` file cannot open while the Calculator is hidden. Restores
    /// the previous selection so the title, highlight, and Save target keep
    /// matching the document that is still in the editor.
    private func rejectHiddenCalculatorFile(_ url: URL) -> Bool {
        guard url.pathExtension.lowercased() == CalculatorDocument.fileExtension,
              !generalSettings.showCalculator else { return false }
        let previous = editorController.currentFileURL
        if selectedFile == url, previous != url {
            isInternalSelectionChange = true
            selectedFile = previous
        }
        editorController.showStatus("Calculator is hidden. Show it in View → Sidebar Features.", duration: 4)
        return true
    }

    private func handleSnippetInsertion(notification: Notification) {
        if let snippetKey = notification.object as? String {
            switch snippetKey {
            case "table": editorController.insertTableSnippet()
            case "image": editorController.insertImageSnippet()
            case "equation": editorController.openNewEquationEditor()
            default: break
            }
        }
    }
    
    // MARK: - Helper Methods
    private func toggleWindowMaximize() {
        // Funnel through the shared, debounced entry point so a double-click that
        // is also seen by the AppKit title-bar monitor zooms exactly once.
        AppDelegate.toggleWindowZoom()
    }
    
    /// Records `url` in Open Recent together with how this window is showing
    /// it: inside a project, on its own, or as a Notes page. Reopening uses
    /// this, so a standalone file must never be recorded as a project (it
    /// would then create an index and `vectorcaches/` beside it).
    ///
    /// `fileSystem.currentFolder` is the window's canonical project state, and
    /// every caller sets it *before* the load, so the mode is never taken from
    /// a folder the window is in the middle of leaving.
    private func recordRecent(_ url: URL) {
        let root = fileSystem.currentFolder
        let inNotebook = root.map {
            ProjectWindowRouter.isSameFolder($0, NotebookManager.shared.rootDirectory)
        } ?? false
        let projectRoot = (root != nil && !inNotebook) ? root : nil
        RecentFilesManager.shared.add(url: url, projectRoot: projectRoot, inNotebook: inNotebook)
    }

    /// Loads `url` into the editor. `recordInRecents` is false for reloads of
    /// the file already shown (it changed on disk, or the window reappeared):
    /// a reload is not an open, and recording it would overwrite how the file
    /// was opened. For example, a Notes window that reloads a page edited in
    /// a project window would otherwise turn its Project entry into a Note.
    func loadFile(url: URL?, recordInRecents: Bool = true) {
        guard let url = url else { return }
        print("[DEBUG] loadFile: Starting load for \(url.lastPathComponent)")
        let loadID = UUID()
        self.currentLoadID = loadID

        // 1. Do NOT clear state here. Wait for new content.

        // 2. Pre-check file type for non-textual files to avoid delay
        // Check extension manually since editorController.currentFileURL isn't updated yet
        let ext = url.pathExtension.lowercased()

        // Calculator sessions open in the Calculator panel, not the editor.
        if ext == CalculatorDocument.fileExtension {
            if rejectHiddenCalculatorFile(url) { return }
            editorController.currentFileURL = url
            editorController.calculatorSession.load(from: url)
            withAnimation {
                editorController.isSidebarVisible = true
                editorController.sidebarContent = .calculator
            }
            if recordInRecents { recordRecent(url) }
            return
        }

        // PDFs and raster images keep their existing preview path. Every
        // other file is inspected as bytes: text opens in the normal editor,
        // while binary data gets its own raw-byte/hex editor.
        if ext == "pdf" || EditorFileTypes.isImageFile(url) {
            self.editorController.currentFileURL = url
            self.currentPDFURL = nil
            return
        }

        self.loadDocumentContent(url: url, loadID: loadID, recordInRecents: recordInRecents)
    }

    private func loadDocumentContent(url: URL, loadID: UUID, recordInRecents: Bool) {
        print("[DEBUG] loadFile: Dispatching background read")
        let isKnownText = EditorFileTypes.isEditableTextFile(url)
        let isKnownBinary = EditorFileTypes.isKnownBinaryFile(url)
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let fileExtension = url.pathExtension.lowercased()
                let canDetectBinary = !isKnownText && fileExtension != "pdf" && !EditorFileTypes.isImageFile(url)
                if isKnownBinary || canDetectBinary {
                    let totalSize = try BinaryFileStream.fileSize(at: url)
                    let probeData = try BinaryFileStream.readChunk(
                        from: url,
                        offset: 0,
                        length: BinaryFileStream.pageSize
                    )
                    if isKnownBinary || !TextFileEncoding.looksLikeText(probeData) {
                        DispatchQueue.main.async {
                            guard self.currentLoadID == loadID else { return }
                            self.editorController.loadBinaryDocument(
                                url: url,
                                data: probeData,
                                totalFileSize: totalSize,
                                windowOffset: 0
                            )
                            self.currentPDFURL = nil
                            if recordInRecents { self.recordRecent(url) }
                        }
                        return
                    }
                }
                let fileData = try Data(contentsOf: url)
                // LyX files need conversion; every other text file is simply
                // decoded (BOM-aware UTF-8/UTF-16, then Windows-1252/Latin-1).
                let content: String
                if fileExtension == "lyx" {
                    content = try LyxToTypstConverter.load(from: url)
                } else {
                    content = TextFileEncoding.decode(fileData).text
                }
                print("[DEBUG] loadFile: Read success (len: \(content.count)). Dispatching main update (id: \(loadID))")
                DispatchQueue.main.async {
                    guard self.currentLoadID == loadID else { 
                        print("[DEBUG] loadFile: Load ID mismatch (cancelled)")
                        return 
                    }
                    
                    // Update State ATOMICALLY (as much as possible)
                    self.editorController.currentFileURL = url
                    if !EditorFileTypes.isEditableTextFile(url) {
                        self.editorController.currentFileType = .text
                    }
                    self.currentPDFURL = nil
                    self.reloadToken = UUID()
                    self.exportedPDFURL = url.deletingPathExtension().appendingPathExtension("pdf")
                    if recordInRecents { self.recordRecent(url) }
                    
                    self.editorController.syncSavedContent(content)
                    self.editorController.noteDiskState(for: url)
                    // Decide the highlight grammar once, for this document's
                    // size. Must happen before `sourceCode` is set so the editor
                    // is created with the right language; see
                    // `updateLargeDocumentHighlighting`.
                    self.editorController.updateLargeDocumentHighlighting(for: content.utf16.count)
                    // Freshly loaded content has an up-to-date (soon-to-be-built) preview.
                    self.editorController.previewStale = false
                    print("[DEBUG] loadFile: Updating sourceCode")
                    self.editorController.sourceCode = content
                    // A Find-in-Project click asked for a line in this file;
                    // the content is in, so the reveal can scroll to it now.
                    self.editorController.revealPendingLine()
                    // Reset undo manager/state by creating new state?
                    // self.editorController.editorState = .init() // Let .id() handle recreation or keep state?
                    // Better to reset state for new file
                    self.editorController.editorState = .init()
                    
                    self.scheduleCompilation(with: content, force: true)
                    
                    // Check for recovery
                    if AutoRecoveryManager.shared.hasRecovery(for: url) {
                        if let recovered = AutoRecoveryManager.shared.restoreContent(for: url) {
                            // Only offer recovery if it differs from what we just loaded
                             let normalizedDisk = content.trimmingCharacters(in: .whitespacesAndNewlines)
                             let normalizedRecovery = recovered.trimmingCharacters(in: .whitespacesAndNewlines)
                             
                             if normalizedDisk != normalizedRecovery {
                                 self.recoveryContentToRestore = recovered
                                 self.showRecoveryAlert = true
                             } else {
                                 // Recovery is same as disk (maybe user saved but validation didn't clear?)
                                 AutoRecoveryManager.shared.clearRecovery(for: url)
                             }
                        }
                    }
                    
                    print("[DEBUG] loadFile: Complete")
                }
            } catch {
                print("[ERROR] loadFile: Failed to load file at \(url): \(error)")
                DispatchQueue.main.async {
                    guard self.currentLoadID == loadID else { return }
                    // Update URL anyway so we can show error or empty state correctly?
                    // Or keep previous file?
                    // If we don't update currentFileURL, we stay on old file.
                    
                    if (try? url.checkResourceIsReachable()) != true {
                        self.editorController.missingFileName = url.lastPathComponent
                        self.editorController.showFileNotFoundAlert = true
                        RecentFilesManager.shared.remove(url: url)
                        let previous = self.editorController.currentFileURL
                        if previous == url {
                            // Reloading the open file failed: it is gone.
                            self.editorController.isFileDeletedOnDisk = true
                        } else if self.selectedFile == url {
                            // Point the selection back at the document that
                            // is still loaded, so the title, Save target and
                            // unsaved-changes state keep matching it.
                            if self.selectedFile != previous { self.isInternalSelectionChange = true }
                            self.selectedFile = previous
                        }
                    } else {
                         // File exists but read failed (e.g. binary?)
                         self.editorController.currentFileURL = url
                         // Don't update sourceCode
                    }
                }
            }
        }
    }
    
    func saveFile(to url: URL? = nil) {
        let targetURL = url ?? selectedFile
        
        if targetURL == nil {
            // Show save panel for unsaved file
            let panel = NSSavePanel()
            panel.allowedContentTypes = [UTType(filenameExtension: "typ")!]
            panel.nameFieldStringValue = "untitled.typ"
            if panel.runModal() == .OK, let savedURL = panel.url {
                 guard performSave(to: savedURL) else { return }
                 fileSystem.isNewUnsavedFile = false
                 self.selectedFile = savedURL
                 // The main window turns the saved file's folder into its
                 // project, unless another window already has that folder:
                 // a project is open in one window only.
                 let folder = savedURL.deletingLastPathComponent()
                 if self.editorController === AppDelegate.shared?.editorController,
                    fileSystem.currentFolder == nil,
                    AppDelegate.shared?.isProjectOpen(folder) != true {
                     self.editorController.isSidebarVisible = true
                     fileSystem.currentFolder = folder
                     fileSystem.loadFiles()
                     // The file just became part of a project, so record it
                     // that way: reopening it should bring the project back.
                     recordRecent(savedURL)
                 }
            }
            return
        }
        
        guard let url = targetURL else { return }

        // The file's folder is gone too (deleted or moved): writing there
        // would fail, so ask where to save instead.
        let folder = url.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: folder.path) {
            let panel = NSSavePanel()
            panel.title = "Save “\(url.lastPathComponent)”"
            panel.message = "The original folder no longer exists."
            panel.nameFieldStringValue = url.lastPathComponent
            if let type = UTType(filenameExtension: url.pathExtension) { panel.allowedContentTypes = [type] }
            guard panel.runModal() == .OK, let newURL = panel.url else { return }
            let wasShowing = (selectedFile == url)
            if editorController.currentFileURL == url { editorController.currentFileURL = newURL }
            guard performSave(to: newURL) else { return }
            if wasShowing {
                isInternalSelectionChange = true
                selectedFile = newURL
            }
            return
        }

        performSave(to: url)
    }
    
    @discardableResult
    private func performSave(to url: URL) -> Bool {
        if editorController.currentFileType == .binary {
            do {
                _ = try editorController.writeBinaryWindow(to: url)
                editorController.noteDiskState(for: url)
                recordRecent(url)
                editorController.showStatus("Binary file saved", duration: 2)
                return true
            } catch let parseError as BinaryHex.ParseError {
                editorController.binaryParseError = parseError.localizedDescription
                editorController.showStatus("Invalid hex bytes: \(parseError.localizedDescription)", duration: 4)
                return false
            } catch {
                print("[ERROR] Failed to save binary file \(url.lastPathComponent): \(error)")
                editorController.showStatus("Failed to save binary file: \(error.localizedDescription)", duration: 4)
                return false
            }
        }
        // Capture a rotating backup of the CURRENT on-disk content before overwriting.
        // Only fires on explicit Save (not on .note auto-save), guarding against the
        // insert-clears-text class of bugs where a save would otherwise destroy good work.
        BackupManager.shared.backupExistingFile(at: url, projectRoot: editorController.projectRootURL)

        do {
            try editorController.sourceCode.write(to: url, atomically: true, encoding: .utf8)
            recordRecent(url)
            // Mark the buffer saved right away (not on the next run-loop
            // turn): the close/quit prompts check it straight after asking
            // for the save. The document is the one loaded in the editor,
            // even while the selection already points at the next file.
            if url == editorController.currentFileURL || url == selectedFile || fileSystem.isNewUnsavedFile {
                editorController.syncSavedContent(editorController.sourceCode)
                editorController.noteDiskState(for: url)
                AutoRecoveryManager.shared.clearRecovery(for: url) // Clear recovery on save
            }
            DispatchQueue.main.async {
                if url == self.selectedFile || fileSystem.isNewUnsavedFile {
                    self.scheduleCompilation(with: self.editorController.sourceCode, force: true)
                    // Only Typst/Markdown documents have a PDF to export. Saving
                    // a Python or JSON file must not invoke the Typst compiler.
                    if self.editorController.isProseFile {
                        self.exportPDF(from: url) // Update clean PDF on disk on save
                    }
                    self.lastSaved = Date()
                    self.editorController.showStatus("File Saved")
                    withAnimation { self.showSavePopup = true }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) { withAnimation { self.showSavePopup = false } }
                }
            }
            return true
        } catch {
            print("[ERROR] Failed to save file \(url.lastPathComponent): \(error)")
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "“\(url.lastPathComponent)” couldn't be saved."
            alert.informativeText = error.localizedDescription
            alert.runModal()
            return false
        }
    }
    
    @MainActor
    func handleExport(format: String) {
        guard let url = selectedFile else { return }
        let suggestedName = url.deletingPathExtension().appendingPathExtension(format).lastPathComponent
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: format)!]
        panel.nameFieldStringValue = suggestedName
        if panel.runModal() == .OK, let dest = panel.url {
            let exportDestination = TypstCompiler.exportDestinationURL(for: format, requested: dest)
            Task {
                let ext = url.pathExtension.lowercased()

                if format == "pdf" {
                    let cleanResult = await compiler.compileClean(content: editorController.sourceCode,
                                                                 fileExtension: ext,
                                                                 originalFileURL: url,
                                                                 projectRoot: editorController.projectRootURL)
                    if cleanResult.success, let tempPDF = cleanResult.pdfURL {
                        do {
                            if FileManager.default.fileExists(atPath: dest.path) {
                                try FileManager.default.removeItem(at: dest)
                            }
                            try FileManager.default.copyItem(at: tempPDF, to: dest)
                            await MainActor.run {
                                NSWorkspace.shared.open(dest)
                                if let root = editorController.projectRootURL, dest.path.hasPrefix(root.path) { fileSystem.loadFiles() }
                            }
                            return
                        } catch {
                            // Fall through to preview fallback
                        }
                    }
                    
                    // Fallback to preview PDF if available (e.g. when syntax is broken)
                    if let previewPDF = currentPDFURL ?? compiler.currentShadowPDFURL,
                       FileManager.default.fileExists(atPath: previewPDF.path) {
                        do {
                            if FileManager.default.fileExists(atPath: dest.path) {
                                try FileManager.default.removeItem(at: dest)
                            }
                            try FileManager.default.copyItem(at: previewPDF, to: dest)
                            await MainActor.run {
                                NSWorkspace.shared.open(dest)
                                if let root = editorController.projectRootURL, dest.path.hasPrefix(root.path) { fileSystem.loadFiles() }
                            }
                            return
                        } catch {
                            print("[ERROR] Failed to export preview PDF to \(dest.lastPathComponent): \(error)")
                        }
                    }
                    
                    await MainActor.run {
                        editorController.lastExportError = cleanResult.error ?? "Failed to export PDF"
                        editorController.showExportErrorAlert = true
                    }
                } else {
                    // Every image export (PNG/SVG) goes through the same
                    // pipeline as the preview — Markdown/Note conversion when
                    // needed, calculator static compilation, preambles — and
                    // uses the editor buffer, like PDF export.
                    let result = await compiler.exportFormatted(content: editorController.sourceCode,
                                                               fileExtension: ext,
                                                               originalFileURL: url,
                                                               outputURL: exportDestination,
                                                               format: format,
                                                               projectRoot: editorController.projectRootURL)
                    await MainActor.run {
                        if result.success {
                            let openedURL = TypstCompiler.firstGeneratedExportURL(for: exportDestination) ?? exportDestination
                            NSWorkspace.shared.open(openedURL)
                            if let root = editorController.projectRootURL, openedURL.path.hasPrefix(root.path) { fileSystem.loadFiles() }
                        } else {
                            editorController.lastExportError = result.error ?? "Unknown error"
                            editorController.showExportErrorAlert = true
                        }
                    }
                }
            }
        }
    }

    /// File ▸ Export As ▸ Standard Typst: a .typ that compiles without TypstEdit.
    func handleExportStandardTypst() {
        guard let url = selectedFile else { return }
        let panel = NSSavePanel()
        panel.title = "Export as Standard Typst"
        panel.message = "Calculator values are inlined; runtime calculator functions are bundled next to the file."
        panel.allowedContentTypes = [UTType(filenameExtension: "typ") ?? .plainText]
        panel.nameFieldStringValue = url.deletingPathExtension().lastPathComponent + "-standard.typ"
        panel.directoryURL = url.deletingLastPathComponent()
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        Task {
            let result = await compiler.exportStandardTypst(
                content: editorController.sourceCode,
                fileExtension: url.pathExtension,
                destination: destination)
            await MainActor.run {
                if result.success {
                    NSWorkspace.shared.activateFileViewerSelecting(result.files)
                    editorController.showStatus(result.notes.last ?? "Exported standard Typst", duration: 4)
                    if let root = editorController.projectRootURL, destination.path.hasPrefix(root.path) { fileSystem.loadFiles() }
                } else {
                    editorController.lastExportError = ([result.error ?? "Export failed"] + result.notes).joined(separator: "\n\n")
                    editorController.showExportErrorAlert = true
                }
            }
        }
    }

    func exportPDF(from sourceURL: URL) {
        let pdfDestination = sourceURL.deletingPathExtension().appendingPathExtension("pdf")
        
        Task {
            let ext = sourceURL.pathExtension.lowercased()
            let result = await compiler.compileClean(content: editorController.sourceCode,
                                                     fileExtension: ext,
                                                     originalFileURL: sourceURL, // Pass source URL to inherit its filename
                                                     projectRoot: editorController.projectRootURL)
            
            if result.success, let tempPDF = result.pdfURL {
                do {
                    if FileManager.default.fileExists(atPath: pdfDestination.path) {
                        try FileManager.default.removeItem(at: pdfDestination)
                    }
                    try FileManager.default.copyItem(at: tempPDF, to: pdfDestination)
                    await MainActor.run {
                        self.exportedPDFURL = pdfDestination
                    }
                } catch {
                    print("[ERROR] Failed to export clean PDF: \(error)")
                }
            } else if ext == "note" || ext == "md",
                      let fallbackPDF = self.currentPDFURL ?? self.compiler.currentShadowPDFURL,
                      FileManager.default.fileExists(atPath: fallbackPDF.path) {
                // Fallback for broken syntax: export the working preview PDF so final file exists
                do {
                    if FileManager.default.fileExists(atPath: pdfDestination.path) {
                        try FileManager.default.removeItem(at: pdfDestination)
                    }
                    try FileManager.default.copyItem(at: fallbackPDF, to: pdfDestination)
                    await MainActor.run {
                        self.exportedPDFURL = pdfDestination
                        print("[INFO] Exported preview PDF to \(pdfDestination.lastPathComponent) as fallback")
                    }
                } catch {
                    print("[ERROR] Failed to export preview fallback PDF: \(error)")
                }
            }
        }
    }
    
    func printPDF() async {
        let pdfURLToPrint: URL?
        if let cleanURL = editorController.cleanPDFURL {
            pdfURLToPrint = cleanURL
        } else {
            pdfURLToPrint = await editorController.generateCleanPDF(compiler: compiler, fileURL: selectedFile, fallbackPreviewURL: currentPDFURL)
        }
        
        guard let url = pdfURLToPrint ?? currentPDFURL ?? compiler.currentShadowPDFURL, let document = PDFDocument(url: url) else { return }
        let printInfo = NSPrintInfo.shared
        printInfo.topMargin = 0; printInfo.bottomMargin = 0; printInfo.leftMargin = 0; printInfo.rightMargin = 0
        document.printOperation(for: printInfo, scalingMode: .pageScaleToFit, autoRotate: true)?.run()
    }
    
    func scheduleCompilation(with content: String? = nil, force: Bool = false) {
        // A duplicate main window shares the controller but must never run a
        // second compiler (or auto-save) for the same document.
        guard !windowRole.isDuplicate else { return }
        let isUnsaved = fileSystem.isNewUnsavedFile && selectedFile == nil
        let isCompilable = editorController.isTypstFile || editorController.isMarkdownFile
        guard (selectedFile != nil || isUnsaved), isCompilable else {
            compiler.cleanUp(); currentPDFURL = nil; return
        }

        let url = selectedFile ?? FileManager.default.temporaryDirectory.appendingPathComponent("untitled.typ")

        let debounce = compileDebounce
        let effectiveForce = force || (debounce.workItem != nil && debounce.pendingIsForced)
        debounce.pendingIsForced = effectiveForce

        debounce.workItem?.cancel()
        let currentSource = content ?? editorController.sourceCode
        let isDark = editorController.isPreviewDarkMode
        let isNote = url.pathExtension.lowercased() == "note"
        let delay = isNote ? 3.0 : 0.5
        // Note files: auto-save always runs (prevents data loss), but compilation
        // (the whole-document Markdown→Typst sanitization + a typst CLI process + a
        // PDF snapshot) is deliberately NOT triggered by typing or by merely showing
        // the preview pane — that is what grinds large notes to a halt on memory-
        // constrained machines. The preview is regenerated ONLY on an explicit Save
        // (`force`). While stale, the preview pane shows a "tap to update" badge.
        // The FIRST compile is exempt: until a PDF exists there is nothing to show
        // and no badge to tap, so a freshly opened/pasted note would render an
        // empty preview pane forever.
        let shouldCompile = !isNote || effectiveForce || compiler.currentShadowPDFURL == nil
        let role = windowRole
        let newWorkItem = DispatchWorkItem {
            // The window may have been identified as a duplicate during the
            // debounce delay.
            guard !role.isDuplicate else { return }
            debounce.pendingIsForced = false
            // Auto-save is only needed when the buffer actually holds unsaved
            // edits; rewriting an unchanged file would pointlessly bump its
            // modification date (and trip anything watching it).
            // Never auto-save a note that was deleted on disk: that would
            // silently bring the deleted file back. An explicit Save still can.
            let needsAutoSave = self.editorController.hasUnsavedChanges
                && FileManager.default.fileExists(atPath: url.path)
            Task {
                compiler.isDarkMode = isDark

                // Auto-save .note files to prevent data loss
                if isNote, needsAutoSave {
                    do {
                        try await Task.detached {
                            try currentSource.write(to: url, atomically: true, encoding: .utf8)
                        }.value
                        DispatchQueue.main.async {
                            self.editorController.syncSavedContent(currentSource)
                            // Re-baseline the disk-state snapshot after OUR OWN
                            // write. Without this, the external-change poller
                            // sees the new modification date, assumes another
                            // app edited the file, and silently reloads it —
                            // which force-recompiles and auto-saves again,
                            // closing and recreating the PDF viewer forever.
                            self.editorController.noteDiskState(for: url)
                            AutoRecoveryManager.shared.clearRecovery(for: url)
                        }
                    } catch {
                        print("[ERROR] Failed to auto-save note: \(error)")
                    }
                }

                guard shouldCompile else { return }
                await compiler.updateContent(
                    source: currentSource, fileURL: url,
                    projectRoot: self.editorController.projectRootURL)
            }
        }
        debounce.workItem = newWorkItem
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: newWorkItem)
    }
    
    @MainActor
    func handleBackup() {
        guard let root = fileSystem.currentFolder else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.zip]
        panel.nameFieldStringValue = "\(root.lastPathComponent)_backup.zip"
        if panel.runModal() == .OK, let dest = panel.url {
            Task {
                if await fileSystem.createBackup(to: dest) { NSWorkspace.shared.open(dest.deletingLastPathComponent()) }
                else { editorController.lastExportError = "Failed to create project backup."; editorController.showExportErrorAlert = true }
            }
        }
    }
    
    // MARK: - Markdown Export / Share

    private func markdownExportFileLoader() -> ((String) -> String?)? {
        let baseDirectory = selectedFile?.deletingLastPathComponent()
            ?? editorController.currentFileURL?.deletingLastPathComponent()
            ?? fileSystem.currentFolder
            ?? editorController.projectRootURL
        guard let baseDirectory else { return nil }

        return { filename in
            let fileURL = baseDirectory.appendingPathComponent(filename)
            return try? String(contentsOf: fileURL, encoding: .utf8)
        }
    }

    /// Presents a Save panel and writes the converted Markdown to disk.
    @MainActor
    func handleExportAsMarkdown() {
        let alreadyMarkdown = editorController.isMarkdownFile
        let markdown = TypstToMarkdownConverter.convert(
            editorController.sourceCode,
            isAlreadyMarkdown: alreadyMarkdown,
            fileLoader: markdownExportFileLoader()
        )

        let panel = NSSavePanel()
        // UTType.markdown requires macOS 27; construct from extension for compatibility.
        if let mdType = UTType(filenameExtension: "md") {
            panel.allowedContentTypes = [mdType]
        }
        let baseName = selectedFile?.deletingPathExtension().lastPathComponent ?? "document"
        panel.nameFieldStringValue = "\(baseName).md"
        panel.title = "Export as Markdown"
        guard panel.runModal() == .OK, let dest = panel.url else { return }

        do {
            try markdown.write(to: dest, atomically: true, encoding: .utf8)
            NSWorkspace.shared.open(dest)
            if let root = editorController.projectRootURL, dest.path.hasPrefix(root.path) {
                fileSystem.loadFiles()
            }
        } catch {
            editorController.lastExportError = "Failed to save Markdown: \(error.localizedDescription)"
            editorController.showExportErrorAlert = true
        }
    }

    @MainActor
    func handleShareAsPDF() {
        Task {
            let pdfURL = await editorController.generateCleanPDF(
                compiler: compiler,
                fileURL: selectedFile,
                fallbackPreviewURL: currentPDFURL ?? compiler.currentShadowPDFURL
            ) ?? currentPDFURL ?? compiler.currentShadowPDFURL

            guard let pdfURL else {
                editorController.lastExportError = "Could not prepare PDF for sharing."
                editorController.showExportErrorAlert = true
                return
            }

            let picker = NSSharingServicePicker(items: [pdfURL])
            if let contentView = NSApp.keyWindow?.contentView {
                let anchorRect = NSRect(x: contentView.bounds.midX, y: contentView.bounds.midY, width: 1, height: 1)
                picker.show(relativeTo: anchorRect, of: contentView, preferredEdge: .minY)
            }
        }
    }

    /// Converts the document to Markdown and opens the macOS share sheet.
    @MainActor
    func handleShareAsMarkdown() {
        let alreadyMarkdown = editorController.isMarkdownFile
        let markdown = TypstToMarkdownConverter.convert(
            editorController.sourceCode,
            isAlreadyMarkdown: alreadyMarkdown,
            fileLoader: markdownExportFileLoader()
        )

        // Write to a temporary file so we can share a URL (richer than a raw string).
        let tmpDir = FileManager.default.temporaryDirectory
        let baseName = selectedFile?.deletingPathExtension().lastPathComponent ?? "document"
        let tmpURL = tmpDir.appendingPathComponent("\(baseName).md")
        do {
            try markdown.write(to: tmpURL, atomically: true, encoding: .utf8)
        } catch {
            editorController.lastExportError = "Could not prepare Markdown for sharing: \(error.localizedDescription)"
            editorController.showExportErrorAlert = true
            return
        }

        let picker = NSSharingServicePicker(items: [tmpURL])
        // Anchor the picker to the key window's content view.
        if let contentView = NSApp.keyWindow?.contentView {
            let anchorRect = NSRect(x: contentView.bounds.midX, y: contentView.bounds.midY, width: 1, height: 1)
            picker.show(relativeTo: anchorRect, of: contentView, preferredEdge: .minY)
        }
    }

    /// Menu commands are window/document-specific, but the `.menuCommand`
    /// notification is broadcast to every open window's `ContentView`. Without
    /// this guard, each window would react — presenting a save panel per window
    /// (the "export dialog appears twice" bug) or applying edits to the wrong
    /// document. Only the key window (the one the user is interacting with)
    /// should act.
    private func shouldHandleMenuCommand() -> Bool {
        guard let hostingWindow else { return true }
        guard let keyWindow = NSApp.keyWindow else { return true }
        return hostingWindow === keyWindow
    }

    @MainActor
    func handleMenuCommand(_ command: String) {
        switch command {
        case "newFile": fileSystem.createNewFile()
        case "renameFile": if let url = selectedFile { beginRename(of: url) }
        case "quickExportPDF": if let url = selectedFile { exportPDF(from: url) }
        case "exportPDF": handleExport(format: "pdf")
        case "exportPNG": handleExport(format: "png")
        case "exportSVG": handleExport(format: "svg")
        case "openLayoutEditor": editorController.openLayoutEditor()
        case "undo": editorController.undo()
        case "redo": editorController.redo()
        case "cut": editorController.cutSelection()
        case "copy": editorController.copySelection()
        case "paste": editorController.pasteSelection()
        case "pasteAsPlainText": editorController.pasteAsPlainText()
        case "pasteForceTypst": editorController.pasteForceConvertToTypst()

        case "delete": editorController.deleteSelection()
        case "goToLine": editorController.showGoToLineAlert = true
        case "findInProject":
            editorController.isSidebarVisible = true
            editorController.sidebarContent = .files
            editorController.requestFindInProject()

        case "selectAll": editorController.selectAll()
        case "promoteHeading": editorController.promoteHeadingSelection()
        case "demoteHeading": editorController.demoteHeadingSelection()
        
        // Formatting
        case "toggleBold": editorController.toggleBold()
        case "toggleItalic": editorController.toggleItalic()
        case "toggleUnderline": editorController.toggleUnderline()
        case "toggleHighlight": editorController.toggleHighlight()
        case "toggleStrike": editorController.toggleStrike()
        case "toggleSubscript": editorController.toggleSubscript()
        case "toggleSuperscript": editorController.toggleSuperscript()
        case "toggleLineComment": editorController.toggleLineComment()
        case "toggleBlockComment": editorController.toggleBlockComment()
        case "formatDocument": editorController.formatDocument()
        
        // Lists & Code
        case "toggleBulletList": editorController.toggleBulletList()
        case "toggleNumberList": editorController.toggleNumberList()
        case "toggleDescriptionList": editorController.toggleDescriptionList()
        case "toggleCode": editorController.toggleCode()
        case "toggleCodeBlock": editorController.toggleCodeBlock()
        case "toggleQuote": editorController.toggleQuote()
        
        // Insert / Open Editors
        case "insertPageBreak": editorController.insertPageBreak()
        case "insertHorizontalLine": editorController.insertHorizontalLine()
        case "insertFootnote": editorController.openFootnoteEditor() // "insertFootnote" menu item usually opens editor or inserts default
        case "openTagEditor": editorController.openTagEditor()
        case "insertBibliography": editorController.toggleBibliography()
        case "openContextualEditor": editorController.openContextualEditor()
        case "openFigureEditor": editorController.openFigureEditor()
        case "openSymbolPicker": editorController.showSymbolPicker = true
        case "openOutlineEditor": editorController.openOutlineEditor()
        case "openExternalDataEditor": editorController.openExternalDataEditor()
        case "showHelp": editorController.showHelp = true
            
        // Note: For SourceEditor, selection/cursor logic might need to be hooked up to `editorState`
        case "toggleSidebar": withAnimation { editorController.isSidebarVisible.toggle() }
        case "viewEditorOnly": withAnimation { editorController.viewMode = .editorOnly }
        case "viewPreviewOnly": withAnimation { editorController.viewMode = .previewOnly }
        case "viewBothPanels": withAnimation { editorController.viewMode = .both }
        case "splitVertical": withAnimation { editorController.isVerticalSplit = true }
        case "splitHorizontal": withAnimation { editorController.isVerticalSplit = false }
        case "resetSplitLayout":
            if let hostingWindow {
                NotificationCenter.default.post(name: .resetSplitLayout, object: hostingWindow)
            }

        case "toggleScopedBlock": editorController.toggleScopedBlock()
        case "openBlockEditor": editorController.openBlockEditor()
        case "openGridEditor": editorController.openGridEditor()
        case "aiPrompt": editorController.openAIPromptEditor()
        case "openProjectSettings": editorController.showProjectSettings = true
        case "openFoundationEditor": editorController.openFoundationEditor()
        case "zoomIn": editorController.zoomIn()
        case "zoomOut": editorController.zoomOut()
        case "previewZoomIn": editorController.pdfZoomIn()
        case "previewZoomOut": editorController.pdfZoomOut()
        case "previewZoomFit": editorController.fitPDFToWindow()
        case "refreshPreview":
            scheduleCompilation(with: editorController.sourceCode, force: true)
            reloadToken = UUID()
        case "runPython": runPythonFile()
        case "clearPythonTerminal": pythonTerminal.clear()
        case "restartPythonTerminal":
            pythonTerminal.restart(directory: pythonWorkingDirectory)
            pythonTerminal.focusInput()
        case "refreshNotebooks":
            NotebookManager.shared.loadNotebooks()
        case "restoreBackup": showRestoreBackupSheet()

        // Markdown export / share
        case "exportAsMarkdown": handleExportAsMarkdown()
        case "exportStandardTypst": handleExportStandardTypst()
        case "shareAsPDF":       handleShareAsPDF()
        case "shareAsMarkdown":  handleShareAsMarkdown()
        case "copyAsMarkdown":   editorController.copyAsMarkdown()

        default: break
        }
    }

    /// Presents a chooser for the current file's rotating backups and loads the selected
    /// snapshot into the editor (without saving), so the user can review/undo before saving.
    @MainActor
    func showRestoreBackupSheet() {
        guard let url = selectedFile ?? editorController.currentFileURL else {
            editorController.showStatus("Open a file before restoring a backup")
            return
        }
        let backups = BackupManager.shared.listBackups(for: url, projectRoot: editorController.projectRootURL)
        guard !backups.isEmpty else {
            editorController.showStatus("No backups available for this file yet")
            return
        }

        let alert = NSAlert()
        alert.messageText = "Restore Backup for \(url.lastPathComponent)"
        alert.informativeText = "Choose a backup to load into the editor. The file on disk won't change until you Save."
        alert.addButton(withTitle: "Restore")
        alert.addButton(withTitle: "Cancel")

        let popup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 360, height: 26), pullsDown: false)
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        for (i, entry) in backups.enumerated() {
            let label = "#\(i + 1) — \(formatter.string(from: entry.modified))  (\(entry.url.lastPathComponent))"
            popup.addItem(withTitle: label)
        }
        popup.selectItem(at: 0)
        alert.accessoryView = popup

        guard let window = NSApp.windows.first(where: { $0.isVisible && $0.isKeyWindow }) ?? NSApp.mainWindow else {
            if alert.runModal() == .alertFirstButtonReturn {
                restoreSelectedBackup(at: popup.indexOfSelectedItem, from: backups)
            }
            return
        }
        alert.beginSheetModal(for: window) { response in
            guard response == .alertFirstButtonReturn else { return }
            self.restoreSelectedBackup(at: popup.indexOfSelectedItem, from: backups)
        }
    }

    @MainActor
    private func restoreSelectedBackup(at index: Int, from backups: [(url: URL, modified: Date)]) {
        guard backups.indices.contains(index) else { return }
        guard let content = BackupManager.shared.restoreContent(from: backups[index].url) else {
            editorController.showStatus("Could not read backup file")
            return
        }
        editorController.restoreContent(content)
        editorController.showStatus("Restored backup into editor — review and Save to keep")
    }

    private func applyAppKitAppearance(_ theme: AppTheme) {
        switch theme {
        case .light:
            NSApp.appearance = NSAppearance(named: .aqua)
        case .dark:
            NSApp.appearance = NSAppearance(named: .darkAqua)
        case .system:
            NSApp.appearance = nil // Reverts to following macOS System Settings
        }
    }

    private func syncPreviewTheme() {
        let isDark: Bool
        switch themeManager.appTheme {
        case .light: isDark = false
        case .dark: isDark = true
        case .system: isDark = (colorScheme == .dark)
        }
        
        if editorController.isPreviewDarkMode != isDark {
            editorController.isPreviewDarkMode = isDark
        }
    }
}
