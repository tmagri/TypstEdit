import SwiftUI

/// A streamable binary document editor. Loads one 64 KB window at a time from
/// disk so arbitrarily large files open instantaneously. Apply (or Cmd+S Save)
/// parses the active window's hex bytes and patches the file on disk.
struct BinaryEditorView: View {
    let fileURL: URL
    @ObservedObject var editorController: EditorController
    @EnvironmentObject var themeManager: ThemeManager
    @State private var jumpOffsetText: String = ""

    private var formattedTotalSize: String {
        ByteCountFormatter.string(fromByteCount: Int64(min(editorController.binaryFileSize, UInt64(Int64.max))), countStyle: .file)
    }

    private var windowRangeLabel: String {
        let start = editorController.binaryWindowOffset
        let count = UInt64(editorController.binaryData?.count ?? 0)
        let end = start + count
        return String(format: "0x%llX–0x%llX", start, end)
    }

    private var canGoPrevious: Bool {
        editorController.binaryWindowOffset > 0 && !editorController.hasUnsavedChanges
    }

    private var canGoNext: Bool {
        let loadedEnd = editorController.binaryWindowOffset + UInt64(editorController.binaryData?.count ?? 0)
        return loadedEnd < editorController.binaryFileSize && !editorController.hasUnsavedChanges
    }

    var body: some View {
        ZStack {
            themeManager.editorBackground
            VStack(spacing: 0) {
                header
                navigationBar
                editorSection
                hexView
            }
        }
        .id(fileURL.absoluteString)
    }

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "doc.fill")
                .font(.system(size: 13))
                .foregroundColor(themeManager.textColor.opacity(0.7))
            Text(fileURL.lastPathComponent)
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(themeManager.textColor)
                .lineLimit(1)
            Text("\(formattedTotalSize) (\(editorController.binaryFileSize) bytes)")
                .font(.system(size: 11))
                .foregroundColor(themeManager.secondaryTextColor)
            Spacer()
            Text("Window \(windowRangeLabel)")
                .font(.system(size: 11, design: .monospaced))
                .foregroundColor(themeManager.textColor.opacity(0.8))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(Color(NSColor.controlBackgroundColor).opacity(0.45))
        .overlay(Divider(), alignment: .bottom)
    }

    private var navigationBar: some View {
        HStack(spacing: 8) {
            Button {
                let page = UInt64(editorController.binaryPageSize)
                let target = editorController.binaryWindowOffset > page ? editorController.binaryWindowOffset - page : 0
                editorController.loadBinaryWindow(at: target)
            } label: {
                Label("Prev", systemImage: "chevron.left")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(!canGoPrevious)

            Text("Page \(editorController.binaryCurrentPage) of \(editorController.binaryTotalPages)")
                .font(.system(size: 11, design: .monospaced))
                .foregroundColor(themeManager.secondaryTextColor)

            Button {
                let target = editorController.binaryWindowOffset + UInt64(editorController.binaryPageSize)
                editorController.loadBinaryWindow(at: target)
            } label: {
                Label("Next", systemImage: "chevron.right")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(!canGoNext)

            Spacer()

            TextField("Offset (e.g. 0x10000)", text: $jumpOffsetText)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 11, design: .monospaced))
                .frame(width: 150)
                .onSubmit { jumpToOffset() }

            Button("Jump") {
                jumpToOffset()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(editorController.hasUnsavedChanges)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .background(Color(NSColor.controlBackgroundColor).opacity(0.3))
        .overlay(Divider(), alignment: .bottom)
    }

    private var editorSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Editable hex bytes (current 64 KB window)")
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(themeManager.textColor)
            Text("Enter two-digit hex bytes separated by spaces. Apply previews the table below; Save (⌘S) patches the file on disk.")
                .font(.system(size: 11))
                .foregroundColor(themeManager.secondaryTextColor)
            HStack(spacing: 8) {
                TextField("Hex bytes", text: $editorController.binaryHexText)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.body, design: .monospaced))
                    .onSubmit { applyHex() }
                Button("Apply") {
                    applyHex()
                }
                .buttonStyle(.bordered)
            }
            if let errorMessage = editorController.binaryParseError {
                Text(errorMessage)
                    .font(.system(size: 11))
                    .foregroundColor(.red)
            }
        }
        .padding(16)
        .background(Color(NSColor.controlBackgroundColor).opacity(0.25))
        .overlay(Divider(), alignment: .bottom)
    }

    private var hexView: some View {
        ScrollView {
            let rows = editorController.binaryRows
            if rows.isEmpty {
                Text("Empty binary file — enter hex bytes above and save.")
                    .font(.system(size: 12))
                    .foregroundColor(themeManager.secondaryTextColor)
                    .padding(16)
            } else {
                LazyVStack(alignment: .leading, spacing: 3) {
                    ForEach(rows, id: \.offset) { row in
                        HStack(spacing: 12) {
                            Text(row.offset)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundColor(themeManager.secondaryTextColor)
                                .frame(width: 88, alignment: .trailing)
                            Text(row.hex)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundColor(themeManager.textColor)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Text(row.ascii)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundColor(themeManager.secondaryTextColor)
                                .frame(width: 160, alignment: .leading)
                        }
                    }
                }
                .padding(16)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func applyHex() {
        do {
            try editorController.applyBinaryHexText(editorController.binaryHexText)
            editorController.showStatus("Hex applied — save to write the file", duration: 3)
        } catch {
            editorController.binaryParseError = error.localizedDescription
        }
    }

    private func jumpToOffset() {
        let trimmed = jumpOffsetText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let offset: UInt64?
        if trimmed.lowercased().hasPrefix("0x") {
            offset = UInt64(trimmed.dropFirst(2), radix: 16)
        } else {
            offset = UInt64(trimmed, radix: 16) ?? UInt64(trimmed)
        }
        guard let target = offset else {
            editorController.binaryParseError = "“\(trimmed)” is not a valid hex offset."
            return
        }
        editorController.loadBinaryWindow(at: target)
    }
}
