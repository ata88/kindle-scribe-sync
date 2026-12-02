import Foundation

/// Finds what was written by hand on a page we printed ourselves: the annotated page compared
/// with our original, pixel by pixel. Works whether the handwriting came back burned into the
/// page or drawn on top – we never need to know Amazon's export format.
///
///   * both pages are rendered to the same size (gray, 0 = black … 255 = white)
///   * the annotated page may be shifted a little (other margins): the best offset is searched
///   * printed ink is widened a little, so resampling edges of the print do not count as writing
///   * what is dark on the annotated page and not printed is handwriting; specks are dropped
///   * strokes close to each other form one note (a word, a line, a margin remark)
public enum InkDiff {
    public struct Gray: Sendable {
        public var width: Int
        public var height: Int
        public var pixels: [UInt8]
        public init(width: Int, height: Int, pixels: [UInt8]) {
            precondition(pixels.count == width * height)
            self.width = width; self.height = height; self.pixels = pixels
        }
        public init(width: Int, height: Int, fill: UInt8 = 255) {
            self.init(width: width, height: height, pixels: Array(repeating: fill, count: width * height))
        }
        public subscript(x: Int, y: Int) -> UInt8 {
            get { pixels[y * width + x] }
            set { pixels[y * width + x] = newValue }
        }
    }

    public struct Box: Hashable, Sendable {
        public var x0: Int, y0: Int, x1: Int, y1: Int   // inclusive
        public var width: Int { x1 - x0 + 1 }
        public var height: Int { y1 - y0 + 1 }
        public init(x0: Int, y0: Int, x1: Int, y1: Int) { self.x0 = x0; self.y0 = y0; self.x1 = x1; self.y1 = y1 }

        func expanded(_ d: Int) -> Box { Box(x0: x0 - d, y0: y0 - d, x1: x1 + d, y1: y1 + d) }
        func intersects(_ o: Box) -> Bool { x0 <= o.x1 && o.x0 <= x1 && y0 <= o.y1 && o.y0 <= y1 }
        func union(_ o: Box) -> Box { Box(x0: min(x0, o.x0), y0: min(y0, o.y0), x1: max(x1, o.x1), y1: max(y1, o.y1)) }
    }

    public struct Result: Sendable {
        /// Only the handwriting, black on white, same size as the pages.
        public var ink: Gray
        /// The annotated page lined up with ours, the print faded: handwriting stays complete even
        /// where it crosses printed text (the AI reads it better, the user sees where it is).
        public var display: Gray
        /// One box per note, top to bottom.
        public var notes: [Box]
        /// Share of the page covered by handwriting (0…1).
        public var coverage: Double
        /// The offset the annotated page was shifted by.
        public var offset: (dx: Int, dy: Int)
    }

    public static let inkThreshold: UInt8 = 150
    public static let printThreshold: UInt8 = 185

    public static func extract(original: Gray, annotated: Gray, maxShift: Int = 6, minPixels: Int = 14,
                               groupGap: Int? = nil) -> Result {
        precondition(original.width == annotated.width && original.height == annotated.height)
        let w = original.width, h = original.height
        let raw = mask(original, below: printThreshold)
        let printed = dilate(raw, width: w, height: h, radius: max(2, w / 600))
        // the offset is measured on the exact print (the widened one fits several offsets equally)
        let offset = bestOffset(printed: raw, annotated: annotated, w: w, h: h, maxShift: maxShift)

        // dark where nothing was printed
        var candidate = [Bool](repeating: false, count: w * h)
        for y in 0..<h {
            let sy = y + offset.dy
            guard sy >= 0 && sy < h else { continue }
            for x in 0..<w {
                let sx = x + offset.dx
                guard sx >= 0 && sx < w else { continue }
                if annotated.pixels[sy * w + sx] < inkThreshold && !printed[y * w + x] { candidate[y * w + x] = true }
            }
        }
        // the annotated page lined up, print faded to a light gray
        var display = Gray(width: w, height: h)
        for y in 0..<h {
            let sy = y + offset.dy
            guard sy >= 0 && sy < h else { continue }
            for x in 0..<w {
                let sx = x + offset.dx
                guard sx >= 0 && sx < w else { continue }
                let v = annotated.pixels[sy * w + sx]
                display.pixels[y * w + x] = raw[y * w + x] ? 255 - (255 - v) / 10 : v   // print barely visible: the AI reads only the handwriting
            }
        }
        // connected strokes; specks (scan noise, anti-aliasing leftovers) are dropped
        var ink = Gray(width: w, height: h)
        var strokes: [Box] = []
        var label = [Int32](repeating: 0, count: w * h)
        var next: Int32 = 1
        var stack: [Int] = []
        var inkPixels = 0
        for start in 0..<(w * h) where candidate[start] && label[start] == 0 {
            var members: [Int] = []
            var box = Box(x0: start % w, y0: start / w, x1: start % w, y1: start / w)
            label[start] = next
            stack.append(start)
            while let p = stack.popLast() {
                members.append(p)
                let x = p % w, y = p / w
                box = Box(x0: min(box.x0, x), y0: min(box.y0, y), x1: max(box.x1, x), y1: max(box.y1, y))
                for (nx, ny) in [(x - 1, y), (x + 1, y), (x, y - 1), (x, y + 1), (x - 1, y - 1), (x + 1, y + 1), (x - 1, y + 1), (x + 1, y - 1)]
                    where nx >= 0 && ny >= 0 && nx < w && ny < h {
                    let q = ny * w + nx
                    if candidate[q] && label[q] == 0 { label[q] = next; stack.append(q) }
                }
            }
            next += 1
            // a stroke is more than a dot and not a hairline left over from the print's edges
            guard members.count >= minPixels, box.width >= 3 || box.height >= 6 else { continue }
            for p in members { ink.pixels[p] = 0 }
            inkPixels += members.count
            strokes.append(box)
        }
        // strokes close to each other belong to one note
        let gap = groupGap ?? max(12, w / 45)
        var groups: [Box] = []
        for s in strokes.sorted(by: { ($0.y0, $0.x0) < ($1.y0, $1.x0) }) {
            var merged = s
            var changed = true
            while changed {
                changed = false
                for (i, g) in groups.enumerated().reversed() where g.expanded(gap).intersects(merged) {
                    merged = merged.union(g)
                    groups.remove(at: i)
                    changed = true
                }
            }
            groups.append(merged)
        }
        groups.sort { ($0.y0, $0.x0) < ($1.y0, $1.x0) }
        return Result(ink: ink, display: display, notes: groups, coverage: Double(inkPixels) / Double(w * h), offset: offset)
    }

    static func mask(_ g: Gray, below t: UInt8) -> [Bool] { g.pixels.map { $0 < t } }

    /// Square dilation (separable: rows, then columns).
    static func dilate(_ m: [Bool], width w: Int, height h: Int, radius r: Int) -> [Bool] {
        guard r > 0 else { return m }
        var rows = [Bool](repeating: false, count: m.count)
        for y in 0..<h {
            var last = -r - 1
            // forward and backward passes mark everything within r of a set pixel
            for x in 0..<w { if m[y * w + x] { last = x }; if x - last <= r { rows[y * w + x] = true } }
            last = w + r + 1
            for x in stride(from: w - 1, through: 0, by: -1) { if m[y * w + x] { last = x }; if last - x <= r { rows[y * w + x] = true } }
        }
        var out = [Bool](repeating: false, count: m.count)
        for x in 0..<w {
            var last = -r - 1
            for y in 0..<h { if rows[y * w + x] { last = y }; if y - last <= r { out[y * w + x] = true } }
            last = h + r + 1
            for y in stride(from: h - 1, through: 0, by: -1) { if rows[y * w + x] { last = y }; if last - y <= r { out[y * w + x] = true } }
        }
        return out
    }

    /// The shift of the annotated page that lines its print up best with ours (coarse, on a sample grid).
    static func bestOffset(printed: [Bool], annotated: Gray, w: Int, h: Int, maxShift: Int) -> (dx: Int, dy: Int) {
        guard maxShift > 0 else { return (0, 0) }
        let step = max(1, min(w, h) / 300)
        var best = (dx: 0, dy: 0), bestScore = Int.min
        for dy in -maxShift...maxShift {
            for dx in -maxShift...maxShift {
                var score = 0
                var y = maxShift
                while y < h - maxShift {
                    var x = maxShift
                    while x < w - maxShift {
                        // how much of our print the shifted page covers (handwriting elsewhere does not count)
                        if printed[y * w + x] && annotated.pixels[(y + dy) * w + (x + dx)] < inkThreshold { score += 1 }
                        x += step
                    }
                    y += step
                }
                if score > bestScore || (score == bestScore && abs(dx) + abs(dy) < abs(best.dx) + abs(best.dy)) {
                    bestScore = score
                    best = (dx, dy)
                }
            }
        }
        return best
    }

    /// A box cut out of an image (clamped), as its own image.
    public static func crop(_ g: Gray, _ b: Box, padding: Int = 0) -> (Gray, Box) {
        let box = Box(x0: max(0, b.x0 - padding), y0: max(0, b.y0 - padding),
                      x1: min(g.width - 1, b.x1 + padding), y1: min(g.height - 1, b.y1 + padding))
        var out = Gray(width: box.width, height: box.height)
        for y in 0..<box.height {
            for x in 0..<box.width { out.pixels[y * box.width + x] = g.pixels[(box.y0 + y) * g.width + box.x0 + x] }
        }
        return (out, box)
    }
}

// MARK: - notes taken from an annotated draft

/// One handwritten note found on a sermon draft the user shared back from the Scribe.
public struct DraftNote: Codable, Hashable, Sendable, Identifiable {
    public var id: String
    /// Which version of the sermon it was written on, and where.
    public var versionTitle: String
    public var page: Int
    /// Position on the page (0…1).
    public var box: NormRect
    /// The printed text next to the note – where it belongs in the sermon.
    public var context: String
    /// The section heading the note is in.
    public var section: String?
    /// Recognized text (nil until the AI has read it).
    public var text: String?
    /// The note as an image, relative to the library.
    public var imageFile: String
    public var importedAt: Date
    /// Taken over into the sermon by the user.
    public var integrated = false

    public init(id: String, versionTitle: String, page: Int, box: NormRect, context: String, section: String?,
                text: String?, imageFile: String, importedAt: Date) {
        self.id = id; self.versionTitle = versionTitle; self.page = page; self.box = box; self.context = context
        self.section = section; self.text = text; self.imageFile = imageFile; self.importedAt = importedAt
    }
}

public enum DraftImport {
    /// The sent version a shared file belongs to: Amazon names the export after the document
    /// (sometimes with additions), so the closest Kindle title wins – if it is close enough.
    public static func match(fileName: String, versions: [(sermonID: String, kindleTitle: String)]) -> (sermonID: String, kindleTitle: String)? {
        let name = normalize((fileName as NSString).deletingPathExtension)
        guard !name.isEmpty else { return nil }
        var best: ((String, String), Double)?
        for v in versions {
            let t = normalize(v.kindleTitle)
            guard !t.isEmpty else { continue }
            var score = Learning.similarity(name, t)
            if name.contains(t) || (t.contains(name) && name.count >= t.count / 2) { score = max(score, 0.95) }
            if score >= 0.8 && score > (best?.1 ?? 0) { best = ((v.sermonID, v.kindleTitle), score) }
        }
        return best?.0
    }

    /// File-name friendly comparison: letters and digits only.
    static func normalize(_ s: String) -> String {
        s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "de_DE"))
            .components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }.joined(separator: " ")
    }
}
