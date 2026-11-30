import XCTest
import PDFKit
import CoreText
import ObjCExceptionCatcher
@testable import TypstEdit

/// PDF import: layout rules on synthetic runs, ruled tables from synthetic
/// rules, the outline, the emitters, AI reply parsing, and one end-to-end
/// import of a PDF drawn by the test.
final class PDFImportTests: XCTestCase {

    private func run(_ text: String, x: CGFloat, y: CGFloat, width: CGFloat? = nil, size: CGFloat = 10, bold: Bool = false) -> PDFTextRun {
        PDFTextRun(text: text, rect: CGRect(x: x, y: y, width: width ?? CGFloat(text.count) * size * 0.5, height: size * 1.2),
                   fontSize: size, isBold: bold)
    }

    /// A run set in a typewriter font, one character per 0.6 em like real
    /// monospace, so code tests can compute the indentation.
    private func mono(_ text: String, x: CGFloat, y: CGFloat, size: CGFloat = 9) -> PDFTextRun {
        var run = run(text, x: x, y: y, width: CGFloat(text.count) * size * 0.6, size: size)
        run.isMonospace = true
        return run
    }

    // MARK: - Line joining

    func testSoftHyphenJoinsWithoutSpace() {
        XCTAssertEqual(PDFLayoutAnalyzer.joinLines(["requires atten\u{00AD}", "tion to order"]), "requires attention to order")
    }

    func testVisibleHyphenJoinsOnlyBeforeLowercase() {
        XCTAssertEqual(PDFLayoutAnalyzer.joinLines(["incomprehen-", "sibilities"]), "incomprehensibilities")
        XCTAssertEqual(PDFLayoutAnalyzer.joinLines(["well-", "Known"]), "well- Known")
    }

    func testRangeBrokenAfterDashKeepsDash() {
        XCTAssertEqual(PDFLayoutAnalyzer.joinLines(["Prophet (1:1-", "4:1a)."]), "Prophet (1:1-4:1a).")
    }

    // MARK: - Markers and headings

    func testListMarkers() {
        XCTAssertEqual(PDFLayoutAnalyzer.listMarker(in: "• Item")?.ordered, false)
        XCTAssertEqual(PDFLayoutAnalyzer.listMarker(in: "3. Item")?.number, 3)
        XCTAssertEqual(PDFLayoutAnalyzer.listMarker(in: "(IV) Outline")?.ordered, true)
        XCTAssertNil(PDFLayoutAnalyzer.listMarker(in: "Plain text"))
        XCTAssertTrue(PDFLayoutAnalyzer.isBareMarker("(ii)"))
        XCTAssertTrue(PDFLayoutAnalyzer.isBareMarker("•"))
        XCTAssertFalse(PDFLayoutAnalyzer.isBareMarker("Total"))
    }

    func testCapitalsHeadingRejectsKeyValuePairs() {
        XCTAssertTrue(PDFLayoutAnalyzer.isCapitalsHeading("BIBLIOGRAPHY"))
        XCTAssertFalse(PDFLayoutAnalyzer.isCapitalsHeading("HOST: 10.10.10.10:1010"))
        XCTAssertFalse(PDFLayoutAnalyzer.isCapitalsHeading("Introduction"))
    }

    // MARK: - Reading order

    func testTwoColumnsReadLeftColumnFirst() {
        let rects = [
            CGRect(x: 100, y: 760, width: 400, height: 20),   // full-width title
            CGRect(x: 50, y: 700, width: 240, height: 12),    // left 1
            CGRect(x: 320, y: 700, width: 240, height: 12),   // right 1
            CGRect(x: 50, y: 685, width: 240, height: 12),    // left 2
            CGRect(x: 320, y: 685, width: 240, height: 12),   // right 2
        ]
        XCTAssertEqual(PDFLayoutAnalyzer.readingOrder(rects, minGutter: 6), [0, 1, 3, 2, 4])
    }

    func testCentredAuthorLineIsNotSplitBetweenColumns() {
        let rects = [
            CGRect(x: 250, y: 740, width: 45, height: 11),    // "Jane Doe"  (left of gutter)
            CGRect(x: 318, y: 740, width: 50, height: 11),    // "John Smith" (right of gutter)
            CGRect(x: 50, y: 700, width: 250, height: 12),
            CGRect(x: 316, y: 700, width: 250, height: 12),
            CGRect(x: 50, y: 685, width: 250, height: 12),
            CGRect(x: 316, y: 685, width: 250, height: 12),
        ]
        let order = PDFLayoutAnalyzer.readingOrder(rects, minGutter: 6)
        XCTAssertEqual(Array(order.prefix(2)), [0, 1])
    }

    // MARK: - Tables from text alignment

    func testAlignedShortCellsFormATable() {
        var runs: [PDFTextRun] = []
        for (r, row) in [["Method", "Precision", "Recall"], ["Baseline", "0.71", "0.64"],
                         ["Ours", "0.93", "0.91"], ["Oracle", "0.99", "0.98"]].enumerated() {
            for (c, text) in row.enumerated() {
                runs.append(run(text, x: 100 + CGFloat(c) * 80, y: 500 - CGFloat(r) * 16, width: 40))
            }
        }
        let detection = PDFLayoutAnalyzer.detectTables(in: runs, pageSize: CGSize(width: 612, height: 792))
        guard case .table(let table)? = detection.regions.first?.kind else { return XCTFail("no table") }
        XCTAssertEqual(table.rows.count, 4)
        XCTAssertEqual(table.rows[2], ["Ours", "0.93", "0.91"])
        XCTAssertFalse(table.isComplex)
    }

    func testTwoColumnProseIsNotATable() {
        let line = "Portable documents are designed for printing rather than for reuse"
        let runs = (0..<8).flatMap { i in
            [run(line, x: 50, y: 700 - CGFloat(i) * 14, width: 240), run(line, x: 320, y: 700 - CGFloat(i) * 14, width: 240)]
        }
        XCTAssertTrue(PDFLayoutAnalyzer.detectTables(in: runs, pageSize: CGSize(width: 612, height: 792)).regions.isEmpty)
    }

    func testTermDescriptionTable() {
        var runs = [run("Site", x: 60, y: 600, width: 25), run("Importance", x: 160, y: 600, width: 60)]
        for (i, site) in ["Acco", "Arad", "Ashdod"].enumerated() {
            let y = 580 - CGFloat(i) * 30
            runs.append(run(site, x: 60, y: y, width: 30))
            runs.append(run("Important commercial centre and port city", x: 160, y: y, width: 220))
            runs.append(run("occupied from the Bronze Age onwards.", x: 160, y: y - 13, width: 200))
        }
        let detection = PDFLayoutAnalyzer.detectTables(in: runs, pageSize: CGSize(width: 612, height: 792))
        guard case .table(let table)? = detection.regions.first?.kind else { return XCTFail("no table") }
        XCTAssertEqual(table.rows.first, ["Site", "Importance"])
        XCTAssertEqual(table.rows[1], ["Acco", "Important commercial centre and port city occupied from the Bronze Age onwards."])
    }

    // MARK: - Running heads

    func testRepeatedRunningHeadIsRemoved() {
        let size = CGSize(width: 600, height: 800)
        let pages = (1...4).map { n in
            [run("Journal of Testing · Vol. \(n)", x: 50, y: 780), run("Body text on page \(n) that stays.", x: 50, y: 400),
             run("\(n)", x: 300, y: 20)]
        }
        let cleaned = PDFLayoutAnalyzer.removeRunningHeaders(pages: pages, pageSizes: Array(repeating: size, count: 4))
        XCTAssertTrue(cleaned.allSatisfy { $0.count == 1 && $0[0].text.hasPrefix("Body text") })
    }

    // MARK: - Ruled tables

    func testLatticeBuildsMergedCells() {
        typealias Line = PDFLatticeTables.Line
        // Two rows; the top row is one cell spanning both columns.
        let rulings = PDFLatticeTables.Rulings(
            horizontal: [Line(position: 700, start: 100, end: 300), Line(position: 680, start: 100, end: 300),
                         Line(position: 660, start: 100, end: 300)],
            vertical: [Line(position: 100, start: 660, end: 700), Line(position: 300, start: 660, end: 700),
                       Line(position: 200, start: 660, end: 680)])
        let runs = [run("Request", x: 180, y: 685, width: 40), run("Path", x: 110, y: 665, width: 25),
                    run("/api/task", x: 210, y: 665, width: 50)]
        let detection = PDFLatticeTables.tables(from: rulings, runs: runs)
        guard case .table(let table)? = detection.regions.first?.kind else { return XCTFail("no table") }
        XCTAssertEqual(table.rows, [["Request", ""], ["Path", "/api/task"]])
        XCTAssertEqual(table.spans, [PDFCellSpan(row: 0, column: 0, rowSpan: 1, columnSpan: 2)])
        let typst = PDFImportEmitter.typstTable(table, rect: .zero, contentWidth: 400)
        // Cells carry explicit x/y so Typst never auto-places them (the
        // auto-placement shift that broke SOP-DPK-AMR-002's alarm table).
        XCTAssertTrue(typst.contains("table.cell(x: 0, y: 0, colspan: 2)[Request]"))
        XCTAssertTrue(typst.contains("table.cell(x: 0, y: 1)[Path]"))
    }

    func testFramedCodeKeepsIndentation() {
        typealias Line = PDFLatticeTables.Line
        let rulings = PDFLatticeTables.Rulings(
            horizontal: [Line(position: 700, start: 50, end: 400), Line(position: 600, start: 50, end: 400)],
            vertical: [Line(position: 50, start: 600, end: 700), Line(position: 400, start: 600, end: 700)])
        let runs = [run("{", x: 60, y: 680), run("\"code\": \"A2\",", x: 80, y: 666), run("}", x: 60, y: 652)]
        let detection = PDFLatticeTables.tables(from: rulings, runs: runs)
        guard case .block(let block)? = detection.regions.first?.kind, case .text(let text) = block.content else {
            return XCTFail("no code block")
        }
        XCTAssertEqual(block.kind, .code(language: "json"))
        XCTAssertEqual(text, "{\n    \"code\": \"A2\",\n}")
    }

    // MARK: - Code from the monospace font

    /// Consecutive lines in a typewriter font become one fenced code block,
    /// with the indentation rebuilt from where each line starts.
    func testMonospaceLinesBecomeACodeBlock() {
        let lines = [
            PDFLayoutAnalyzer.Line(text: "func greet(name string) {", rect: CGRect(x: 100, y: 700, width: 140, height: 11),
                                   fontSize: 9, isBold: false, mathScore: 0, isTitle: false,
                                   runs: [mono("func greet(name string) {", x: 100, y: 700)]),
            PDFLayoutAnalyzer.Line(text: "return \"hello \" + name", rect: CGRect(x: 110, y: 686, width: 120, height: 11),
                                   fontSize: 9, isBold: false, mathScore: 0, isTitle: false,
                                   runs: [mono("return \"hello \" + name", x: 110, y: 686)]),
            PDFLayoutAnalyzer.Line(text: "}", rect: CGRect(x: 100, y: 672, width: 6, height: 11),
                                   fontSize: 9, isBold: false, mathScore: 0, isTitle: false,
                                   runs: [mono("}", x: 100, y: 672)]),
            // Prose after the sample: set apart by a paragraph gap.
            PDFLayoutAnalyzer.Line(text: "The function above returns a greeting.", rect: CGRect(x: 100, y: 640, width: 180, height: 11),
                                   fontSize: 10, isBold: false, mathScore: 0, isTitle: false,
                                   runs: [run("The function above returns a greeting.", x: 100, y: 640)]),
        ]
        let blocks = PDFLayoutAnalyzer.textBlocks(from: lines, bodyFontSize: 10)
        guard let code = blocks.first, case .code(let language) = code.kind, case .text(let text) = code.content else {
            return XCTFail("expected a code block: \(blocks)")
        }
        XCTAssertNil(language)
        XCTAssertEqual(text, "func greet(name string) {\n  return \"hello \" + name\n}")
        XCTAssertEqual(blocks.count, 2, "\(blocks)")
        XCTAssertEqual(blocks.last?.kind, .paragraph)
    }

    /// An ALL-CAPS code line ("GET /orders") is code, not a capitals heading,
    /// because the font is the stronger signal.
    func testMonospaceCapsLineIsCodeNotHeading() {
        let lines = [
            PDFLayoutAnalyzer.Line(text: "GET /orders HTTP/1.1", rect: CGRect(x: 100, y: 700, width: 110, height: 10),
                                   fontSize: 9, isBold: false, mathScore: 0, isTitle: false,
                                   runs: [mono("GET /orders HTTP/1.1", x: 100, y: 700)]),
            PDFLayoutAnalyzer.Line(text: "Host: example.com", rect: CGRect(x: 100, y: 686, width: 90, height: 10),
                                   fontSize: 9, isBold: false, mathScore: 0, isTitle: false,
                                   runs: [mono("Host: example.com", x: 100, y: 686)]),
        ]
        let blocks = PDFLayoutAnalyzer.textBlocks(from: lines, bodyFontSize: 10)
        XCTAssertEqual(blocks.count, 1, "\(blocks)")
        XCTAssertEqual(blocks.first?.kind, .code(language: nil))
    }

    /// Prose with one inline monospace word stays prose: the mono fraction
    /// is far below the line's threshold.
    func testInlineMonospaceWordDoesNotMakeCode() {
        let lines = [
            PDFLayoutAnalyzer.Line(text: "Edit the config.yml file to change the settings.",
                                   rect: CGRect(x: 100, y: 700, width: 220, height: 11),
                                   fontSize: 10, isBold: false, mathScore: 0, isTitle: false,
                                   runs: [run("Edit the ", x: 100, y: 700, size: 10),
                                          mono("config.yml", x: 152, y: 700),
                                          run(" file to change the settings.", x: 212, y: 700, size: 10)]),
        ]
        let blocks = PDFLayoutAnalyzer.textBlocks(from: lines, bodyFontSize: 10)
        XCTAssertEqual(blocks.count, 1, "\(blocks)")
        XCTAssertEqual(blocks.first?.kind, .paragraph)
    }

    /// A listing's blank line survives as an empty line in the block.
    func testMonospaceBlankLineSeparatingSamples() {
        let lines = [
            PDFLayoutAnalyzer.Line(text: "a = 1", rect: CGRect(x: 100, y: 700, width: 28, height: 11),
                                   fontSize: 9, isBold: false, mathScore: 0, isTitle: false,
                                   runs: [mono("a = 1", x: 100, y: 700)]),
            PDFLayoutAnalyzer.Line(text: "b = 2", rect: CGRect(x: 100, y: 660, width: 28, height: 11),
                                   fontSize: 9, isBold: false, mathScore: 0, isTitle: false,
                                   runs: [mono("b = 2", x: 100, y: 660)]),
        ]
        let blocks = PDFLayoutAnalyzer.textBlocks(from: lines, bodyFontSize: 10)
        guard let code = blocks.first, case .code = code.kind, case .text(let text) = code.content else {
            return XCTFail("expected a code block: \(blocks)")
        }
        XCTAssertEqual(text, "a = 1\n\nb = 2")
    }

    func testTableContinuedOnNextPageWithoutLeadingColumn() {
        var first = PDFTableData(rows: [["Body", "groupCode", "String"]], headerRows: 0)
        first.columnEdges = [50, 150, 250, 350]
        var second = PDFTableData(rows: [["strategy", "String"]], headerRows: 0)
        second.columnEdges = [150, 250, 350]
        var document = PDFImportedDocument(pages: [
            PDFImportedPage(index: 0, size: .zero, blocks: [PDFImportedBlock(kind: .table, rect: .zero, content: .table(first))]),
            PDFImportedPage(index: 1, size: .zero, blocks: [PDFImportedBlock(kind: .table, rect: .zero, content: .table(second))]),
        ])
        PDFLayoutAnalyzer.mergeContinuedTables(&document)
        guard case .table(let merged) = document.pages[0].blocks[0].content else { return XCTFail() }
        XCTAssertEqual(merged.rows, [["Body", "groupCode", "String"], ["", "strategy", "String"]])
        XCTAssertEqual(merged.spans, [PDFCellSpan(row: 0, column: 0, rowSpan: 2, columnSpan: 1)])
        XCTAssertTrue(document.pages[1].blocks.isEmpty)
    }

    // MARK: - Outline

    func testOutlineMakesHeadingsAndSplitsMergedText() {
        var document = PDFImportedDocument(pages: [PDFImportedPage(index: 0, size: CGSize(width: 600, height: 800), blocks: [
            PDFImportedBlock(kind: .paragraph, rect: CGRect(x: 50, y: 700, width: 300, height: 12),
                             content: .text("CTU Task – Buffer Rack Inbound The rack is filled first.")),
        ])])
        PDFOutlineHeadings.apply([.init(title: "3.7  CTU Task – Buffer Rack Inbound", level: 2, pageIndex: 0, point: CGPoint(x: 50, y: 712))],
                                 to: &document)
        let blocks = document.pages[0].blocks
        XCTAssertEqual(blocks[0].kind, .heading(level: 2))
        XCTAssertEqual(blocks[0].content, .text("3.7 CTU Task – Buffer Rack Inbound"))
        XCTAssertEqual(blocks[1].content, .text("The rack is filled first."))
    }

    // MARK: - Emitters

    func testMarkupEscaping() {
        XCTAssertEqual(PDFImportEmitter.escapeMarkup("- 5 *bold* #x $y @ref"), "\\- 5 \\*bold\\* \\#x \\$y \\@ref")
        XCTAssertEqual(PDFImportEmitter.escapeMarkup("1. not a list"), "1\\. not a list")
        XCTAssertEqual(PDFImportEmitter.escapeMarkup("see https://a.b/c_d"), "see https://a.b/c_d")
    }

    func testListLabelsAreKept() {
        let items = [
            PDFImportedBlock(kind: .listItem(depth: 0, ordered: true), rect: .zero, content: .text("(IV) Outline")),
            PDFImportedBlock(kind: .listItem(depth: 1, ordered: true), rect: .zero, content: .text("(a) Birth of Samuel")),
        ]
        let typst = PDFImportEmitter.typstList(items[...])
        XCTAssertTrue(typst.contains("#set list(marker: [])"))
        XCTAssertTrue(typst.contains("- (IV) Outline"))
        XCTAssertTrue(typst.contains("  - (a) Birth of Samuel"))
        let numbered = PDFImportEmitter.typstList([PDFImportedBlock(kind: .listItem(depth: 0, ordered: true), rect: .zero, content: .text("3. Third"))][...])
        XCTAssertEqual(numbered, "3. Third")
    }

    func testFenceOutgrowsBackticksInside() {
        XCTAssertEqual(PDFImportEmitter.fenced("a ```b```", language: nil), "````\na ```b```\n````")
    }

    // MARK: - AI replies

    func testAITableRepliesInTSVOrMarkdown() {
        XCTAssertEqual(PDFImportAI.parseTable("A\tB\n1\t2"), [["A", "B"], ["1", "2"]])
        XCTAssertEqual(PDFImportAI.parseTable("```\n| A | B |\n|---|---|\n| 1 | 2 |\n```"), [["A", "B"], ["1", "2"]])
        XCTAssertNil(PDFImportAI.parseTable("I cannot read this image."))
    }

    func testAIFormulaReplyIsUnwrapped() {
        XCTAssertEqual(PDFImportAI.cleanLatex("$$E = mc^2$$"), "E = mc^2")
        XCTAssertEqual(PDFImportAI.cleanLatex("\\begin{equation}a+b\\label{x}\\end{equation}"), "a+b")
        XCTAssertNil(PDFImportAI.cleanLatex("\\frac{a}{b"))
    }

    // MARK: - Scripts

    func testRightToLeftLinesAreDetected() {
        XCTAssertTrue(TextScript.isRightToLeftLine("هذا نص عربي للاختبار"))
        XCTAssertTrue(TextScript.isRightToLeftLine("זהו טקסט בעברית"))
        XCTAssertFalse(TextScript.isRightToLeftLine("This is English text"))
        XCTAssertFalse(TextScript.isRightToLeftLine("Αυτό είναι ελληνικά"))
        // Mixed text is judged by its majority.
        XCTAssertTrue(TextScript.isRightToLeftLine("كتاب book"))
        XCTAssertFalse(TextScript.isRightToLeftLine("The word for book is كتاب كتاب x"))
    }

    func testRightToLeftWordsAreReadInLogicalOrder() {
        // A PDF draws an Arabic line from its right edge, so extraction
        // delivers the words reversed.
        let drawn = ["اليسار.", "إلى", "اليمين", "من", "صحيح", "بترتيب"]
        XCTAssertEqual(PDFPageExtractor.readingOrderedWords(drawn).joined(separator: " "),
                       "بترتيب صحيح من اليمين إلى اليسار.")
        XCTAssertEqual(PDFPageExtractor.readingOrderedWords(["Hello", "world"]), ["Hello", "world"])
    }

    func testCJKLineBreakAddsNoSpace() {
        // The sentence is one run of characters; the printed line break in
        // the middle of it must not become a space.
        XCTAssertEqual(PDFLayoutAnalyzer.joinLines(["这是一段用于测试的中文文本，用来检查提取", "出来。"]),
                       "这是一段用于测试的中文文本，用来检查提取出来。")
        XCTAssertEqual(PDFLayoutAnalyzer.joinLines(["日本語の文章を", "確認します。"]),
                       "日本語の文章を確認します。")
        // A Latin word next to CJK keeps its space.
        XCTAssertEqual(PDFLayoutAnalyzer.joinLines(["The book is 书", "and it is good"]),
                       "The book is 书 and it is good")
    }

    func testGreekIsNotMathematics() {
        // Greek prose was read as display math (Greek letters counted as math
        // symbols) and turned into an image.
        XCTAssertLessThan(PDFLayoutAnalyzer.mathSymbolFraction("Αυτό είναι ένα κείμενο στα ελληνικά"), 0.2)
        XCTAssertLessThan(PDFLayoutAnalyzer.mathSymbolFraction("Это текст на русском"), 0.2)
        // Real math is still recognised (4 of the 7 visible characters here).
        XCTAssertGreaterThan(PDFLayoutAnalyzer.mathSymbolFraction("E = m c ∑ ∫ ∞"), 0.5)
    }

    func testRightToLeftParagraphKeepsRightAlignedWrap() {
        // A Hebrew paragraph: the first line is full, the second is short and
        // ends at the right edge (RTL alignment), which must not be read as a
        // new, indented paragraph.
        var lines: [PDFLayoutAnalyzer.Line] = []
        for (index, text) in ["זהו טקסט בעברית לבדיקה. הוא כולל מספר מילים", "לשמאל."].enumerated() {
            let width: CGFloat = index == 0 ? 400 : 60
            lines.append(.init(text: text,
                               rect: CGRect(x: 500 - width, y: 600 - CGFloat(index) * 15,
                                            width: width, height: 11),
                               fontSize: 11, isBold: false, mathScore: 0, isTitle: false))
        }
        let blocks = PDFLayoutAnalyzer.textBlocks(from: lines, bodyFontSize: 11)
        XCTAssertEqual(blocks.count, 1, "\(blocks)")
        XCTAssertEqual(blocks.first?.content, .text("זהו טקסט בעברית לבדיקה. הוא כולל מספר מילים לשמאל."))
    }

    // MARK: - End to end

    /// Draws a small PDF (title, two paragraphs, a ruled table with a merged
    /// header) and imports it.
    func testImportOfDrawnPDF() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("PDFImportTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("drawn.pdf")
        try PDFTestFixtures.draw(to: url)

        let result = try await PDFImporter(sourceURL: url, outputDirectory: folder, baseName: "drawn").run()
        let blocks = result.document.blocks
        XCTAssertEqual(blocks.first?.kind.isHeading, true, result.typst)
        XCTAssertEqual(blocks.first?.content, .text("Quarterly Report"))
        XCTAssertTrue(blocks.contains { $0.content == .text("Revenue grew in every region this quarter.") }, result.typst)
        guard let table = blocks.compactMap({ block -> PDFTableData? in
            if case .table(let t) = block.content { return t } else { return nil }
        }).first else { return XCTFail("no table: \(result.typst)") }
        XCTAssertEqual(table.rows.count, 3, result.typst)
        XCTAssertEqual(table.rows[1], ["North", "120"], result.typst)
        XCTAssertEqual(table.spans.first?.columnSpan, 2, result.typst)
    }

    /// A solid-colour raster image, for drawing a picture into a test PDF
    /// with `CGContext.draw(_:in:)` (which embeds it as an Image XObject).
    private func solidImage(width: Int, height: Int, red: UInt8, green: UInt8, blue: UInt8) -> CGImage {
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        for i in 0..<(width * height) {
            pixels[i * 4] = red; pixels[i * 4 + 1] = green; pixels[i * 4 + 2] = blue; pixels[i * 4 + 3] = 255
        }
        let context = CGContext(data: &pixels, width: width, height: height, bitsPerComponent: 8,
                                bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        return context.makeImage()!
    }

    /// The colour of one pixel of a decoded image, as 8-bit RGB components.
    private func pixel(_ image: CGImage, x: Int, y: Int) -> (UInt8, UInt8, UInt8) {
        let width = image.width, height = image.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let context = CGContext(data: &pixels, width: width, height: height, bitsPerComponent: 8,
                                bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let offset = (y * width + x) * 4
        return (pixels[offset], pixels[offset + 1], pixels[offset + 2])
    }

    /// A figure that is one embedded picture keeps its own bytes: the saved
    /// file decodes back to the exact pixels drawn, with none of the
    /// softening a render of the page region would add.
    func testEmbeddedFigureSavesOriginalImageBytes() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("PDFImportTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("photo.pdf")

        var box = CGRect(x: 0, y: 0, width: 612, height: 792)
        guard let pdf = CGContext(url as CFURL, mediaBox: &box, nil) else { return XCTFail("no PDF context") }
        pdf.beginPDFPage(nil)
        func draw(_ string: String, x: CGFloat, y: CGFloat, size: CGFloat = 11, bold: Bool = false) {
            let font = CTFontCreateWithName((bold ? "Helvetica-Bold" : "Helvetica") as CFString, size, nil)
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: string, attributes: [.font: font]))
            pdf.textPosition = CGPoint(x: x, y: y)
            CTLineDraw(line, pdf)
        }
        draw("Site Survey", x: 72, y: 740, size: 16, bold: true)
        draw("The team inspected the site and photographed the equipment below.", x: 72, y: 700)
        let image = solidImage(width: 40, height: 30, red: 200, green: 30, blue: 30)
        pdf.draw(image, in: CGRect(x: 200, y: 500, width: 120, height: 90))
        pdf.endPDFPage()
        pdf.closePDF()

        let result = try await PDFImporter(sourceURL: url, outputDirectory: folder, baseName: "photo").run()
        guard let figureBlock = result.document.blocks.first(where: { $0.kind == .figure }) else {
            return XCTFail("no figure block: \(result.typst)")
        }
        guard case .figure(let figure) = figureBlock.content, let relativePath = figure.relativePath else {
            return XCTFail("figure has no saved image: \(result.typst)")
        }
        let data = try Data(contentsOf: folder.appendingPathComponent(relativePath))
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let saved = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            return XCTFail("saved figure is not a decodable image")
        }
        // The embedded picture's own pixel grid (40×30), not the crop's
        // render-scaled size.
        XCTAssertEqual(saved.width, 40)
        XCTAssertEqual(saved.height, 30)
        let (r, g, b) = pixel(saved, x: 20, y: 15)
        XCTAssertEqual(r, 200); XCTAssertEqual(g, 30); XCTAssertEqual(b, 30)
    }

    /// Two pictures drawn touching — a photo with its arrow image beside it —
    /// are one figure: both keep their own bytes, and the emitted Typst lays
    /// them side by side.
    func testTouchingPicturesFormOneFigure() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("PDFImportTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("pair.pdf")

        var box = CGRect(x: 0, y: 0, width: 612, height: 792)
        guard let pdf = CGContext(url as CFURL, mediaBox: &box, nil) else { return XCTFail("no PDF context") }
        pdf.beginPDFPage(nil)
        func draw(_ string: String, x: CGFloat, y: CGFloat, size: CGFloat = 11) {
            let font = CTFontCreateWithName("Helvetica" as CFString, size, nil)
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: string, attributes: [.font: font]))
            pdf.textPosition = CGPoint(x: x, y: y)
            CTLineDraw(line, pdf)
        }
        draw("Inspection photos follow, with marker overlays on each.", x: 72, y: 730)
        // A photo and its arrow image, drawn touching at x=320.
        let photo = solidImage(width: 40, height: 30, red: 200, green: 30, blue: 30)
        let arrow = solidImage(width: 20, height: 10, red: 20, green: 60, blue: 220)
        pdf.draw(photo, in: CGRect(x: 200, y: 500, width: 120, height: 90))
        pdf.draw(arrow, in: CGRect(x: 320, y: 530, width: 60, height: 30))
        pdf.endPDFPage()
        pdf.closePDF()

        let result = try await PDFImporter(sourceURL: url, outputDirectory: folder, baseName: "pair").run()
        guard let figureBlock = result.document.blocks.first(where: { $0.kind == .figure }) else {
            return XCTFail("no figure block: \(result.typst)")
        }
        guard case .figure(let figure) = figureBlock.content else {
            return XCTFail("not a figure: \(result.typst)")
        }
        // Both pictures kept their own bytes, chained as one group.
        XCTAssertEqual(figure.embeddedImages.count, 2, result.typst)
        let paths = figure.embeddedImages.compactMap(\.relativePath)
        XCTAssertEqual(paths.count, 2, result.typst)
        for path in paths {
            XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent(path).path),
                          "missing \(path)")
        }
        // The emitted Typst lays the pair side by side in one figure.
        XCTAssertTrue(result.typst.contains("grid(columns: 2"), result.typst)
    }

    /// A picture drawn inside a ruled table's cell is kept with that cell:
    /// the emitted Typst places an `#image(...)` in the cell that held it.
    func testTableCellPictureIsPlacedInItsCell() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("PDFImportTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("catalog.pdf")

        var box = CGRect(x: 0, y: 0, width: 612, height: 792)
        guard let pdf = CGContext(url as CFURL, mediaBox: &box, nil) else { return XCTFail("no PDF context") }
        pdf.beginPDFPage(nil)
        func text(_ string: String, x: CGFloat, y: CGFloat, size: CGFloat = 11) {
            let font = CTFontCreateWithName("Helvetica" as CFString, size, nil)
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: string, attributes: [.font: font]))
            pdf.textPosition = CGPoint(x: x, y: y)
            CTLineDraw(line, pdf)
        }
        // A two-column, two-row ruled table: "Item" / "Picture" header, one
        // data row holding a photo under "Picture".
        let top: CGFloat = 700
        pdf.setStrokeColor(gray: 0, alpha: 1)
        pdf.setLineWidth(0.8)
        for dy in [0.0, 24, 60] as [CGFloat] {
            pdf.move(to: CGPoint(x: 72, y: top - dy)); pdf.addLine(to: CGPoint(x: 372, y: top - dy))
        }
        for x in [72.0, 222, 372] as [CGFloat] {
            pdf.move(to: CGPoint(x: x, y: top - 60)); pdf.addLine(to: CGPoint(x: x, y: top))
        }
        pdf.strokePath()
        text("Item", x: 90, y: top - 16)
        text("Picture", x: 240, y: top - 16)
        text("Widget", x: 90, y: top - 46)
        // Clear of every rule, like a real photo in a cell (one that touched
        // a border would occlude it in the rendered page and break the rule
        // detection that reads the table's lines).
        let image = solidImage(width: 40, height: 20, red: 20, green: 120, blue: 40)
        pdf.draw(image, in: CGRect(x: 250, y: top - 48, width: 40, height: 20))
        pdf.endPDFPage()
        pdf.closePDF()

        let result = try await PDFImporter(sourceURL: url, outputDirectory: folder, baseName: "catalog").run()
        guard let table = result.document.blocks.compactMap({ block -> PDFTableData? in
            if case .table(let t) = block.content { return t } else { return nil }
        }).first else { return XCTFail("no table: \(result.typst)") }
        XCTAssertEqual(table.cellImages.count, 1, result.typst)
        guard let cellImage = table.cellImages.first, let relativePath = cellImage.relativePath else {
            return XCTFail("cell picture was not saved: \(result.typst)")
        }
        // The data row (row 1), under "Picture" (column 1).
        XCTAssertEqual(cellImage.row, 1, result.typst)
        XCTAssertEqual(cellImage.column, 1, result.typst)
        XCTAssertTrue(result.typst.contains("#image(\"\(relativePath)\""), result.typst)
    }

    /// End to end: lines set in Courier between prose paragraphs become one
    /// fenced code block; the prose around them stays paragraphs.
    func testImportOfDrawnPDFKeepsMonospaceSampleAsCode() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("PDFImportTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("sample.pdf")

        var box = CGRect(x: 0, y: 0, width: 612, height: 792)
        guard let pdf = CGContext(url as CFURL, mediaBox: &box, nil) else { return XCTFail("no PDF context") }
        pdf.beginPDFPage(nil)
        func draw(_ string: String, x: CGFloat, y: CGFloat, size: CGFloat = 11,
                  font name: String = "Helvetica") {
            let font = CTFontCreateWithName(name as CFString, size, nil)
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: string, attributes: [.font: font]))
            pdf.textPosition = CGPoint(x: x, y: y)
            CTLineDraw(line, pdf)
        }
        draw("Installation", x: 72, y: 720, size: 16, font: "Helvetica-Bold")
        draw("Run the command below to install the tool.", x: 72, y: 690)
        draw("brew install typstedit", x: 72, y: 650, size: 10, font: "Courier")
        draw("typstedit --version", x: 72, y: 634, size: 10, font: "Courier")
        draw("The command prints the installed version.", x: 72, y: 600)
        pdf.endPDFPage()
        pdf.closePDF()

        let result = try await PDFImporter(sourceURL: url, outputDirectory: folder, baseName: "sample").run()
        let blocks = result.document.blocks
        guard let code = blocks.first(where: { if case .code = $0.kind { return true } else { return false } }),
              case .text(let text) = code.content else {
            return XCTFail("no code block: \(result.typst)")
        }
        XCTAssertEqual(text, "brew install typstedit\ntypstedit --version", result.typst)
        XCTAssertTrue(result.typst.contains("```\nbrew install typstedit\ntypstedit --version\n```"), result.typst)
        XCTAssertEqual(blocks.filter { $0.kind == .paragraph }.count, 2, result.typst)
    }

    // MARK: - Safe PDFKit exception handling

    func testSafeAttributedStringCatchesException() {
        var thrown = false
        do {
            _ = try ObjCExceptionCatcher.tryExecute {
                NSException(name: NSExceptionName("TestException"), reason: "Testing exception catch", userInfo: nil).raise()
                return nil
            }
        } catch {
            thrown = true
        }
        XCTAssertTrue(thrown, "ObjCExceptionCatcher should catch NSException and translate to Swift error")
    }

    func testSafeAttributedStringForPageHandlesNil() {
        let page: PDFPage? = nil
        XCTAssertNil(ObjCExceptionCatcher.safeAttributedString(for: page))
    }

    func testLatticeCoalescesSplitSegmentsAndSeparatesAdjacentTables() {
        typealias Line = PDFLatticeTables.Line
        // Table 1: (100..220, y: 660..700), with left border drawn in two touching segments.
        // Table 2: (220..340, y: 600..660), touching Table 1 only at corner (220, 660).
        let rulings = PDFLatticeTables.Rulings(
            horizontal: [
                Line(position: 700, start: 100, end: 220),
                Line(position: 680, start: 100, end: 220),
                Line(position: 660, start: 100, end: 220),
                Line(position: 660, start: 220, end: 340),
                Line(position: 630, start: 220, end: 340),
                Line(position: 600, start: 220, end: 340),
            ],
            vertical: [
                Line(position: 100, start: 680, end: 700),
                Line(position: 100, start: 660, end: 680),
                Line(position: 160, start: 660, end: 700),
                Line(position: 220, start: 660, end: 700),
                Line(position: 220, start: 600, end: 660),
                Line(position: 280, start: 600, end: 660),
                Line(position: 340, start: 600, end: 660),
            ]
        )
        let runs = [
            run("A1", x: 110, y: 685, width: 20), run("B1", x: 170, y: 685, width: 20),
            run("A2", x: 110, y: 665, width: 20), run("B2", x: 170, y: 665, width: 20),
            run("C1", x: 230, y: 640, width: 20), run("D1", x: 290, y: 640, width: 20),
            run("C2", x: 230, y: 610, width: 20), run("D2", x: 290, y: 610, width: 20),
        ]
        let detection = PDFLatticeTables.tables(from: rulings, runs: runs)
        XCTAssertEqual(detection.regions.count, 2)
        if case .table(let t1) = detection.regions[0].kind,
           case .table(let t2) = detection.regions[1].kind {
            XCTAssertEqual(t1.rows, [["A1", "B1"], ["A2", "B2"]])
            XCTAssertEqual(t2.rows, [["C1", "D1"], ["C2", "D2"]])
        } else {
            XCTFail("Expected two separate tables")
        }
    }

}


