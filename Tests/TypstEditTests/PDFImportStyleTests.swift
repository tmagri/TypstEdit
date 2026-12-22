import XCTest
@testable import TypstEdit

/// Unit tests for the styled-span pipeline (2026-11-27 P0 work):
/// span building from runs, the dash-separator rule, span rendering and
/// margin-furniture capture. Pure functions — no PDFKit, no fixtures.
final class PDFImportStyleTests: XCTestCase {

    // MARK: Helpers

    private func run(_ text: String, x: CGFloat = 0, size: CGFloat = 11,
                     bold: Bool = false, italic: Bool = false,
                     mono: Bool = false, script: PDFSpanScript = .none,
                     color: String? = nil, link: String? = nil) -> PDFTextRun {
        var r = PDFTextRun(text: text, rect: CGRect(x: x, y: 100, width: CGFloat(text.count) * 5, height: size * 1.2), fontSize: size)
        r.isBold = bold
        r.isItalic = italic
        r.isMonospace = mono
        r.script = script
        r.color = color
        r.link = link
        return r
    }

    private func line(_ runs: [PDFTextRun], text: String? = nil) -> PDFLayoutAnalyzer.Line {
        let joined = text ?? runs.map(\.text).joined(separator: " ")
        let rect = runs.reduce(CGRect.null) { $0.union($1.rect) }
        return PDFLayoutAnalyzer.Line(text: joined, rect: rect, fontSize: 11, isBold: false,
                                      mathScore: 0, isTitle: false, runs: runs)
    }

    // MARK: Span building

    func testPlainRunsProduceNilSpans() {
        let lines = [line([run("Plain"), run("text", x: 30)])]
        XCTAssertNil(PDFLayoutAnalyzer.styledSpans(from: lines))
    }

    func testBoldRunProducesSpan() {
        let lines = [line([run("Plain "), run("bold", x: 40, bold: true), run(" rest", x: 70)])]
        let spans = PDFLayoutAnalyzer.styledSpans(from: lines)
        XCTAssertNotNil(spans)
        XCTAssertEqual(spans?.map(\.text).joined(), "Plain bold rest")
        XCTAssertEqual(spans?.filter(\.isBold).map(\.text), [" bold"])
    }

    func testColorAndLinkCarryThrough() {
        let lines = [line([run("red", color: "#AA0000"), run(" link", x: 30, link: "https://example.com")])]
        let spans = PDFLayoutAnalyzer.styledSpans(from: lines)
        XCTAssertEqual(spans?.first?.color, "#AA0000")
        XCTAssertEqual(spans?.last?.link, "https://example.com")
    }

    func testIncompleteSpansDropToNil() {
        // A run whose text is not in the line text: completeness check must fail.
        var bogus = line([run("visible")])
        bogus.text = "different text entirely"
        XCTAssertNil(PDFLayoutAnalyzer.styledSpans(from: [bogus]))
    }

    func testSuperscriptRunSurvivesAsScriptSpan() {
        let small = run("2", x: 20, size: 8, script: .raised)
        let spans = PDFLayoutAnalyzer.styledSpans(from: [line([run("E = mc"), small])])
        // The space before a styled run rides on the new span, mirroring
        // joinLines' word joining.
        XCTAssertEqual(spans?.filter { $0.script == .raised }.map(\.text), [" 2"])
    }

    // MARK: Dash separator (the em-dash bug)

    func testDashSeparatorIsNotABullet() {
        XCTAssertNil(PDFLayoutAnalyzer.listMarker(in: "— End of page one content —"))
        XCTAssertNil(PDFLayoutAnalyzer.listMarker(in: "- section break -"))
    }

    func testRealBulletsStillMatch() {
        XCTAssertNotNil(PDFLayoutAnalyzer.listMarker(in: "- First bullet item"))
        XCTAssertNotNil(PDFLayoutAnalyzer.listMarker(in: "• Second bullet"))
        XCTAssertNotNil(PDFLayoutAnalyzer.listMarker(in: "— A dash bullet that keeps going and eventually ends with a full stop."))
    }

    // MARK: Rendering

    func testRenderSpansFallbackToPlain() {
        let out = PDFImportEmitter.renderSpans(nil, plain: "a *b* c", atLineStart: false)
        XCTAssertEqual(out, "a \\*b\\* c")
    }

    func testRenderBoldItalicMono() {
        let spans = [
            PDFStyledSpan(text: "plain ", isBold: false),
            PDFStyledSpan(text: "bold", isBold: true),
            PDFStyledSpan(text: " it", isItalic: true),
            PDFStyledSpan(text: " raw", isMonospace: true),
        ]
        let out = PDFImportEmitter.renderSpans(spans, plain: "plain bold it raw", atLineStart: false)
        // Whitespace rides outside the markers: Typst reads `* text*` as
        // literal asterisks, and a glued marker would merge with the
        // previous word ("word.* text").
        XCTAssertEqual(out, "plain *bold* _it_ `raw`")
    }

    func testRenderLinkColorScript() {
        let spans = [
            PDFStyledSpan(text: "x", script: .raised),
            PDFStyledSpan(text: " red", color: "#AA0000"),
            PDFStyledSpan(text: " link", link: "https://e.com"),
        ]
        let out = PDFImportEmitter.renderSpans(spans, plain: "x red link", atLineStart: false)
        XCTAssertEqual(out, "#super[x]#text(fill: rgb(\"#AA0000\"))[ red]#link(\"https://e.com\")[ link]")
    }

    func testLineStartEscapeAppliesToStyledOutput() {
        let spans = [PDFStyledSpan(text: "= not a heading", isBold: true)]
        let out = PDFImportEmitter.renderSpans(spans, plain: "= not a heading", atLineStart: true)
        // The escape lands inside the styling, where Typst still reads it.
        XCTAssertTrue(out.contains("\\="), out)
    }

    // MARK: Furniture

    func testFurnitureCapturesRepeatingHeader() {
        func pageRuns(_ header: String, _ page: Int) -> [PDFTextRun] {
            var head = PDFTextRun(text: header, rect: CGRect(x: 60, y: 790, width: 120, height: 12), fontSize: 10)
            head.isBold = true
            let body = PDFTextRun(text: "Body text of page \(page).", rect: CGRect(x: 60, y: 400, width: 300, height: 12), fontSize: 11)
            return [head, body]
        }
        let pages = (0..<4).map { pageRuns("Running Header", $0) }
        let sizes = Array(repeating: CGSize(width: 612, height: 792), count: 4)
        let furniture = PDFLayoutAnalyzer.pageFurniture(pages: pages, pageSizes: sizes)
        XCTAssertEqual(furniture.header?.text, "Running Header")
        XCTAssertEqual(furniture.footer, nil)
        XCTAssertFalse(furniture.pageNumbers)
    }

    func testFurnitureDetectsPageNumbersOnly() {
        func pageRuns(_ n: Int) -> [PDFTextRun] {
            let num = PDFTextRun(text: "\(n)", rect: CGRect(x: 300, y: 20, width: 12, height: 12), fontSize: 10)
            let body = PDFTextRun(text: "Body.", rect: CGRect(x: 60, y: 400, width: 300, height: 12), fontSize: 11)
            return [num, body]
        }
        let pages = (1...4).map(pageRuns)
        let sizes = Array(repeating: CGSize(width: 612, height: 792), count: 4)
        let furniture = PDFLayoutAnalyzer.pageFurniture(pages: pages, pageSizes: sizes)
        XCTAssertNil(furniture.header)
        XCTAssertNil(furniture.footer)
        XCTAssertTrue(furniture.pageNumbers)
    }

    func testFurnitureIgnoresOneOffText() {
        let pages: [[PDFTextRun]] = [
            [PDFTextRun(text: "Chapter 1", rect: CGRect(x: 60, y: 790, width: 90, height: 12), fontSize: 10)],
            [PDFTextRun(text: "Chapter 2", rect: CGRect(x: 60, y: 790, width: 90, height: 12), fontSize: 10)],
            [PDFTextRun(text: "Chapter 3", rect: CGRect(x: 60, y: 790, width: 90, height: 12), fontSize: 10)],
        ]
        let sizes = Array(repeating: CGSize(width: 612, height: 792), count: 3)
        let furniture = PDFLayoutAnalyzer.pageFurniture(pages: pages, pageSizes: sizes)
        XCTAssertNil(furniture.header)
    }

    func testMultiLineHeaderAndLogoRenderInPageSetup() {
        var doc = PDFImportedDocument(sourceName: "test.pdf")
        doc.pages = [PDFImportedPage(index: 0, size: CGSize(width: 595.28, height: 841.89))]
        doc.bodyFontSize = 11
        doc.runningHeader = PDFMarginText(
            text: "Standard Operating Procedure\nDocument ID: SOP-001",
            isBold: true,
            lines: [
                PDFMarginLine(text: "Standard Operating Procedure", isBold: true, fontSize: 16),
                PDFMarginLine(text: "Document ID: SOP-001", isBold: false, fontSize: 11),
            ]
        )
        doc.runningHeaderLogo = "test-assets/header-logo.png"
        let setup = PDFImportEmitter.pageSetup(doc)
        XCTAssertTrue(setup.contains("header-logo.png"), setup)
        XCTAssertTrue(setup.contains("#text(size: 16pt)[*Standard Operating Procedure*]"), setup)
        XCTAssertTrue(setup.contains("Document ID: SOP-001"), setup)
    }

    func testTableCellFillsBordersAndSpansEmit() {
        var table = PDFTableData(
            rows: [["Header", "Value"], ["Row", "42"]],
            headerRows: 1
        )
        table.cellFills = ["0,0": "#2BA8DF", "0,1": "#2BA8DF"]
        table.borderWidth = 1.0
        table.borderColor = "#333333"
        table.cellSpans = [
            "0,0": [PDFStyledSpan(text: "Header", isBold: true, color: "#FFFFFF")],
        ]
        let out = PDFImportEmitter.typstTable(
            table,
            rect: CGRect(x: 50, y: 500, width: 400, height: 60),
            contentWidth: 500
        )
        XCTAssertTrue(out.contains("stroke: 1pt + rgb(\"#333333\")"), out)
        XCTAssertTrue(out.contains("table.cell(fill: rgb(\"#2BA8DF\"))[#text(fill: rgb(\"#FFFFFF\"))[*Header*]]"), out)
        XCTAssertTrue(out.contains("table.cell(fill: rgb(\"#2BA8DF\"))[Value]"), out)
        XCTAssertTrue(out.contains("[Row], [42]"), out)
    }

    func testSpannedTableEmitsCellFillsAndBorderStyle() {
        var table = PDFTableData(
            rows: [["Title", ""], ["A", "B"]],
            headerRows: 1
        )
        table.spans = [PDFCellSpan(row: 0, column: 0, rowSpan: 1, columnSpan: 2)]
        table.cellFills = ["0,0": "#B4C5E7"]
        table.borderWidth = 0.5
        let out = PDFImportEmitter.typstTable(
            table,
            rect: CGRect(x: 50, y: 500, width: 400, height: 60),
            contentWidth: 500
        )
        XCTAssertTrue(out.contains("stroke: 0.5pt"), out)
        XCTAssertTrue(out.contains("table.cell(x: 0, y: 0, colspan: 2, fill: rgb(\"#B4C5E7\"))[Title]"), out)
    }

    func testBackgroundFillThresholdAndWhiteFilter() {
        let cell = CGRect(x: 100, y: 100, width: 100, height: 20)
        let whiteFill = PDFLatticeTables.PaintedRect(
            style: .filled, rect: cell, color: "#FFFFFF", strokeWidth: 0
        )
        XCTAssertNil(PDFLatticeTables.backgroundFill(for: cell, in: [whiteFill]))

        let partialFill = PDFLatticeTables.PaintedRect(
            style: .filled, rect: CGRect(x: 100, y: 100, width: 40, height: 20), color: "#E0E8F0", strokeWidth: 0
        )
        XCTAssertNil(PDFLatticeTables.backgroundFill(for: cell, in: [partialFill]))

        let coveringFill = PDFLatticeTables.PaintedRect(
            style: .filled, rect: CGRect(x: 100, y: 100, width: 95, height: 20), color: "#6DCFF5", strokeWidth: 0
        )
        XCTAssertEqual(PDFLatticeTables.backgroundFill(for: cell, in: [whiteFill, coveringFill]), "#6DCFF5")
    }

    func testNormalizedFontFamily() {
        XCTAssertEqual(PDFPageExtractor.normalizedFontFamily("ABCDEF+Arial-BoldMT"), "Arial")
        XCTAssertEqual(PDFPageExtractor.normalizedFontFamily("TimesNewRomanPS-ItalicMT"), "Times New Roman")
        XCTAssertEqual(PDFPageExtractor.normalizedFontFamily("RZHVFT+NewCM10-Regular-Identity-H"), "New Computer Modern")
        XCTAssertEqual(PDFPageExtractor.normalizedFontFamily("CourierNewPSMT"), "Courier New")
        XCTAssertNil(PDFPageExtractor.normalizedFontFamily("  "))
    }

    func testDocumentFontMarginsAndParagraphShadingEmit() {
        var doc = PDFImportedDocument(sourceName: "styled.pdf")
        doc.bodyFontSize = 10
        doc.bodyFontName = "Arial"
        doc.margins = PDFPageMargins(top: 50, bottom: 54, left: 40, right: 40)
        var block = PDFImportedBlock(
            kind: .paragraph,
            rect: CGRect(x: 40, y: 700, width: 500, height: 30),
            content: .text("Note: shaded text.")
        )
        block.backgroundColor = "#F0F4FA"
        block.spans = [
            PDFStyledSpan(text: "Note:", isBold: true, fontName: "Georgia"),
            PDFStyledSpan(text: " shaded text.", fontName: "Arial"),
        ]
        doc.pages = [PDFImportedPage(index: 0, size: CGSize(width: 595.28, height: 841.89), blocks: [block])]
        let typst = PDFImportEmitter.typst(doc)
        XCTAssertTrue(typst.contains("#set text(font: \"Arial\", size: 10pt)"), typst)
        XCTAssertTrue(typst.contains("margin: (top: 50pt, bottom: 54pt, left: 40pt, right: 40pt)"), typst)
        XCTAssertTrue(typst.contains("#block(fill: rgb(\"#F0F4FA\"), inset: 6pt, width: 100%)["), typst)
        XCTAssertTrue(typst.contains("#text(font: \"Georgia\")[*Note:*]"), typst)
        XCTAssertFalse(typst.contains("#text(font: \"Arial\")"), typst)
    }

    func testMonospaceFramedCodeRecognizedWithoutPunctuation() {
        typealias Line = PDFLatticeTables.Line
        let rulings = PDFLatticeTables.Rulings(
            horizontal: [Line(position: 200, start: 50, end: 350), Line(position: 140, start: 50, end: 350)],
            vertical: [Line(position: 50, start: 140, end: 200), Line(position: 350, start: 140, end: 200)]
        )
        var line1 = PDFTextRun(text: "select id name", rect: CGRect(x: 60, y: 175, width: 120, height: 10), fontSize: 10)
        line1.isMonospace = true
        var line2 = PDFTextRun(text: "from users", rect: CGRect(x: 60, y: 155, width: 90, height: 10), fontSize: 10)
        line2.isMonospace = true
        let detection = PDFLatticeTables.tables(from: rulings, runs: [line1, line2])
        XCTAssertEqual(detection.regions.count, 1)
        if case .block(let block) = detection.regions[0].kind {
            XCTAssertEqual(block.kind, .code(language: nil))
        } else {
            XCTFail("Expected monospace framed block to be detected as code, got \(detection.regions[0].kind)")
        }
    }

    func testObjectPlaceholderSpanDoesNotEmitEmptyBoldStars() {
        let spans = [PDFStyledSpan(text: "\u{FFFC}", isBold: true, color: "#FF0000")]
        let out = PDFImportEmitter.renderSpans(spans, plain: "\u{FFFC}", atLineStart: false)
        XCTAssertEqual(out, "")
        XCTAssertFalse(out.contains("**"))
    }
}
