import Foundation

/// Rewrites explicit dark text colours for the dark preview.
///
/// Documents written for a white page commonly set text colours directly, e.g.
/// `#set text(fill: rgb("#1f2937"))` or a heading's `set text(fill: rgb("#0f4c81"))`.
/// In the dark preview those colours sit on `#1a1a1a` and become hard to read.
/// This adapter lightens dark colours only when they are the `fill:` value of a
/// `text`/`set text` call, and leaves colours inside light-filled `block`, `box`
/// and `highlight` bodies alone: those surfaces keep dark ink.
nonisolated enum DarkModeColorAdapter {

    /// Colours whose relative luminance is above this already read well on the
    /// dark page. Darker ones are lightened to `targetLuminance`.
    private static let darkLuminanceThreshold = 0.30
    private static let targetLuminance = 0.36

    private struct ParenFrame {
        let callee: String?
        let isSurfaceContainer: Bool
    }

    private static let surfaceContainers: Set<String> = ["block", "box", "highlight"]

    static func adaptTextColors(in source: String) -> String {
        guard source.contains("fill") || source.contains("rgb") else { return source }
        let chars = Array(source)
        let count = chars.count
        var output = ""
        output.reserveCapacity(source.count)

        var index = 0
        var parens: [ParenFrame] = []
        var bracketSkips: [Bool] = []
        var pendingSurfaceBody = false

        func currentSkip() -> Bool { bracketSkips.last ?? false }

        while index < count {
            let ch = chars[index]

            // Comments are copied without changing the parser state.
            if ch == "/", index + 1 < count, chars[index + 1] == "/" {
                while index < count, chars[index] != "\n" {
                    output.append(chars[index])
                    index += 1
                }
                continue
            }
            if ch == "/", index + 1 < count, chars[index + 1] == "*" {
                output.append(chars[index])
                output.append(chars[index + 1])
                index += 2
                while index < count {
                    if chars[index] == "*", index + 1 < count, chars[index + 1] == "/" {
                        output.append("*")
                        output.append("/")
                        index += 2
                        break
                    }
                    output.append(chars[index])
                    index += 1
                }
                continue
            }

            if ch.isWhitespace {
                output.append(ch)
                index += 1
                continue
            }

            // A surface call's content block follows its closing `)` (possibly
            // across whitespace or a line break).
            if pendingSurfaceBody {
                pendingSurfaceBody = false
                if ch == "[" {
                    bracketSkips.append(true)
                    output.append(ch)
                    index += 1
                    continue
                }
            }

            // String literals: copy verbatim. RGB literals in fill position are
            // matched before reaching this point.
            if ch == "\"" {
                output.append(ch)
                index += 1
                while index < count {
                    let c = chars[index]
                    output.append(c)
                    index += 1
                    if c == "\\", index < count {
                        output.append(chars[index])
                        index += 1
                    } else if c == "\"" {
                        break
                    }
                }
                continue
            }

            // Raw spans (inline code and fenced blocks): copy verbatim so code
            // examples are never rewritten.
            if ch == "`" {
                var run = 0
                while index + run < count, chars[index + run] == "`" { run += 1 }
                var end = index + run
                while end < count {
                    if chars[end] == "`" {
                        var closing = 0
                        while end + closing < count, chars[end + closing] == "`" { closing += 1 }
                        if closing >= run { end += closing; break }
                        end += closing
                    } else {
                        end += 1
                    }
                }
                let stop = min(end, count)
                while index < stop {
                    output.append(chars[index])
                    index += 1
                }
                continue
            }

            if ch == "(" {
                let callee = identifier(before: index, in: chars)
                let last = callee.map(lastComponent) ?? nil
                parens.append(ParenFrame(
                    callee: last,
                    isSurfaceContainer: last.map(surfaceContainers.contains) ?? false
                ))
                output.append(ch)
                index += 1
                continue
            }
            if ch == ")" {
                output.append(ch)
                index += 1
                if let frame = parens.popLast(), frame.isSurfaceContainer {
                    pendingSurfaceBody = true
                }
                continue
            }
            if ch == "[" {
                bracketSkips.append(currentSkip())
                output.append(ch)
                index += 1
                continue
            }
            if ch == "]" {
                _ = bracketSkips.popLast()
                output.append(ch)
                index += 1
                continue
            }

            if isIdentifierStart(ch) {
                var wordEnd = index + 1
                while wordEnd < count, isIdentifierContinue(chars[wordEnd]) { wordEnd += 1 }
                let word = String(chars[index..<wordEnd])

                if word == "fill", !currentSkip(), parens.last?.callee == "text" {
                    var colon = wordEnd
                    while colon < count, chars[colon].isWhitespace { colon += 1 }
                    if colon < count, chars[colon] == ":",
                       colon + 1 >= count || chars[colon + 1] != ":" {
                        var valueStart = colon + 1
                        while valueStart < count, chars[valueStart].isWhitespace { valueStart += 1 }
                        if let literal = rgbLiteral(in: chars, at: valueStart) {
                            // Keep the original word/colon/spacing, then either
                            // the adapted colour or the original literal.
                            output.append(contentsOf: chars[index..<valueStart])
                            if let adapted = adaptedHex(r: literal.r, g: literal.g, b: literal.b) {
                                output.append("rgb(\"#\(adapted)\")")
                            } else {
                                output.append(contentsOf: chars[valueStart..<literal.end])
                            }
                            index = literal.end
                            continue
                        }
                    }
                }

                // Paren-less surface calls like `#highlight[...]` / `#box[...]`
                // also start a light-surface body on their next `[`.
                if surfaceContainers.contains(word) {
                    var look = wordEnd
                    while look < count, chars[look].isWhitespace { look += 1 }
                    if look < count, chars[look] == "[" {
                        pendingSurfaceBody = true
                    }
                }

                output.append(contentsOf: chars[index..<wordEnd])
                index = wordEnd
                continue
            }

            output.append(ch)
            index += 1
        }

        return output
    }

    // MARK: - Tokens

    private struct RGBLiteral {
        let r: Double
        let g: Double
        let b: Double
        let end: Int
    }

    private static func isIdentifierStart(_ ch: Character) -> Bool {
        ch.isLetter || ch == "_"
    }

    private static func isIdentifierContinue(_ ch: Character) -> Bool {
        ch.isLetter || ch.isNumber || ch == "_" || ch == "-"
    }

    private static func identifier(before index: Int, in chars: [Character]) -> String? {
        var i = index - 1
        while i >= 0, chars[i].isWhitespace { i -= 1 }
        let end = i + 1
        while i >= 0 {
            let ch = chars[i]
            if isIdentifierContinue(ch) || ch == "." {
                i -= 1
            } else {
                break
            }
        }
        guard i + 1 < end else { return nil }
        return String(chars[(i + 1)..<end])
    }

    private static func lastComponent(_ name: String) -> String {
        if let dot = name.lastIndex(of: ".") {
            return String(name[name.index(after: dot)...])
        }
        return name
    }

    /// Matches `rgb("#rrggbb")` / `rgb("#rgb")` (with optional whitespace).
    private static func rgbLiteral(in chars: [Character], at start: Int) -> RGBLiteral? {
        let count = chars.count
        var i = start
        guard i + 3 <= count,
              chars[i] == "r", chars[i + 1] == "g", chars[i + 2] == "b" else { return nil }
        i += 3
        if i < count, isIdentifierContinue(chars[i]) { return nil }
        while i < count, chars[i].isWhitespace { i += 1 }
        guard i < count, chars[i] == "(" else { return nil }
        i += 1
        while i < count, chars[i].isWhitespace { i += 1 }
        guard i < count, chars[i] == "\"" else { return nil }
        i += 1
        var hex = ""
        while i < count, chars[i] != "\"" {
            hex.append(chars[i])
            i += 1
        }
        guard i < count, chars[i] == "\"" else { return nil }
        i += 1
        while i < count, chars[i].isWhitespace { i += 1 }
        guard i < count, chars[i] == ")" else { return nil }
        i += 1

        if hex.hasPrefix("#") { hex.removeFirst() }
        guard hex.count == 3 || hex.count == 6,
              hex.allSatisfy({ $0.isHexDigit }) else { return nil }

        let expanded: String
        if hex.count == 3 {
            expanded = hex.map { "\($0)\($0)" }.joined()
        } else {
            expanded = hex
        }
        guard let value = UInt32(expanded, radix: 16) else { return nil }
        let r = Double((value >> 16) & 0xFF) / 255.0
        let g = Double((value >> 8) & 0xFF) / 255.0
        let b = Double(value & 0xFF) / 255.0
        return RGBLiteral(r: r, g: g, b: b, end: i)
    }

    // MARK: - Colour adaptation

    private static func linear(_ c: Double) -> Double {
        c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
    }

    private static func relativeLuminance(r: Double, g: Double, b: Double) -> Double {
        0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b)
    }

    /// Returns a lighter hex RGB (without `#`) for a dark colour, or nil when
    /// the colour is already light enough for the dark page.
    private static func adaptedHex(r: Double, g: Double, b: Double) -> String? {
        let lum = relativeLuminance(r: r, g: g, b: b)
        guard lum < darkLuminanceThreshold else { return nil }

        // Increase HSL lightness while keeping hue and saturation, stopping once
        // the target luminance is reached.
        let maxC = max(r, g, b)
        let minC = min(r, g, b)
        let delta = maxC - minC
        let lightness = (maxC + minC) / 2
        var hue = 0.0
        var saturation = 0.0
        if delta > 0 {
            saturation = lightness > 0.5
                ? delta / (2 - maxC - minC)
                : delta / (maxC + minC)
            if maxC == r {
                hue = ((g - b) / delta).truncatingRemainder(dividingBy: 6)
            } else if maxC == g {
                hue = (b - r) / delta + 2
            } else {
                hue = (r - g) / delta + 4
            }
            hue /= 6
            if hue < 0 { hue += 1 }
        }

        func rgb(atLightness l: Double) -> (Double, Double, Double) {
            if saturation == 0 { return (l, l, l) }
            let q = l < 0.5 ? l * (1 + saturation) : l + saturation - l * saturation
            let p = 2 * l - q
            func channel(_ t: Double) -> Double {
                var x = t
                if x < 0 { x += 1 }
                if x > 1 { x -= 1 }
                if x < 1 / 6 { return p + (q - p) * 6 * x }
                if x < 1 / 2 { return q }
                if x < 2 / 3 { return p + (q - p) * (2 / 3 - x) * 6 }
                return p
            }
            return (channel(hue + 1 / 3), channel(hue), channel(hue - 1 / 3))
        }

        var lo = lightness
        var hi = 1.0
        for _ in 0..<24 {
            let mid = (lo + hi) / 2
            let c = rgb(atLightness: mid)
            if relativeLuminance(r: c.0, g: c.1, b: c.2) >= targetLuminance {
                hi = mid
            } else {
                lo = mid
            }
        }
        let result = rgb(atLightness: hi)
        func hexByte(_ value: Double) -> String {
            let byte = max(0, min(255, Int((value * 255).rounded())))
            let hex = String(byte, radix: 16, uppercase: false)
            return byte < 16 ? "0" + hex : hex
        }
        return hexByte(result.0) + hexByte(result.1) + hexByte(result.2)
    }
}
