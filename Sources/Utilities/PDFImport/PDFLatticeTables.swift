import Foundation
import PDFKit

/// Ruled ("lattice") tables, rebuilt from the lines that draw them.
///
/// Manuals, specifications, forms and invoices draw every cell border. Those
/// lines carry the whole structure — including merged cells — so this reads
/// them directly instead of guessing columns from text alignment:
///
/// 1. Extract thin horizontal/vertical rules from the PDF content stream and
///    supplement with a rendered-bitmap scan for non-vector/rasterized rules.
/// 2. Coalesce touching collinear segments, plane-subdivide at 2D crossings,
///    and flood-fill grid cells across absent internal edges into sealed rooms.
/// 3. Cluster adjacent rooms into separate tables, prune hairline slivers,
///    and assign words to cells with bounded overflow and best-fit overlap.
enum PDFLatticeTables {

    struct Line: Equatable {
        /// The fixed coordinate (y for horizontal, x for vertical), in points.
        var position: CGFloat
        /// Extent along the line, in points.
        var start: CGFloat
        var end: CGFloat
        /// Stroke width in points, when known from the content stream.
        var strokeWidth: CGFloat = 0
        /// Stroke colour ("#RRGGBB"), nil for black or unknown.
        var color: String? = nil
    }

    struct PaintedRect: Sendable, Equatable {
        enum Style: Sendable, Equatable { case filled, stroked }
        var style: Style
        var rect: CGRect
        var color: String?
        var strokeWidth: CGFloat
    }

    struct Rulings {
        var horizontal: [Line] = []
        var vertical: [Line] = []
        /// Filled rectangles captured from the page content stream (used for
        /// table cell shading and paragraph background fills).
        var fills: [PaintedRect] = []
        var isEmpty: Bool { horizontal.isEmpty || vertical.isEmpty }
    }

    // MARK: - Ruling Lines

    /// Long thin ink runs on the page. Combines exact vector rules from the
    /// content stream with rendered bitmap runs (for scanned or complex-path
    /// borders). Glyph strokes are short, so a minimum length (15 pt across,
    /// 10 pt down) leaves only drawn rules.
    static func rulings(page: PDFPage, displaySize: CGSize) -> Rulings {
        let vector = vectorRulings(page: page)
        let bitmap = bitmapRulings(page: page, displaySize: displaySize)
        if vector.horizontal.isEmpty && vector.vertical.isEmpty {
            return bitmap
        }
        // Merge bitmap rules that are not already represented by a vector rule
        // within 2pt on the same coordinate and overlapping span.
        var h = vector.horizontal
        for b in bitmap.horizontal {
            let covered = vector.horizontal.contains { v in
                abs(v.position - b.position) <= 2.5 && min(v.end, b.end) - max(v.start, b.start) > (b.end - b.start) * 0.5
            }
            if !covered { h.append(b) }
        }
        var v = vector.vertical
        for b in bitmap.vertical {
            let covered = vector.vertical.contains { vec in
                abs(vec.position - b.position) <= 2.5 && min(vec.end, b.end) - max(vec.start, b.start) > (b.end - b.start) * 0.5
            }
            if !covered { v.append(b) }
        }
        return Rulings(horizontal: h, vertical: v, fills: vector.fills)
    }

    /// Returns the dominant non-white fill colour ("#RRGGBB") covering at
    /// least 60% of `rect`, or `nil` when none qualifies.
    static func backgroundFill(for rect: CGRect, in fills: [PaintedRect]) -> String? {
        let area = rect.width * rect.height
        guard area > 0 else { return nil }
        var best: (color: String, coverage: CGFloat)?
        for fill in fills where fill.style == .filled && fill.rect.width > 3 && fill.rect.height > 3 {
            guard let color = fill.color, color != "#FFFFFF" else { continue }
            let overlap = fill.rect.intersection(rect)
            guard !overlap.isNull else { continue }
            let coverage = (overlap.width * overlap.height) / area
            if coverage >= 0.6, coverage > (best?.coverage ?? 0) {
                best = (color, coverage)
            }
        }
        return best?.color
    }

    /// Extracts thin horizontal/vertical rules and filled background rects
    /// directly from PDF vector path and colour operators.
    private static func vectorRulings(page: PDFPage) -> Rulings {
        guard let pageRef = page.pageRef else { return Rulings() }
        let content = CGPDFContentStreamCreateWithPage(pageRef)
        defer { CGPDFContentStreamRelease(content) }

        let state = PathScanState(display: page.transform(for: .cropBox))
        let table = CGPDFOperatorTableCreate()!
        defer { CGPDFOperatorTableRelease(table) }

        CGPDFOperatorTableSetCallback(table, "q", pathOpSave)
        CGPDFOperatorTableSetCallback(table, "Q", pathOpRestore)
        CGPDFOperatorTableSetCallback(table, "cm", pathOpConcat)
        CGPDFOperatorTableSetCallback(table, "w", pathOpLineWidth)
        CGPDFOperatorTableSetCallback(table, "rg", pathOpFillRGB)
        CGPDFOperatorTableSetCallback(table, "RG", pathOpStrokeRGB)
        CGPDFOperatorTableSetCallback(table, "g", pathOpFillGray)
        CGPDFOperatorTableSetCallback(table, "G", pathOpStrokeGray)
        CGPDFOperatorTableSetCallback(table, "k", pathOpFillCMYK)
        CGPDFOperatorTableSetCallback(table, "K", pathOpStrokeCMYK)
        CGPDFOperatorTableSetCallback(table, "sc", pathOpFillSC)
        CGPDFOperatorTableSetCallback(table, "scn", pathOpFillSC)
        CGPDFOperatorTableSetCallback(table, "SC", pathOpStrokeSC)
        CGPDFOperatorTableSetCallback(table, "SCN", pathOpStrokeSC)
        CGPDFOperatorTableSetCallback(table, "re", pathOpRect)
        CGPDFOperatorTableSetCallback(table, "m", pathOpMoveTo)
        CGPDFOperatorTableSetCallback(table, "l", pathOpLineTo)
        CGPDFOperatorTableSetCallback(table, "h", pathOpClosePath)
        CGPDFOperatorTableSetCallback(table, "f", pathOpFill)
        CGPDFOperatorTableSetCallback(table, "F", pathOpFill)
        CGPDFOperatorTableSetCallback(table, "f*", pathOpFill)
        CGPDFOperatorTableSetCallback(table, "S", pathOpStroke)
        CGPDFOperatorTableSetCallback(table, "s", pathOpStroke)
        CGPDFOperatorTableSetCallback(table, "B", pathOpFillAndStroke)
        CGPDFOperatorTableSetCallback(table, "B*", pathOpFillAndStroke)
        CGPDFOperatorTableSetCallback(table, "b", pathOpFillAndStroke)
        CGPDFOperatorTableSetCallback(table, "b*", pathOpFillAndStroke)

        let scanner = CGPDFScannerCreate(content, table, Unmanaged.passUnretained(state).toOpaque())
        CGPDFScannerScan(scanner)
        CGPDFScannerRelease(scanner)

        var h: [Line] = []
        var v: [Line] = []
        var fills: [PaintedRect] = []
        for path in state.paths {
            let rect = path.rect
            if rect.height <= 3.0 && rect.width >= 15 {
                let width = path.style == .filled ? rect.height : path.strokeWidth
                h.append(Line(position: rect.midY, start: rect.minX, end: rect.maxX,
                              strokeWidth: width, color: path.color))
            } else if rect.width <= 3.0 && rect.height >= 10 {
                let width = path.style == .filled ? rect.width : path.strokeWidth
                v.append(Line(position: rect.midX, start: rect.minY, end: rect.maxY,
                              strokeWidth: width, color: path.color))
            } else if path.style == .filled && rect.width > 3.0 && rect.height > 3.0 {
                fills.append(path)
            }
        }
        return Rulings(horizontal: h, vertical: v, fills: fills)
    }

    private static func bitmapRulings(page: PDFPage, displaySize: CGSize) -> Rulings {
        let scale: CGFloat = 2
        let width = Int(displaySize.width * scale), height = Int(displaySize.height * scale)
        guard width > 0, height > 0, width * height < 30_000_000,
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
        else { return Rulings() }
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.scaleBy(x: scale, y: scale)
        page.draw(with: .cropBox, to: context)
        guard let data = context.data?.assumingMemoryBound(to: UInt8.self) else { return Rulings() }
        let dark: UInt8 = 100

        var horizontal: [(y: Int, x0: Int, x1: Int)] = []
        let minAcross = Int(15 * scale)
        for y in 0..<height {
            let base = y * width
            var start = -1
            for x in 0...width {
                let isDark = x < width && data[base + x] < dark
                if isDark { if start < 0 { start = x } } else if start >= 0 {
                    if x - start >= minAcross { horizontal.append((y, start, x - 1)) }
                    start = -1
                }
            }
        }
        var vertical: [(x: Int, y0: Int, y1: Int)] = []
        let minDown = Int(10 * scale)
        var openSince = [Int](repeating: -1, count: width)
        for y in 0...height {
            let base = y * width
            for x in 0..<width {
                let isDark = y < height && data[base + x] < dark
                if isDark {
                    if openSince[x] < 0 { openSince[x] = y }
                } else if openSince[x] >= 0 {
                    if y - openSince[x] >= minDown { vertical.append((x, openSince[x], y - 1)) }
                    openSince[x] = -1
                }
            }
        }

        let h = merge(horizontal.map { (Int($0.y), $0.x0, $0.x1) }).map {
            Line(position: displaySize.height - CGFloat($0.position) / scale,
                 start: CGFloat($0.start) / scale, end: CGFloat($0.end + 1) / scale)
        }
        let v = merge(vertical.map { (Int($0.x), $0.y0, $0.y1) }).map {
            Line(position: CGFloat($0.position) / scale,
                 start: displaySize.height - CGFloat($0.end + 1) / scale, end: displaySize.height - CGFloat($0.start) / scale)
        }
        return Rulings(horizontal: h, vertical: v)
    }

    /// Joins segments on neighbouring pixel lines that overlap.
    private static func merge(_ segments: [(Int, Int, Int)]) -> [(position: CGFloat, start: Int, end: Int)] {
        var lines: [(first: Int, last: Int, start: Int, end: Int)] = []
        for (position, start, end) in segments.sorted(by: { $0.0 < $1.0 }) {
            if let i = lines.lastIndex(where: { position - $0.last <= 2 && min($0.end, end) - max($0.start, start) > (end - start) / 2 }) {
                lines[i].last = position
                lines[i].start = min(lines[i].start, start)
                lines[i].end = max(lines[i].end, end)
            } else {
                lines.append((position, position, start, end))
            }
        }
        return lines.map { (CGFloat($0.first + $0.last) / 2, $0.start, $0.end) }
    }

    // MARK: - Closure-Based Table Detection

    struct Detection {
        var regions: [PDFRegion]
        var consumed: Set<Int>
    }

    private struct Room {
        var r0: Int
        var r1: Int
        var c0: Int
        var c1: Int
    }

    private struct Grid {
        var rowYs: [CGFloat]   // top-down (y-up space)
        var colXs: [CGFloat]   // left-right
        var hasH: [[Bool]]     // [nR+1][nC]
        var hasV: [[Bool]]     // [nR][nC+1]
        var nR: Int
        var nC: Int
    }

    /// Tables from touching rules, with words assigned to their cells.
    ///
    /// `images` are the page's pictures with their placement rectangles; any
    /// that fall inside a cell become that cell's content, so a photo column
    /// keeps its pictures instead of losing them.
    static func tables(from rulings: Rulings, runs: [PDFTextRun],
                       images: [PDFImagePlacement] = []) -> Detection {
        guard !rulings.isEmpty else { return Detection(regions: [], consumed: []) }

        // Close any open 1-horizontal-rule frames (cut by page break) before coalescing.
        let augmented = closeOpenFrames(rulings)
        let hs = coalesceLines(augmented.horizontal)
        let vs = coalesceLines(augmented.vertical)
        guard hs.count >= 2, vs.count >= 2, let grid = makeGrid(hs: hs, vs: vs) else {
            return Detection(regions: [], consumed: [])
        }

        // Flood every grid cell across absent internal edges to form rooms.
        var roomId = Array(repeating: Array(repeating: -1, count: grid.nC), count: grid.nR)
        var rooms: [Room] = []
        for b in 0..<grid.nR {
            for c in 0..<grid.nC {
                guard roomId[b][c] == -1 else { continue }
                let id = rooms.count
                var stack: [(Int, Int)] = [(b, c)]
                roomId[b][c] = id
                var room = Room(r0: b, r1: b, c0: c, c1: c)
                while let (cr, cc) = stack.popLast() {
                    room.r0 = min(room.r0, cr); room.r1 = max(room.r1, cr)
                    room.c0 = min(room.c0, cc); room.c1 = max(room.c1, cc)
                    if cr > 0, roomId[cr - 1][cc] == -1, !grid.hasH[cr][cc] {
                        roomId[cr - 1][cc] = id; stack.append((cr - 1, cc))
                    }
                    if cr + 1 < grid.nR, roomId[cr + 1][cc] == -1, !grid.hasH[cr + 1][cc] {
                        roomId[cr + 1][cc] = id; stack.append((cr + 1, cc))
                    }
                    if cc > 0, roomId[cr][cc - 1] == -1, !grid.hasV[cr][cc] {
                        roomId[cr][cc - 1] = id; stack.append((cr, cc - 1))
                    }
                    if cc + 1 < grid.nC, roomId[cr][cc + 1] == -1, !grid.hasV[cr][cc + 1] {
                        roomId[cr][cc + 1] = id; stack.append((cr, cc + 1))
                    }
                }
                rooms.append(room)
            }
        }

        // Keep only fully-enclosed rooms: every exterior edge must be a drawn wall.
        let sealed = rooms.filter { isSealed($0, grid: grid) }
        guard !sealed.isEmpty else { return Detection(regions: [], consumed: []) }

        // Cluster rooms by grid-edge adjacency (corner-touching boxes stay separate).
        var parent = Array(0..<sealed.count)
        func find(_ i: Int) -> Int {
            var i = i
            while parent[i] != i { parent[i] = parent[parent[i]]; i = parent[i] }
            return i
        }
        func union(_ a: Int, _ b: Int) {
            let ra = find(a), rb = find(b)
            if ra != rb { parent[rb] = ra }
        }
        func touches(_ a: Room, _ b: Room) -> Bool {
            if a.r1 + 1 == b.r0 || b.r1 + 1 == a.r0 {
                if max(a.c0, b.c0) <= min(a.c1, b.c1) { return true }
            }
            if a.c1 + 1 == b.c0 || b.c1 + 1 == a.c0 {
                if max(a.r0, b.r0) <= min(a.r1, b.r1) { return true }
            }
            return false
        }
        for i in 0..<sealed.count {
            for j in (i + 1)..<sealed.count where touches(sealed[i], sealed[j]) {
                union(i, j)
            }
        }

        var grouped: [Int: [Room]] = [:]
        for (i, room) in sealed.enumerated() {
            grouped[find(i), default: []].append(room)
        }

        var regions: [PDFRegion] = []
        var consumed = Set<Int>()
        for root in grouped.keys.sorted() {
            guard let clusterRooms = grouped[root] else { continue }
            if clusterRooms.count == 1 {
                let rect = roomRect(clusterRooms[0], grid: grid)
                if rect.width >= 40, rect.height >= 16,
                   let code = codeFrame(rect, runs: runs, consumed: &consumed) {
                    regions.append(code)
                }
                continue
            }
            if let table = compactAndBuild(rooms: clusterRooms, grid: grid, runs: runs,
                                           images: images, fills: rulings.fills,
                                           rulings: rulings, consumed: &consumed) {
                regions.append(table)
            }
        }
        regions.sort { $0.rect.minY > $1.rect.minY }
        return Detection(regions: regions, consumed: consumed)
    }

    private static func closeOpenFrames(_ rulings: Rulings) -> Rulings {
        let h = rulings.horizontal, v = rulings.vertical
        let tolerance: CGFloat = 2
        var parent = Array(0..<(h.count + v.count))
        func find(_ i: Int) -> Int { var i = i; while parent[i] != i { parent[i] = parent[parent[i]]; i = parent[i] }; return i }
        for (i, hl) in h.enumerated() {
            for (j, vl) in v.enumerated()
            where vl.position >= hl.start - tolerance && vl.position <= hl.end + tolerance
                && hl.position >= vl.start - tolerance && hl.position <= vl.end + tolerance {
                parent[find(i)] = find(h.count + j)
            }
        }
        var clusters: [Int: (h: [Line], v: [Line])] = [:]
        for i in h.indices { clusters[find(i), default: ([], [])].h.append(h[i]) }
        for j in v.indices { clusters[find(h.count + j), default: ([], [])].v.append(v[j]) }

        var outH = h
        for cluster in clusters.values where cluster.v.count >= 2 && cluster.h.count == 1 {
            if let rule = cluster.h.first {
                let top = cluster.v.map(\.end).max()!, bottom = cluster.v.map(\.start).min()!
                let missing = abs(rule.position - top) < abs(rule.position - bottom) ? bottom : top
                if abs(missing - rule.position) >= 16 {
                    outH.append(Line(position: missing, start: rule.start, end: rule.end))
                }
            }
        }
        return Rulings(horizontal: outH, vertical: v)
    }

    /// Merge collinear segments that share the same fixed coordinate (within 1pt)
    /// and touch or overlap end-to-end (gap <= 1pt).
    private static func coalesceLines(_ lines: [Line]) -> [Line] {
        guard !lines.isEmpty else { return lines }
        var buckets: [(pos: CGFloat, items: [Line])] = []
        for line in lines.sorted(by: { $0.position < $1.position }) {
            if let idx = buckets.lastIndex(where: { abs($0.pos - line.position) < 1.0 }) {
                buckets[idx].items.append(line)
            } else {
                buckets.append((line.position, [line]))
            }
        }
        var out: [Line] = []
        for bucket in buckets {
            let sorted = bucket.items.sorted { $0.start < $1.start }
            var cur = sorted[0]
            for next in sorted.dropFirst() {
                if next.start <= cur.end + 1.0 {
                    cur = Line(position: cur.position, start: cur.start, end: max(cur.end, next.end))
                } else {
                    out.append(cur)
                    cur = next
                }
            }
            out.append(cur)
        }
        return out
    }

    private static func makeGrid(hs: [Line], vs: [Line]) -> Grid? {
        // Plane subdivision: cut walls at true 2D crossing points so edge
        // presence comes from real wall segments, not other tables' edges.
        var splitH: [Line] = []
        for h in hs {
            let cuts = vs.filter {
                $0.position > h.start + 1.0 && $0.position < h.end - 1.0
                    && $0.start <= h.position + 1.0 && $0.end >= h.position - 1.0
            }.map(\.position).sorted()
            if cuts.isEmpty { splitH.append(h); continue }
            var prev = h.start
            for x in cuts { splitH.append(Line(position: h.position, start: prev, end: x)); prev = x }
            splitH.append(Line(position: h.position, start: prev, end: h.end))
        }
        var splitV: [Line] = []
        for v in vs {
            let cuts = hs.filter {
                $0.position > v.start + 1.0 && $0.position < v.end - 1.0
                    && $0.start <= v.position + 1.0 && $0.end >= v.position - 1.0
            }.map(\.position).sorted(by: >)
            if cuts.isEmpty { splitV.append(v); continue }
            var prev = v.end
            for y in cuts { splitV.append(Line(position: v.position, start: y, end: prev)); prev = y }
            splitV.append(Line(position: v.position, start: v.start, end: prev))
        }

        func tiers(_ values: [CGFloat], tol: CGFloat = 1.5) -> [CGFloat] {
            let sorted = values.sorted()
            var out: [CGFloat] = []
            var idx = 0
            while idx < sorted.count {
                let seed = sorted[idx]
                var acc: [CGFloat] = []
                var j = idx
                while j < sorted.count, sorted[j] - seed <= tol {
                    acc.append(sorted[j]); j += 1
                }
                out.append(acc.reduce(0, +) / CGFloat(acc.count))
                idx = j
            }
            return out
        }

        func mergeTiers(_ raw: [CGFloat]) -> [CGFloat] {
            var out: [CGFloat] = []
            var i = 0
            while i < raw.count {
                if i + 1 < raw.count, abs(raw[i + 1] - raw[i]) < 5.0 {
                    out.append((raw[i] + raw[i + 1]) / 2)
                    i += 2
                } else {
                    out.append(raw[i])
                    i += 1
                }
            }
            return out
        }

        func nearestTier(_ v: CGFloat, in tierList: [CGFloat], tol: CGFloat) -> Int {
            var best = -1
            var bestDist = tol
            for (i, t) in tierList.enumerated() {
                let d = abs(t - v)
                if d <= bestDist { bestDist = d; best = i }
            }
            return best
        }

        let colXs = tiers(vs.map(\.position)).sorted(by: <)
        let rowYs = mergeTiers(tiers(hs.map(\.position)).sorted(by: >))
        let nR = rowYs.count - 1
        let nC = colXs.count - 1
        guard nR >= 1, nC >= 1 else { return nil }

        var hasH = Array(repeating: Array(repeating: false, count: nC), count: nR + 1)
        var hasV = Array(repeating: Array(repeating: false, count: nC + 1), count: nR)
        for h in splitH {
            let b = nearestTier(h.position, in: rowYs, tol: 2.5)
            guard b >= 0 else { continue }
            for c in 0..<nC where h.start <= colXs[c] + 2.5 && h.end >= colXs[c + 1] - 2.5 {
                hasH[b][c] = true
            }
        }
        for v in splitV {
            let c = nearestTier(v.position, in: colXs, tol: 2.5)
            guard c >= 0 else { continue }
            for b in 0..<nR {
                let yTop = rowYs[b], yBottom = rowYs[b + 1]
                if v.start <= yBottom + 2.5 && v.end >= yTop - 2.5 {
                    hasV[b][c] = true
                }
            }
        }
        return Grid(rowYs: rowYs, colXs: colXs, hasH: hasH, hasV: hasV, nR: nR, nC: nC)
    }

    private static func isSealed(_ room: Room, grid: Grid) -> Bool {
        for r in room.r0...room.r1 {
            for c in room.c0...room.c1 {
                if r == 0 || !(r - 1 >= room.r0 && r - 1 <= room.r1 && c >= room.c0 && c <= room.c1) {
                    if !grid.hasH[r][c] { return false }
                }
                if r == grid.nR - 1 || !(r + 1 >= room.r0 && r + 1 <= room.r1 && c >= room.c0 && c <= room.c1) {
                    if !grid.hasH[r + 1][c] { return false }
                }
                if c == 0 || !(r >= room.r0 && r <= room.r1 && c - 1 >= room.c0 && c - 1 <= room.c1) {
                    if !grid.hasV[r][c] { return false }
                }
                if c == grid.nC - 1 || !(r >= room.r0 && r <= room.r1 && c + 1 >= room.c0 && c + 1 <= room.c1) {
                    if !grid.hasV[r][c + 1] { return false }
                }
            }
        }
        return true
    }

    private static func roomRect(_ room: Room, grid: Grid) -> CGRect {
        let x0 = grid.colXs[room.c0], x1 = grid.colXs[room.c1 + 1]
        let yTop = grid.rowYs[room.r0], yBottom = grid.rowYs[room.r1 + 1]
        return CGRect(x: x0, y: yBottom, width: x1 - x0, height: yTop - yBottom)
    }

    private static func compactAndBuild(rooms roomsIn: [Room], grid: Grid, runs: [PDFTextRun],
                                        images: [PDFImagePlacement],
                                        fills: [PaintedRect] = [],
                                        rulings: Rulings = Rulings(),
                                        consumed: inout Set<Int>) -> PDFRegion? {
        var rooms = roomsIn
        var bandBounds = Set<Int>(), colBounds = Set<Int>()
        for room in rooms {
            bandBounds.insert(room.r0); bandBounds.insert(room.r1 + 1)
            colBounds.insert(room.c0); colBounds.insert(room.c1 + 1)
        }
        let bandList = bandBounds.sorted { grid.rowYs[$0] > grid.rowYs[$1] }
        var colList = colBounds.sorted { grid.colXs[$0] < grid.colXs[$1] }
        guard bandList.count >= 2, colList.count >= 2 else { return nil }

        // Prune hairline sliver columns (< 4pt) per cluster.
        var guardCount = 0
        while guardCount < 32 {
            guardCount += 1
            var hairlineP = -1
            for p in 0..<(colList.count - 1) {
                if grid.colXs[colList[p + 1]] - grid.colXs[colList[p]] < 4.0 {
                    hairlineP = p; break
                }
            }
            guard hairlineP >= 0 else { break }
            if hairlineP == 0 {
                let removed = colList[1]
                if colList.count > 2 {
                    let nextAfter = colList[2]
                    for ri in rooms.indices {
                        if rooms[ri].c0 == removed { rooms[ri].c0 = colList[0] }
                        if rooms[ri].c1 + 1 == removed { rooms[ri].c1 = nextAfter - 1 }
                    }
                }
                colList.remove(at: 1)
            } else {
                let removed = colList[hairlineP]
                let nextBoundary = colList[hairlineP + 1]
                for ri in rooms.indices {
                    if rooms[ri].c0 == removed { rooms[ri].c0 = nextBoundary }
                    if rooms[ri].c1 + 1 == removed { rooms[ri].c1 = nextBoundary - 1 }
                }
                colList.remove(at: hairlineP)
            }
        }

        let localRowYs = bandList.map { grid.rowYs[$0] }
        let localColXs = colList.map { grid.colXs[$0] }
        let bandMap = Dictionary(uniqueKeysWithValues: bandList.enumerated().map { ($1, $0) })
        let colMap = Dictionary(uniqueKeysWithValues: colList.enumerated().map { ($1, $0) })

        var localRooms: [Room] = []
        for room in rooms {
            guard let rT = bandMap[room.r0], let rB = bandMap[room.r1 + 1],
                  let cL = colMap[room.c0], let cR = colMap[room.c1 + 1],
                  rB > rT, cR > cL else { continue }
            localRooms.append(Room(r0: rT, r1: rB, c0: cL, c1: cR))
        }

        let rowCount = localRowYs.count - 1
        let colCount = localColXs.count - 1
        guard rowCount >= 1, colCount >= 1, !localRooms.isEmpty else { return nil }

        let rect = CGRect(x: localColXs.first!, y: localRowYs.last!,
                          width: localColXs.last! - localColXs.first!,
                          height: localRowYs.first! - localRowYs.last!)
        guard rect.width >= 40, rect.height >= 16 else { return nil }

        let cellRects: [CGRect] = localRooms.map { r in
            CGRect(x: localColXs[r.c0], y: localRowYs[r.r1],
                   width: localColXs[r.c1] - localColXs[r.c0],
                   height: localRowYs[r.r0] - localRowYs[r.r1])
        }

        // Assign text runs to rooms using best-fit containment with tolerance,
        // then majority-overlap fallback.
        var roomRunIndices = Array(repeating: [Int](), count: localRooms.count)
        var used = Set<Int>()
        for runIdx in runs.indices where !consumed.contains(runIdx) {
            let run = runs[runIdx]
            let rRect = run.rect
            let tol = max(run.fontSize, 4) / 3.0

            var best = -1
            var bestArea: CGFloat = 0
            for (i, cRect) in cellRects.enumerated() {
                let overflowAllow = max(tol, cRect.width * 0.35)
                guard rRect.minX >= cRect.minX - tol,
                      rRect.maxX <= cRect.maxX + overflowAllow,
                      rRect.minY >= cRect.minY - tol,
                      rRect.maxY <= cRect.maxY + tol else { continue }
                let inter = cRect.intersection(rRect)
                let area = inter.isNull ? 0 : inter.width * inter.height
                if area > bestArea { bestArea = area; best = i }
            }
            if best >= 0 {
                roomRunIndices[best].append(runIdx)
                used.insert(runIdx)
                continue
            }

            var best2 = -1
            var bestArea2: CGFloat = 0
            for (i, cRect) in cellRects.enumerated() {
                let inter = cRect.intersection(rRect)
                guard !inter.isNull else { continue }
                let area = inter.width * inter.height
                if area > bestArea2 { bestArea2 = area; best2 = i }
            }
            let rArea = max(rRect.width * rRect.height, 1)
            if best2 >= 0, bestArea2 >= 0.4 * rArea {
                roomRunIndices[best2].append(runIdx)
                used.insert(runIdx)
            }
        }

        var tableGrid = Array(repeating: Array(repeating: "", count: colCount), count: rowCount)
        var cellSpans: [String: [PDFStyledSpan]] = [:]
        var spans: [PDFCellSpan] = []
        var headerBold = true
        var headerHasText = false

        for (i, room) in localRooms.enumerated() {
            let words = roomRunIndices[i].map { runs[$0] }
            let orderedWords: [PDFTextRun]
            let lines: [String]
            if words.allSatisfy({ $0.textOrder != nil }) {
                orderedWords = words.sorted { $0.textOrder! < $1.textOrder! }
                lines = orderedWords.map(\.text)
            } else {
                let grouped = PDFLayoutAnalyzer.groupIntoRows(words)
                orderedWords = grouped.flatMap { row in row.members.map { words[$0] } }
                lines = grouped.map { row in
                    row.members.map { words[$0].text }.joined(separator: " ")
                }
            }
            let plainText = PDFLayoutAnalyzer.joinLines(lines)
            tableGrid[room.r0][room.c0] = plainText
            if orderedWords.contains(where: \.hasStyle) {
                var built: [PDFStyledSpan] = []
                for (wIdx, word) in orderedWords.enumerated() {
                    let trimmed = word.text
                        .replacingOccurrences(of: "\u{FFFC}", with: "")
                        .replacingOccurrences(of: "\u{FFFE}", with: "")
                        .replacingOccurrences(of: "\u{FFFF}", with: "")
                        .trimmingCharacters(in: .whitespaces)
                    guard !trimmed.isEmpty else { continue }
                    var span = PDFStyledSpan(text: trimmed)
                    span.isBold = word.isBold
                    span.isItalic = word.isItalic
                    span.isMonospace = word.isMonospace
                    span.script = word.script
                    span.color = word.color
                    span.fontName = word.fontName
                    span.link = word.link
                    let space = !built.isEmpty && wIdx > 0 ? " " : ""
                    if let last = built.last, last.sameStyle(as: span) {
                        built[built.count - 1].text += space + trimmed
                    } else {
                        span.text = space + trimmed
                        built.append(span)
                    }
                }
                if built.contains(where: { !$0.isPlain }) {
                    let joined = built.map(\.text).joined()
                    let normJoined = joined.split(whereSeparator: \.isWhitespace).joined(separator: " ")
                    let normPlain = plainText.split(whereSeparator: \.isWhitespace).joined(separator: " ")
                    if normJoined == normPlain {
                        cellSpans["\(room.r0),\(room.c0)"] = built
                    }
                }
            }
            let rowSpan = room.r1 - room.r0
            let colSpan = room.c1 - room.c0
            if rowSpan > 1 || colSpan > 1 {
                spans.append(PDFCellSpan(row: room.r0, column: room.c0, rowSpan: rowSpan, columnSpan: colSpan))
            }
            if room.r0 == 0, !words.isEmpty {
                headerHasText = true
                if !words.allSatisfy(\.isBold) { headerBold = false }
            }
        }

        // Pictures belong to the cell they are drawn in. A cell is chosen by
        // the picture's centre when that lies inside it, otherwise by the
        // largest overlap — the same rule that places text, so a photo and
        // its caption in one cell stay together.
        var cellImages: [PDFCellImage] = []
        for image in images {
            guard image.data != nil, image.rect.width >= 4, image.rect.height >= 4 else { continue }
            let centre = CGPoint(x: image.rect.midX, y: image.rect.midY)
            var best: (index: Int, area: CGFloat)?
            for (index, cellRect) in cellRects.enumerated() {
                if cellRect.contains(centre) { best = (index, .greatestFiniteMagnitude); break }
                let overlap = cellRect.intersection(image.rect)
                guard !overlap.isNull else { continue }
                let area = overlap.width * overlap.height
                if area > (best?.area ?? 0) { best = (index, area) }
            }
            guard let best else { continue }
            // A picture that straddles two cells mostly outside this table is
            // not a cell picture.
            let area = image.rect.width * image.rect.height
            if best.area < .greatestFiniteMagnitude, best.area < area * 0.4 { continue }
            let room = localRooms[best.index]
            // A picture above every line of the cell's text was drawn above
            // it: the cell's text sits below the picture on the page. Text
            // layer placeholders (U+FFFC) stand at the picture's own height
            // and say nothing about where the prose is.
            let words = roomRunIndices[best.index].map { runs[$0] }
                .filter { !$0.text.trimmingCharacters(in: .whitespaces).isEmpty && !$0.text.contains("\u{FFFC}") }
            let textTop = words.map(\.rect.maxY).max()
            let aboveText = textTop.map { image.rect.minY >= $0 } ?? false
            cellImages.append(PDFCellImage(row: room.r0, column: room.c0, rect: image.rect,
                                           aboveText: aboveText,
                                           relativePath: nil, data: image.data, isJPEG: image.isJPEG))
        }
        cellImages.sort { ($0.rect.maxY, $0.rect.minX) > ($1.rect.maxY, $1.rect.minX) }

        guard used.contains(where: { !runs[$0].text.trimmingCharacters(in: .whitespaces).isEmpty }),
              tableGrid.contains(where: { $0.contains(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) })
        else { return nil }
        consumed.formUnion(used)

        var table = PDFTableData(rows: tableGrid, headerRows: headerBold && headerHasText ? 1 : 0)
        table.spans = spans.sorted { ($0.row, $0.column) < ($1.row, $1.column) }
        table.cellImages = cellImages
        table.columnEdges = localColXs
        table.rowEdges = localRowYs
        if !cellSpans.isEmpty { table.cellSpans = cellSpans }
        table.isComplex = false

        // Match filled background rectangles to cells.
        if !fills.isEmpty {
            var cellFills: [String: String] = [:]
            for (i, room) in localRooms.enumerated() {
                if let fill = backgroundFill(for: cellRects[i], in: fills) {
                    cellFills["\(room.r0),\(room.c0)"] = fill
                }
            }
            if !cellFills.isEmpty { table.cellFills = cellFills }
        }

        // Measure dominant border stroke width and colour from rules inside this table.
        let expanded = rect.insetBy(dx: -2, dy: -2)
        let matchingH = rulings.horizontal.filter {
            $0.position >= expanded.minY && $0.position <= expanded.maxY
                && $0.end >= expanded.minX && $0.start <= expanded.maxX
        }
        let matchingV = rulings.vertical.filter {
            $0.position >= expanded.minX && $0.position <= expanded.maxX
                && $0.end >= expanded.minY && $0.start <= expanded.maxY
        }
        let allRules = matchingH + matchingV
        let widths = allRules.map(\.strokeWidth).filter { $0 > 0.05 && $0 <= 3.0 }.sorted()
        if !widths.isEmpty {
            table.borderWidth = widths[widths.count / 2]
        }
        var colorCounts: [String: Int] = [:]
        for rule in allRules {
            colorCounts[rule.color ?? "#000000", default: 0] += 1
        }
        if let dominant = colorCounts.max(by: { $0.value < $1.value })?.key, dominant != "#000000" {
            table.borderColor = dominant
        }

        return PDFRegion(kind: .table(table), rect: rect)
    }

    // MARK: - Framed Code

    /// A single framed cell whose lines read as code (braces, brackets,
    /// `"key": value`, an HTTP request line) becomes a preformatted block
    /// with line breaks and indentation rebuilt from geometry. Other frames
    /// are callout boxes: `nil`, and their text flows normally.
    private static func codeFrame(_ frame: CGRect, runs: [PDFTextRun], consumed: inout Set<Int>) -> PDFRegion? {
        let inside = runs.indices.filter { !consumed.contains($0) && frame.contains(CGPoint(x: runs[$0].rect.midX, y: runs[$0].rect.midY)) }
        guard inside.count >= 2 else { return nil }
        let words = inside.map { runs[$0] }
        let rows = PDFLayoutAnalyzer.groupIntoRows(words)
        let size = words.map(\.fontSize).sorted()[words.count / 2]
        let charWidth = max(size * 0.5, 1)
        let left = words.map(\.rect.minX).min() ?? frame.minX
        let pitch = PDFLayoutAnalyzer.median(zip(rows, rows.dropFirst()).map { $0.rect.midY - $1.rect.midY }.filter { $0 > 0 }) ?? size * 1.3

        var lines: [String] = []
        var previous: CGRect?
        for row in rows {
            if let previous, previous.midY - row.rect.midY > pitch * 1.6 { lines.append("") }
            var line = String(repeating: " ", count: max(0, Int((words[row.members[0]].rect.minX - left) / charWidth + 0.5)))
            var end: CGFloat?
            for member in row.members {
                let word = words[member]
                if let end { line += String(repeating: " ", count: min(8, max(1, Int((word.rect.minX - end) / charWidth + 0.5)))) }
                line += word.text
                end = word.rect.maxX
            }
            lines.append(line)
            previous = row.rect
        }
        let codeLike = lines.filter { $0.range(of: #"[{}\[\];=]|":\s|^\s*(GET|POST|PUT|DELETE|PATCH|HEAD) \S"#, options: .regularExpression) != nil }.count
        let monoCount = words.filter(\.isMonospace).count
        let mostlyMonospace = monoCount * 2 >= words.count
        guard lines.count >= 2, (codeLike * 10 >= lines.count * 3 || mostlyMonospace) else { return nil }

        consumed.formUnion(inside)
        let text = lines.joined(separator: "\n")
        let isJSON = text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("{") || text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("[")
        var block = PDFImportedBlock(kind: .code(language: isJSON ? "json" : nil), rect: frame, content: .text(text))
        block.fontSize = size
        return PDFRegion(kind: .block(block), rect: frame)
    }
}

// MARK: - Content stream path scanner

private final class PathScanState {
    struct GraphicsState {
        var ctm: CGAffineTransform
        var fillColor: String?
        var strokeColor: String?
        var lineWidth: CGFloat
    }

    var ctm = CGAffineTransform.identity
    var fillColor: String? = nil
    var strokeColor: String? = nil
    var lineWidth: CGFloat = 0.5
    var stack: [GraphicsState] = []
    var display: CGAffineTransform
    var pendingRect: CGRect?
    var pathStart: CGPoint?
    var pathEnd: CGPoint?
    var paths: [PDFLatticeTables.PaintedRect] = []

    init(display: CGAffineTransform) {
        self.display = display
    }

    func flushPath(fill: Bool, stroke: Bool) {
        let rawRect: CGRect?
        if let r = pendingRect {
            rawRect = r
        } else if let s = pathStart, let e = pathEnd {
            let minX = min(s.x, e.x), minY = min(s.y, e.y)
            let maxX = max(s.x, e.x), maxY = max(s.y, e.y)
            rawRect = (maxX - minX < 0.5 && maxY - minY < 0.5)
                ? nil
                : CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
        } else {
            rawRect = nil
        }
        pendingRect = nil
        pathStart = nil
        pathEnd = nil
        guard let rawRect else { return }

        let corners = [
            CGPoint(x: rawRect.minX, y: rawRect.minY),
            CGPoint(x: rawRect.maxX, y: rawRect.minY),
            CGPoint(x: rawRect.minX, y: rawRect.maxY),
            CGPoint(x: rawRect.maxX, y: rawRect.maxY),
        ]
        let displayed = corners.map { $0.applying(ctm).applying(display) }
        guard let minX = displayed.map(\.x).min(),
              let minY = displayed.map(\.y).min(),
              let maxX = displayed.map(\.x).max(),
              let maxY = displayed.map(\.y).max() else { return }
        let displayRect = CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY).standardized
        guard displayRect.width > 0.5 || displayRect.height > 0.5 else { return }

        let scale = max(hypot(ctm.a, ctm.b), hypot(ctm.c, ctm.d))
        let displayWidth = lineWidth * (scale > 0.01 ? scale : 1)
        if fill {
            paths.append(PDFLatticeTables.PaintedRect(style: .filled, rect: displayRect,
                                                      color: fillColor, strokeWidth: 0))
        }
        if stroke {
            paths.append(PDFLatticeTables.PaintedRect(style: .stroked, rect: displayRect,
                                                      color: strokeColor, strokeWidth: displayWidth))
        }
    }
}

private func pathState(_ info: UnsafeMutableRawPointer?) -> PathScanState? {
    guard let info else { return nil }
    return Unmanaged<PathScanState>.fromOpaque(info).takeUnretainedValue()
}

private func pathPopNumber(_ scanner: CGPDFScannerRef) -> CGFloat? {
    var real: CGPDFReal = 0
    return CGPDFScannerPopNumber(scanner, &real) ? CGFloat(real) : nil
}

private func pathPopNumbers(_ scanner: CGPDFScannerRef, _ count: Int) -> [CGFloat] {
    var values = [CGFloat](repeating: 0, count: count)
    for index in (0..<count).reversed() { values[index] = pathPopNumber(scanner) ?? 0 }
    return values
}

private func rgbToHex(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) -> String? {
    let ri = max(0, min(255, Int(r * 255 + 0.5)))
    let gi = max(0, min(255, Int(g * 255 + 0.5)))
    let bi = max(0, min(255, Int(b * 255 + 0.5)))
    if ri == 0 && gi == 0 && bi == 0 { return nil }
    return String(format: "#%02X%02X%02X", ri, gi, bi)
}

private func cmykToHex(_ c: CGFloat, _ m: CGFloat, _ y: CGFloat, _ k: CGFloat) -> String? {
    rgbToHex((1 - c) * (1 - k), (1 - m) * (1 - k), (1 - y) * (1 - k))
}

private func pathOpSave(_ scanner: CGPDFScannerRef, _ info: UnsafeMutableRawPointer?) {
    guard let state = pathState(info) else { return }
    state.stack.append(PathScanState.GraphicsState(ctm: state.ctm, fillColor: state.fillColor,
                                                   strokeColor: state.strokeColor, lineWidth: state.lineWidth))
}

private func pathOpRestore(_ scanner: CGPDFScannerRef, _ info: UnsafeMutableRawPointer?) {
    guard let state = pathState(info), let prev = state.stack.popLast() else { return }
    state.ctm = prev.ctm
    state.fillColor = prev.fillColor
    state.strokeColor = prev.strokeColor
    state.lineWidth = prev.lineWidth
}

private func pathOpConcat(_ scanner: CGPDFScannerRef, _ info: UnsafeMutableRawPointer?) {
    guard let state = pathState(info) else { return }
    let v = pathPopNumbers(scanner, 6)
    let m = CGAffineTransform(a: v[0], b: v[1], c: v[2], d: v[3], tx: v[4], ty: v[5])
    state.ctm = m.concatenating(state.ctm)
}

private func pathOpLineWidth(_ scanner: CGPDFScannerRef, _ info: UnsafeMutableRawPointer?) {
    guard let state = pathState(info), let w = pathPopNumber(scanner) else { return }
    state.lineWidth = max(0, w)
}

private func pathOpFillRGB(_ scanner: CGPDFScannerRef, _ info: UnsafeMutableRawPointer?) {
    guard let state = pathState(info) else { return }
    let v = pathPopNumbers(scanner, 3)
    state.fillColor = rgbToHex(v[0], v[1], v[2])
}

private func pathOpStrokeRGB(_ scanner: CGPDFScannerRef, _ info: UnsafeMutableRawPointer?) {
    guard let state = pathState(info) else { return }
    let v = pathPopNumbers(scanner, 3)
    state.strokeColor = rgbToHex(v[0], v[1], v[2])
}

private func pathOpFillGray(_ scanner: CGPDFScannerRef, _ info: UnsafeMutableRawPointer?) {
    guard let state = pathState(info), let g = pathPopNumber(scanner) else { return }
    state.fillColor = rgbToHex(g, g, g)
}

private func pathOpStrokeGray(_ scanner: CGPDFScannerRef, _ info: UnsafeMutableRawPointer?) {
    guard let state = pathState(info), let g = pathPopNumber(scanner) else { return }
    state.strokeColor = rgbToHex(g, g, g)
}

private func pathOpFillCMYK(_ scanner: CGPDFScannerRef, _ info: UnsafeMutableRawPointer?) {
    guard let state = pathState(info) else { return }
    let v = pathPopNumbers(scanner, 4)
    state.fillColor = cmykToHex(v[0], v[1], v[2], v[3])
}

private func pathOpStrokeCMYK(_ scanner: CGPDFScannerRef, _ info: UnsafeMutableRawPointer?) {
    guard let state = pathState(info) else { return }
    let v = pathPopNumbers(scanner, 4)
    state.strokeColor = cmykToHex(v[0], v[1], v[2], v[3])
}

private func pathOpFillSC(_ scanner: CGPDFScannerRef, _ info: UnsafeMutableRawPointer?) {
    guard let state = pathState(info) else { return }
    var nums: [CGFloat] = []
    while let n = pathPopNumber(scanner) { nums.append(n) }
    nums.reverse()
    switch nums.count {
    case 1: state.fillColor = rgbToHex(nums[0], nums[0], nums[0])
    case 3: state.fillColor = rgbToHex(nums[0], nums[1], nums[2])
    case 4: state.fillColor = cmykToHex(nums[0], nums[1], nums[2], nums[3])
    default: break
    }
}

private func pathOpStrokeSC(_ scanner: CGPDFScannerRef, _ info: UnsafeMutableRawPointer?) {
    guard let state = pathState(info) else { return }
    var nums: [CGFloat] = []
    while let n = pathPopNumber(scanner) { nums.append(n) }
    nums.reverse()
    switch nums.count {
    case 1: state.strokeColor = rgbToHex(nums[0], nums[0], nums[0])
    case 3: state.strokeColor = rgbToHex(nums[0], nums[1], nums[2])
    case 4: state.strokeColor = cmykToHex(nums[0], nums[1], nums[2], nums[3])
    default: break
    }
}

private func pathOpRect(_ scanner: CGPDFScannerRef, _ info: UnsafeMutableRawPointer?) {
    guard let state = pathState(info) else { return }
    let v = pathPopNumbers(scanner, 4)
    state.pendingRect = CGRect(x: v[0], y: v[1], width: v[2], height: v[3])
}

private func pathOpMoveTo(_ scanner: CGPDFScannerRef, _ info: UnsafeMutableRawPointer?) {
    guard let state = pathState(info) else { return }
    let v = pathPopNumbers(scanner, 2)
    state.pathStart = CGPoint(x: v[0], y: v[1])
    state.pathEnd = nil
}

private func pathOpLineTo(_ scanner: CGPDFScannerRef, _ info: UnsafeMutableRawPointer?) {
    guard let state = pathState(info) else { return }
    let v = pathPopNumbers(scanner, 2)
    state.pathEnd = CGPoint(x: v[0], y: v[1])
}

private func pathOpClosePath(_ scanner: CGPDFScannerRef, _ info: UnsafeMutableRawPointer?) {
    guard let state = pathState(info) else { return }
    if state.pathEnd == nil { state.pathEnd = state.pathStart }
}

private func pathOpFill(_ scanner: CGPDFScannerRef, _ info: UnsafeMutableRawPointer?) {
    guard let state = pathState(info) else { return }
    state.flushPath(fill: true, stroke: false)
}

private func pathOpStroke(_ scanner: CGPDFScannerRef, _ info: UnsafeMutableRawPointer?) {
    guard let state = pathState(info) else { return }
    state.flushPath(fill: false, stroke: true)
}

private func pathOpFillAndStroke(_ scanner: CGPDFScannerRef, _ info: UnsafeMutableRawPointer?) {
    guard let state = pathState(info) else { return }
    state.flushPath(fill: true, stroke: true)
}
