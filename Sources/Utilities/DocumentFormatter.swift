import Foundation

/// Pure-Swift document formatter that fixes indentation, trailing whitespace,
/// excess blank lines, and final newlines without ever dropping or altering
/// non-whitespace content.
enum DocumentFormatter {

    enum Style: Equatable, Sendable {
        /// Typst markup/code (`.typ`, `.note`).
        case typst
        /// Brace/bracket-delimited source languages and JSON/JSONC.
        case braceCode
        /// Indentation-sensitive or prose formats (Python, YAML, Markdown, plain text).
        /// Preserves leading indentation and only normalizes line endings, trailing
        /// whitespace, excess blank lines, and the final newline.
        case whitespaceOnly
    }

    struct Options: Equatable, Sendable {
        var indentWidth: Int
        var trimTrailingWhitespace: Bool = true
        var maxConsecutiveBlankLines: Int = 2
        var ensureFinalNewline: Bool = true

        init(
            indentWidth: Int = 2,
            trimTrailingWhitespace: Bool = true,
            maxConsecutiveBlankLines: Int = 2,
            ensureFinalNewline: Bool = true
        ) {
            self.indentWidth = max(1, indentWidth)
            self.trimTrailingWhitespace = trimTrailingWhitespace
            self.maxConsecutiveBlankLines = max(0, maxConsecutiveBlankLines)
            self.ensureFinalNewline = ensureFinalNewline
        }
    }

    private static let braceCodeExtensions: Set<String> = [
        "json", "jsonc", "json5", "geojson", "webmanifest",
        "css", "scss", "less",
        "js", "mjs", "cjs", "jsx", "ts", "mts", "cts", "tsx",
        "c", "h", "cc", "cpp", "cxx", "hpp", "hxx", "c++", "h++",
        "m", "mm", "cs", "csx", "java", "kt", "kts",
        "swift", "go", "rs", "php", "phtml", "scala", "sc", "dart", "zig",
    ]

    /// Chooses the formatting style for a file URL.
    /// Defaults to `.typst` for untitled documents (`nil`).
    static func style(for url: URL?) -> Style {
        guard let url else { return .typst }
        if EditorFileTypes.isTypstFamily(url) { return .typst }
        let ext = url.pathExtension.lowercased()
        if braceCodeExtensions.contains(ext) { return .braceCode }
        return .whitespaceOnly
    }

    /// Default options matching `EditorController.setupDefaultConfiguration()`.
    static func defaultOptions(for url: URL?) -> Options {
        let s = style(for: url)
        return Options(indentWidth: s == .braceCode ? 4 : 2)
    }

    /// Formats `text` using the style and defaults inferred from `url`.
    static func format(_ text: String, url: URL? = nil, options: Options? = nil) -> String {
        let resolvedStyle = style(for: url)
        let resolvedOptions = options ?? defaultOptions(for: url)
        return format(text, style: resolvedStyle, options: resolvedOptions)
    }

    /// Formats `text` with an explicit `style` and `options`.
    static func format(_ text: String, style: Style, options: Options) -> String {
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        if normalized.allSatisfy({ $0.isWhitespace }) {
            return ""
        }

        let lines = normalized.components(separatedBy: "\n")
        let resultLines: [String]
        switch style {
        case .typst:
            resultLines = formatTypst(lines: lines, options: options)
        case .braceCode:
            resultLines = formatBraceCode(lines: lines, options: options)
        case .whitespaceOnly:
            resultLines = formatWhitespaceOnly(lines: lines, options: options)
        }

        // Drop trailing blank lines produced by trailing newlines in the input,
        // then append a single newline if requested.
        var output = resultLines
        while let last = output.last, last.isEmpty {
            output.removeLast()
        }
        guard !output.isEmpty else { return "" }

        var joined = output.joined(separator: "\n")
        if options.ensureFinalNewline {
            joined.append("\n")
        }
        return joined
    }

    /// Maps a UTF-16 cursor offset from `original` to the corresponding line
    /// and clamped column inside `formatted`.
    static func remappedCursorOffset(in original: String, formatted: String, cursorUTF16: Int) -> Int {
        let origNS = original as NSString
        let fmtNS = formatted as NSString
        let clampedOrig = max(0, min(cursorUTF16, origNS.length))

        // Count 0-based line index and UTF-16 column on that line.
        var lineIndex = 0
        var lineStart = 0
        var i = 0
        while i < clampedOrig {
            let ch = origNS.character(at: i)
            if ch == 0x0A { // \n
                lineIndex += 1
                lineStart = i + 1
            } else if ch == 0x0D { // \r
                if i + 1 < clampedOrig && origNS.character(at: i + 1) == 0x0A {
                    i += 1
                }
                lineIndex += 1
                lineStart = i + 1
            }
            i += 1
        }
        let col = clampedOrig - lineStart

        // Find the same line in `formatted`.
        var fmtLine = 0
        var fmtLineStart = 0
        var j = 0
        while fmtLine < lineIndex && j < fmtNS.length {
            if fmtNS.character(at: j) == 0x0A {
                fmtLine += 1
                fmtLineStart = j + 1
            }
            j += 1
        }
        // Find end of that line in `formatted`.
        var fmtLineEnd = fmtLineStart
        while fmtLineEnd < fmtNS.length && fmtNS.character(at: fmtLineEnd) != 0x0A {
            fmtLineEnd += 1
        }
        let lineLength = fmtLineEnd - fmtLineStart
        return min(fmtLineStart + min(col, lineLength), fmtNS.length)
    }

    // MARK: - Whitespace-only formatter

    private static func formatWhitespaceOnly(lines: [String], options: Options) -> [String] {
        var output: [String] = []
        var blankRun = 0
        var started = false

        for rawLine in lines {
            let line = options.trimTrailingWhitespace ? trimTrailing(rawLine) : rawLine
            if line.isEmpty {
                guard started else { continue }
                blankRun += 1
                if blankRun <= options.maxConsecutiveBlankLines {
                    output.append("")
                }
            } else {
                started = true
                blankRun = 0
                output.append(line)
            }
        }
        return output
    }

    // MARK: - Typst formatter

    private enum Delimiter {
        case paren   // (
        case bracket // [
        case brace   // {
    }

    private struct TypstScanState {
        var stack: [Delimiter] = []
        var blockCommentDepth: Int = 0
        var inString: Bool = false
        var rawFenceLength: Int = 0
        var inDisplayMath: Bool = false
        var mathBaseDepth: Int = 0
        var mathFirstInteriorIndent: Int? = nil
    }

    private static func formatTypst(lines: [String], options: Options) -> [String] {
        var state = TypstScanState()
        var output: [String] = []
        var blankRun = 0
        var started = false
        var inTopLevelList = false

        for rawLine in lines {
            // Inside a multi-line string: preserve line verbatim so string contents never change.
            if state.inString {
                started = true
                blankRun = 0
                output.append(rawLine)
                scanTypstStringContinuation(rawLine, state: &state)
                continue
            }

            // Inside a fenced raw block (``` ... ```): preserve interior lines verbatim,
            // align only the closing fence to the current block indent.
            if state.rawFenceLength > 0 {
                let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
                let leadingTicks = leadingBacktickCount(in: trimmed)
                if leadingTicks >= state.rawFenceLength,
                   trimmed.dropFirst(leadingTicks).allSatisfy({ $0.isWhitespace }) {
                    let indent = String(repeating: " ", count: state.stack.count * options.indentWidth)
                    state.rawFenceLength = 0
                    started = true
                    blankRun = 0
                    output.append(indent + trimmed)
                } else {
                    started = true
                    blankRun = 0
                    output.append(rawLine)
                }
                continue
            }

            let trimmedTrailing = options.trimTrailingWhitespace ? trimTrailing(rawLine) : rawLine
            let trimmed = trimmedTrailing.trimmingCharacters(in: .whitespaces)

            // Blank line handling.
            if trimmed.isEmpty {
                guard started else { continue }
                if state.stack.isEmpty && !state.inDisplayMath && state.blockCommentDepth == 0 {
                    inTopLevelList = false
                }
                blankRun += 1
                if blankRun <= options.maxConsecutiveBlankLines {
                    output.append("")
                }
                continue
            }

            started = true
            blankRun = 0

            // Multi-line block comment continuation line.
            if state.blockCommentDepth > 0 {
                let baseSpaces = state.stack.count * options.indentWidth
                let extra = (trimmed.hasPrefix("*") || trimmed.hasPrefix("*/")) ? 1 : 0
                let indent = String(repeating: " ", count: baseSpaces + extra)
                output.append(indent + trimmed)
                scanTypstLine(trimmed, state: &state, consumeLeadingClosers: false)
                continue
            }

            // Display math block handling (`$` on its own line opens/closes).
            if state.inDisplayMath {
                if isStandaloneDisplayMathFence(trimmed) {
                    let indent = String(repeating: " ", count: state.mathBaseDepth * options.indentWidth)
                    output.append(indent + trimmed)
                    state.inDisplayMath = false
                    state.mathFirstInteriorIndent = nil
                } else {
                    // Preserve relative alignment spaces inside display math (e.g. `&= ...`).
                    let rawIndent = leadingWhitespaceWidth(rawLine, tabWidth: options.indentWidth)
                    let base = (state.mathBaseDepth + 1) * options.indentWidth
                    let rel: Int
                    if let first = state.mathFirstInteriorIndent {
                        rel = max(0, rawIndent - first)
                    } else {
                        state.mathFirstInteriorIndent = rawIndent
                        rel = 0
                    }
                    let indent = String(repeating: " ", count: base + rel)
                    output.append(indent + trimmed)
                }
                continue
            }

            // Pop leading closing delimiters before computing this line's indent.
            let leadingClosers = consumeLeadingTypstClosers(in: trimmed)
            for _ in 0..<leadingClosers.count {
                if !state.stack.isEmpty {
                    state.stack.removeLast()
                }
            }

            // Check if this line opens a standalone display math block (`$` alone).
            if isStandaloneDisplayMathFence(trimmed) {
                let indent = String(repeating: " ", count: state.stack.count * options.indentWidth)
                output.append(indent + trimmed)
                state.inDisplayMath = true
                state.mathBaseDepth = state.stack.count
                state.mathFirstInteriorIndent = nil
                inTopLevelList = false
                continue
            }

            let indentCount = state.stack.count
            let rawTrimmedLeading = rawLine.drop { $0 == " " || $0 == "\t" }

            // Scan the remainder of the line to update stack, comments, strings, raw fences.
            let scanStart = trimmed.index(trimmed.startIndex, offsetBy: leadingClosers.count)
            scanTypstLine(String(trimmed[scanStart...]), state: &state, consumeLeadingClosers: false)

            // If this line ends inside an unclosed string, keep its trailing spaces verbatim.
            let lineContent = state.inString ? String(rawTrimmedLeading) : trimmed

            // Preserve intentional nesting of top-level Typst lists (`- `, `+ `, `/ `).
            let emitLine: String
            if indentCount == 0 && !trimmed.hasPrefix("#") && !trimmed.hasPrefix("=") {
                if isTypstListItem(trimmed) {
                    inTopLevelList = true
                    emitLine = state.inString ? rawLine : trimmedTrailing
                } else if inTopLevelList && leadingWhitespaceWidth(rawLine, tabWidth: options.indentWidth) > 0 {
                    emitLine = state.inString ? rawLine : trimmedTrailing
                } else {
                    inTopLevelList = false
                    emitLine = lineContent
                }
            } else {
                inTopLevelList = false
                let indent = String(repeating: " ", count: indentCount * options.indentWidth)
                emitLine = indent + lineContent
            }

            output.append(emitLine)
        }

        return output
    }

    private static func isStandaloneDisplayMathFence(_ trimmed: String) -> Bool {
        trimmed == "$"
    }

    private static func isTypstListItem(_ trimmed: String) -> Bool {
        trimmed.hasPrefix("- ") || trimmed.hasPrefix("+ ") || trimmed.hasPrefix("/ ")
    }

    private static func leadingBacktickCount(in s: String) -> Int {
        var count = 0
        for ch in s {
            if ch == "`" { count += 1 } else { break }
        }
        return count
    }

    private static func consumeLeadingTypstClosers(in trimmed: String) -> [Character] {
        var closers: [Character] = []
        for ch in trimmed {
            if ch == ")" || ch == "]" || ch == "}" {
                closers.append(ch)
            } else {
                break
            }
        }
        return closers
    }

    private static func scanTypstStringContinuation(_ line: String, state: inout TypstScanState) {
        let chars = Array(line)
        var i = 0
        while i < chars.count {
            let ch = chars[i]
            if ch == "\\" {
                i += 2
                continue
            }
            if ch == "\"" {
                state.inString = false
                if i + 1 < chars.count {
                    scanTypstLine(String(chars[(i + 1)...]), state: &state, consumeLeadingClosers: false)
                }
                return
            }
            i += 1
        }
    }

    private static func scanTypstLine(_ line: String, state: inout TypstScanState, consumeLeadingClosers: Bool) {
        let chars = Array(line)
        var i = 0
        var inInlineMath = false

        while i < chars.count {
            let ch = chars[i]
            let next: Character? = (i + 1 < chars.count) ? chars[i + 1] : nil

            // Block comments support nesting in Typst.
            if state.blockCommentDepth > 0 {
                if ch == "/" && next == "*" {
                    state.blockCommentDepth += 1
                    i += 2
                    continue
                }
                if ch == "*" && next == "/" {
                    state.blockCommentDepth -= 1
                    i += 2
                    continue
                }
                i += 1
                continue
            }

            // Line comment ignores the rest of the line.
            if ch == "/" && next == "/" {
                return
            }

            // Start of block comment.
            if ch == "/" && next == "*" {
                state.blockCommentDepth = 1
                i += 2
                continue
            }

            // Escaped character outside strings/raw.
            if ch == "\\" {
                i += 2
                continue
            }

            // String literal.
            if ch == "\"" {
                state.inString = true
                i += 1
                while i < chars.count {
                    if chars[i] == "\\" {
                        i += 2
                        continue
                    }
                    if chars[i] == "\"" {
                        state.inString = false
                        i += 1
                        break
                    }
                    i += 1
                }
                continue
            }

            // Raw inline span or fenced raw block.
            if ch == "`" {
                var tickCount = 0
                while i + tickCount < chars.count && chars[i + tickCount] == "`" {
                    tickCount += 1
                }
                if tickCount >= 3 {
                    // Check if closed on the same line.
                    var j = i + tickCount
                    var closed = false
                    while j < chars.count {
                        if chars[j] == "`" {
                            var closeCount = 0
                            while j + closeCount < chars.count && chars[j + closeCount] == "`" {
                                closeCount += 1
                            }
                            if closeCount >= tickCount {
                                i = j + closeCount
                                closed = true
                                break
                            }
                            j += closeCount
                        } else {
                            j += 1
                        }
                    }
                    if !closed {
                        state.rawFenceLength = tickCount
                        return
                    }
                    continue
                } else {
                    // Inline raw span (1 or 2 backticks).
                    var j = i + tickCount
                    while j < chars.count {
                        if chars[j] == "`" {
                            var closeCount = 0
                            while j + closeCount < chars.count && chars[j + closeCount] == "`" {
                                closeCount += 1
                            }
                            if closeCount == tickCount {
                                i = j + closeCount
                                break
                            }
                            j += closeCount
                        } else {
                            j += 1
                        }
                    }
                    if j >= chars.count { return }
                    continue
                }
            }

            // Track inline `$...$` so brackets inside math don't skew code indent.
            if ch == "$" {
                inInlineMath.toggle()
                i += 1
                continue
            }

            if !inInlineMath {
                switch ch {
                case "(": state.stack.append(.paren)
                case "[": state.stack.append(.bracket)
                case "{": state.stack.append(.brace)
                case ")", "]", "}":
                    if !state.stack.isEmpty {
                        state.stack.removeLast()
                    }
                default:
                    break
                }
            }

            i += 1
        }
    }

    // MARK: - Brace-code formatter

    private struct BraceScanState {
        var depth: Int = 0
        var inBlockComment: Bool = false
        var stringDelimiter: Character? = nil
    }

    private static func formatBraceCode(lines: [String], options: Options) -> [String] {
        var state = BraceScanState()
        var output: [String] = []
        var blankRun = 0
        var started = false

        for rawLine in lines {
            // Preserve lines inside multi-line strings / template literals verbatim.
            if state.stringDelimiter != nil {
                started = true
                blankRun = 0
                output.append(rawLine)
                scanBraceLine(rawLine, state: &state)
                continue
            }

            let trimmedTrailing = options.trimTrailingWhitespace ? trimTrailing(rawLine) : rawLine
            let trimmed = trimmedTrailing.trimmingCharacters(in: .whitespaces)

            if trimmed.isEmpty {
                guard started else { continue }
                blankRun += 1
                if blankRun <= options.maxConsecutiveBlankLines {
                    output.append("")
                }
                continue
            }

            started = true
            blankRun = 0

            if state.inBlockComment {
                let extra = (trimmed.hasPrefix("*") || trimmed.hasPrefix("*/")) ? 1 : 0
                let indent = String(repeating: " ", count: state.depth * options.indentWidth + extra)
                output.append(indent + trimmed)
                scanBraceLine(trimmed, state: &state)
                continue
            }

            let leadingClosers = consumeLeadingTypstClosers(in: trimmed)
            state.depth = max(0, state.depth - leadingClosers.count)
            let lineDepth = state.depth
            let rawTrimmedLeading = rawLine.drop { $0 == " " || $0 == "\t" }

            let scanStart = trimmed.index(trimmed.startIndex, offsetBy: leadingClosers.count)
            scanBraceLine(String(trimmed[scanStart...]), state: &state)

            let lineContent = state.stringDelimiter != nil ? String(rawTrimmedLeading) : trimmed
            let indent = String(repeating: " ", count: lineDepth * options.indentWidth)
            output.append(indent + lineContent)
        }

        return output
    }

    private static func scanBraceLine(_ line: String, state: inout BraceScanState) {
        let chars = Array(line)
        var i = 0

        while i < chars.count {
            let ch = chars[i]
            let next: Character? = (i + 1 < chars.count) ? chars[i + 1] : nil

            if let delim = state.stringDelimiter {
                if ch == "\\" {
                    i += 2
                    continue
                }
                if ch == delim {
                    state.stringDelimiter = nil
                }
                i += 1
                continue
            }

            if state.inBlockComment {
                if ch == "*" && next == "/" {
                    state.inBlockComment = false
                    i += 2
                    continue
                }
                i += 1
                continue
            }

            if ch == "/" && next == "/" {
                return
            }

            if ch == "/" && next == "*" {
                state.inBlockComment = true
                i += 2
                continue
            }

            if ch == "\"" || ch == "'" || ch == "`" {
                state.stringDelimiter = ch
                i += 1
                continue
            }

            switch ch {
            case "{", "(", "[":
                state.depth += 1
            case "}", ")", "]":
                state.depth = max(0, state.depth - 1)
            default:
                break
            }
            i += 1
        }
    }

    // MARK: - Helpers

    private static func trimTrailing(_ s: String) -> String {
        var end = s.endIndex
        while end > s.startIndex {
            let prev = s.index(before: end)
            let ch = s[prev]
            if ch == " " || ch == "\t" {
                end = prev
            } else {
                break
            }
        }
        return String(s[..<end])
    }

    private static func leadingWhitespaceWidth(_ s: String, tabWidth: Int) -> Int {
        var width = 0
        for ch in s {
            if ch == " " {
                width += 1
            } else if ch == "\t" {
                width += tabWidth
            } else {
                break
            }
        }
        return width
    }
}
