import Foundation
import CoreGraphics

/// Renders a `PDFImportedDocument` as Typst, Markdown or JSON.
///
/// The Typst output is meant to compile on the first try: all text is
/// escaped for markup, and anything uncertain (an untranscribed formula, an
/// irregular table) is emitted as its cropped image, with the recovered text
/// kept in a `TODO(import)` comment for the user to finish.
enum PDFImportEmitter {

    // MARK: - Typst

    static func typst(_ document: PDFImportedDocument) -> String {
        var out: [String] = []
        out.append("// Imported from \"\(document.sourceName)\" by TypstEdit.")
        out.append("// Search for TODO(import) to review formulas and tables that need a check.")
        out.append(pageSetup(document))
        // OCR layers can report implausible sizes; keep the default then.
        var textArgs: [String] = []
        if let font = document.bodyFontName, !font.isEmpty {
            textArgs.append("font: \"\(escapeString(font))\"")
        }
        if (7...16).contains(document.bodyFontSize) {
            textArgs.append("size: \(formatPoints(document.bodyFontSize))")
        }
        if !textArgs.isEmpty {
            out.append("#set text(\(textArgs.joined(separator: ", ")))")
        }
        out.append("#set par(justify: true)")
        // Justified text in narrow cells stretches its spaces.
        out.append("#show table: set par(justify: false)")
        out.append("")

        var outlineEmitted = false
        for page in document.pages {
            let contentWidth = textWidth(of: page)
            var index = 0
            let blocks = page.blocks
            while index < blocks.count {
                let block = blocks[index]
                if block.kind == .contents {
                    // A printed contents page: Typst rebuilds it from the headings.
                    if !outlineEmitted {
                        out.append("#outline()")
                        out.append("")
                        outlineEmitted = true
                    }
                    index += 1
                    continue
                }
                if case .listItem = block.kind {
                    var end = index
                    while end < blocks.count, case .listItem = blocks[end].kind { end += 1 }
                    out.append(typstList(blocks[index..<end], defaultFont: document.bodyFontName))
                    out.append("")
                    index = end
                    continue
                }
                if let rendered = typstBlock(block, contentWidth: contentWidth, defaultFont: document.bodyFontName) {
                    out.append(rendered)
                    out.append("")
                }
                index += 1
            }
        }
        return out.joined(separator: "\n").replacingOccurrences(of: #"\n{3,}"#, with: "\n\n", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines) + "\n"
    }

    private static func typstBlock(_ block: PDFImportedBlock, contentWidth: CGFloat, defaultFont: String? = nil) -> String? {
        let rendered: String?
        switch (block.kind, block.content) {
        case (.heading(let level), .text(let text)):
            let spans = renderSpans(block.spans, plain: text, atLineStart: false, dropBold: true, defaultFont: defaultFont)
            rendered = String(repeating: "=", count: level) + " " + spans
        case (.paragraph, .text(let text)), (.caption, .text(let text)):
            rendered = renderSpans(block.spans, plain: text, atLineStart: true, defaultFont: defaultFont)
        case (.code(let language), .text(let text)):
            rendered = fenced(text, language: language)
        case (_, .table(let table)):
            rendered = typstTable(table, rect: block.rect, contentWidth: contentWidth, defaultFont: defaultFont)
        case (_, .figure(let figure)):
            rendered = typstFigure(figure, rect: block.rect, contentWidth: contentWidth)
        case (_, .formula(let formula)):
            rendered = typstFormula(formula, rect: block.rect)
        default:
            rendered = nil
        }
        guard let rendered else { return nil }
        if let fill = block.backgroundColor, !fill.isEmpty,
           block.kind != .table, block.kind != .figure, block.kind != .formula {
            return "#block(fill: rgb(\"\(fill)\"), inset: 6pt, width: 100%)[\n\(rendered)\n]"
        }
        return rendered
    }

    /// One list. Bullets become `- item`. Decimal labels use Typst's explicit
    /// numbering (`3. item`), so a list continued from the previous page
    /// keeps its numbers. Other labels ("(IV)", "(a)") are kept as written
    /// in a list with no marker, so cross-references to them stay valid.
    static func typstList(_ items: ArraySlice<PDFImportedBlock>, defaultFont: String? = nil) -> String {
        let parsed = items.map(listLabel)
        let labelled = parsed.contains { $0?.number == nil && $0 != nil }
        var lines: [String] = []
        for (block, label) in zip(items, parsed) {
            guard case .listItem(let depth, _) = block.kind else { continue }
            let indent = String(repeating: "  ", count: depth)
            if let label, let number = label.number {
                lines.append(indent + "\(number). " + renderSpans(block.spans, plain: label.rest, atLineStart: false, defaultFont: defaultFont))
            } else if let label {
                lines.append(indent + "- " + renderSpans(block.spans, plain: label.label + " " + label.rest, atLineStart: false, defaultFont: defaultFont))
            } else {
                // In a marker-less (labelled) list a bullet item keeps its bullet.
                lines.append(indent + "- " + (labelled ? "• " : "")
                             + renderSpans(block.spans, plain: block.content.plainText, atLineStart: false, defaultFont: defaultFont))
            }
        }
        let body = lines.joined(separator: "\n")
        return labelled ? "#[\n#set list(marker: [])\n\(body)\n]" : body
    }

    /// For an ordered item: its label ("3.", "(IV)"), the number when the
    /// label is plain decimal, and the text after it. `nil` for bullets.
    static func listLabel(_ block: PDFImportedBlock) -> (label: String, number: Int?, rest: String)? {
        guard case .listItem(_, let ordered) = block.kind, ordered else { return nil }
        let text = block.content.plainText
        guard let marker = PDFLayoutAnalyzer.listMarker(in: text) else { return nil }
        let label = String(text.prefix(marker.length)).trimmingCharacters(in: .whitespaces)
        let rest = String(text.dropFirst(marker.length)).trimmingCharacters(in: .whitespaces)
        let decimal = label.range(of: #"^\d+[.)]$"#, options: .regularExpression) != nil
        return (label, decimal ? marker.number : nil, rest)
    }

    static func typstTable(_ table: PDFTableData, rect: CGRect, contentWidth: CGFloat, defaultFont: String? = nil) -> String {
        let caption = table.caption.map { "  caption: [\(escapeMarkup(stripCaptionLabel($0), atLineStart: false))],\n" } ?? ""
        let grid = typstGrid(table, defaultFont: defaultFont)

        // Irregular table nobody fixed: show the original image, keep the
        // recovered cells in a comment, ready to uncomment.
        if table.isComplex && table.source != .ai, let image = table.imagePath {
            let width = widthPercent(rect.width, of: contentWidth)
            var text = "// TODO(import): complex table, shown as an image. Recovered cells below — check, then replace the image.\n"
            text += "#figure(\n  image(\"\(escapeString(image))\", width: \(width)%),\n\(caption)  kind: table,\n)"
            if !grid.isEmpty { text += "\n/*\n\(grid.replacingOccurrences(of: "*/", with: "* /"))\n*/" }
            return text
        }
        guard !grid.isEmpty else { return "" }
        let note = table.source == .ai ? "// TODO(import): table transcribed by AI — check against the PDF.\n" : ""
        if caption.isEmpty { return note + grid }
        // Inside `#figure(...)` we are already in code mode: no `#`.
        return note + "#figure(\n" + indent(String(grid.dropFirst()), by: 2) + ",\n" + caption + ")"
    }

    /// `#table(...)` with the header wrapped in `table.header`, and merged
    /// cells as `table.cell(rowspan:, colspan:)`.
    private static func typstGrid(_ table: PDFTableData, defaultFont: String? = nil) -> String {
        let rows = table.normalizedRows
        guard !rows.isEmpty else { return "" }
        let columns = table.columnCount
        if !table.spans.isEmpty { return typstSpannedGrid(table, rows: rows, columns: columns, defaultFont: defaultFont) }
        // Pictures, grouped by the cell that holds them.
        var imagesAt: [[Int]: [PDFCellImage]] = [:]
        for image in table.cellImages {
            imagesAt[[image.row, image.column], default: []].append(image)
        }
        var lines = ["#table(", "  columns: \(columnSpec(table, columns: columns)),", "  align: left,"]
        if let stroke = tableStrokeSpec(table) {
            lines.append("  stroke: \(stroke),")
        }
        let headerCount = min(table.headerRows, rows.count - 1)
        if headerCount > 0 {
            let cells = rows.prefix(headerCount).enumerated().flatMap { rowIndex, row in
                row.enumerated().map { column, text in
                    formattedCell(table, row: rowIndex, column: column, text: text,
                                  images: imagesAt[[rowIndex, column]] ?? [],
                                  cellWidth: cellWidth(table, column: column),
                                  defaultFont: defaultFont)
                }
            }.joined(separator: ", ")
            lines.append("  table.header(\(cells)),")
        }
        for (rowIndex, row) in rows.dropFirst(max(headerCount, 0)).enumerated() {
            let actual = rowIndex + max(headerCount, 0)
            lines.append("  " + row.enumerated().map { column, text in
                formattedCell(table, row: actual, column: column, text: text,
                              images: imagesAt[[actual, column]] ?? [],
                              cellWidth: cellWidth(table, column: column),
                              defaultFont: defaultFont)
            }.joined(separator: ", ") + ",")
        }
        lines.append(")")
        return lines.joined(separator: "\n")
    }

    private static func tableStrokeSpec(_ table: PDFTableData) -> String? {
        let hasWidth = table.borderWidth.map { $0 > 0.05 && $0 <= 3.0 } ?? false
        let widthStr = hasWidth ? formatPoints(table.borderWidth!) : nil
        let colorStr = table.borderColor.map { "rgb(\"\($0)\")" }
        switch (widthStr, colorStr) {
        case let (w?, c?): return "\(w) + \(c)"
        case let (w?, nil): return w
        case let (nil, c?): return c
        case (nil, nil): return nil
        }
    }

    private static func formattedCell(_ table: PDFTableData, row: Int, column: Int,
                                      text: String, images: [PDFCellImage],
                                      cellWidth: CGFloat?,
                                      defaultFont: String? = nil) -> String {
        let key = "\(row),\(column)"
        let content = cell(text, spans: table.cellSpans?[key], images: images,
                           cellWidth: cellWidth, defaultFont: defaultFont)
        if let fill = table.cellFills?[key] {
            return "table.cell(fill: rgb(\"\(fill)\"))\(content)"
        }
        return content
    }

    /// The original column widths as `fr` shares when the rules gave them
    /// (Typst's automatic sizing squeezes wide text columns), else a count.
    private static func columnSpec(_ table: PDFTableData, columns: Int) -> String {
        guard table.columnEdges.count == columns + 1, columns > 1 else { return "\(columns)" }
        let widths = zip(table.columnEdges, table.columnEdges.dropFirst()).map { max(1, Int(($1 - $0).rounded())) }
        return "(" + widths.map { "\($0)fr" }.joined(separator: ", ") + ")"
    }

    /// Cells in row-major order. Positions are explicit (`table.cell(x:, y:)`)
    /// because Typst's auto-placement fills the next free slot: a rowspan
    /// that ends mid-table leaves holes a later row's cells fall into,
    /// shifting everything left and pushing a colspan past the grid (hard
    /// compile error, first seen on SOP-DPK-AMR-002). Explicit positions
    /// also keep cells at their true coordinates when a hole sits mid-row.
    private static func typstSpannedGrid(_ table: PDFTableData, rows: [[String]], columns: Int, defaultFont: String? = nil) -> String {
        var covered = Set<[Int]>()
        var spanAt: [[Int]: PDFCellSpan] = [:]
        for span in table.spans {
            spanAt[[span.row, span.column]] = span
            for r in span.row..<(span.row + span.rowSpan) {
                for c in span.column..<(span.column + span.columnSpan) where !(r == span.row && c == span.column) {
                    covered.insert([r, c])
                }
            }
        }
        // Pictures, grouped by the cell that holds them.
        var imagesAt: [[Int]: [PDFCellImage]] = [:]
        for image in table.cellImages {
            imagesAt[[image.row, image.column], default: []].append(image)
        }
        // A header row must not be crossed by a span from below it.
        let header = table.headerRows > 0 && !table.spans.contains { $0.row == 0 && $0.rowSpan > 1 } ? 1 : 0
        var lines = ["#table(", "  columns: \(columnSpec(table, columns: columns)),", "  align: left + horizon,"]
        if let stroke = tableStrokeSpec(table) {
            lines.append("  stroke: \(stroke),")
        }
        for (r, row) in rows.enumerated() {
            var cells: [String] = []
            for (c, text) in row.enumerated() where !covered.contains([r, c]) {
                let span = spanAt[[r, c]]
                let width = cellWidth(table, column: c, spanning: span?.columnSpan ?? 1)
                let key = "\(r),\(c)"
                let content = cell(text, spans: table.cellSpans?[key], images: imagesAt[[r, c]] ?? [],
                                   cellWidth: width, defaultFont: defaultFont)
                var arguments = ["x: \(c)", "y: \(r)"]
                if let span {
                    if span.rowSpan > 1 { arguments.append("rowspan: \(span.rowSpan)") }
                    if span.columnSpan > 1 { arguments.append("colspan: \(span.columnSpan)") }
                }
                if let fill = table.cellFills?[key] {
                    arguments.append("fill: rgb(\"\(fill)\")")
                }
                cells.append("table.cell(\(arguments.joined(separator: ", ")))\(content)")
            }
            guard !cells.isEmpty else { continue }
            lines.append(r < header ? "  table.header(\(cells.joined(separator: ", "))),"
                                    : "  " + cells.joined(separator: ", ") + ",")
        }
        lines.append(")")
        return lines.joined(separator: "\n")
    }

    /// A cell's width in points, when the rules gave it. `spanning` is the
    /// cell's colspan, so a picture centred in a merged cell is sized to the
    /// whole cell rather than to its first column.
    private static func cellWidth(_ table: PDFTableData, column: Int, spanning: Int = 1) -> CGFloat? {
        guard table.columnEdges.count == table.columnCount + 1,
              column >= 0, column + spanning < table.columnEdges.count else { return nil }
        return table.columnEdges[column + spanning] - table.columnEdges[column]
    }

    private static func cell(_ text: String) -> String {
        "[\(escapeMarkup(text, atLineStart: false))]"
    }

    /// A cell's content: its text, then the pictures drawn inside it.
    ///
    /// A picture is sized to the cell rather than to the page: the width it
    /// occupied in the source cell, capped to the cell's own width, so a
    /// photo column keeps its pictures at their original size instead of
    /// overflowing the column.
    private static func cell(_ text: String, spans: [PDFStyledSpan]? = nil,
                             images: [PDFCellImage], cellWidth: CGFloat?,
                             defaultFont: String? = nil) -> String {
        "[\(cellBody(text, spans: spans, images: images, cellWidth: cellWidth, defaultFont: defaultFont))]"
    }

    private static func cellBody(_ text: String, spans: [PDFStyledSpan]? = nil,
                                 images: [PDFCellImage], cellWidth: CGFloat?,
                                 defaultFont: String? = nil) -> String {
        let escaped = renderSpans(spans, plain: text, atLineStart: false, defaultFont: defaultFont)
        let drawn = images.compactMap { image -> DrawnPicture? in
            guard let path = image.relativePath else { return nil }
            return DrawnPicture(path: path, rect: image.rect, aboveText: image.aboveText)
        }
        guard !drawn.isEmpty else { return escaped }

        // Pictures the page drew abreast stay abreast: a cell holding two
        // screenshots side by side is a row of pictures, not a column. Each
        // row becomes a grid, and rows are stacked like any other content.
        func rendered(_ row: [DrawnPicture]) -> String {
            let widths = fittedWidths(row, cellWidth: cellWidth)
            let cells = zip(row, widths).map { picture, width in
                "[#image(\"\(escapeString(picture.path))\", width: \(formatPoints(width)))]"
            }
            guard cells.count > 1 else { return String(cells[0].dropFirst().dropLast()) }
            return "#grid(columns: \(cells.count), column-gutter: 2pt, align: horizon, \(cells.joined(separator: ", ")))"
        }
        // A picture drawn above the text is emitted above it, so a caption
        // keeps its place and a row of photos keeps its header.
        let leading = pictureBlocks(drawn.filter(\.aboveText)).map(rendered)
        let trailing = pictureBlocks(drawn.filter { !$0.aboveText }).map(rendered)
        var parts = leading
        if !escaped.isEmpty { parts.append(escaped) }
        return (parts + trailing).joined(separator: " \\ ")
    }

    /// One picture ready for a cell, with the rect that says where the page
    /// drew it.
    private struct DrawnPicture {
        var path: String
        var rect: CGRect
        var aboveText: Bool
    }

    /// The width each picture in a row gets, in points.
    ///
    /// A picture keeps the width it had on the page unless the row is wider
    /// than the cell; then the row shrinks as a whole, so its pictures keep
    /// their relative sizes instead of one overflowing the others.
    private static func fittedWidths(_ row: [DrawnPicture], cellWidth: CGFloat?) -> [CGFloat] {
        let natural = row.map(\.rect.width)
        guard let cellWidth, cellWidth > 0 else { return natural }
        let gutters = CGFloat(max(row.count - 1, 0)) * 2
        let total = natural.reduce(0, +) + gutters
        guard total > cellWidth else { return natural }
        let scale = (cellWidth - gutters) / (total - gutters)
        return natural.map { max(4, $0 * scale) }
    }

    /// Groups pictures into rows by the vertical band they occupy: pictures
    /// whose rectangles overlap vertically were drawn abreast and belong in
    /// the same row. The result is top to bottom, left to right.
    private static func pictureBlocks(_ pictures: [DrawnPicture]) -> [[DrawnPicture]] {
        let sorted = pictures.sorted {
            if abs($0.rect.maxY - $1.rect.maxY) > 2 { return $0.rect.maxY > $1.rect.maxY }
            return $0.rect.minX < $1.rect.minX
        }
        var blocks: [[DrawnPicture]] = []
        for picture in sorted {
            if let last = blocks.last, let reference = last.first {
                // Same band when the rectangles overlap vertically by more
                // than half of the shorter one.
                let overlap = min(reference.rect.maxY, picture.rect.maxY) - max(reference.rect.minY, picture.rect.minY)
                let shorter = min(reference.rect.height, picture.rect.height)
                if overlap > shorter * 0.5 {
                    blocks[blocks.count - 1].append(picture)
                    continue
                }
            }
            blocks.append([picture])
        }
        return blocks.map { $0.sorted { $0.rect.minX < $1.rect.minX } }
    }

    private static func typstFigure(_ figure: PDFFigure, rect: CGRect, contentWidth: CGFloat) -> String? {
        // The pictures the page itself drew, saved to their own files.
        let pictures = figure.embeddedImages.compactMap { image -> (path: String, rect: CGRect)? in
            guard let path = image.relativePath else { return nil }
            return (path, image.rect)
        }
        guard !pictures.isEmpty || figure.relativePath != nil else { return nil }

        var text = "#figure(\n"
        if pictures.count <= 1 {
            // One picture, or a crop of the whole region: a single image at
            // its own placement size (or the region's, for a crop).
            let path = pictures.first?.path ?? figure.relativePath!
            let drawn = pictures.first?.rect ?? rect
            let width = widthPercent(drawn.width, of: contentWidth)
            text += "  image(\"\(escapeString(path))\", width: \(width)%),\n"
        } else {
            // A cluster: pictures drawn abreast stay abreast, each at the
            // share of the region's width it had on the page.
            let rows = pictureRows(pictures)
            let total = max(rows.map { row in row.reduce(CGFloat(0)) { $0 + $1.rect.width } }.max() ?? 1, 1)
            for row in rows {
                let shares = row.map { max(10, Int(($0.rect.width / total * 100).rounded())) }
                let joined = zip(row, shares).map { picture, share in
                    "[#image(\"\(escapeString(picture.path))\", width: \(share)%)]"
                }.joined(separator: " ")
                if row.count == 1 {
                    text += "  image(\"\(escapeString(row[0].path))\", width: \(shares[0])%),\n"
                } else {
                    text += "  grid(columns: \(row.count), \(joined)),\n"
                }
            }
        }
        if let caption = figure.caption {
            text += "  caption: [\(escapeMarkup(stripCaptionLabel(caption), atLineStart: false))],\n"
        }
        return text + ")"
    }

    /// Groups a cluster's pictures into rows: pictures whose rectangles
    /// overlap vertically were drawn abreast and belong in one row. The
    /// result is top to bottom, left to right.
    private static func pictureRows(_ pictures: [(path: String, rect: CGRect)]) -> [[(path: String, rect: CGRect)]] {
        let sorted = pictures.sorted {
            if abs($0.rect.maxY - $1.rect.maxY) > 2 { return $0.rect.maxY > $1.rect.maxY }
            return $0.rect.minX < $1.rect.minX
        }
        var rows: [[(path: String, rect: CGRect)]] = []
        for picture in sorted {
            if let last = rows.last, let reference = last.first {
                let overlap = min(reference.rect.maxY, picture.rect.maxY) - max(reference.rect.minY, picture.rect.minY)
                let shorter = min(reference.rect.height, picture.rect.height)
                if overlap > shorter * 0.5 {
                    rows[rows.count - 1].append(picture)
                    continue
                }
            }
            rows.append([picture])
        }
        return rows.map { $0.sorted { $0.rect.minX < $1.rect.minX } }
    }

    private static func typstFormula(_ formula: PDFFormula, rect: CGRect) -> String? {
        if let typst = formula.typst, !typst.isEmpty {
            let note = formula.source == .ai ? "// TODO(import): formula transcribed by AI — check against the PDF.\n" : ""
            return note + "$ \(typst) $"
        }
        if let image = formula.imagePath {
            let source = formula.sourceText.replacingOccurrences(of: "\n", with: " ")
                .replacingOccurrences(of: "*/", with: "* /")
            return "// TODO(import): formula shown as an image. Text layer: \(source.prefix(200))\n"
                + "#align(center, image(\"\(escapeString(image))\", width: \(formatPoints(rect.width))))"
        }
        // No crop and no math: keep the text so nothing is lost.
        return escapeMarkup(formula.sourceText.replacingOccurrences(of: "\n", with: " "), atLineStart: true)
    }

    // MARK: - Page Setup

    static func pageSetup(_ document: PDFImportedDocument) -> String {
        guard let size = document.pages.first?.size, size.width > 0 else { return "#set page(paper: \"a4\")" }
        let portrait = CGSize(width: min(size.width, size.height), height: max(size.width, size.height))
        let flipped = size.width > size.height ? ", flipped: true" : ""
        let papers: [(String, CGSize)] = [
            ("a4", CGSize(width: 595.28, height: 841.89)),
            ("us-letter", CGSize(width: 612, height: 792)),
            ("us-legal", CGSize(width: 612, height: 1008)),
            ("a5", CGSize(width: 419.53, height: 595.28)),
            ("a3", CGSize(width: 841.89, height: 1190.55)),
        ]
        var furniture = ""
        // Margin furniture the import removed goes back as page setup. A
        // custom footer and Typst's `numbering` would clash, so numbers are
        // only requested when there is no footer text to emit.
        if let header = document.runningHeader {
            let rendered = renderMargin(header, bodyFontSize: document.bodyFontSize)
            if let logo = document.runningHeaderLogo {
                furniture += ", header: grid(columns: (auto, 1fr), column-gutter: 8pt, align: horizon, image(\"\(escapeString(logo))\", height: 24pt), [\(rendered)])"
            } else {
                furniture += ", header: [\(rendered)]"
            }
        } else if let logo = document.runningHeaderLogo {
            furniture += ", header: image(\"\(escapeString(logo))\", height: 24pt)"
        }
        // "Page N of M" margins become a live page counter (each page must
        // show its own number). Counter access needs `context`, so the
        // footer is a context block: static wording inside align(center),
        // counter expressions inline. The static text survives escaping;
        // counter markup is appended outside escapeMarkup.
        if document.pageNumberingIncludesTotal == true {
            let counter = "#counter(page).display() of #counter(page).final().first()"
            if let footer = document.runningFooter {
                let text = renderMargin(footer, bodyFontSize: document.bodyFontSize)
                furniture += ", footer: context align(center)[\(text) \\ Page \(counter)]"
            } else {
                furniture += ", footer: context align(center)[Page \(counter)]"
            }
        } else if let footer = document.runningFooter {
            furniture += ", footer: [\(renderMargin(footer, bodyFontSize: document.bodyFontSize))]"
        } else if document.hasPageNumbers {
            furniture += ", numbering: \"1\""
        }
        if let margins = document.margins {
            furniture += ", margin: (top: \(formatPoints(margins.top)), bottom: \(formatPoints(margins.bottom)), left: \(formatPoints(margins.left)), right: \(formatPoints(margins.right)))"
        }
        if let paper = papers.first(where: { abs($0.1.width - portrait.width) < 4 && abs($0.1.height - portrait.height) < 4 }) {
            return "#set page(paper: \"\(paper.0)\"\(flipped)\(furniture))"
        }
        return "#set page(width: \(formatPoints(size.width)), height: \(formatPoints(size.height))\(furniture))"
    }

    private static func renderMargin(_ margin: PDFMarginText, bodyFontSize: CGFloat) -> String {
        let lines: [PDFMarginLine]
        if let explicit = margin.lines, !explicit.isEmpty {
            lines = explicit
        } else {
            lines = margin.text.components(separatedBy: "\n").map {
                PDFMarginLine(text: $0, isBold: margin.isBold, fontSize: nil)
            }
        }
        return lines.map { line -> String in
            let escaped = escapeMarkup(line.text, atLineStart: false)
            var out = line.isBold ? "*\(escaped)*" : escaped
            if let sz = line.fontSize, sz > 0, abs(sz - bodyFontSize) >= 1.5 {
                out = "#text(size: \(formatPoints(sz)))[\(out)]"
            }
            return out
        }.joined(separator: " \\\n")
    }

    /// Width of the text block, estimated from where text actually sits.
    private static func textWidth(of page: PDFImportedPage) -> CGFloat {
        let textBlocks = page.blocks.filter { if case .text = $0.content { return true } else { return false } }
        let rects = (textBlocks.isEmpty ? page.blocks : textBlocks).map(\.rect)
        guard let minX = rects.map(\.minX).min(), let maxX = rects.map(\.maxX).max(), maxX - minX > 50 else {
            return max(page.size.width - 144, 100)
        }
        return maxX - minX
    }

    private static func widthPercent(_ width: CGFloat, of total: CGFloat) -> Int {
        let percent = Int((width / max(total, 1) * 100 / 5).rounded()) * 5
        return min(max(percent, 15), 100)
    }

    private static func formatPoints(_ value: CGFloat) -> String {
        let rounded = (value * 2).rounded() / 2
        return rounded == rounded.rounded() ? "\(Int(rounded))pt" : "\(rounded)pt"
    }

    /// "Figure 3: A chart" → "A chart"; Typst numbers figures itself.
    static func stripCaptionLabel(_ caption: String) -> String {
        let stripped = caption.replacingOccurrences(
            of: #"^(figure|fig\.|table|tab\.|chart|exhibit|listing|plate|scheme)\s*[0-9IVX]+[a-z]?\s*[.:|—–-]\s*"#,
            with: "", options: [.regularExpression, .caseInsensitive])
        return stripped.isEmpty ? caption : stripped
    }

    private static func indent(_ text: String, by spaces: Int) -> String {
        let pad = String(repeating: " ", count: spaces)
        return text.split(separator: "\n", omittingEmptySubsequences: false).map { pad + $0 }.joined(separator: "\n")
    }

    // MARK: - Styled spans

    /// Renders a block's styled spans as Typst markup, falling back to the
    /// plain escaped text when the spans are absent or do not reproduce it.
    ///
    /// Nesting, innermost out: monospace (`raw` text) → bold → italic →
    /// script → colour → link. Inside a link, `#link("url")[…]` accepts
    /// styled content; inside a colour, `#text(fill: …)[…]` accepts
    /// scripts. A monospace span keeps its text raw (only its own brackets
    /// are literal), so it is always the innermost layer.
    static func renderSpans(_ spans: [PDFStyledSpan]?, plain: String, atLineStart: Bool, dropBold: Bool = false, defaultFont: String? = nil) -> String {
        guard let spans, !spans.isEmpty else { return escapeMarkup(plain, atLineStart: atLineStart) }
        var out = ""
        for (index, span) in spans.enumerated() {
            // Marker-adjacent whitespace would break the markup: Typst reads
            // `* text*` as literal asterisks, and a span that swallowed the
            // word gap leaves `word.* text` glued to the previous one. Keep
            // the padding outside the styled body.
            var lead = ""
            var trail = ""
            var content = span.text
            while let first = content.first, first == " " {
                lead += " "
                content.removeFirst()
            }
            while let last = content.last, last == " " {
                trail += " "
                content.removeLast()
            }
            var body: String
            if content.isEmpty {
                body = lead + trail
            } else if span.isMonospace {
                // Raw text: no markup inside, the fence only has to be longer
                // than any backtick run in the text.
                var longest = 0, current = 0
                for character in content {
                    current = character == "`" ? current + 1 : 0
                    longest = max(longest, current)
                }
                let fence = String(repeating: "`", count: longest + 1)
                body = lead + fence + content + fence + trail
            } else {
                body = escapeMarkup(content, atLineStart: atLineStart && index == 0 && lead.isEmpty)
                if !body.trimmingCharacters(in: .whitespaces).isEmpty {
                    if span.isBold, !dropBold { body = "*" + body + "*" }
                    if span.isItalic { body = "_" + body + "_" }
                    if span.script == .raised { body = "#super[" + body + "]" }
                    if span.script == .lowered { body = "#sub[" + body + "]" }
                }
                body = lead + body + trail
            }
            let hasVisible = !body.trimmingCharacters(in: .whitespaces).isEmpty
            if let color = span.color, hasVisible { body = "#text(fill: rgb(\"\(color)\"))[" + body + "]" }
            if let font = span.fontName, !font.isEmpty, !span.isMonospace, font != defaultFont, hasVisible {
                body = "#text(font: \"\(escapeString(font))\")[" + body + "]"
            }
            if let link = span.link, hasVisible { body = "#link(\"\(escapeString(link))\")[" + body + "]" }
            out += body
        }
        // A styled first span would swallow the line-start escape, and a
        // line that now begins with markup text is not at line start any
        // more — escape only when the output itself starts dangerously.
        if atLineStart, let first = out.first, "=-+".contains(first), !out.hasPrefix("\\") {
            out = "\\" + out
        }
        return out
    }

    // MARK: - Escaping

    /// Escapes text for Typst markup so PDF text can never be read as markup.
    static func escapeMarkup(_ text: String, atLineStart: Bool = true) -> String {
        // U+FFFC and neighbours are PDFKit's stand-ins for inline objects
        // (images already export separately); they render as tofu in Typst.
        let cleaned = text.replacingOccurrences(of: "\u{FFFC}", with: "")
                          .replacingOccurrences(of: "\u{FFFE}", with: "")
                          .replacingOccurrences(of: "\u{FFFF}", with: "")
        var out = ""
        out.reserveCapacity(cleaned.count + 8)
        let words = cleaned.split(separator: " ", omittingEmptySubsequences: false)
        for (index, word) in words.enumerated() {
            if index > 0 { out += " " }
            // URLs stay intact: Typst links them and they contain no markup.
            if word.hasPrefix("http://") || word.hasPrefix("https://") {
                out += word.replacingOccurrences(of: "]", with: "\\]").replacingOccurrences(of: "[", with: "\\[")
                continue
            }
            var previous: Character?
            for character in word {
                switch character {
                case "\\", "#", "$", "*", "_", "`", "<", ">", "@", "[", "]", "~":
                    out += "\\\(character)"
                case "/" where previous == "/":
                    out += "\\/"
                case "*" where previous == "/":
                    out += "\\*"
                default:
                    out.append(character)
                }
                previous = character
            }
        }
        // Line-start markers would turn the text into a heading or list —
        // also inside `[...]` cells, where `[- 5]` is a list. Always escape.
        if let first = out.first {
            if "=-+/".contains(first) {
                out = "\\" + out
            } else if out.range(of: #"^\d+\.\s"#, options: .regularExpression) != nil,
                      let dot = out.firstIndex(of: ".") {
                out.replaceSubrange(dot...dot, with: "\\.")
            }
        }
        return out
    }

    /// A fenced raw block, valid in both Typst and Markdown. The fence is
    /// longer than any backtick run inside, so the content cannot close it.
    static func fenced(_ text: String, language: String?) -> String {
        var longest = 0, current = 0
        for character in text {
            current = character == "`" ? current + 1 : 0
            longest = max(longest, current)
        }
        let fence = String(repeating: "`", count: max(3, longest + 1))
        return fence + (language ?? "") + "\n" + text + "\n" + fence
    }

    static func escapeString(_ text: String) -> String {
        text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    }

    // MARK: - Markdown

    static func markdown(_ document: PDFImportedDocument) -> String {
        // Each entry is one Markdown block; consecutive list items are joined
        // with a single newline so they stay one list.
        var entries: [(text: String, isListItem: Bool)] = []
        for block in document.blocks {
            switch (block.kind, block.content) {
            case (.heading(let level), .text(let text)):
                entries.append((String(repeating: "#", count: level) + " " + text, false))
            case (.code(let language), .text(let text)):
                entries.append((fenced(text, language: language), false))
            case (.contents, _):
                continue
            case (.listItem(let depth, _), .text(let text)):
                let indent = String(repeating: "  ", count: depth)
                if let label = listLabel(block) {
                    entries.append((indent + (label.number.map { "\($0). " } ?? "- \(label.label) ") + label.rest, true))
                } else {
                    entries.append((indent + "- " + text, true))
                }
            case (_, .text(let text)):
                entries.append((escapeMarkdownLineStart(text), false))
            case (_, .table(let table)):
                var parts: [String] = []
                if let caption = table.caption { parts.append("*\(caption)*\n") }
                if table.isComplex && table.source != .ai, let image = table.imagePath {
                    parts.append("![\(table.caption ?? "Table")](\(image))")
                } else {
                    parts.append(markdownTable(table))
                }
                entries.append((parts.joined(), false))
            case (_, .figure(let figure)):
                guard let path = figure.relativePath else {
                    // No image file (text-only reading): keep a marker.
                    entries.append(("[Figure\(figure.caption.map { ": \($0)" } ?? "")]", false))
                    continue
                }
                var text = "![\(figure.caption ?? "Figure")](\(path))"
                if let caption = figure.caption { text += "\n\n*\(caption)*" }
                entries.append((text, false))
            case (_, .formula(let formula)):
                if let latex = formula.latex {
                    entries.append(("$$\n\(latex)\n$$", false))
                } else if let image = formula.imagePath {
                    entries.append(("![formula](\(image))", false))
                } else {
                    entries.append((formula.sourceText, false))
                }
            }
        }
        var out = ""
        for (index, entry) in entries.enumerated() {
            if index > 0 { out += entry.isListItem && entries[index - 1].isListItem ? "\n" : "\n\n" }
            out += entry.text
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines) + "\n"
    }

    private static func markdownTable(_ table: PDFTableData) -> String {
        let rows = table.normalizedRows
        guard let first = rows.first else { return "" }
        let clean = { (cell: String) in cell.replacingOccurrences(of: "|", with: "\\|") }
        var lines = ["| " + first.map(clean).joined(separator: " | ") + " |",
                     "|" + String(repeating: " --- |", count: first.count)]
        for row in rows.dropFirst() { lines.append("| " + row.map(clean).joined(separator: " | ") + " |") }
        return lines.joined(separator: "\n")
    }

    private static func escapeMarkdownLineStart(_ text: String) -> String {
        if let first = text.first, "#>-+*".contains(first) { return "\\" + text }
        return text
    }

    // MARK: - JSON

    static func json(_ document: PDFImportedDocument) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(document), let text = String(data: data, encoding: .utf8) else { return "{}" }
        return text + "\n"
    }
}
