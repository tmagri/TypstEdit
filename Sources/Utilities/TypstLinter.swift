import Foundation

/// Pure, in-process static linter for Typst source files.
///
/// Complements the `typst` CLI by catching issues that compile cleanly (or are
/// easy to miss during editing) without spawning an external language server:
///   - Deprecated / renamed Typst APIs (`locate(`, `style(`, `pdf.embed(`)
///   - Likely bugs (`type(x) == "string"` — `type()` returns a type, not a string)
///   - Duplicate top-level `#let` definitions and duplicate `#import` paths
///   - Unreachable statements after `return` / `break` / `continue` inside
///     code blocks (via `TypstScanner` / `TypstCodeParser`)
///   - Reference hygiene via `ReferenceChecker` (duplicate `<label>`s always;
///     unused `<label>`s when the document is standalone)
///
/// Every rule skips comments (`//`, `/* */`), fenced raw blocks, inline raw,
/// and string literals so prose and code examples do not produce false positives.
enum TypstLinter {
    /// Maximum number of lint diagnostics returned for a single document.
    static let maxDiagnostics = 50

    /// Structured lint finding before conversion to `TypstError`.
    struct Diagnostic: Equatable, Sendable {
        enum Rule: String, Equatable, Sendable {
            case deprecatedLocate = "deprecated-locate"
            case deprecatedStyle = "deprecated-style"
            case deprecatedPDFEmbed = "deprecated-pdf-embed"
            case typeComparedToString = "type-compared-to-string"
            case duplicateLet = "duplicate-let"
            case duplicateImport = "duplicate-import"
            case unreachableCode = "unreachable-code"
            case duplicateLabel = "duplicate-label"
            case unusedLabel = "unused-label"
        }

        let rule: Rule
        /// 1-based line number in the source text.
        let line: Int
        /// 0-based column offset in the source line, when known.
        var column: Int? = nil
        /// Highlight length in characters, when known.
        var length: Int? = nil
        let message: String
        var snippet: String? = nil
        var hints: [String] = []

        func toTypstError() -> TypstError {
            var error = TypstError(line: line, message: message, severity: .warning)
            error.column = column
            error.length = length
            error.snippet = snippet
            error.hints = hints
            return error
        }
    }

    // MARK: - Precompiled Patterns

    private static let inlineRawRegex = try! NSRegularExpression(pattern: "`[^`]*`")
    private static let stringRegex = try! NSRegularExpression(pattern: "\"(?:[^\"\\\\]|\\\\.)*\"")

    /// Standalone `locate(` (not `.locate(` or `my_locate(`).
    private static let locateCallRegex = try! NSRegularExpression(
        pattern: "(?<![\\w.\\-])locate\\s*\\("
    )
    /// Standalone `style(` (not `.style(`, `my_style(`, or named argument `style:`).
    private static let styleCallRegex = try! NSRegularExpression(
        pattern: "(?<![\\w.\\-])style\\s*\\("
    )
    /// `pdf.embed(` — renamed to `pdf.attach(` in Typst 0.14+.
    private static let pdfEmbedRegex = try! NSRegularExpression(
        pattern: "(?<![\\w.\\-])pdf\\.embed\\s*\\("
    )
    /// `type(...) == "string"` or `!= "string"` (checks before string blanking).
    private static let typeStringCompareRegex = try! NSRegularExpression(
        pattern: "\\btype\\s*\\([^()]*\\)\\s*(?:==|!=)\\s*\"[a-zA-Z0-9_ -]+\""
    )
    /// Top-level `#let name =` or `#let name(...) =`.
    private static let topLevelLetRegex = try! NSRegularExpression(
        pattern: "^#let\\s+([A-Za-z_][A-Za-z0-9_\\-]*)\\s*(?:\\(|=)"
    )
    /// Top-level `#import "path"`.
    private static let topLevelImportRegex = try! NSRegularExpression(
        pattern: "^#import\\s+\"([^\"]+)\""
    )
    /// Presence of cross-file constructs that make single-file unused-label checks unsafe.
    private static let externalRefRegex = try! NSRegularExpression(
        pattern: "(?<![\\w.\\-])(?:import|include)\\s+\"|\\bbibliography\\s*\\("
    )

    // MARK: - Public Entry Points

    /// Runs all lint rules on `source` and returns diagnostics sorted by line.
    static func lint(_ source: String, filePath: String = "document.typ") -> [Diagnostic] {
        var diagnostics: [Diagnostic] = []
        let normalized = source.replacingOccurrences(of: "\r\n", with: "\n")
        let lines = normalized.components(separatedBy: "\n")

        var inRawBlock = false
        var inBlockComment = false
        var hasExternalConstructs = false

        var seenTopLevelLets: [String: Int] = [:]
        var seenTopLevelImports: [String: Int] = [:]

        for (index, rawLine) in lines.enumerated() {
            let lineNumber = index + 1
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)

            if trimmed.hasPrefix("```") {
                inRawBlock.toggle()
                continue
            }
            guard !inRawBlock else { continue }

            let uncommented = stripComments(rawLine, inBlockComment: &inBlockComment)
            guard !uncommented.isEmpty else { continue }

            let noInlineRaw = blank(inlineRawRegex, in: uncommented)

            // Check `type(x) == "foo"` before strings are blanked out.
            if let match = firstMatch(typeStringCompareRegex, in: noInlineRaw) {
                diagnostics.append(Diagnostic(
                    rule: .typeComparedToString,
                    line: lineNumber,
                    column: match.column,
                    length: match.length,
                    message: "`type(...)` returns a type value, not a string, so this comparison will not match as expected.",
                    snippet: rawLine,
                    hints: ["Compare against the type itself (e.g. `type(x) == str` or `type(x) == int`)."]
                ))
            }

            // Check top-level `#import "path"` before strings are blanked out.
            if let match = firstMatch(topLevelImportRegex, in: noInlineRaw, captureGroup: 1),
               let path = match.captured {
                hasExternalConstructs = true
                if let firstLine = seenTopLevelImports[path] {
                    diagnostics.append(Diagnostic(
                        rule: .duplicateImport,
                        line: lineNumber,
                        column: match.column,
                        length: match.length,
                        message: "Duplicate import of `\"\(path)\"` (already imported on line \(firstLine)).",
                        snippet: rawLine,
                        hints: ["Remove the redundant `#import` statement."]
                    ))
                } else {
                    seenTopLevelImports[path] = lineNumber
                }
            } else if hasMatch(externalRefRegex, in: noInlineRaw) {
                hasExternalConstructs = true
            }

            // Blank strings for the remaining code-pattern checks.
            let scrubbed = blank(stringRegex, in: noInlineRaw)

            // Deprecated APIs.
            if let match = firstMatch(locateCallRegex, in: scrubbed) {
                diagnostics.append(Diagnostic(
                    rule: .deprecatedLocate,
                    line: lineNumber,
                    column: match.column,
                    length: match.length,
                    message: "`locate(loc => ...)` is deprecated in modern Typst.",
                    snippet: rawLine,
                    hints: ["Use `context { ... }` and `here()` instead of `locate(loc => ...)`."]
                ))
            }
            if let match = firstMatch(styleCallRegex, in: scrubbed) {
                diagnostics.append(Diagnostic(
                    rule: .deprecatedStyle,
                    line: lineNumber,
                    column: match.column,
                    length: match.length,
                    message: "`style(styles => ...)` is deprecated in modern Typst.",
                    snippet: rawLine,
                    hints: ["Use `context { ... }` instead of `style(styles => ...)`."]
                ))
            }
            if let match = firstMatch(pdfEmbedRegex, in: scrubbed) {
                diagnostics.append(Diagnostic(
                    rule: .deprecatedPDFEmbed,
                    line: lineNumber,
                    column: match.column,
                    length: match.length,
                    message: "`pdf.embed(...)` was renamed to `pdf.attach(...)` in Typst 0.14+.",
                    snippet: rawLine,
                    hints: ["Replace `pdf.embed(` with `pdf.attach(`."]
                ))
            }

            // Duplicate top-level `#let` bindings.
            if let match = firstMatch(topLevelLetRegex, in: scrubbed, captureGroup: 1),
               let name = match.captured {
                if let firstLine = seenTopLevelLets[name] {
                    diagnostics.append(Diagnostic(
                        rule: .duplicateLet,
                        line: lineNumber,
                        column: match.column,
                        length: match.length,
                        message: "Duplicate top-level `#let \(name)` (previously defined on line \(firstLine)).",
                        snippet: rawLine,
                        hints: ["Rename one binding or remove the earlier definition if it is no longer needed."]
                    ))
                } else {
                    seenTopLevelLets[name] = lineNumber
                }
            }
        }

        // AST check: unreachable statements inside top-level `#{ ... }` and `#let f(...) = { ... }` blocks.
        diagnostics.append(contentsOf: checkUnreachableCode(in: normalized, lines: lines))

        // ReferenceChecker integration: duplicate labels always; unused labels for standalone files.
        var refReport = ReferenceChecker.Report()
        ReferenceChecker.scanTypst(normalized, path: filePath, into: &refReport)

        for (name, locations) in refReport.labels.sorted(by: { $0.key < $1.key }) {
            let sorted = locations.sorted()
            if sorted.count > 1 {
                let first = sorted[0]
                for duplicate in sorted.dropFirst() {
                    diagnostics.append(Diagnostic(
                        rule: .duplicateLabel,
                        line: duplicate.line,
                        message: "Duplicate label `<\(name)>` (first defined on line \(first.line)).",
                        snippet: lineText(at: duplicate.line, in: lines),
                        hints: ["Labels must be unique so `@\(name)` is unambiguous."]
                    ))
                }
            } else if !hasExternalConstructs,
                      let only = sorted.first,
                      refReport.references[name] == nil {
                diagnostics.append(Diagnostic(
                    rule: .unusedLabel,
                    line: only.line,
                    message: "Label `<\(name)>` is defined but never referenced in this file.",
                    snippet: lineText(at: only.line, in: lines),
                    hints: ["Add `@\(name)` where needed, or remove the label if it is unused."]
                ))
            }
        }

        diagnostics.sort { lhs, rhs in
            if lhs.line != rhs.line { return lhs.line < rhs.line }
            if lhs.rule.rawValue != rhs.rule.rawValue { return lhs.rule.rawValue < rhs.rule.rawValue }
            return lhs.message < rhs.message
        }

        if diagnostics.count > maxDiagnostics {
            return Array(diagnostics.prefix(maxDiagnostics))
        }
        return diagnostics
    }

    /// Convenience helper returning `TypstError` warnings ready for `TypstCompiler`.
    static func lintWarnings(_ source: String, filePath: String = "document.typ") -> [TypstError] {
        lint(source, filePath: filePath).map { $0.toTypstError() }
    }

    // MARK: - AST Unreachable-Code Check

    private static func checkUnreachableCode(in source: String, lines: [String]) -> [Diagnostic] {
        var diagnostics: [Diagnostic] = []
        var inRawBlock = false
        var inBlockComment = false

        var lineOffset = 0
        for (index, rawLine) in lines.enumerated() {
            let lineNumber = index + 1
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            defer { lineOffset += rawLine.count + 1 }

            if trimmed.hasPrefix("```") {
                inRawBlock.toggle()
                continue
            }
            guard !inRawBlock else { continue }

            let uncommented = stripComments(rawLine, inBlockComment: &inBlockComment)
            guard uncommented.hasPrefix("#{") || uncommented.hasPrefix("#let ") else { continue }

            guard let bracePos = findCodeBlockOpenBrace(in: uncommented) else { continue }
            let startIdx = source.index(source.startIndex, offsetBy: min(lineOffset + bracePos, source.count))
            let tail = String(source[startIdx...])
            let scanner = TypstScanner(tail)
            let parser = TypstCodeParser(
                scanner: scanner,
                parseMarkupBracketBlock: {
                    Self.skipBalanced(scanner: scanner, open: "[", close: "]")
                    return []
                },
                parseMarkupBracedBlock: {
                    Self.skipBalanced(scanner: scanner, open: "{", close: "}")
                    return []
                }
            )
            guard let statements = try? parser.parseCodeBlock(consumingBrace: true) else { continue }

            if let unreachableRule = findUnreachable(in: statements) {
                diagnostics.append(Diagnostic(
                    rule: .unreachableCode,
                    line: lineNumber,
                    message: unreachableRule,
                    snippet: rawLine,
                    hints: ["Remove statements after `return`, `break`, or `continue` in the same block."]
                ))
            }
        }
        return diagnostics
    }

    private static func skipBalanced(scanner: TypstScanner, open: Character, close: Character) {
        var depth = 0
        var inString = false
        var escaped = false
        while !scanner.isAtEnd {
            let ch = scanner.advance()
            if inString {
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    inString = false
                }
                continue
            }
            if ch == "\"" {
                inString = true
            } else if ch == open {
                depth += 1
            } else if ch == close {
                depth -= 1
                if depth <= 0 { return }
            }
        }
    }

    private static func findCodeBlockOpenBrace(in line: String) -> Int? {
        if line.hasPrefix("#{") { return 1 }
        // Only check `#let ... = {` when `=` appears before `{`.
        guard let eqIdx = line.firstIndex(of: "="),
              let braceIdx = line[eqIdx...].firstIndex(of: "{") else { return nil }
        return line.distance(from: line.startIndex, to: braceIdx)
    }

    private static func findUnreachable(in statements: [TypstExpr]) -> String? {
        for (idx, stmt) in statements.enumerated() {
            if idx + 1 < statements.count {
                switch stmt {
                case .returnStmt:
                    return "Unreachable code after `return` statement in this code block."
                case .breakStmt:
                    return "Unreachable code after `break` statement in this code block."
                case .continueStmt:
                    return "Unreachable code after `continue` statement in this code block."
                default:
                    break
                }
            }
            switch stmt {
            case .ifStmt(_, let thenBody, let elseBody):
                if let msg = findUnreachable(in: [thenBody]) { return msg }
                if let elseBody, let msg = findUnreachable(in: [elseBody]) { return msg }
            case .forLoop(_, _, let body), .whileLoop(_, let body), .closure(_, let body):
                if let msg = findUnreachable(in: [body]) { return msg }
            case .codeBlock(let inner):
                if let msg = findUnreachable(in: inner) { return msg }
            default:
                break
            }
        }
        return nil
    }

    // MARK: - Helpers

    private struct RegexHit {
        let column: Int
        let length: Int
        let captured: String?
    }

    private static func lineText(at oneBasedLine: Int, in lines: [String]) -> String? {
        let idx = oneBasedLine - 1
        guard idx >= 0 && idx < lines.count else { return nil }
        return lines[idx]
    }

    private static func hasMatch(_ regex: NSRegularExpression, in text: String) -> Bool {
        let nsRange = NSRange(location: 0, length: (text as NSString).length)
        return regex.firstMatch(in: text, range: nsRange) != nil
    }

    private static func firstMatch(
        _ regex: NSRegularExpression,
        in text: String,
        captureGroup: Int? = nil
    ) -> RegexHit? {
        let nsRange = NSRange(location: 0, length: (text as NSString).length)
        guard let match = regex.firstMatch(in: text, range: nsRange),
              let fullRange = Range(match.range, in: text) else {
            return nil
        }
        let targetRange: Range<String.Index>
        let captured: String?
        if let captureGroup,
           captureGroup < match.numberOfRanges,
           let groupRange = Range(match.range(at: captureGroup), in: text) {
            targetRange = groupRange
            captured = String(text[groupRange])
        } else {
            targetRange = fullRange
            captured = nil
        }
        let column = text.distance(from: text.startIndex, to: targetRange.lowerBound)
        let length = text.distance(from: targetRange.lowerBound, to: targetRange.upperBound)
        return RegexHit(column: column, length: length, captured: captured)
    }

    /// Replaces every match with spaces of equal length so column offsets stay exact.
    private static func blank(_ regex: NSRegularExpression, in text: String) -> String {
        let ns = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return text }
        let mutable = NSMutableString(string: text)
        for match in matches.reversed() {
            let spaces = String(repeating: " ", count: match.range.length)
            mutable.replaceCharacters(in: match.range, with: spaces)
        }
        return mutable as String
    }

    /// Strips `//` line comments and `/* */` block comments while preserving URLs (`://`).
    private static func stripComments(_ line: String, inBlockComment: inout Bool) -> String {
        var output = ""
        var previous: Character?
        let characters = Array(line)
        var index = 0
        while index < characters.count {
            let character = characters[index]
            let next = index + 1 < characters.count ? characters[index + 1] : nil
            if inBlockComment {
                if character == "*", next == "/" {
                    inBlockComment = false
                    output.append("  ")
                    index += 2
                    continue
                }
                output.append(" ")
                index += 1
                continue
            }
            if character == "/", next == "*" {
                inBlockComment = true
                output.append("  ")
                index += 2
                continue
            }
            if character == "/", next == "/", previous != ":" {
                break
            }
            output.append(character)
            previous = character
            index += 1
        }
        return output
    }
}
