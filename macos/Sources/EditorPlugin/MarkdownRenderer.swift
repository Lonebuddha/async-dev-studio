import AppKit

@MainActor
enum MarkdownRenderer {
    enum Style { case preview, print }

    static func render(_ markdown: String, style: Style) throws -> NSAttributedString {
        let ink: NSColor = style == .preview ? .textColor : NSColor(calibratedWhite: 0.12, alpha: 1)
        let secondaryInk: NSColor = style == .preview ? .secondaryLabelColor : NSColor(calibratedWhite: 0.38, alpha: 1)
        let shaded: NSColor = style == .preview ? .alternatingContentBackgroundColors[1] : NSColor(calibratedWhite: 0.95, alpha: 1)
        let border: NSColor = style == .preview ? .separatorColor : NSColor(calibratedWhite: 0.8, alpha: 1)
        let linkColor: NSColor = style == .preview ? .linkColor : NSColor(calibratedRed: 0.12, green: 0.29, blue: 0.58, alpha: 1)
        let bodySize: CGFloat = style == .preview ? 13 : 11
        let parsed = try AttributedString(markdown: markdown)
        let result = NSMutableAttributedString(string: "")
        var blockID: Int?
        var paragraph = NSMutableParagraphStyle()
        var blockFont = NSFont.systemFont(ofSize: bodySize)
        var blockColor = ink
        var codeBlock = false
        var tables: [Int: NSTextTable] = [:]
        var seenListItems: Set<Int> = []

        for run in parsed.runs {
            let components = run.presentationIntent?.components ?? []
            if blockID != components.first?.identity || result.length == 0 {
                if result.length > 0 {
                    result.append(NSAttributedString(string: "\n", attributes: [.font: blockFont, .paragraphStyle: paragraph]))
                }
                blockID = components.first?.identity
                paragraph = NSMutableParagraphStyle()
                paragraph.lineSpacing = 3
                paragraph.paragraphSpacing = 9
                paragraph.lineBreakMode = .byWordWrapping
                blockFont = NSFont.systemFont(ofSize: bodySize)
                blockColor = ink
                codeBlock = false
                var listItem: PresentationIntent.IntentType?
                var orderedList = false
                var depth = 0
                var tableColumns: [PresentationIntent.TableColumn] = []
                var tableID: Int?
                var row = 0
                var column = 0
                var header = false

                for component in components.reversed() {
                    switch component.kind {
                    case .header(let level):
                        blockFont = NSFont.systemFont(ofSize: [25, 20, 16, 13, 12, 11][min(max(level - 1, 0), 5)], weight: .bold)
                        paragraph.paragraphSpacingBefore = 12
                        paragraph.paragraphSpacing = 8
                        paragraph.headerLevel = level
                    case .orderedList: orderedList = true; depth += 1
                    case .unorderedList: orderedList = false; depth += 1
                    case .listItem: listItem = component
                    case .codeBlock:
                        codeBlock = true
                        blockFont = NSFont.monospacedSystemFont(ofSize: bodySize - 1.5, weight: .regular)
                        paragraph.headIndent = 10
                        paragraph.firstLineHeadIndent = 10
                        paragraph.tailIndent = -10
                        paragraph.lineSpacing = 2
                    case .blockQuote:
                        paragraph.headIndent += 18
                        paragraph.firstLineHeadIndent += 18
                        blockColor = secondaryInk
                    case .thematicBreak:
                        blockColor = style == .preview ? secondaryInk : NSColor(calibratedWhite: 0.65, alpha: 1)
                    case .table(let columns): tableID = component.identity; tableColumns = columns
                    case .tableHeaderRow: header = true
                    case .tableRow(let index): row = index
                    case .tableCell(let index): column = index
                    default: break
                    }
                }
                if let item = listItem, case .listItem(let ordinal) = item.kind {
                    let indent = paragraph.headIndent + CGFloat(depth) * 20
                    paragraph.headIndent = indent
                    paragraph.firstLineHeadIndent = indent
                    paragraph.paragraphSpacing = 4
                    if seenListItems.insert(item.identity).inserted {
                        paragraph.firstLineHeadIndent = indent - 16
                        paragraph.tabStops = [NSTextTab(textAlignment: .left, location: indent)]
                        result.append(NSAttributedString(string: orderedList ? "\(ordinal).\t" : "•\t", attributes: [
                            .font: blockFont, .foregroundColor: blockColor, .paragraphStyle: paragraph
                        ]))
                    }
                }
                if let tableID, !tableColumns.isEmpty {
                    let table: NSTextTable
                    if let existing = tables[tableID] { table = existing }
                    else {
                        table = NSTextTable()
                        table.numberOfColumns = tableColumns.count
                        table.layoutAlgorithm = .fixedLayoutAlgorithm
                        table.collapsesBorders = true
                        table.setContentWidth(100, type: .percentageValueType)
                        tables[tableID] = table
                    }
                    let cell = NSTextTableBlock(table: table, startingRow: row, rowSpan: 1, startingColumn: column, columnSpan: 1)
                    cell.setContentWidth(100 / CGFloat(tableColumns.count), type: .percentageValueType)
                    cell.setWidth(6, type: .absoluteValueType, for: .padding)
                    cell.setWidth(0.5, type: .absoluteValueType, for: .border)
                    cell.setBorderColor(border)
                    if header {
                        cell.backgroundColor = style == .preview ? shaded : NSColor(calibratedWhite: 0.94, alpha: 1)
                        blockFont = NSFont.systemFont(ofSize: bodySize, weight: .semibold)
                    }
                    paragraph.textBlocks = [cell]
                    paragraph.paragraphSpacing = 0
                    paragraph.lineSpacing = 2
                    if column < tableColumns.count {
                        switch tableColumns[column].alignment {
                        case .center: paragraph.alignment = .center
                        case .right: paragraph.alignment = .right
                        default: break
                        }
                    }
                }
            }

            let inline = run.inlinePresentationIntent ?? []
            var font = blockFont
            if inline.contains(.code) { font = NSFont.monospacedSystemFont(ofSize: blockFont.pointSize * 0.92, weight: .regular) }
            if inline.contains(.stronglyEmphasized) { font = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask) }
            if inline.contains(.emphasized) { font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask) }
            var attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: blockColor, .paragraphStyle: paragraph]
            if codeBlock || inline.contains(.code) { attributes[.backgroundColor] = shaded }
            if inline.contains(.strikethrough) { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            if let link = run.link {
                if style == .print || ["https", "http", "mailto"].contains(link.scheme?.lowercased() ?? "") {
                    attributes[.link] = link
                }
                attributes[.foregroundColor] = linkColor
                attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue
            }
            // Images use their alt text; do not fetch remote resources while rendering.
            var text = String(parsed[run.range].characters)
            if codeBlock, text.hasSuffix("\n") { text.removeLast() }
            result.append(NSAttributedString(string: text, attributes: attributes))
        }
        return result
    }
}
