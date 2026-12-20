#!/bin/sh
set -eu
macos_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
swift package --package-path "$macos_root" --disable-sandbox resolve
# Apply the reviewed SwiftTerm 1.5.1 selection fixes after fresh resolutions:
# extraction endpoints, screen-relative mouse coordinates, output reconciliation,
# and Shift-drag selection while an application has requested mouse reporting.
python3 - "$macos_root/.build/checkouts/SwiftTerm/Sources/SwiftTerm/SelectionService.swift" <<'PY'
import pathlib
import stat
import sys

path = pathlib.Path(sys.argv[1])
source = path.read_text()
original = '''let max = if Position.compare(start, end) == .after {
            end
        } else {
            start
        }'''
corrected = '''let max = if Position.compare(start, end) == .after {
            start
        } else {
            end
        }'''
if source.count(original) == 1:
    mode = stat.S_IMODE(path.stat().st_mode)
    try:
        path.chmod(mode | stat.S_IWUSR)
        path.write_text(source.replace(original, corrected, 1))
    finally:
        path.chmod(mode)
elif source.count(corrected) != 1:
    sys.exit('SwiftTerm selection patch no longer matches; review the dependency before building.')

def change(path, original, corrected):
    source = path.read_text()
    # Insertions retain the original anchor inside their replacement.
    if original in corrected and source.count(corrected) == 1:
        return
    if source.count(original) == 1:
        mode = stat.S_IMODE(path.stat().st_mode)
        try:
            path.chmod(mode | stat.S_IWUSR)
            path.write_text(source.replace(original, corrected, 1))
        finally:
            path.chmod(mode)
    elif source.count(corrected) != 1:
        sys.exit(f'SwiftTerm patch no longer matches {path.name}; review before building.')

root = path.parents[0]
mac = root / 'Mac/MacTerminalView.swift'
apple = root / 'Apple/AppleTerminalView.swift'
# All Studio terminal panes use the same history capacity on macOS.
change(apple, '''        let terminalOptions = TerminalOptions(cols: Int(width / cellDimension.width),
                                              rows: Int(height / cellDimension.height))''', '''        #if os(macOS)
        let scrollback = 5_000
        #else
        let scrollback = TerminalOptions.default.scrollback
        #endif
        let terminalOptions = TerminalOptions(cols: Int(width / cellDimension.width),
                                              rows: Int(height / cellDimension.height),
                                              scrollback: scrollback)''')
# Private CSI u sequences belong to keyboard negotiation, not cursor restore.
# A probe after drawing a prompt must leave the cursor on that prompt.
change(root / 'Terminal.swift',
       'parser.csiHandlers [UInt8 (ascii: "u")] = { [unowned self] pars, collect in cmdRestoreCursor (pars, collect) }',
       '''parser.csiHandlers [UInt8 (ascii: "u")] = { [unowned self] pars, collect in
            guard collect.isEmpty else { return }
            cmdRestoreCursor (pars, collect)
        }''')
# Inline programs scroll the region above their composer with CSI S. Preserve
# those rows in the primary buffer, just as a line feed at the margin does.
terminal = root / 'Terminal.swift'
change(terminal, '''    func cmdScrollUp (_ pars: [Int], _ collect: cstring)
    {''', '''    func cmdScrollUp (_ pars: [Int], _ collect: cstring)
    {
        if collect.isEmpty && buffer.hasScrollback && buffer.scrollTop == 0 && !marginMode {
            let count = min(buffer.scrollBottom + 1, max(pars.first ?? 1, 1))
            for _ in 0..<count { scroll() }
            return
        }''')
change(terminal, '''    var userScrolling = false
    var lineFeedMode = false''', '    var lineFeedMode = false')
change(terminal, '''    public func scroll (isWrapped: Bool = false)
    {
        let buffer = self.buffer''', '''    public func scroll (isWrapped: Bool = false)
    {
        let buffer = self.buffer
        let userScrolling = buffer.yDisp < buffer.yBase''')
# Expose the shared keyboard hook so the app can map Home/End per terminal mode.
change(mac, '    public override func keyDown(with event: NSEvent) {',
       '    open override func keyDown(with event: NSEvent) {')
# Shared wheel handling: native scrollback, mouse reporting, and Shift bypass.
change(mac, '''    public override func scrollWheel(with event: NSEvent) {
        if event.deltaY == 0 {
            return
        }
        let velocity = calcScrollingVelocity(delta: Int (abs (event.deltaY)))
        if event.deltaY > 0 {
            scrollUp (lines: velocity)
        } else {
            scrollDown(lines: velocity)
        }
    }''', '''    public override func scrollWheel(with event: NSEvent) {
        // AppKit maps Shift-wheel to the horizontal axis. Treat that as vertical
        // history navigation when Shift is used to bypass mouse reporting.
        let studioScrollDelta = event.deltaY != 0 ? event.deltaY
            : (event.modifierFlags.contains(.shift) ? event.deltaX : 0)
        if studioScrollDelta == 0 {
            return
        }
        let velocity = calcScrollingVelocity(delta: Int (abs (studioScrollDelta)))
        if allowMouseReporting && !event.modifierFlags.contains(.shift) && terminal.mouseMode != .off {
            let hit = calculateMouseHit(with: event)
            let flags = terminal.encodeButton(button: studioScrollDelta > 0 ? 4 : 5,
                release: false, shift: false, meta: event.modifierFlags.contains(.option),
                control: event.modifierFlags.contains(.control))
            for _ in 0..<min(velocity, 20) {
                terminal.sendEvent(buttonFlags: flags, x: hit.grid.col,
                    y: min(max(hit.grid.row, 0), terminal.rows - 1),
                    pixelX: hit.pixels.col, pixelY: hit.pixels.row)
            }
            return
        }
        if studioScrollDelta > 0 {
            scrollUp (lines: velocity)
        } else {
            scrollDown(lines: velocity)
        }
    }''')
if 'Restore the native input responder.' not in mac.read_text():
    change(mac, '    public override func mouseDown(with event: NSEvent) {', '''    public override func mouseDown(with event: NSEvent) {
        // A SwiftUI tab update is not guaranteed when the user clicks back
        // after focusing another control. Restore the native input responder.
        if window?.attachedSheet == nil { window?.makeFirstResponder(self) }''')
change(mac,
       'let row = Int ((frame.height-point.y) / cellDimension.height) + terminal.buffer.yDisp',
       'let row = Int ((frame.height-point.y) / cellDimension.height)')
# Use SwiftTerm's own cell geometry and wrap markers for local file links.
change(mac, '    public override func mouseUp(with event: NSEvent) {',
       '    open override func mouseUp(with event: NSEvent) {')
change(mac, '    public override func mouseDragged(with event: NSEvent) {',
       '    open override func mouseDragged(with event: NSEvent) {')
change(mac, '    public override func mouseDown(with event: NSEvent) {',
       '''    public func studioLinkHit(at point: CGPoint) -> (link: String?, text: String, offset: Int)? {
        guard bounds.contains(point) else { return nil }
        let hit = calculateMouseHit(at: point).grid
        let buffer = terminal.buffer
        let row = buffer.yDisp + hit.row
        guard hit.row < terminal.rows, row < buffer.lines.count else { return nil }
        if let payload = buffer.lines[row][hit.col].getPayload() as? String,
           let separator = payload.firstIndex(of: ";") {
            return (String(payload[payload.index(after: separator)...]), "", 0)
        }

        var first = row
        while first > 0 && buffer.lines[first].isWrapped { first -= 1 }
        var last = row
        while last + 1 < buffer.lines.count && buffer.lines[last + 1].isWrapped { last += 1 }
        var text = ""
        var offset: Int?
        for lineIndex in first...last {
            let line = buffer.lines[lineIndex]
            var column = 0
            while column < terminal.cols {
                let cell = line[column]
                let width = max(Int(cell.width), 1)
                if lineIndex == row && (column..<(column + width)).contains(hit.col) {
                    offset = text.utf16.count
                }
                let character = cell.getCharacter()
                text.append(character == "\\0" ? " " : character)
                column += width
            }
        }
        return offset.map { (nil, text, $0) }
    }

    open override func mouseDown(with event: NSEvent) {''')
change(mac, '''    open func linefeed(source: Terminal) {
        selection.selectNone()
    }''', '''    open func linefeed(source: Terminal) {
        // Selection is reconciled against the buffer after output is parsed.
    }''')
change(mac, 'if allowMouseReporting && terminal.mouseMode.sendButtonPress()',
       'if allowMouseReporting && !event.modifierFlags.contains(.shift) && terminal.mouseMode.sendButtonPress()')
change(mac, 'if allowMouseReporting && terminal.mouseMode.sendButtonRelease()',
       'if allowMouseReporting && !event.modifierFlags.contains(.shift) && terminal.mouseMode.sendButtonRelease()')
change(mac, 'if allowMouseReporting {', 'if allowMouseReporting && !event.modifierFlags.contains(.shift) {')
change(mac, '''        case 1:
            if selection.active == true {
                if event.modifierFlags.contains(.shift) {
                    selection.shiftExtend(row: hit.row, col: hit.col)
                } else {
                    selection.active = false
                }
            }''', '''        case 1:
            if selection.active && event.modifierFlags.contains(.shift) {
                selection.shiftExtend(row: hit.row, col: hit.col)
            } else {
                selection.setSoftStart(row: hit.row, col: hit.col)
            }''')
change(apple, '''        search.invalidate()
        selection.active = false
        startDisplayUpdates()''', '''        search.invalidate()
        #if os(macOS)
        selection.beginOutput()
        #else
        selection.active = false
        #endif
        startDisplayUpdates()''')
change(apple, '''    func feedFinish ()
    {
        suspendDisplayUpdates ()''', '''    func feedFinish ()
    {
        #if os(macOS)
        selection.endOutput()
        #endif
        suspendDisplayUpdates ()''')
change(path, '    public func getSelectedText () -> String {', '''    // Keep buffer-relative selection anchors while output scrolls or evicts history.
    private var outputSnapshot: (buffer: Buffer, top: Int, start: Position, end: Position,
                                 pivot: Position?, first: BufferLine, last: BufferLine, text: String)?

    func beginOutput() {
        outputSnapshot = nil
        guard active else { return }
        let buffer = terminal.buffer
        guard start.row >= 0, start.row < buffer.lines.count,
              end.row >= 0, buffer.lines.count > 0 else { selectNone(); return }
        let boundedEnd = Position(col: end.col, row: min(end.row, buffer.lines.count - 1))
        outputSnapshot = (buffer, buffer.linesTop, start, boundedEnd, pivot,
                          buffer.lines[start.row], buffer.lines[boundedEnd.row], getSelectedText())
    }

    func endOutput() {
        guard let saved = outputSnapshot else { return }
        defer { outputSnapshot = nil }
        guard active else { return }
        let buffer = terminal.buffer
        let delta = buffer.linesTop - saved.top
        let firstRow = saved.start.row - delta
        let lastRow = saved.end.row - delta
        guard buffer === saved.buffer, delta >= 0,
              firstRow >= 0, lastRow >= 0,
              firstRow < buffer.lines.count, lastRow < buffer.lines.count,
              buffer.lines[firstRow] === saved.first, buffer.lines[lastRow] === saved.last else {
            selectNone()
            return
        }
        start = Position(col: saved.start.col, row: firstRow)
        end = Position(col: saved.end.col, row: lastRow)
        if let oldPivot = saved.pivot {
            pivot = oldPivot.row >= delta ? Position(col: oldPivot.col, row: oldPivot.row - delta) : nil
        }
        guard getSelectedText() == saved.text else { selectNone(); return }
        setActiveAndNotify()
    }

    public func getSelectedText () -> String {''')
PY
