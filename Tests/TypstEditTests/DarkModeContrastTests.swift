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
        // dark ink in the SVG is the recoloured text itself. The fixture body
        // goes through the same dark-mode rewrites as a live preview.
        let adaptedBody = TypstCompiler.applyDarkModeRewrites(body)
        var source = TypstCompiler.darkModePreamble
        if includesNotePreamble {
            source += TypstCompiler.notePreamble
        }
        source += "#set page(fill: none)\n" + adaptedBody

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
        XCTAssertFalse(svg.contains(lightInk), "Note box body text must stay light gray")
    }

    func testExplicitDarkTextColoursAreLightened() {
        let source = """
        #set text(font: ("Graphik", "Arial"), size: 10.5pt, fill: rgb("#1f2937"))
        #set text(size: 8.5pt, fill: rgb("#6b7280"))
        #show heading.where(level: 1): it => {
          set text(size: 15pt, weight: "bold", fill: rgb("#0f4c81"))
          it
        }
        #text(size: 15pt, fill: rgb("#374151"))[Subtitle]
        """
        let rewritten = TypstCompiler.applyDarkModeRewrites(source)
        XCTAssertTrue(rewritten.contains("fill: rgb(\"#8fa3c0\")"), rewritten)
        XCTAssertTrue(rewritten.contains("fill: rgb(\"#9da2ad\")"), rewritten)
        XCTAssertTrue(rewritten.contains("fill: rgb(\"#59a8ec\")"), rewritten)
        XCTAssertTrue(rewritten.contains("fill: rgb(\"#96a3b8\")"), rewritten)
        XCTAssertFalse(rewritten.contains("#1f2937"), rewritten)
        XCTAssertFalse(rewritten.contains("#0f4c81"), rewritten)
    }

    func testLightSurfaceColoursAreNotLightened() {
        let source = """
        #block(fill: rgb("#eef4ee"), inset: 10pt)[
          #text(weight: "bold", fill: rgb("#1c6b32"))[The short version]
          Body
        ]
        #box(fill: rgb("#f8fafc"))[
          #text(fill: rgb("#8a2f2f"))[STOP]
        ]
        """
        XCTAssertEqual(
            TypstCompiler.applyDarkModeRewrites(source), source,
            "Colours inside light-filled surfaces must stay dark for their light background")
    }

    func testPartialStrokeEdgesGetDarkStrokeColour() {
        let source = """
        #rect(stroke: (top: 1pt, bottom: 1pt, left: 2pt + rgb("#ff0000")))
        #table(stroke: (left: 0.5pt, right: 0.5pt), columns: 1)[Cell]
        """
        let rewritten = TypstCompiler.applyDarkModeRewrites(source)
        XCTAssertTrue(rewritten.contains("top: 1pt + rgb(\"#d1d1d1\")"), rewritten)
        XCTAssertTrue(rewritten.contains("bottom: 1pt + rgb(\"#d1d1d1\")"), rewritten)
        XCTAssertTrue(rewritten.contains("left: 2pt + rgb(\"#ff0000\")"), rewritten)
        XCTAssertTrue(rewritten.contains("right: 0.5pt + rgb(\"#d1d1d1\")"), rewritten)
    }

    func testPageMarginsAreNotRewrittenAsStrokes() {
        let source = """
        #set page(paper: "us-letter", footer: context align(center)[*COMPANY CONFIDENTIAL* \\ Page #counter(page).display() of #counter(page).final().first()], margin: (top: 62pt, bottom: 96.5pt, left: 51pt, right: 50pt))
        """
        let rewritten = TypstCompiler.applyDarkModeRewrites(source)
        XCTAssertEqual(rewritten, source, "Page margins are lengths, not stroke edges")
        XCTAssertFalse(rewritten.contains("62pt + rgb"), rewritten)
    }

    func testDocumentWithExplicitDarkTextIsReadableInDarkPreview() throws {
        let svg = try compileDarkPreviewSVG("""
        #set text(fill: rgb("#1f2937"))
        Body text on the dark page.
        #block(fill: rgb("#eef4ee"), inset: 8pt)[Light callout text.]
        #table(
          columns: 1,
          fill: (_, row) => if row == 0 { rgb("#e0f2fe") } else { white },
          table.header([Header]),
          [Cell body],
        )
        """)
        XCTAssertTrue(svg.contains("fill=\"#8fa3c0\""), "Dark page body text must be lightened")
        XCTAssertFalse(svg.contains("fill=\"#1f2937\""), "Original dark text must not remain on the dark page")
        XCTAssertTrue(svg.contains(darkInk), "Text on light callout and table surfaces must be dark")
    }
}
