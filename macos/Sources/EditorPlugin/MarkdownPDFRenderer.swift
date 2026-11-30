import AppKit

/// Uses the system Markdown parser and TextKit; exporting requires no external tools.
@MainActor
enum MarkdownPDFRenderer {
    private static let pageSize = NSSize(width: 595.28, height: 841.89)
    private static let margin: CGFloat = 48

    static func render(_ markdown: String, title: String) throws -> Data {
        let storage = NSTextStorage(attributedString: try MarkdownRenderer.render(markdown, style: .print))
        let layout = NSLayoutManager()
        storage.addLayoutManager(layout)
        let data = NSMutableData()
        var mediaBox = CGRect(origin: .zero, size: pageSize)
        guard let consumer = CGDataConsumer(data: data),
              let context = CGContext(consumer: consumer, mediaBox: &mediaBox,
                  [kCGPDFContextTitle: title, kCGPDFContextCreator: "Async Dev Studio"] as CFDictionary) else {
            throw EditorError.pdfConversionFailed
        }
        var nextGlyph = 0
        var page = 0
        repeat {
            let container = NSTextContainer(size: NSSize(width: pageSize.width - margin * 2, height: pageSize.height - margin * 2))
            container.lineFragmentPadding = 0
            layout.addTextContainer(container)
            let range = pageGlyphRange(layout: layout, container: container, storage: storage)
            guard storage.length == 0 || NSMaxRange(range) > nextGlyph else {
                context.closePDF()
                throw EditorError.pdfConversionFailed
            }
            page += 1
            context.beginPDFPage(nil)
            context.saveGState()
            context.translateBy(x: 0, y: pageSize.height)
            context.scaleBy(x: 1, y: -1)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
            layout.drawBackground(forGlyphRange: range, at: NSPoint(x: margin, y: margin))
            layout.drawGlyphs(forGlyphRange: range, at: NSPoint(x: margin, y: margin))
            let footer = NSAttributedString(string: "\(page)", attributes: [
                .font: NSFont.systemFont(ofSize: 9), .foregroundColor: NSColor(calibratedWhite: 0.45, alpha: 1)
            ])
            footer.draw(at: NSPoint(x: (pageSize.width - footer.size().width) / 2, y: pageSize.height - 30))
            NSGraphicsContext.restoreGraphicsState()
            context.restoreGState()
            context.endPDFPage()
            nextGlyph = NSMaxRange(range)
        } while nextGlyph < layout.numberOfGlyphs
        context.closePDF()
        return data as Data
    }

    private static func pageGlyphRange(layout: NSLayoutManager, container: NSTextContainer, storage: NSTextStorage) -> NSRange {
        var range = layout.glyphRange(for: container)
        // Move a trailing heading to the next page together with its first body line.
        while range.length > 0, NSMaxRange(range) < layout.numberOfGlyphs {
            let characters = layout.characterRange(forGlyphRange: range, actualGlyphRange: nil)
            let text = storage.string as NSString
            var end = NSMaxRange(characters)
            while end > characters.location {
                guard let scalar = UnicodeScalar(text.character(at: end - 1)), CharacterSet.whitespacesAndNewlines.contains(scalar) else { break }
                end -= 1
            }
            guard end > characters.location,
                  let style = storage.attribute(.paragraphStyle, at: end - 1, effectiveRange: nil) as? NSParagraphStyle,
                  style.headerLevel > 0 else { break }
            let heading = text.paragraphRange(for: NSRange(location: end - 1, length: 0))
            let glyphs = layout.glyphRange(forCharacterRange: heading, actualCharacterRange: nil)
            let rect = layout.boundingRect(forGlyphRange: NSIntersectionRange(glyphs, range), in: container)
            guard rect.minY > 40, rect.minY < container.size.height else { break }
            container.size.height = rect.minY
            range = layout.glyphRange(for: container)
        }
        return range
    }
}
