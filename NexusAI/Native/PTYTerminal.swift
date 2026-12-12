// PTYTerminal.swift — NexusAI native (build 25)
// VT100/xterm terminal emulator for the interactive PTY session
// (ISHKernelBridge terminal API). The guest shell runs on a real PTY
// slave, so this side must speak escape sequences: SGR colors
// (16/256/truecolor), cursor addressing, erase/insert/delete,
// scroll regions, alternate screen (vim/top/less), DECAWM wrap,
// application cursor keys, bracketed paste. Scrollback is kept for
// the main screen only, like xterm.
//
// Deliberately not implemented: mouse reporting (touch scrolls
// history instead), sixel/kitty graphics, OSC hyperlinks (consumed
// and ignored), character-set translation beyond ignoring G0/G1
// designations (Alpine/BusyBox output is UTF-8).

import Foundation

enum TermColor: Equatable {
    case `default`
    case ansi(Int)                 // 0-255 palette index
    case rgb(UInt8, UInt8, UInt8)
}

struct TermAttrs: Equatable {
    var fg: TermColor = .default
    var bg: TermColor = .default
    var bold = false
    var dim = false
    var italic = false
    var underline = false
    var inverse = false
}

struct TermCell: Equatable {
    var glyph: String = " "        // one grapheme (+ combining marks)
    var width: Int = 1             // 1, or 2 for East-Asian wide
    var attrs = TermAttrs()
    static let blank = TermCell()
}

/// One screen (main or alternate): grid + cursor + modes that are
/// per-screen in xterm.
private struct TermScreen {
    var grid: [[TermCell]]
    var cursorRow = 0
    var cursorCol = 0
    var savedRow = 0
    var savedCol = 0
    var savedAttrs = TermAttrs()
    var scrollTop = 0
    var scrollBottom: Int          // inclusive
    var wrapPending = false

    init(cols: Int, rows: Int) {
        grid = Array(repeating: Array(repeating: .blank, count: cols),
                     count: rows)
        scrollBottom = rows - 1
    }
}

@MainActor
final class TerminalEmulator: ObservableObject {
    @Published private(set) var version = 0   // bumped on any change

    private(set) var cols: Int
    private(set) var rows: Int
    private var main: TermScreen
    private var alt: TermScreen?
    private var attrs = TermAttrs()
    private var insertMode = false
    private(set) var cursorVisible = true
    private(set) var applicationCursorKeys = false
    private(set) var bracketedPaste = false
    /// Scrollback lines (main screen only), oldest first.
    private(set) var scrollback: [[TermCell]] = []
    private let scrollbackCap = 2000

    // Parser state.
    private enum ParseState {
        case ground, escape, csi, osc, oscEscape, charset, escIntermediate
    }
    private var state: ParseState = .ground
    private var csiParams: [Int] = []
    private var csiCurrent: Int? = nil
    private var csiPrivate = false
    private var utf8Pending: [UInt8] = []

    init(cols: Int = 80, rows: Int = 24) {
        self.cols = max(cols, 10)
        self.rows = max(rows, 4)
        main = TermScreen(cols: self.cols, rows: self.rows)
    }

    private var screen: TermScreen {
        get { alt ?? main }
        set { if alt != nil { alt = newValue } else { main = newValue } }
    }
    var isAltScreen: Bool { alt != nil }
    var cursorRow: Int { screen.cursorRow }
    var cursorCol: Int { screen.cursorCol }

    /// Visible row `index` counting scrollback: 0 is the oldest
    /// scrollback line, scrollback.count is the top screen row.
    func line(at index: Int) -> [TermCell]? {
        if index < scrollback.count { return scrollback[index] }
        let row = index - scrollback.count
        guard row >= 0, row < rows else { return nil }
        return screen.grid[row]
    }
    var totalLines: Int { scrollback.count + rows }

    func resize(cols newCols: Int, rows newRows: Int) {
        let c = max(newCols, 10), r = max(newRows, 4)
        guard c != cols || r != rows else { return }
        cols = c; rows = r
        main = resized(main)
        if let a = alt { alt = resized(a) }
        version += 1
    }

    private func resized(_ s: TermScreen) -> TermScreen {
        var out = TermScreen(cols: cols, rows: rows)
        // Keep the bottom rows (prompt stays visible on shrink).
        let keep = min(s.grid.count, rows)
        for i in 0..<keep {
            let src = s.grid[s.grid.count - keep + i]
            out.grid[rows - keep + i] = Array(src.prefix(cols))
                + Array(repeating: .blank,
                        count: max(0, cols - src.count))
        }
        out.cursorRow = min(max(s.cursorRow - (s.grid.count - keep), 0),
                            rows - 1)
        out.cursorCol = min(s.cursorCol, cols - 1)
        out.scrollTop = 0
        out.scrollBottom = rows - 1
        return out
    }

    func clearScrollback() {
        scrollback.removeAll()
        version += 1
    }

    /// Plain-text dump (scrollback + screen) for copy.
    func plainText() -> String {
        var lines: [String] = []
        for i in 0..<totalLines {
            guard let cells = line(at: i) else { continue }
            var text = ""
            for cell in cells where cell.width > 0 { text += cell.glyph }
            while text.hasSuffix(" ") { text.removeLast() }
            lines.append(text)
        }
        while lines.last?.isEmpty == true { lines.removeLast() }
        return lines.joined(separator: "\n")
    }

    // MARK: - Feeding bytes

    func feed(_ data: Data) {
        for byte in data { consume(byte) }
        version += 1
    }

    private func consume(_ byte: UInt8) {
        switch state {
        case .ground:
            consumeGround(byte)
        case .escape:
            consumeEscape(byte)
        case .csi:
            consumeCSI(byte)
        case .osc:
            if byte == 0x07 { state = .ground }          // BEL ends OSC
            else if byte == 0x1B { state = .oscEscape }  // maybe ST
        case .oscEscape:
            state = .ground
            if byte != 0x5C { consumeGround(0x1B); consume(byte) }
        case .charset, .escIntermediate:
            state = .ground   // designation/intermediate byte consumed
        }
    }

    private func consumeGround(_ byte: UInt8) {
        if !utf8Pending.isEmpty || byte >= 0x80 {
            utf8Pending.append(byte)
            if let scalar = decodeUTF8() {
                utf8Pending.removeAll()
                printScalar(scalar)
            } else if utf8Pending.count > 4 {
                utf8Pending.removeAll()
                printScalar("\u{FFFD}")
            }
            return
        }
        switch byte {
        case 0x1B: state = .escape
        case 0x0D: // CR
            var s = screen; s.cursorCol = 0; s.wrapPending = false; screen = s
        case 0x0A, 0x0B, 0x0C: lineFeed()
        case 0x08: // BS
            var s = screen
            s.cursorCol = max(0, s.cursorCol - 1); s.wrapPending = false
            screen = s
        case 0x09: // TAB
            var s = screen
            s.cursorCol = min(cols - 1, (s.cursorCol / 8 + 1) * 8)
            s.wrapPending = false
            screen = s
        case 0x07: break // BEL
        case 0x0E, 0x0F: break // SO/SI charset shift: ignore
        default:
            if byte >= 0x20 && byte != 0x7F {
                printScalar(UnicodeScalar(byte))
            }
        }
    }

    /// Returns the scalar when utf8Pending holds a complete sequence,
    /// nil when more bytes are needed (or the sequence is invalid and
    /// short enough to still be a prefix).
    private func decodeUTF8() -> UnicodeScalar? {
        let b = utf8Pending
        let need: Int
        switch b[0] {
        case 0xC2...0xDF: need = 2
        case 0xE0...0xEF: need = 3
        case 0xF0...0xF4: need = 4
        default: return "\u{FFFD}"
        }
        guard b.count >= need else { return nil }
        let text = String(decoding: b.prefix(need), as: UTF8.self)
        return text.unicodeScalars.first ?? "\u{FFFD}"
    }

    private func consumeEscape(_ byte: UInt8) {
        state = .ground
        switch byte {
        case 0x5B: // [
            state = .csi
            csiParams = []; csiCurrent = nil; csiPrivate = false
        case 0x5D: state = .osc // ]
        case 0x28, 0x29, 0x2A, 0x2B: state = .charset // ( ) * +
        case 0x23: state = .escIntermediate            // # (DECALN etc.)
        case 0x37: saveCursor()                        // 7
        case 0x38: restoreCursor()                     // 8
        case 0x44: lineFeed()                          // D IND
        case 0x45:                                     // E NEL
            var s = screen; s.cursorCol = 0; screen = s; lineFeed()
        case 0x4D: reverseIndex()                      // M RI
        case 0x63: reset()                             // c RIS
        default: break // = > and anything else: ignore
        }
    }

    private func consumeCSI(_ byte: UInt8) {
        switch byte {
        case 0x30...0x39:
            csiCurrent = (csiCurrent ?? 0) * 10 + Int(byte - 0x30)
        case 0x3B: // ;
            csiParams.append(csiCurrent ?? -1); csiCurrent = nil
        case 0x3F: csiPrivate = true // ?
        case 0x3A: // : sub-parameter separator: treat like ;
            csiParams.append(csiCurrent ?? -1); csiCurrent = nil
        case 0x20...0x2F:
            break // intermediates (space, !, ", $...) ignored
        case 0x40...0x7E:
            csiParams.append(csiCurrent ?? -1); csiCurrent = nil
            state = .ground
            handleCSI(final: byte, params: csiParams, priv: csiPrivate)
        default:
            state = .ground
            consume(byte)
        }
    }

    private func param(_ params: [Int], _ i: Int, default def: Int) -> Int {
        guard i < params.count, params[i] >= 0 else { return def }
        return params[i]
    }

    private func handleCSI(final: UInt8, params: [Int], priv: Bool) {
        var s = screen
        let n = max(param(params, 0, default: 1), 1)
        switch final {
        case 0x41: s.cursorRow = max(0, s.cursorRow - n)              // A
        case 0x42: s.cursorRow = min(rows - 1, s.cursorRow + n)       // B
        case 0x43: s.cursorCol = min(cols - 1, s.cursorCol + n)       // C
        case 0x44: s.cursorCol = max(0, s.cursorCol - n)              // D
        case 0x45: s.cursorRow = min(rows - 1, s.cursorRow + n); s.cursorCol = 0 // E
        case 0x46: s.cursorRow = max(0, s.cursorRow - n); s.cursorCol = 0       // F
        case 0x47, 0x60: s.cursorCol = min(cols - 1, n - 1)           // G `
        case 0x48, 0x66:                                              // H f
            s.cursorRow = min(rows - 1, max(param(params, 0, default: 1), 1) - 1)
            s.cursorCol = min(cols - 1, max(param(params, 1, default: 1), 1) - 1)
        case 0x64: s.cursorRow = min(rows - 1, n - 1)                 // d
        case 0x65: s.cursorRow = min(rows - 1, s.cursorRow + n)       // e
        case 0x4A: eraseDisplay(mode: param(params, 0, default: 0), &s) // J
        case 0x4B: eraseLine(mode: param(params, 0, default: 0), &s)    // K
        case 0x4C: insertLines(n, &s)                                 // L
        case 0x4D: deleteLines(n, &s)                                 // M
        case 0x50: deleteChars(n, &s)                                 // P
        case 0x40: insertBlankChars(n, &s)                            // @
        case 0x58: eraseChars(n, &s)                                  // X
        case 0x53: scrollUp(n, &s, saveToScrollback: false)           // S
        case 0x54: scrollDown(n, &s)                                  // T
        case 0x6D: applySGR(params)                                   // m
        case 0x72:                                                    // r
            let top = max(param(params, 0, default: 1), 1) - 1
            let bottom = min(rows, max(param(params, 1, default: rows), 1)) - 1
            if bottom > top {
                s.scrollTop = top; s.scrollBottom = bottom
            }
            s.cursorRow = 0; s.cursorCol = 0
        case 0x73: screen = s; saveCursor(); return                   // s
        case 0x75: screen = s; restoreCursor(); return                // u
        case 0x68, 0x6C:                                              // h l
            setModes(params, priv: priv, enabled: final == 0x68, &s)
        default:
            break // DA, DSR, window ops...: no reply needed for our use
        }
        s.wrapPending = false
        screen = s
    }

    private func setModes(_ params: [Int], priv: Bool, enabled: Bool,
                          _ s: inout TermScreen) {
        for p in params where p >= 0 {
            if priv {
                switch p {
                case 1: applicationCursorKeys = enabled
                case 25: cursorVisible = enabled
                case 47, 1047:
                    if enabled { enterAlt(clear: p == 1047) } else { exitAlt() }
                    s = screen
                case 1048:
                    if enabled { saveCursor() } else { restoreCursor() }
                    s = screen
                case 1049:
                    if enabled { saveCursor(); enterAlt(clear: true) }
                    else { exitAlt(); restoreCursor() }
                    s = screen
                case 2004: bracketedPaste = enabled
                default: break // mouse modes, focus, etc.: ignore
                }
            } else if p == 4 {
                insertMode = enabled
            }
        }
    }

    private func enterAlt(clear: Bool) {
        guard alt == nil else { return }
        alt = TermScreen(cols: cols, rows: rows)
        if !clear { alt?.grid = main.grid }
    }

    private func exitAlt() { alt = nil }

    private func saveCursor() {
        var s = screen
        s.savedRow = s.cursorRow; s.savedCol = s.cursorCol
        s.savedAttrs = attrs
        screen = s
    }

    private func restoreCursor() {
        var s = screen
        s.cursorRow = min(s.savedRow, rows - 1)
        s.cursorCol = min(s.savedCol, cols - 1)
        attrs = s.savedAttrs
        screen = s
    }

    private func reset() {
        main = TermScreen(cols: cols, rows: rows)
        alt = nil
        attrs = TermAttrs()
        insertMode = false
        cursorVisible = true
        applicationCursorKeys = false
        bracketedPaste = false
    }

    // MARK: - Screen operations

    private func lineFeed() {
        var s = screen
        if s.cursorRow == s.scrollBottom {
            scrollUp(1, &s, saveToScrollback: alt == nil
                     && s.scrollTop == 0)
        } else if s.cursorRow < rows - 1 {
            s.cursorRow += 1
        }
        s.wrapPending = false
        screen = s
    }

    private func reverseIndex() {
        var s = screen
        if s.cursorRow == s.scrollTop {
            scrollDown(1, &s)
        } else if s.cursorRow > 0 {
            s.cursorRow -= 1
        }
        screen = s
    }

    private func blankLine() -> [TermCell] {
        var cell = TermCell.blank
        cell.attrs.bg = attrs.bg
        return Array(repeating: cell, count: cols)
    }

    private func scrollUp(_ n: Int, _ s: inout TermScreen,
                          saveToScrollback: Bool) {
        let count = min(n, s.scrollBottom - s.scrollTop + 1)
        guard count > 0 else { return }
        if saveToScrollback {
            for i in 0..<count {
                scrollback.append(s.grid[s.scrollTop + i])
            }
            if scrollback.count > scrollbackCap {
                scrollback.removeFirst(scrollback.count - scrollbackCap)
            }
        }
        s.grid.removeSubrange(s.scrollTop..<(s.scrollTop + count))
        for _ in 0..<count {
            s.grid.insert(blankLine(), at: s.scrollBottom - count + 1)
        }
    }

    private func scrollDown(_ n: Int, _ s: inout TermScreen) {
        let count = min(n, s.scrollBottom - s.scrollTop + 1)
        guard count > 0 else { return }
        s.grid.removeSubrange((s.scrollBottom - count + 1)...s.scrollBottom)
        for _ in 0..<count {
            s.grid.insert(blankLine(), at: s.scrollTop)
        }
    }

    private func insertLines(_ n: Int, _ s: inout TermScreen) {
        guard s.cursorRow >= s.scrollTop,
              s.cursorRow <= s.scrollBottom else { return }
        let count = min(n, s.scrollBottom - s.cursorRow + 1)
        s.grid.removeSubrange((s.scrollBottom - count + 1)...s.scrollBottom)
        for _ in 0..<count { s.grid.insert(blankLine(), at: s.cursorRow) }
    }

    private func deleteLines(_ n: Int, _ s: inout TermScreen) {
        guard s.cursorRow >= s.scrollTop,
              s.cursorRow <= s.scrollBottom else { return }
        let count = min(n, s.scrollBottom - s.cursorRow + 1)
        s.grid.removeSubrange(s.cursorRow..<(s.cursorRow + count))
        for _ in 0..<count {
            s.grid.insert(blankLine(), at: s.scrollBottom - count + 1)
        }
    }

    private func eraseDisplay(mode: Int, _ s: inout TermScreen) {
        switch mode {
        case 0:
            eraseLine(mode: 0, &s)
            for r in (s.cursorRow + 1)..<rows { s.grid[r] = blankLine() }
        case 1:
            eraseLine(mode: 1, &s)
            for r in 0..<s.cursorRow { s.grid[r] = blankLine() }
        case 2:
            for r in 0..<rows { s.grid[r] = blankLine() }
        case 3:
            for r in 0..<rows { s.grid[r] = blankLine() }
            scrollback.removeAll()
        default: break
        }
    }

    private func eraseLine(mode: Int, _ s: inout TermScreen) {
        let blank = blankLine()
        switch mode {
        case 0:
            for c in s.cursorCol..<cols { s.grid[s.cursorRow][c] = blank[c] }
        case 1:
            for c in 0...s.cursorCol { s.grid[s.cursorRow][c] = blank[c] }
        case 2:
            s.grid[s.cursorRow] = blank
        default: break
        }
    }

    private func deleteChars(_ n: Int, _ s: inout TermScreen) {
        let row = s.cursorRow
        let count = min(n, cols - s.cursorCol)
        s.grid[row].removeSubrange(s.cursorCol..<(s.cursorCol + count))
        s.grid[row].append(contentsOf: Array(
            repeating: blankLine()[0], count: count))
    }

    private func insertBlankChars(_ n: Int, _ s: inout TermScreen) {
        let row = s.cursorRow
        let count = min(n, cols - s.cursorCol)
        s.grid[row].insert(contentsOf: Array(
            repeating: blankLine()[0], count: count), at: s.cursorCol)
        s.grid[row] = Array(s.grid[row].prefix(cols))
    }

    private func eraseChars(_ n: Int, _ s: inout TermScreen) {
        let blank = blankLine()[0]
        let end = min(cols, s.cursorCol + n)
        for c in s.cursorCol..<end { s.grid[s.cursorRow][c] = blank }
    }

    private func applySGR(_ params: [Int]) {
        let list = params.isEmpty || params == [-1] ? [0] : params
        var i = 0
        while i < list.count {
            let p = list[i] < 0 ? 0 : list[i]
            switch p {
            case 0: attrs = TermAttrs()
            case 1: attrs.bold = true
            case 2: attrs.dim = true
            case 3: attrs.italic = true
            case 4: attrs.underline = true
            case 7: attrs.inverse = true
            case 22: attrs.bold = false; attrs.dim = false
            case 23: attrs.italic = false
            case 24: attrs.underline = false
            case 27: attrs.inverse = false
            case 30...37: attrs.fg = .ansi(p - 30)
            case 38, 48:
                let isFg = p == 38
                if i + 2 < list.count, list[i + 1] == 5 {
                    if isFg { attrs.fg = .ansi(list[i + 2] & 0xFF) }
                    else { attrs.bg = .ansi(list[i + 2] & 0xFF) }
                    i += 2
                } else if i + 4 < list.count, list[i + 1] == 2 {
                    let color = TermColor.rgb(
                        UInt8(clamping: list[i + 2]),
                        UInt8(clamping: list[i + 3]),
                        UInt8(clamping: list[i + 4]))
                    if isFg { attrs.fg = color } else { attrs.bg = color }
                    i += 4
                }
            case 39: attrs.fg = .default
            case 40...47: attrs.bg = .ansi(p - 40)
            case 49: attrs.bg = .default
            case 90...97: attrs.fg = .ansi(p - 90 + 8)
            case 100...107: attrs.bg = .ansi(p - 100 + 8)
            default: break
            }
            i += 1
        }
    }

    // MARK: - Printing

    private func printScalar(_ scalar: UnicodeScalar) {
        if scalar.properties.isJoinControl { return }
        let width = Self.scalarWidth(scalar)
        if width == 0 {
            // Combining mark: attach to the previous cell.
            var s = screen
            let col = s.wrapPending ? cols - 1 : max(0, s.cursorCol - 1)
            s.grid[s.cursorRow][col].glyph += String(scalar)
            screen = s
            return
        }
        var s = screen
        if s.wrapPending {
            s.cursorCol = 0
            screen = s
            lineFeed()
            s = screen
        }
        if width == 2 && s.cursorCol == cols - 1 {
            // Wide char does not fit: blank the last cell, wrap.
            s.grid[s.cursorRow][s.cursorCol] = blankLine()[0]
            s.cursorCol = 0
            screen = s
            lineFeed()
            s = screen
        }
        if insertMode { insertBlankChars(width, &s) }
        var cell = TermCell()
        cell.glyph = String(scalar)
        cell.width = width
        cell.attrs = attrs
        s.grid[s.cursorRow][s.cursorCol] = cell
        if width == 2 && s.cursorCol + 1 < cols {
            var spacer = TermCell()
            spacer.glyph = ""
            spacer.width = 0
            spacer.attrs = attrs
            s.grid[s.cursorRow][s.cursorCol + 1] = spacer
        }
        if s.cursorCol + width >= cols {
            s.cursorCol = cols - 1
            s.wrapPending = true
        } else {
            s.cursorCol += width
        }
        screen = s
    }

    /// East-Asian wide/fullwidth = 2, combining/zero-width = 0, else 1.
    static func scalarWidth(_ scalar: UnicodeScalar) -> Int {
        let v = scalar.value
        if v == 0 { return 0 }
        if (0x0300...0x036F).contains(v) || (0x1AB0...0x1AFF).contains(v)
            || (0x1DC0...0x1DFF).contains(v) || (0x20D0...0x20FF).contains(v)
            || (0xFE00...0xFE0F).contains(v) || (0xFE20...0xFE2F).contains(v)
            || v == 0x200B || v == 0xFEFF {
            return 0
        }
        if (0x1100...0x115F).contains(v) || (0x2E80...0x303E).contains(v)
            || (0x3041...0x33FF).contains(v) || (0x3400...0x4DBF).contains(v)
            || (0x4E00...0x9FFF).contains(v) || (0xA000...0xA4CF).contains(v)
            || (0xAC00...0xD7A3).contains(v) || (0xF900...0xFAFF).contains(v)
            || (0xFE30...0xFE4F).contains(v) || (0xFF00...0xFF60).contains(v)
            || (0xFFE0...0xFFE6).contains(v) || (0x1F300...0x1F64F).contains(v)
            || (0x1F900...0x1F9FF).contains(v) || (0x20000...0x2FFFD).contains(v)
            || (0x30000...0x3FFFD).contains(v) {
            return 2
        }
        return 1
    }
}

// MARK: - Session

/// Owns the one interactive shell session. Lives for the process so
/// leaving the terminal page does not kill the shell (like Minis);
/// output keeps accumulating in the emulator.
@MainActor
final class TerminalSession: ObservableObject {
    static let shared = TerminalSession()

    let emulator = TerminalEmulator()
    @Published private(set) var state: State = .idle
    enum State: Equatable {
        case idle            // never started
        case starting
        case running
        case exited(Int)     // shell exited with code; can restart
        case failed(String)
    }

    private let inputQueue = DispatchQueue(
        label: "com.example.nexusai.terminal.input", qos: .userInitiated)

    // Output arrives on the bridge's serial queue in chunks that may
    // split escape sequences; buffer + coalesce onto the main queue so
    // chunk order is preserved exactly (unstructured Tasks would not
    // guarantee it) and redraws batch up.
    private final class OutputBuffer: @unchecked Sendable {
        private let lock = NSLock()
        private var pending = Data()
        private var scheduled = false
        /// Append; returns true when the caller must schedule a flush.
        func append(_ data: Data) -> Bool {
            lock.lock(); defer { lock.unlock() }
            pending.append(data)
            if scheduled { return false }
            scheduled = true
            return true
        }
        func drain() -> Data {
            lock.lock(); defer { lock.unlock() }
            let data = pending
            pending = Data()
            scheduled = false
            return data
        }
    }
    private let outputBuffer = OutputBuffer()

    private init() {}

    nonisolated func enqueueOutput(_ data: Data) {
        if outputBuffer.append(data) {
            DispatchQueue.main.async {
                MainActor.assumeIsolated { TerminalSession.shared.flushOutput() }
            }
        }
    }

    private func flushOutput() {
        let data = outputBuffer.drain()
        if !data.isEmpty { emulator.feed(data) }
    }

    func startIfNeeded() {
        switch state {
        case .running, .starting: return
        default: break
        }
        state = .starting
        let cols = emulator.cols, rows = emulator.rows
        let extraEnv = AppStore.validEnv(AppStore.shared.envVars)
            .map { "\($0.key)=\($0.value)" }
        ISHSandbox.shared.ensureBooted { [weak self] result in
            // Completion on the sandbox queue; bridge launch is
            // synchronous execve+task_start, fine off-main.
            switch result {
            case .failure(let error):
                Task { @MainActor in
                    self?.state = .failed(error.localizedDescription)
                }
            case .success:
                do {
                    try ISHKernelBridge.shared().startTerminalSession(
                        withColumns: Int32(cols), rows: Int32(rows),
                        extraEnvironment: extraEnv,
                        outputHandler: { data in
                            TerminalSession.shared.enqueueOutput(data)
                        },
                        exitHandler: { code in
                            DispatchQueue.main.async {
                                MainActor.assumeIsolated {
                                    let session = TerminalSession.shared
                                    session.flushOutput()
                                    session.emulator.feed(Data(
                                        "\r\n[会话已结束，退出码 \(code)，点右上角重启]\r\n"
                                            .utf8))
                                    if session.state == .running
                                        || session.state == .starting {
                                        session.state = .exited(Int(code))
                                    }
                                }
                            }
                        })
                    Task { @MainActor in
                        guard let self = self else { return }
                        self.state = .running
                        // Geometry may have changed while booting.
                        self.resize(cols: self.emulator.cols,
                                    rows: self.emulator.rows)
                    }
                } catch {
                    Task { @MainActor in
                        self?.state = .failed(error.localizedDescription)
                    }
                }
            }
        }
    }

    func restart() {
        ISHKernelBridge.shared().terminateTerminalSession()
        state = .idle
        emulator.feed(Data("\r\n[重启会话]\r\n".utf8))
        // Give the old shell a moment to die so the bridge does not see
        // it as still running and no-op the start.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            self?.startIfNeeded()
        }
    }

    func send(_ data: Data) {
        guard state == .running else { return }
        inputQueue.async {
            ISHKernelBridge.shared().sendTerminalInput(data)
        }
    }

    func send(text: String) { send(Data(text.utf8)) }

    func resize(cols: Int, rows: Int) {
        emulator.resize(cols: cols, rows: rows)
        ISHKernelBridge.shared().setTerminalColumns(
            Int32(emulator.cols), rows: Int32(emulator.rows))
    }
}
