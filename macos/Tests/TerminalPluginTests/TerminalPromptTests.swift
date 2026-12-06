import SwiftTerm

final class TerminalPromptTests {
    func testKeyboardProtocolQueriesKeepCursorOnPrompt() throws {
        let emulator = HeadlessTerminal { _ in }
        let terminal = emulator.terminal!
        // The CLI saves its starting cursor, draws a prompt several rows lower,
        // and then probes whether the terminal supports extended keyboard input.
        terminal.feed(text: "\u{1b}[3;1H\u{1b}7Banner\u{1b}[9;1H> ")
        for sequence in ["?u", ">1u", "=1u", "<u"] {
            // Terminal reads may split anywhere in the sequence.
            terminal.feed(text: "\u{1b}[")
            terminal.feed(text: sequence)
            try expectEqual(terminal.getCursorLocation().y, 8)
            try expectEqual(terminal.getCursorLocation().x, 2)
        }
        terminal.feed(text: "Hello Codex")
        try expectEqual(terminal.getLine(row: 2)?.translateToString(trimRight: true), "Banner")
        try expectEqual(terminal.getLine(row: 8)?.translateToString(trimRight: true), "> Hello Codex")

        // Keep both legitimate restore forms working.
        terminal.feed(text: "\u{1b}[u")
        try expectEqual(terminal.getCursorLocation().y, 2)
        terminal.feed(text: "\u{1b}[9;1H\u{1b}8")
        try expectEqual(terminal.getCursorLocation().y, 2)
    }
}
