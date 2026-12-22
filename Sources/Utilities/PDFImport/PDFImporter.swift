import Foundation
import PDFKit
import JavaScriptCore

/// Runs a whole PDF import: extract → clean up → lay out → crop → (AI) → emit.
///
/// Call `run` off the main actor. PDFKit objects never leave this type, so
/// the caller only deals with the Sendable result and the files written.
struct PDFImporter: Sendable {
    let sourceURL: URL
    /// Folder the `.typ` is written to; assets go in a sibling folder.
    let outputDirectory: URL
    /// Output file name without extension.
    let baseName: String
    var options: PDFImportOptions = .default
    /// Set (on the main actor) when the user allowed AI for this import.
    var aiTarget: PDFImportAI.Target?

    typealias Progress = @Sendable (String) -> Void

    enum ImportError: LocalizedError {
        case unreadable, locked, empty
        var errorDescription: String? {
            switch self {
            case .unreadable: return "The file could not be opened as a PDF."
            case .locked: return "The PDF is password protected."
            case .empty: return "The PDF has no pages in the selected range."
            }
        }
    }

    var assetsFolderName: String { "\(baseName)-assets" }
    var assetsDirectory: URL { outputDirectory.appendingPathComponent(assetsFolderName, isDirectory: true) }

    // MARK: - Run

    func run(progress: Progress = { _ in }) async throws -> PDFImportResult {
        guard let pdf = PDFDocument(url: sourceURL) else { throw ImportError.unreadable }
        if pdf.isLocked && !pdf.unlock(withPassword: "") { throw ImportError.locked }

        let all = 0..<pdf.pageCount
        let range = options.pageRange.map { max($0.lowerBound - 1, 0)..<min($0.upperBound, pdf.pageCount) } ?? all
        guard !range.isEmpty else { throw ImportError.empty }
        var warnings: [String] = []
        /// BibleWorks fonts used by the document whose codes this import does
        /// not decode, reported once at the end.
        var undecodedFonts: Set<String> = []

        // 1. Text per page: the text layer when usable, otherwise OCR.
        var work: [PageWork] = []
        for index in range {
            try Task.checkCancellation()
            guard let page = pdf.page(at: index) else { continue }
            progress("Reading page \(index + 1) of \(pdf.pageCount)…")
            let size = PDFPageExtractor.displaySize(of: page)
            // Autorelease pools per page keep memory flat on long books:
            // PDFKit and CoreGraphics objects are autoreleased. A pool cannot
            // span an `await`, so the OCR path wraps its synchronous parts.
            // Scanned pages go to the image path even when they carry an
            // OCR text layer: trust the picture, not an
            // invisible layer whose geometry (sizes, line boxes) is noise.
            // A scan's text layer, when present, is the scanner's OCR: its
            // text and word positions are good, but its sizes come from word
            // boxes and Use it, with sizes untrusted. Scans with
            // no layer are read from the image.
            let scanned = PDFPageExtractor.isScannedPage(page)
            // Text in a BibleWorks font we cannot decode (its transliteration
            // or symbol fonts) would come out as codes; say so once for the
            // import, rather than on every page of a long book.
            if !options.forceOCR {
                for font in PDFPageExtractor.undecodedLegacyFonts(of: page) {
                    undecodedFonts.insert(PDFLegacyFonts.baseName(font))
                }
            }
            // Ruled tables first: their rules also keep text runs from
            // crossing cell borders.
            let layer: (runs: [PDFTextRun], all: [PDFTextRun], tables: [PDFRegion], images: [PDFImagePlacement], fills: [PDFLatticeTables.PaintedRect])? = options.forceOCR ? nil : autoreleasepool {
                let rulings = PDFLatticeTables.rulings(page: page, displaySize: size)
                let links = PDFPageExtractor.linkTargets(for: page)
                guard var runs = PDFPageExtractor.textLayerRuns(for: page, barriers: rulings.vertical, links: links) else { return nil }
                PDFPageExtractor.applyInkWeight(page: page, displaySize: size, runs: &runs, sizesTrusted: !scanned)
                let all = runs
                // The page's own pictures, with their placement rects. Read
                // before the table pass so a photo column keeps its pictures.
                let images = PDFImages.on(page: page)
                let lattice = PDFLatticeTables.tables(from: rulings, runs: runs, images: images)
                runs = runs.enumerated().filter { !lattice.consumed.contains($0.offset) }.map(\.element)
                return (runs, all, lattice.regions, images, rulings.fills)
            }
            if let layer {
                var item = PageWork(index: index, size: size, runs: layer.runs, presetTables: layer.tables,
                                    engine: .textLayer, sizesTrusted: !scanned)
                item.bodySample = layer.all
                item.images = layer.images
                item.fills = layer.fills
                work.append(item)            } else if let image = autoreleasepool(invoking: { PDFPageExtractor.render(page, scale: 3) }) {
                progress("Recognising text on page \(index + 1)…")
                let ocr = await PDFPageExtractor.recognize(image, page: page, displaySize: size, textLayer: nil)
                var runs = ocr.runs
                if !runs.isEmpty {
                    autoreleasepool { PDFPageExtractor.applyInkWeight(page: page, displaySize: size, runs: &runs, sizesTrusted: false) }
                }
                work.append(PageWork(index: index, size: size, runs: runs, presetTables: ocr.regions,
                                     engine: ocr.engine, sizesTrusted: false, tableRuns: ocr.lines))
                if ocr.runs.isEmpty && ocr.regions.isEmpty { warnings.append("Page \(index + 1): no text found.") }
            } else {
                warnings.append("Page \(index + 1) could not be rendered.")
            }
        }

        var document = PDFImportedDocument(sourceName: sourceURL.lastPathComponent)

        // 2. Running headers / page numbers, then the body size.
        // What repeats in the margins is captured before it is removed, so
        // the emitters can put the furniture back as page setup.
        if options.removeRunningHeaders {
            // Producers sometimes mark ruled-table content as artifacts
            // too (SOP: the repeated ID table sits inside Footer marks).
            // Recognised tables are content, not furniture: unmark their
            // runs before the furniture vote, or the ID table would be
            // swallowed into the footer and the remover would drop it.
            for item in work.indices {
                guard !work[item].presetTables.isEmpty else { continue }
                let rects = work[item].presetTables.map(\.rect)
                let unmarked = work[item].sizeSample.map { run -> PDFTextRun in
                    guard run.artifact != nil,
                          rects.contains(where: { $0.insetBy(dx: 2, dy: 2).contains(CGPoint(x: run.rect.midX, y: run.rect.midY)) })
                    else { return run }
                    var copy = run
                    copy.artifact = nil
                    return copy
                }
                if work[item].bodySample.isEmpty { work[item].runs = unmarked }
                else { work[item].bodySample = unmarked }
            }
            let furniture = PDFLayoutAnalyzer.furnitureWithNumberingStyle(pages: work.map(\.sizeSample), pageSizes: work.map(\.size),
                                                                 tableRects: work.flatMap { $0.presetTables.map(\.rect) })
            document.runningHeader = furniture.header
            document.runningFooter = furniture.footer
            document.hasPageNumbers = furniture.pageNumbers
            document.pageNumberingIncludesTotal = furniture.numberingIncludesTotal
            // Recognised blocks (scanned pages) take part as stand-in runs,
            // so a running head is dropped whichever path read the page.
            func standIn(_ region: PDFRegion) -> PDFTextRun? {
                guard case .block(let block) = region.kind, case .text(let text) = block.content else { return nil }
                return PDFTextRun(text: text, rect: region.rect, fontSize: block.fontSize ?? 10)
            }
            let combined = work.map { item in item.runs + item.presetTables.compactMap(standIn) }
            let cleaned = PDFLayoutAnalyzer.removeRunningHeaders(pages: combined, pageSizes: work.map(\.size))
            for i in work.indices {
                let kept = Set(cleaned[i].map { "\($0.rect.origin.x),\($0.rect.origin.y)|\($0.text)" })
                let key = { (run: PDFTextRun) in "\(run.rect.origin.x),\(run.rect.origin.y)|\(run.text)" }
                work[i].runs = work[i].runs.filter { kept.contains(key($0)) }
                work[i].presetTables = work[i].presetTables.filter { region in
                    guard let run = standIn(region) else { return true }
                    return kept.contains(key(run))
                }
            }
        }
        let sampleRuns = work.flatMap(\.sizeSample)
        let bodySize = PDFLayoutAnalyzer.bodyFontSize(sampleRuns)
        let bodyFont = PDFLayoutAnalyzer.bodyFontName(sampleRuns)

        // 3. Tables, figures and reading order, page by page.
        document.bodyFontSize = bodySize
        document.bodyFontName = bodyFont
        for item in work {
            try Task.checkCancellation()
            guard let page = pdf.page(at: item.index) else { continue }
            progress("Analysing layout of page \(item.index + 1)…")
            let blocks: [PDFImportedBlock] = autoreleasepool {
                let tables = PDFLayoutAnalyzer.detectTables(in: item.runs, pageSize: item.size)
                var regions = item.presetTables + tables.regions
                var runs = tables.remaining
                // Tables the layout model missed, found on its lines; the
                // recognised paragraphs they cover are dropped.
                if !item.tableRuns.isEmpty {
                    let found = PDFLayoutAnalyzer.detectTables(in: item.tableRuns, pageSize: item.size).regions
                    regions.removeAll { region in
                        guard case .block = region.kind else { return false }
                        return found.contains { PDFPageExtractor.insideFraction(region.rect, $0.rect) > 0.5 }
                    }
                    regions += found
                }
                if options.extractFigures {
                    let figures = PDFPageExtractor.detectFigures(page: page, displaySize: item.size, runs: runs,
                                                                 tableRects: regions.map(\.rect),
                                                                 maskedRuns: item.sizeSample)
                    runs = runs.enumerated().filter { !figures.absorbed.contains($0.offset) }.map(\.element)
                    // Small line-shaped "figures" are often text drawn as
                    // outlines (section numbers, headings): read them back.
                    var recovered: [PDFTextRun] = []
                    for region in figures.regions {
                        if case .figure = region.kind,
                           let text = PDFPageExtractor.textInLineShapedRegion(page: page, rect: region.rect, known: item.sizeSample) {
                            recovered += text
                        } else if case .figure(let existing) = region.kind,
                                  embeddedImages(in: region.rect, page: page, images: item.images).count > 0 {
                            // The region is a picture cluster the page draws:
                            // keep each picture, at full resolution, instead
                            // of re-rendering the area.
                            var figure = existing
                            figure.embeddedImages = embeddedImages(in: region.rect, page: page, images: item.images)
                            regions.append(PDFRegion(kind: .figure(figure), rect: region.rect))
                        } else {
                            regions.append(region)
                        }
                    }
                    // Smaller line-shaped ink: kept only if it reads as text.
                    // Scans have no outlined text and plenty of specks.
                    if item.sizesTrusted {
                        for rect in figures.textCandidates {
                            recovered += PDFPageExtractor.textInLineShapedRegion(page: page, rect: rect, known: item.sizeSample) ?? []
                        }
                    }
                    if !recovered.isEmpty {
                        runs += recovered
                        PDFPageExtractor.applyInkWeight(page: page, displaySize: item.size, runs: &runs, sizesTrusted: item.sizesTrusted)
                    }
                }
                // Books mix body sizes (small-print sections, charts): judge
                // headings against this page's own prose when it has enough.
                let sample = item.bodySample.isEmpty ? runs : item.bodySample
                let pageProse = sample.filter { $0.text.count >= 25 }.reduce(0) { $0 + $1.text.count }
                let pageBody = pageProse >= 600 ? PDFLayoutAnalyzer.bodyFontSize(sample) : bodySize
                // Untrusted sizes: no heading by size at all.
                let factor: CGFloat = !item.sizesTrusted ? 100 : (PDFLayoutAnalyzer.sizeIsReliable(runs) ? 1.15 : 1.8)
                var assembled = PDFLayoutAnalyzer.assemblePage(runs: runs, regions: regions, bodyFontSize: pageBody,
                                                               headingSizeFactor: factor)
                if !item.fills.isEmpty {
                    for i in assembled.indices {
                        switch assembled[i].kind {
                        case .table, .figure, .formula, .contents:
                            continue
                        default:
                            assembled[i].backgroundColor = PDFLatticeTables.backgroundFill(
                                for: assembled[i].rect, in: item.fills)
                        }
                    }
                }
                return assembled
            }
            document.pages.append(PDFImportedPage(index: item.index, size: item.size, blocks: blocks, engine: item.engine))
        }
        PDFLayoutAnalyzer.finalize(&document)
        document.margins = measureMargins(document)
        // The PDF's bookmarks, when it has them, are the authority on headings.
        PDFOutlineHeadings.apply(PDFOutlineHeadings.entries(of: pdf), to: &document)

        // 4. Crops: figures, complex tables and formulas get images.
        if options.writeAssets {
            progress("Saving figures…")
            try writeCrops(&document, pdf: pdf, warnings: &warnings)
        }

        // 5. AI for formulas and complex tables (opt-in).
        if let aiTarget {
            try await applyAI(&document, pdf: pdf, target: aiTarget, progress: progress, warnings: &warnings)
        }

        progress("Writing Typst…")
        if !undecodedFonts.isEmpty {
            warnings.append("The document uses the BibleWorks legacy fonts "
                + undecodedFonts.sorted().joined(separator: ", ")
                + ". Text in those fonts has no Unicode mapping, so its characters (transliteration marks, symbols) may be wrong; check anything set in them.")
        }
        return PDFImportResult(document: document,
                               typst: PDFImportEmitter.typst(document),
                               markdown: PDFImportEmitter.markdown(document),
                               json: PDFImportEmitter.json(document),
                               warnings: warnings)
    }

    private struct PageWork {
        var index: Int
        var size: CGSize
        var runs: [PDFTextRun]
        var presetTables: [PDFRegion]
        var engine: PDFPageEngine
        /// False on scans: sizes come from OCR boxes, so headings must not
        /// be judged by size.
        var sizesTrusted = true
        /// Recognised lines, used only to find tables the layout model
        /// missed (Vision document pages, whose text arrives as blocks).
        var tableRuns: [PDFTextRun] = []
        /// Every text run on the page, table cells included, for judging
        /// the body size: in a manual, table text *is* the body text.
        var bodySample: [PDFTextRun] = []
        /// The page's own pictures, read from the content stream, with their
        /// placement rects and bytes.
        var images: [PDFImagePlacement] = []
        /// Filled background rectangles from the content stream (used for
        /// paragraph shading and callout boxes).
        var fills: [PDFLatticeTables.PaintedRect] = []
        var sizeSample: [PDFTextRun] { bodySample.isEmpty ? runs : bodySample }
    }

    // MARK: - Crops

    /// The pictures a figure region holds, chained into one group.
    ///
    /// A drawing is often a cluster: a photo with an arrow image beside it,
    /// a trio of photos with marker boxes on them. The grouping rule is
    /// geometric: a picture joins the group of another picture whose bounds
    /// it touches within a small tolerance (a base pass and a looser one at
    /// three times the distance), and groups a picture bridges are merged.
    /// Pictures that mostly sit inside the region and touch the chain keep
    /// their own bytes — full resolution, one file each — while a vector
    /// chart or a shaded text box (no images at all) is left to the crop
    /// fallback.
    private func embeddedImages(in rect: CGRect, page: PDFPage,
                                images: [PDFImagePlacement]) -> [PDFEmbeddedImage] {
        let members = images.filter { image in
            PDFPageExtractor.insideFraction(image.rect, rect) >= 0.6
        }
        guard !members.isEmpty else { return [] }
        guard members.allSatisfy({ $0.data != nil && !$0.data!.isEmpty }) else {
            // A member whose bytes cannot be read would come out half as a
            // file and half as a crop of the same area: the crop alone keeps
            // the whole cluster honest.
            return []
        }

        // Chain: union-find over placements that touch within tolerance.
        let base: CGFloat = 1.0, loose: CGFloat = 3.0
        var parent = Array(0..<members.count)
        func find(_ i: Int) -> Int {
            var i = i
            while parent[i] != i { parent[i] = parent[parent[i]]; i = parent[i] }
            return i
        }
        func touches(_ a: CGRect, _ b: CGRect, _ tolerance: CGFloat) -> Bool {
            a.insetBy(dx: -tolerance, dy: -tolerance).intersects(b.insetBy(dx: -tolerance, dy: -tolerance))
        }
        for i in members.indices {
            for j in 0..<i where touches(members[i].rect, members[j].rect, base)
                || touches(members[i].rect, members[j].rect, loose) {
                parent[max(find(i), find(j))] = min(find(i), find(j))
            }
        }
        // The group that owns the region's centre is the figure; a stray
        // picture barely clipped by the region's edge stays out.
        let centre = CGPoint(x: rect.midX, y: rect.midY)
        var counts: [Int: Int] = [:]
        for i in members.indices { counts[find(i), default: 0] += 1 }
        guard !counts.isEmpty else { return [] }
        let root: Int
        if let hit = members.firstIndex(where: { $0.rect.contains(centre) }) {
            root = find(hit)
        } else {
            // No member holds the centre: the largest chain is the figure.
            root = counts.max { $0.value < $1.value }!.key
        }
        let group = members.enumerated().filter { find($0.offset) == root }.prefix(64)
        return group.map { image in
            PDFEmbeddedImage(rect: image.element.rect, relativePath: nil,
                             data: image.element.data, isJPEG: image.element.isJPEG)
        }
    }

    /// Removes crops a previous import of the same file wrote, so a re-import
    /// never leaves stale images. Only files matching the importer's own
    /// naming pattern are touched.
    private func removeStaleCrops() {
        let manager = FileManager.default
        guard let names = try? manager.contentsOfDirectory(atPath: assetsDirectory.path) else { return }
        for name in names where name.range(of: #"^p\d+-(figure|table|equation|image)\d+\.(png|jpg)$"#, options: .regularExpression) != nil {
            try? manager.removeItem(at: assetsDirectory.appendingPathComponent(name))
        }
    }

    /// Estimates document margins from the median outer edges of body blocks.
    private func measureMargins(_ document: PDFImportedDocument) -> PDFPageMargins? {
        var lefts: [CGFloat] = []
        var rights: [CGFloat] = []
        var tops: [CGFloat] = []
        var bottoms: [CGFloat] = []
        for page in document.pages where page.size.width > 100 && page.size.height > 100 && !page.blocks.isEmpty {
            let rects = page.blocks.map(\.rect).filter { !$0.isNull && $0.width > 2 && $0.height > 2 }
            guard let minX = rects.map(\.minX).min(),
                  let maxX = rects.map(\.maxX).max(),
                  let minY = rects.map(\.minY).min(),
                  let maxY = rects.map(\.maxY).max() else { continue }
            lefts.append(max(0, minX))
            rights.append(max(0, page.size.width - maxX))
            bottoms.append(max(0, minY))
            tops.append(max(0, page.size.height - maxY))
        }
        guard !lefts.isEmpty else { return nil }
        func clamp(_ values: [CGFloat]) -> CGFloat {
            let sorted = values.sorted()
            let med = sorted[sorted.count / 2]
            return min(max(med, 18), 120)
        }
        return PDFPageMargins(top: clamp(tops), bottom: clamp(bottoms),
                              left: clamp(lefts), right: clamp(rights))
    }

    private func writeCrops(_ document: inout PDFImportedDocument, pdf: PDFDocument, warnings: inout [String]) throws {
        removeStaleCrops()
        var created = false
        extractHeaderLogo(&document, pdf: pdf, created: &created)
        if let header = document.runningHeader {
            // Keep body-band figures out of header-logo detection: only
            // top-band repeating figures (minY >= 78% of page height) qualify.
            _ = header
        }
        for p in document.pages.indices {
            // Writing a page's figures is slow enough to notice on a long
            // book, so Cancel is honoured between pages.
            try Task.checkCancellation()
            let pageIndex = document.pages[p].index
            guard let page = pdf.page(at: pageIndex) else { continue }
            var counters: [String: Int] = [:]

            func fileName(_ kind: String, _ ext: String) -> String {
                counters[kind, default: 0] += 1
                return "p\(pageIndex + 1)-\(kind)\(counters[kind]!).\(ext)"
            }

            /// Writes bytes a page already carries (an embedded picture).
            func save(_ data: Data, kind: String, ext: String) -> String? {
                let name = fileName(kind, ext)
                do {
                    if !created {
                        try FileManager.default.createDirectory(at: assetsDirectory, withIntermediateDirectories: true)
                        created = true
                    }
                    try data.write(to: assetsDirectory.appendingPathComponent(name))
                    return "\(assetsFolderName)/\(name)"
                } catch {
                    warnings.append("Could not save \(name): \(error.localizedDescription)")
                    return nil
                }
            }

            /// Renders a region of the page (vector drawings, page furniture).
            func crop(_ rect: CGRect, kind: String) -> String? {
                let name = fileName(kind, "png")
                let padded = rect.insetBy(dx: -1.5, dy: -1.5)
                    .intersection(CGRect(origin: .zero, size: document.pages[p].size))
                guard !padded.isNull,
                      let image = autoreleasepool(invoking: { PDFPageExtractor.render(page, scale: options.cropScale, region: padded) })
                else { return nil }
                do {
                    if !created {
                        try FileManager.default.createDirectory(at: assetsDirectory, withIntermediateDirectories: true)
                        created = true
                    }
                    try PDFPageExtractor.writePNG(image, to: assetsDirectory.appendingPathComponent(name))
                    return "\(assetsFolderName)/\(name)"
                } catch {
                    warnings.append("Could not save \(name): \(error.localizedDescription)")
                    return nil
                }
            }

            for b in document.pages[p].blocks.indices {
                let block = document.pages[p].blocks[b]
                switch block.content {
                case .figure(var figure):
                    guard options.extractFigures else { continue }
                    // A figure of embedded pictures is saved as those
                    // pictures, not as a render of the area: no resampling,
                    // no page background, no neighbouring ink. With more
                    // than one picture there is no single file, so the
                    // block's path is the fallback crop for size.
                    var savedPaths: [String] = []
                    for index in figure.embeddedImages.indices {
                        guard let data = figure.embeddedImages[index].data else { continue }
                        figure.embeddedImages[index].relativePath = save(
                            data, kind: "figure",
                            ext: figure.embeddedImages[index].isJPEG ? "jpg" : "png")
                        figure.embeddedImages[index].data = nil
                        savedPaths.append(figure.embeddedImages[index].relativePath ?? "")
                    }
                    if savedPaths.count == 1, let only = savedPaths.first, !only.isEmpty {
                        figure.relativePath = only
                    } else if savedPaths.count > 1 {
                        figure.relativePath = crop(block.rect, kind: "figure")
                    } else {
                        figure.relativePath = crop(block.rect, kind: "figure")
                    }
                    document.pages[p].blocks[b].content = .figure(figure)
                case .table(var table):
                    // Pictures inside cells are written for every table, not
                    // only the irregular ones: a photo column is regular by
                    // geometry and irregular only in what it holds.
                    if options.extractFigures {
                        for index in table.cellImages.indices {
                            guard let data = table.cellImages[index].data else { continue }
                            table.cellImages[index].relativePath = save(
                                data, kind: "image",
                                ext: table.cellImages[index].isJPEG ? "jpg" : "png")
                            table.cellImages[index].data = nil
                        }
                    }
                    if table.isComplex {
                        table.imagePath = crop(block.rect, kind: "table")
                    }
                    document.pages[p].blocks[b].content = .table(table)
                case .formula(var formula):
                    formula.imagePath = crop(block.rect, kind: "equation")
                    document.pages[p].blocks[b].content = .formula(formula)
                default:
                    continue
                }
            }
        }
    }

    /// Detects the picture that repeats in the top margin band across pages
    /// (a running header logo), writes it once as `header-logo.png`, sets
    /// `document.runningHeaderLogo`, and removes the figure blocks that hold
    /// it.
    ///
    /// The pictures themselves are the evidence: a logo is an image XObject
    /// drawn at the same place on most pages, so its bytes repeat and its
    /// rectangle repeats. Reading it that way is exact — a blob found in a
    /// render also contains the rule under the heading, so its width drifts
    /// from page to page and the cluster never forms.
    private func extractHeaderLogo(_ document: inout PDFImportedDocument, pdf: PDFDocument, created: inout Bool) {
        guard options.extractFigures, document.pages.count >= 2 else { return }
        let threshold = max(2, (document.pages.count + 1) / 2)

        // Pictures in the top band of each page, grouped by their bytes.
        struct Candidate { var pages: Set<Int>; var rect: CGRect; var image: PDFImagePlacement }
        var groups: [Data: Candidate] = [:]
        for p in document.pages.indices {
            let pageSize = document.pages[p].size
            guard pageSize.height > 0,
                  let page = pdf.page(at: document.pages[p].index) else { continue }
            for image in PDFImages.on(page: page) {
                guard image.rect.minY >= pageSize.height * 0.78,
                      let data = image.data, !data.isEmpty else { continue }
                if var candidate = groups[data] {
                    candidate.pages.insert(p)
                    groups[data] = candidate
                } else {
                    groups[data] = Candidate(pages: [p], rect: image.rect, image: image)
                }
            }
        }
        // The topmost repeating picture is the logo.
        guard let winner = groups.values
            .filter({ $0.pages.count >= threshold })
            .max(by: { a, b in
                if a.pages.count != b.pages.count { return a.pages.count < b.pages.count }
                return a.rect.maxY < b.rect.maxY
            }),
              let data = winner.image.data else {
            extractHeaderLogoFromBlocks(&document, pdf: pdf, created: &created)
            return
        }

        do {
            if !created {
                try FileManager.default.createDirectory(at: assetsDirectory, withIntermediateDirectories: true)
                created = true
            }
            let name = "header-logo.\(winner.image.isJPEG ? "jpg" : "png")"
            try data.write(to: assetsDirectory.appendingPathComponent(name))
            document.runningHeaderLogo = "\(assetsFolderName)/\(name)"
        } catch {
            // If the logo cannot be written, leave the figure blocks intact.
            return
        }
        // Drop any figure block that held the logo: it would otherwise be
        // emitted twice (once in the header, once in the body).
        for p in winner.pages {
            document.pages[p].blocks.removeAll { block in
                block.kind == .figure && block.rect.intersects(winner.rect.insetBy(dx: -4, dy: -4))
            }
        }
    }

    /// Fallback for a logo drawn as vectors (no image XObject): a figure that
    /// repeats at the same place in the top band becomes the header image.
    private func extractHeaderLogoFromBlocks(_ document: inout PDFImportedDocument, pdf: PDFDocument, created: inout Bool) {
        var candidates: [(page: Int, block: Int, rect: CGRect)] = []
        for p in document.pages.indices {
            let pageSize = document.pages[p].size
            guard pageSize.height > 0 else { continue }
            for b in document.pages[p].blocks.indices {
                let block = document.pages[p].blocks[b]
                guard block.kind == .figure, block.rect.minY >= pageSize.height * 0.78 else { continue }
                candidates.append((p, b, block.rect))
            }
        }
        guard candidates.count >= 2 else { return }
        // Group candidates with matching rect (within 12pt).
        var clusters: [[(page: Int, block: Int, rect: CGRect)]] = []
        for cand in candidates {
            if let idx = clusters.firstIndex(where: { group in
                let r = group[0].rect
                return abs(r.minX - cand.rect.minX) < 12 && abs(r.minY - cand.rect.minY) < 12
                    && abs(r.width - cand.rect.width) < 12 && abs(r.height - cand.rect.height) < 12
            }) {
                clusters[idx].append(cand)
            } else {
                clusters.append([cand])
            }
        }
        let threshold = max(2, (document.pages.count + 1) / 2)
        guard let winner = clusters.filter({ Set($0.map(\.page)).count >= threshold })
            .max(by: { $0.count < $1.count }),
              let first = winner.first,
              let pdfPage = pdf.page(at: document.pages[first.page].index) else { return }

        let padded = first.rect.insetBy(dx: -1.5, dy: -1.5)
            .intersection(CGRect(origin: .zero, size: document.pages[first.page].size))
        guard !padded.isNull,
              let image = autoreleasepool(invoking: { PDFPageExtractor.render(pdfPage, scale: options.cropScale, region: padded) })
        else { return }
        do {
            if !created {
                try FileManager.default.createDirectory(at: assetsDirectory, withIntermediateDirectories: true)
                created = true
            }
            let name = "header-logo.png"
            try PDFPageExtractor.writePNG(image, to: assetsDirectory.appendingPathComponent(name))
            document.runningHeaderLogo = "\(assetsFolderName)/\(name)"
        } catch {
            // If the logo cannot be written, leave the figure blocks intact.
            return
        }
        // Remove the duplicate logo figures from every page.
        let toRemove = Dictionary(grouping: winner, by: \.page).mapValues { Set($0.map(\.block)) }
        for (p, blockSet) in toRemove {
            document.pages[p].blocks = document.pages[p].blocks.enumerated()
                .filter { !blockSet.contains($0.offset) }.map(\.element)
        }
    }

    // MARK: - AI

    private enum AIJob: Sendable {
        case formula(page: Int, block: Int, png: Data, hint: String)
        case table(page: Int, block: Int, png: Data, hint: [[String]])
    }

    private enum AIOutcome: Sendable {
        case formula(page: Int, block: Int, latex: String?)
        case table(page: Int, block: Int, rows: [[String]]?)
        case failed(String)
        /// The server was busy or did not answer: stop sending, since more
        /// requests would only queue behind it.
        case unavailable(String)
    }

    private func applyAI(_ document: inout PDFImportedDocument, pdf: PDFDocument, target: PDFImportAI.Target,
                         progress: Progress, warnings: inout [String]) async throws {
        var jobs: [AIJob] = []
        if let header = document.runningHeader {
            // Keep body-band figures out of header-logo detection: only
            // top-band repeating figures (minY >= 78% of page height) qualify.
            _ = header
        }
        for p in document.pages.indices {
            // Rendering every formula and table can take a while on a long
            // book, so Cancel must be able to stop it here too.
            try Task.checkCancellation()
            guard let page = pdf.page(at: document.pages[p].index) else { continue }
            for b in document.pages[p].blocks.indices {
                let block = document.pages[p].blocks[b]
                let region = block.rect.insetBy(dx: -4, dy: -4)
                switch block.content {
                case .formula(let formula):
                    if let image = PDFPageExtractor.render(page, scale: 3, region: region), let png = PDFPageExtractor.pngData(image) {
                        jobs.append(.formula(page: p, block: b, png: png, hint: formula.sourceText))
                    }
                case .table(let table) where table.isComplex:
                    if let image = PDFPageExtractor.render(page, scale: 2.5, region: region), let png = PDFPageExtractor.pngData(image) {
                        jobs.append(.table(page: p, block: b, png: png, hint: table.rows))
                    }
                default:
                    continue
                }
            }
        }
        guard !jobs.isEmpty else { return }

        var outcomes: [AIOutcome] = []
        let total = jobs.count
        var finished = 0
        // Local servers often handle one request at a time: send one at a
        // time, so the import never queues several requests behind the chat.
        let concurrency = target.isLocal ? 1 : max(1, options.aiConcurrency)
        var stoppedBecause: String?
        try await withThrowingTaskGroup(of: AIOutcome.self) { group in
            var next = 0
            func enqueue() {
                guard next < jobs.count, stoppedBecause == nil else { return }
                let job = jobs[next]
                next += 1
                group.addTask { try await Self.perform(job, target: target) }
            }
            for _ in 0..<min(concurrency, jobs.count) { enqueue() }
            while let outcome = try await group.next() {
                // Cancel Import cancels the parent task; stop sending and let
                // the group wind down instead of working through the queue.
                try Task.checkCancellation()
                outcomes.append(outcome)
                finished += 1
                if case .unavailable(let reason) = outcome, stoppedBecause == nil {
                    stoppedBecause = reason
                    progress("AI unavailable — keeping the remaining items as images…")
                } else {
                    progress("AI: \(finished) of \(total) formulas and tables…")
                }
                enqueue()
            }
        }

        let converter = LatexToTypst()
        var failures = 0
        var firstError: String?
        for outcome in outcomes {
            try Task.checkCancellation()
            switch outcome {
            case .formula(let p, let b, let latex):
                guard let latex, case .formula(var formula) = document.pages[p].blocks[b].content else { failures += 1; continue }
                guard let typst = converter.convert(latex) else { failures += 1; continue }
                formula.latex = latex
                formula.typst = typst
                formula.source = .ai
                document.pages[p].blocks[b].content = .formula(formula)
            case .table(let p, let b, let rows):
                guard let rows, case .table(var table) = document.pages[p].blocks[b].content else { failures += 1; continue }
                table.rows = rows
                table.headerRows = 1
                table.source = .ai
                document.pages[p].blocks[b].content = .table(table)
            case .failed(let message), .unavailable(let message):
                failures += 1
                if firstError == nil { firstError = message }
            }
        }
        if let stoppedBecause {
            let notTried = total - outcomes.count
            warnings.append("\(stoppedBecause) The import stopped using AI so it would not wait in the model's queue; "
                + "\(failures + notTried) of \(total) formulas and tables are kept as images. Run the import again when the model is free.")
        } else if failures > 0 {
            var message = "AI could not transcribe \(failures) of \(total) items; they are kept as images."
            if let firstError { message += " First error: \(firstError)" }
            warnings.append(message)
        }
    }

    private static func perform(_ job: AIJob, target: PDFImportAI.Target) async throws -> AIOutcome {
        do {
            switch job {
            case .formula(let p, let b, let png, let hint):
                return .formula(page: p, block: b, latex: try await PDFImportAI.transcribeFormula(png, hint: hint, target: target))
            case .table(let p, let b, let png, let hint):
                return .table(page: p, block: b, rows: try await PDFImportAI.transcribeTable(png, hint: hint, target: target))
            }
        } catch let error as PDFImportAI.ServerError {
            return .unavailable(error.localizedDescription)
        } catch is CancellationError {
            // A cancelled request is not a failure to report: let the import
            // stop.
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            return .failed(error.localizedDescription)
        }
    }
}

// MARK: - LaTeX → Typst

/// Converts LaTeX math to Typst math with the bundled `tex2typst` (the same
/// converter the equation editor uses), run headless in JavaScriptCore.
/// Falls back to the LyX importer's converter if the script is unavailable.
final class LatexToTypst {
    private lazy var context: JSContext? = {
        guard let url = ModuleResources.main.url(forResource: "tex2typst.min", withExtension: "js")
                ?? ModuleResources.main.url(forResource: "tex2typst.min", withExtension: "js", subdirectory: "Vendor")
                ?? Bundle.main.url(forResource: "tex2typst.min", withExtension: "js"),
              let script = try? String(contentsOf: url, encoding: .utf8),
              let context = JSContext() else { return nil }
        context.evaluateScript("var window = this;")
        context.evaluateScript(script)
        guard context.objectForKeyedSubscript("tex2typst")?.isUndefined == false else { return nil }
        return context
    }()

    func convert(_ latex: String) -> String? {
        if let context {
            context.exception = nil
            let result = context.objectForKeyedSubscript("tex2typst")?.call(withArguments: [latex])
            if context.exception == nil, let text = result?.toString(), result?.isString == true {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty, PDFImportAI.isBalanced(trimmed) { return trimmed }
            }
        }
        let fallback = LyxToTypstConverter.convertLatexMathToTypst(latex).trimmingCharacters(in: .whitespacesAndNewlines)
        return fallback.isEmpty ? nil : fallback
    }
}
