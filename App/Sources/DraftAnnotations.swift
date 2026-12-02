import AppKit
import KSSCore
import PDFKit

/// Finds the handwriting on a draft shared back from the Scribe, by comparing every page with the
/// PDF this app sent. Pages Amazon appends (sticky notes) are compared with an empty page.
enum DraftAnnotations {
    struct Found {
        var page: Int
        var box: NormRect
        /// The note alone (no print), for the AI and for showing.
        var png: Data
        /// The printed text next to the note.
        var context: String
    }

    enum ExtractError: LocalizedError {
        case unreadable(String)
        var errorDescription: String? {
            switch self {
            case .unreadable(let f): return L("PDF nicht lesbar: %@", f)
            }
        }
    }

    static let renderWidth = 1100

    static func extract(original: URL, annotated: URL) throws -> [Found] {
        guard let o = PDFDocument(url: original) else { throw ExtractError.unreadable(original.lastPathComponent) }
        guard let a = PDFDocument(url: annotated) else { throw ExtractError.unreadable(annotated.lastPathComponent) }
        guard let first = o.page(at: 0) else { return [] }
        let size = first.bounds(for: .mediaBox).size
        let w = renderWidth, h = Int(Double(w) * size.height / size.width)
        var found: [Found] = []
        for i in 0..<a.pageCount {
            guard let ap = a.page(at: i) else { continue }
            let op = i < o.pageCount ? o.page(at: i) : nil
            let og = op.map { gray($0, width: w, height: h) } ?? InkDiff.Gray(width: w, height: h)
            let ag = gray(ap, width: w, height: h)
            let r = InkDiff.extract(original: og, annotated: ag)
            // a page that is nearly all "new" is not our page at all (another document)
            guard r.coverage < 0.25 || op == nil else { continue }
            for box in r.notes {
                let (crop, cb) = InkDiff.crop(r.display, box, padding: 14)
                guard let png = png(crop) else { continue }
                let norm = NormRect(x0: Double(cb.x0) / Double(w), y0: Double(cb.y0) / Double(h),
                                    x1: Double(cb.x1 + 1) / Double(w), y1: Double(cb.y1 + 1) / Double(h))
                let context = op.map { contextText($0, norm) } ?? L("Notizzettel")
                found.append(Found(page: i, box: norm, png: png, context: context))
            }
        }
        return found
    }

    /// A page drawn into an 8-bit gray bitmap of the given size (stretched if the page's shape differs).
    static func gray(_ page: PDFPage, width: Int, height: Int) -> InkDiff.Gray {
        let bounds = page.bounds(for: .mediaBox)
        guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else {
            return InkDiff.Gray(width: width, height: height)
        }
        ctx.setFillColor(gray: 1, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.interpolationQuality = .high
        ctx.scaleBy(x: CGFloat(width) / bounds.width, y: CGFloat(height) / bounds.height)
        ctx.translateBy(x: -bounds.minX, y: -bounds.minY)
        page.draw(with: .mediaBox, to: ctx)
        guard let data = ctx.data else { return InkDiff.Gray(width: width, height: height) }
        let bytes = data.bindMemory(to: UInt8.self, capacity: width * height)
        return InkDiff.Gray(width: width, height: height, pixels: Array(UnsafeBufferPointer(start: bytes, count: width * height)))
    }

    /// PNG of a gray image; small notes are enlarged so the AI reads them well.
    static func png(_ g: InkDiff.Gray) -> Data? {
        let scale = g.width < 320 ? 2 : 1
        let w = g.width * scale, h = g.height * scale
        var px = [UInt8](repeating: 255, count: w * h)
        for y in 0..<h { for x in 0..<w { px[y * w + x] = g.pixels[(y / scale) * g.width + x / scale] } }
        guard let provider = CGDataProvider(data: Data(px) as CFData),
              let img = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: w,
                                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                                provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent) else { return nil }
        return NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:])
    }

    /// The printed text beside a note: the lines at its height; for a note in a gap, the line above.
    static func contextText(_ page: PDFPage, _ box: NormRect) -> String {
        let b = page.bounds(for: .mediaBox)
        let top = b.maxY - box.y0 * b.height, bottom = b.maxY - box.y1 * b.height
        let textWidth = CGRect(x: b.minX, y: 0, width: b.width - ScribePage.right(.narrow) + 40, height: 0)
        func text(_ y0: CGFloat, _ y1: CGFloat) -> String {
            let r = CGRect(x: textWidth.minX, y: max(b.minY + 32, y0), width: textWidth.width, height: max(1, y1 - max(b.minY + 32, y0)))
            let s = page.selection(for: r)?.string ?? ""
            return s.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression).trimmingCharacters(in: .whitespaces)
        }
        var t = text(bottom - 2, top + 2)
        var look: CGFloat = 0
        while t.count < 12 && look < 140 {          // nothing printed beside it: take what is above
            look += 28
            t = text(top, top + look)
        }
        return t.count > 160 ? String(t.prefix(157)) + "…" : t
    }

    /// A copy of a PDF with handwriting-like text drawn on it – the self-test's stand-in for a draft
    /// annotated on the Scribe.
    static func simulateAnnotations(original: URL, notes: [(page: Int, x: CGFloat, y: CGFloat, text: String)], to out: URL) throws {
        guard let doc = CGPDFDocument(original as CFURL) else { throw ExtractError.unreadable(original.lastPathComponent) }
        var box = doc.page(at: 1)?.getBoxRect(.mediaBox) ?? .zero
        guard let ctx = CGContext(out as CFURL, mediaBox: &box, nil) else { throw ExtractError.unreadable(out.lastPathComponent) }
        let font = NSFont(name: "Noteworthy-Light", size: 13) ?? NSFont(name: "Bradley Hand", size: 13) ?? .systemFont(ofSize: 13)
        for i in 1...doc.numberOfPages {
            guard let page = doc.page(at: i) else { continue }
            var mb = page.getBoxRect(.mediaBox)
            ctx.beginPage(mediaBox: &mb)
            ctx.drawPDFPage(page)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
            for n in notes where n.page == i - 1 {
                NSAttributedString(string: n.text, attributes: [.font: font, .foregroundColor: NSColor.black])
                    .draw(in: CGRect(x: n.x, y: mb.height - n.y - 60, width: 130, height: 60))
            }
            NSGraphicsContext.restoreGraphicsState()
            ctx.endPage()
        }
        ctx.closePDF()
    }
}
