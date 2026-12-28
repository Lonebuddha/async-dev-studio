import AppKit
import JavaScriptCore
import SwiftUI

struct SpreadsheetFile: Sendable {
    let id = UUID()
    let data: Data
    let format: Format

    enum Format: String, Sendable {
        case csv, xlsx, xls, xlsm, xlsb

        init?(url: URL) { self.init(rawValue: url.pathExtension.lowercased()) }
    }
}

struct SpreadsheetSheet: Decodable, Sendable {
    let id = UUID()
    let name: String
    let rows: Int
    let columns: Int
    let truncated: Bool
    let cells: [Int: String]
    private enum CodingKeys: String, CodingKey { case name, rows, columns, truncated, cells }

    func value(row: Int, column: Int) -> String {
        cells[row * SpreadsheetReader.columnLimit + column] ?? ""
    }
}

enum SpreadsheetReader {
    static let byteLimit = 32 * 1024 * 1024
    static let rowLimit = 10_000
    static let columnLimit = 256

    enum Failure: LocalizedError {
        case unavailable, invalidSpreadsheet, tooLarge
        var errorDescription: String? {
            switch self {
            case .unavailable: return "The spreadsheet preview component is unavailable."
            case .invalidSpreadsheet: return "This spreadsheet couldn’t be read. Try opening it in a spreadsheet app."
            case .tooLarge: return "This spreadsheet exceeds the 32 MB preview limit. Open it in a spreadsheet app."
            }
        }
    }

    static func read(_ file: SpreadsheetFile) throws -> [SpreadsheetSheet] {
        guard file.data.count <= byteLimit else { throw Failure.tooLarge }
        if file.data.isEmpty && file.format == .csv {
            return [SpreadsheetSheet(name: "CSV", rows: 0, columns: 0, truncated: false, cells: [:])]
        }
        guard let source = Bundle.module.url(forResource: "xlsx.full.min", withExtension: "js"),
              let context = JSContext() else { throw Failure.unavailable }
        context.evaluateScript(try String(contentsOf: source, encoding: .utf8), withSourceURL: source)
        let parse = context.evaluateScript("""
        (function (base64, isCSV, rowLimit, columnLimit) {
            const options = {
                type: "base64", raw: isCSV, sheetRows: rowLimit + 1, cellHTML: false
            };
            if (isCSV) options.codepage = 65001;
            const workbook = XLSX.read(base64, options);
            return JSON.stringify(workbook.SheetNames.map(function (name) {
                const sheet = workbook.Sheets[name];
                const reference = sheet["!fullref"] || sheet["!ref"];
                const end = reference ? XLSX.utils.decode_range(reference).e : { r: -1, c: -1 };
                const cells = {};
                Object.keys(sheet).forEach(function (address) {
                    if (address[0] === "!") return;
                    const position = XLSX.utils.decode_cell(address);
                    if (position.r >= rowLimit || position.c >= columnLimit) return;
                    const cell = sheet[address];
                    const value = cell.v == null ? (cell.f ? "=" + cell.f : "") : XLSX.utils.format_cell(cell);
                    if (value) cells[position.r * columnLimit + position.c] = value;
                });
                return { name: name, rows: Math.min(end.r + 1, rowLimit),
                    columns: Math.min(end.c + 1, columnLimit),
                    truncated: end.r >= rowLimit || end.c >= columnLimit, cells: cells };
            }));
        })
        """)
        guard let result = parse?.call(withArguments: [file.data.base64EncodedString(), file.format == .csv, rowLimit, columnLimit]),
              result.isString,
              let sheets = try? JSONDecoder().decode([SpreadsheetSheet].self, from: Data(result.toString().utf8)),
              !sheets.isEmpty else { throw Failure.invalidSpreadsheet }
        return sheets
    }
}

struct SpreadsheetPreview: View {
    let file: SpreadsheetFile
    @State private var sheets: [SpreadsheetSheet] = []
    @State private var selection = 0
    @State private var error: String?

    var body: some View {
        VStack(spacing: 0) {
            if let error {
                ContentUnavailableView("Spreadsheet Preview Unavailable", systemImage: "tablecells",
                                       description: Text(error))
            } else if sheets.indices.contains(selection) {
                if sheets.count > 1 {
                    Picker("Worksheet", selection: $selection) {
                        ForEach(sheets.indices, id: \.self) { index in
                            Text(sheets[index].name).tag(index)
                        }
                    }.frame(maxWidth: 300).padding(8)
                }
                let sheet = sheets[selection]
                if sheet.rows == 0 || sheet.columns == 0 {
                    ContentUnavailableView("Empty Worksheet", systemImage: "tablecells")
                } else {
                    SpreadsheetGrid(sheet: sheet).id(selection)
                    if sheet.truncated {
                        Text("Preview shows up to 10,000 rows and 256 columns.")
                            .font(.caption).foregroundStyle(.secondary).padding(5)
                    }
                }
            } else {
                ProgressView("Opening spreadsheet…").frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: file.id) {
            error = nil
            let input = file
            let result = await Task.detached(priority: .userInitiated) { Result { try SpreadsheetReader.read(input) } }.value
            guard !Task.isCancelled else { return }
            switch result {
            case .success(let updated):
                selection = min(selection, updated.count - 1)
                sheets = updated
            case .failure(let failure):
                error = failure.localizedDescription
            }
        }
    }
}

private struct SpreadsheetGrid: NSViewRepresentable {
    let sheet: SpreadsheetSheet

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let table = NSTableView()
        table.setAccessibilityLabel("Spreadsheet")
        table.usesAlternatingRowBackgroundColors = true
        table.gridStyleMask = [.solidHorizontalGridLineMask, .solidVerticalGridLineMask]
        table.columnAutoresizingStyle = .noColumnAutoresizing
        table.allowsColumnReordering = false
        table.dataSource = context.coordinator
        table.delegate = context.coordinator
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.documentView = table
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let table = scroll.documentView as? NSTableView, context.coordinator.sheet?.id != sheet.id else { return }
        context.coordinator.sheet = sheet
        if table.tableColumns.count != sheet.columns + 1 {
            table.tableColumns.forEach { table.removeTableColumn($0) }
            for index in -1..<sheet.columns {
                let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(String(index)))
                column.title = index < 0 ? "#" : Self.columnName(index)
                column.width = index < 0 ? 56 : 140
                table.addTableColumn(column)
            }
        }
        table.reloadData()
    }

    private static func columnName(_ index: Int) -> String {
        var number = index + 1
        var name = ""
        while number > 0 {
            number -= 1
            name = String(UnicodeScalar(65 + number % 26)!) + name
            number /= 26
        }
        return name
    }

    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        var sheet: SpreadsheetSheet?

        func numberOfRows(in tableView: NSTableView) -> Int { sheet?.rows ?? 0 }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard let identifier = tableColumn?.identifier, let column = Int(identifier.rawValue), let sheet else { return nil }
            let cell = tableView.makeView(withIdentifier: identifier, owner: nil) as? NSTextField
                ?? NSTextField(labelWithString: "")
            cell.identifier = identifier
            cell.stringValue = column < 0 ? String(row + 1) : sheet.value(row: row, column: column)
            cell.textColor = column < 0 ? .secondaryLabelColor : .labelColor
            cell.alignment = column < 0 ? .right : .left
            cell.lineBreakMode = .byTruncatingTail
            cell.isSelectable = true
            cell.toolTip = cell.stringValue.isEmpty ? nil : cell.stringValue
            return cell
        }
    }
}
