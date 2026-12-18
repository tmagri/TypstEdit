import XCTest
@testable import TypstEdit

/// Dark mode keeps the light page ink (`#d1d1d1`) for normal text on the dark
/// page, but an explicit light surface — a callout block, note box, table cell
/// or highlight — must flip its inherited ink back to dark. Otherwise a note
/// like the Peak Review callout renders gray on pale green.
final class DarkModeContrastTests: XCTestCase {

    private let darkInk = "fill=\"#1a1a1a\""
    private let lightInk = "fill=\"#d1d1d1\""

    private func compileDarkPreviewSVG(_ body: String, includesNotePreamble: Bool = false) throws -> String {
        guard let typstPath = CASMathRenderer.resolveTypstPath() else {
            throw XCTSkip("Typst is not installed")
        }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("DarkModeContrastTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        // Page fill is cleared after the dark preamble so the only source of
        // dark ink in the SVG is the recoloured text itself.
        var source = TypstCompiler.darkModePreamble
        if includesNotePreamble {
            source += TypstCompiler.notePreamble
        }
        source += "#set page(fill: none)\n" + body

        let input = directory.appendingPathComponent("preview.typ")
        let output = directory.appendingPathComponent("preview.svg")
        try source.write(to: input, atomically: true, encoding: .utf8)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: typstPath)
        process.arguments = ["compile", input.path, output.path]
        let errorPipe = Pipe()
        process.standardOutput = FileHandle.nullDevice
        process.standardError = errorPipe
        try process.run()
        process.waitUntilExit()
        let errorOutput = String(
            data: errorPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        XCTAssertEqual(process.terminationStatus, 0, "dark preview compile failed:\n\(errorOutput)")
        guard process.terminationStatus == 0 else { return "" }
        return try String(contentsOf: output, encoding: .utf8)
    }

    func testLightBlockUsesDarkInkInDarkMode() throws {
        let svg = try compileDarkPreviewSVG("""
        #block(fill: rgb("#eef4ee"), inset: 8pt)[
          #text(size: 12pt, weight: "bold", fill: rgb("#1c6b32"))[The short version]
          Body text on a light callout.
        ]
        """)
        XCTAssertTrue(svg.contains("fill=\"#eef4ee\""), "The authored light fill must be kept")
        XCTAssertTrue(svg.contains("fill=\"#1c6b32\""), "Explicit heading colour must be preserved")
        XCTAssertTrue(svg.contains(darkInk), "Inherited body text inside the light block must be dark")
        XCTAssertFalse(svg.contains(lightInk), "No light ink should remain on the light surface")
    }

    func testNestedDarkBlockRestoresLightInk() throws {
        let svg = try compileDarkPreviewSVG("""
        #block(fill: rgb("#eef4ee"), inset: 8pt)[
          #block(fill: rgb("#222222"), inset: 4pt)[Nested dark surface text]
        ]
        """)
        XCTAssertTrue(svg.contains("fill=\"#222222\""), "Nested dark fill must stay dark")
        XCTAssertTrue(svg.contains(lightInk), "Text inside a nested dark surface must be light")
        XCTAssertFalse(svg.contains(darkInk), "Outer light ink must not leak into the nested dark surface")
    }

    func testBoxTableAndHighlightAdaptToLightFills() throws {
        let cases: [(name: String, body: String)] = [
            ("box", "#box(fill: rgb(\"#eef2f7\"), inset: 4pt)[Box text]"),
            ("table cell", "#table(columns: 1, table.cell(fill: rgb(\"#eef4ee\"))[Cell text])"),
            ("highlight", "#highlight[Highlighted text]"),
        ]
        for testCase in cases {
            let svg = try compileDarkPreviewSVG(testCase.body)
            XCTAssertTrue(
                svg.contains(darkInk),
                "\(testCase.name) on a light fill must use dark ink in dark mode"
            )
            XCTAssertFalse(
                svg.contains(lightInk),
                "\(testCase.name) on a light fill must not keep light ink"
            )
        }
    }

    func testNoteBoxUsesDarkInkInDarkMode() throws {
        let svg = try compileDarkPreviewSVG(
            "#note-box[Title][Body text inside a note box]",
            includesNotePreamble: true)
        XCTAssertTrue(svg.contains("fill=\"#eef2f7\""), "The note box keeps its authored light fill")
        XCTAssertTrue(svg.contains(darkInk), "Note box body text must be dark in the dark preview")
        XCTAssertFalse(svg.contains(lightInk), "Note box body text must not stay light gray")
    }
}
