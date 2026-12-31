import SwiftUI

/// A binary document editor. The hex text is editable; Apply (or Cmd+S Save)
/// parses it into raw bytes, and Save writes those bytes without UTF-8
/// conversion. The rows below provide the familiar offset/hex/ASCII view.
struct BinaryEditorView: View {
    let fileURL: URL
    @ObservedObject var editorController: EditorController
    @EnvironmentObject var themeManager: ThemeManager

    var body: some View {
        ZStack {
            themeManager.editorBackground
            VStack(spacing: 0) {
                header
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
            Text("\(editorController.binaryData?.count ?? 0) bytes")
                .font(.system(size: 11))
                .foregroundColor(themeManager.secondaryTextColor)
            Spacer()
            Text(editorController.isBinaryInlineEditable ? "Binary / Hex" : "Binary / Hex (Read-Only > 256 KB)")
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(themeManager.textColor.opacity(0.8))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(Color(NSColor.controlBackgroundColor).opacity(0.45))
        .overlay(Divider(), alignment: .bottom)
    }

    @ViewBuilder
    private var editorSection: some View {
        if editorController.isBinaryInlineEditable {
            VStack(alignment: .leading, spacing: 8) {
                Text("Editable hex bytes")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(themeManager.textColor)
                Text("Enter two-digit hex bytes separated by spaces. Apply previews the table below; Save (⌘S) validates and writes the file.")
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
        } else {
            HStack {
                Text("Inline hex editing is disabled for files over 256 KB to keep scrolling responsive.")
                    .font(.system(size: 11))
                    .foregroundColor(themeManager.secondaryTextColor)
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(Color(NSColor.controlBackgroundColor).opacity(0.25))
            .overlay(Divider(), alignment: .bottom)
        }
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
                                .frame(width: 72, alignment: .trailing)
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
}
