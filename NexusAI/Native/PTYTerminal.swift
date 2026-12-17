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
/// per-screen in xterm. A class, not a struct: the parser mutates
/// the current screen per printed scalar via a local alias
/// (`var s = screen`), and with a struct every mutation COW-copied
/// the outer grid array plus the touched row — thousands of cell
/// copies per feed slice on the main actor. Reference semantics are
/// safe here because screens are only ever replaced wholesale
/// (resize/reset/alt-enter) and never snapshotted by value; the one
/// shared-grid case (enterAlt clear:false) still COWs at the array
/// level when either screen writes.
private final class TermScreen {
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
    /// Scrollback (main screen only) as a ring buffer: appending past
    /// the cap overwrites the oldest line in O(1) instead of the old
    /// Array.removeFirst O(n) shift on every scrolled line.
    private let scrollbackCap = 2000
    private var scrollbackRing: [[TermCell]?] =
        Array(repeating: nil, count: 2000)
    private var scrollbackHead = 0        // ring index of oldest line
    private(set) var scrollbackCount = 0
    /// Cumulative lines ever appended to scrollback. Monotonic:
    /// ring eviction, clearScrollback() and CSI 3J never decrease
    /// it. TerminalView anchors on this — the absolute index of
    /// scrollback line i is (totalAppendedLines - scrollbackCount
    /// + i), stable as old lines are evicted, unlike a raw
    /// scrollback index which shifts under the reader.
    private(set) var totalAppendedLines = 0
    /// Ordered snapshot for compatibility; hot paths use
    /// scrollbackCount / line(at:) and never materialize this.
    var scrollback: [[TermCell]] {
        (0..<scrollbackCount).compactMap { scrollbackLine(at: $0) }
    }
    private func scrollbackLine(at index: Int) -> [TermCell]? {
        guard index >= 0, index < scrollbackCount else { return nil }
        return scrollbackRing[(scrollbackHead + index) % scrollbackCap]
    }
    private func appendScrollback(_ line: [TermCell]) {
        totalAppendedLines += 1
        if scrollbackCount < scrollbackCap {
            scrollbackRing[(scrollbackHead + scrollbackCount)
                           % scrollbackCap] = line
            scrollbackCount += 1
        } else {
            scrollbackRing[scrollbackHead] = line
            scrollbackHead = (scrollbackHead + 1) % scrollbackCap
        }
    }
    private func resetScrollback() {
        scrollbackRing = Array(repeating: nil, count: scrollbackCap)
        scrollbackHead = 0
        scrollbackCount = 0
    }

    // Parser state.
    private enum ParseState {
        case ground, escape, csi, osc, oscEscape, charset, escIntermediate
    }
    private var state: ParseState = .ground
    private var csiParams: [Int] = []
    private var csiCurrent: Int? = nil
    private var csiPrivate = false
    private var utf8Pending: [UInt8] = []
    /// Hard parser caps: a hostile/buggy guest stream must not grow
    /// parser state or overflow Int (CSI digit accumulation used to
    /// trap on overflow with e.g. ESC[99999999999999999999m).
    private static let csiParamValueCap = 9999
    private static let csiParamCountCap = 32
    private static let csiByteCap = 256
    private static let oscByteCap = 8192
    private var sequenceBytes = 0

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
        if index < scrollbackCount { return scrollbackLine(at: index) }
        let row = index - scrollbackCount
        guard row >= 0, row < rows else { return nil }
        return screen.grid[row]
    }
    var totalLines: Int { scrollbackCount + rows }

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
        resetScrollback()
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

    /// Bounded, time-sliced feeding. A `yes`-style flood used to run
    /// the whole chunk synchronously on the main actor (UI freeze,
    /// unbounded pending Data). Now: at most feedByteSlice bytes /
    /// feedTimeSlice seconds per main-actor turn, the remainder is
    /// queued (capped; oldest bytes dropped past the cap) and a
    /// continuation is scheduled, so input/rendering interleave.
    private var pendingFeed = Data()
    private var feedContinuationScheduled = false
    private var pendingDroppedBytes = 0
    private static let feedByteSlice = 32 * 1024
    private static let feedTimeSlice: TimeInterval = 0.006
    private static let pendingFeedCap = 512 * 1024

    func feed(_ data: Data) {
        if !data.isEmpty {
            pendingFeed.append(data)
            if pendingFeed.count > Self.pendingFeedCap {
                let drop = pendingFeed.count - Self.pendingFeedCap
                pendingFeed.removeFirst(drop)
                pendingDroppedBytes += drop
                // The cut may land inside an escape/UTF-8 sequence;
                // reset the parser so the tail parses cleanly.
                state = .ground
                utf8Pending.removeAll()
            }
        }
        processPendingFeed()
    }

    /// Insert a visible marker for output dropped under backpressure
    /// (called by the session layer, which owns the drop accounting).
    func noteDroppedOutput(bytes: Int) {
        guard bytes > 0 else { return }
        state = .ground
        utf8Pending.removeAll()
        let marker = "\r\n[输出过多，已丢弃 \(bytes) 字节]\r\n"
        for byte in marker.utf8 { consume(byte) }
        version += 1
    }

    private func processPendingFeed() {
        if pendingDroppedBytes > 0 {
            let dropped = pendingDroppedBytes
            pendingDroppedBytes = 0
            noteDroppedOutput(bytes: dropped)
        }
        guard !pendingFeed.isEmpty else { return }
        let deadline = Date().addingTimeInterval(Self.feedTimeSlice)
        var consumed = 0
        // Iterate a snapshot slice; removeFirst once at the end.
        let slice = pendingFeed.prefix(Self.feedByteSlice)
        for byte in slice {
            consume(byte)
            consumed += 1
            if consumed % 4096 == 0, Date() >= deadline { break }
        }
        pendingFeed.removeFirst(consumed)
        version += 1
        if !pendingFeed.isEmpty, !feedContinuationScheduled {
            feedContinuationScheduled = true
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.feedContinuationScheduled = false
                    self.processPendingFeed()
                }
            }
        }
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
            sequenceBytes += 1
            if sequenceBytes > Self.oscByteCap {
                // Unterminated/oversized OSC: abandon it instead of
                // swallowing the rest of the stream forever.
                state = .ground
            } else if byte == 0x07 { state = .ground }  // BEL ends OSC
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
            sequenceBytes = 0
        case 0x5D: state = .osc; sequenceBytes = 0 // ]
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
        sequenceBytes += 1
        if sequenceBytes > Self.csiByteCap {
            // Abandon the sequence; reprocess this byte as ground input
            // so a following ESC still starts a fresh sequence.
            state = .ground
            csiParams = []; csiCurrent = nil
            consume(byte)
            return
        }
        switch byte {
        case 0x30...0x39:
            // Clamp every step: value never exceeds the cap, so the
            // multiply can never overflow Int.
            csiCurrent = min(Self.csiParamValueCap,
                             (csiCurrent ?? 0) * 10 + Int(byte - 0x30))
        case 0x3B, 0x3A: // ; and : (sub-parameter) separators
            if csiParams.count < Self.csiParamCountCap {
                csiParams.append(csiCurrent ?? -1)
            } // else: extra params are consumed and dropped
            csiCurrent = nil
        case 0x3F: csiPrivate = true // ?
        case 0x20...0x2F:
            break // intermediates (space, !, ", $...) ignored
        case 0x40...0x7E:
            if csiParams.count < Self.csiParamCountCap {
                csiParams.append(csiCurrent ?? -1)
            }
            csiCurrent = nil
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

    private func blankCell() -> TermCell {
        var cell = TermCell.blank
        cell.attrs.bg = attrs.bg
        return cell
    }

    private func blankLine() -> [TermCell] {
        Array(repeating: blankCell(), count: cols)
    }

    private func scrollUp(_ n: Int, _ s: inout TermScreen,
                          saveToScrollback: Bool) {
        let count = min(n, s.scrollBottom - s.scrollTop + 1)
        guard count > 0 else { return }
        if saveToScrollback {
            for i in 0..<count {
                appendScrollback(s.grid[s.scrollTop + i])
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
            resetScrollback()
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
            repeating: blankCell(), count: count))
    }

    private func insertBlankChars(_ n: Int, _ s: inout TermScreen) {
        let row = s.cursorRow
        let count = min(n, cols - s.cursorCol)
        s.grid[row].insert(contentsOf: Array(
            repeating: blankCell(), count: count), at: s.cursorCol)
        s.grid[row] = Array(s.grid[row].prefix(cols))
    }

    private func eraseChars(_ n: Int, _ s: inout TermScreen) {
        let blank = blankCell()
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
            // Cap combining-mark accumulation: an endless stream of
            // zero-width marks must not grow one cell without bound.
            if s.grid[s.cursorRow][col].glyph.utf8.count < 64 {
                s.grid[s.cursorRow][col].glyph += String(scalar)
            }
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
            s.grid[s.cursorRow][s.cursorCol] = blankCell()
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
///
/// Generation isolation: every start allocates a fresh, monotonically
/// increasing generation number which is passed to the bridge and
/// echoed back on every output/exit callback; input and resize carry
/// it too. Callbacks or queued input from a previous incarnation are
/// dropped by generation mismatch — restart no longer sleeps and
/// hopes the old shell died (the old 0.6 s guess): it waits for the
/// bridge's kill-confirmation completion, then starts the new
/// generation.
@MainActor
final class TerminalSession: ObservableObject {
    static let shared = TerminalSession()
    /// Pure-v2 wiring: env vars injected by AppStore, read at
    /// session start (restart to pick up changes).
    var environmentProvider: (@MainActor () -> [String: String])?

    let emulator = TerminalEmulator()
    @Published private(set) var state: State = .idle
    enum State: Equatable {
        case idle            // never started
        case starting
        case running
        case exited(Int)     // shell exited with code; can restart
        case failed(String)
    }
    /// Current incarnation. 0 = never started. Only ever increases.
    private(set) var generation: UInt64 = 0

    private let inputQueue = DispatchQueue(
        label: "com.example.nexusai.terminal.input", qos: .userInitiated)
    /// Queued-but-unsent input, guarded by inputLock. Kept as an
    /// explicit queue (not fire-and-forget queue.async blocks) so a
    /// Ctrl-C/Ctrl-Z can jump ahead of a large queued paste instead
    /// of waiting behind every segment, and so restart can purge
    /// stale-generation input.
    /// Lock-boxed so the drain loop can run off the main actor.
    private final class InputBox: @unchecked Sendable {
        private let lock = NSLock()
        private var pending: [(generation: UInt64, data: Data)] = []
        private var draining = false
        /// Enqueue; returns (truncatedBytes, shouldStartDrain).
        func enqueue(generation: UInt64, data: Data,
                     isInterrupt: Bool, maxQueuedBytes: Int)
            -> (truncated: Int, startDrain: Bool)
        {
            lock.lock(); defer { lock.unlock() }
            var truncated = 0
            if isInterrupt {
                pending.removeAll { $0.generation == generation }
                pending.insert((generation, data), at: 0)
            } else {
                let queued = pending.reduce(0) { $0 + $1.data.count }
                if queued + data.count > maxQueuedBytes {
                    truncated = data.count
                } else {
                    pending.append((generation, data))
                }
            }
            let start = !draining && !pending.isEmpty
            if start { draining = true }
            return (truncated, start)
        }
        func purge(except generation: UInt64) {
            lock.lock()
            pending.removeAll { $0.generation != generation }
            lock.unlock()
        }
        func next() -> (generation: UInt64, data: Data)? {
            lock.lock(); defer { lock.unlock() }
            guard !pending.isEmpty else {
                draining = false
                return nil
            }
            return pending.removeFirst()
        }
    }
    private let inputBox = InputBox()
    /// True while a restart's kill-confirmation is in flight; blocks
    /// a manual start from racing the old shell's termination.
    private var restartInFlight = false
    private static let maxSingleInputBytes = 64 * 1024
    private static let maxQueuedInputBytes = 256 * 1024

    // Output arrives on the bridge's serial queue in chunks that may
    // split escape sequences; buffer + coalesce onto the main queue so
    // chunk order is preserved exactly. The buffer is BOUNDED: past
    // the cap the oldest bytes are dropped and the drop is surfaced
    // as a visible marker (never unbounded growth behind a slow UI).
    private final class OutputBuffer: @unchecked Sendable {
        private let lock = NSLock()
        private var pending = Data()
        private var scheduled = false
        private var droppedBytes = 0
        /// The only generation whose output is accepted. The bridge
        /// handler closure gates on its captured generation, which a
        /// dead incarnation's handler still passes — without this
        /// check, output dispatched just before a restart but
        /// appended after the buffer reset landed in the new
        /// session. beginGeneration is called on every generation
        /// change (start/restart) and also clears the backlog.
        private var acceptedGeneration: UInt64 = 0
        private static let cap = 256 * 1024
        func beginGeneration(_ generation: UInt64) {
            lock.lock(); defer { lock.unlock() }
            acceptedGeneration = generation
            pending = Data()
            droppedBytes = 0
        }
        /// Append; returns true when the caller must schedule a flush.
        func append(_ data: Data, generation: UInt64) -> Bool {
            lock.lock(); defer { lock.unlock() }
            guard generation == acceptedGeneration else { return false }
            pending.append(data)
            if pending.count > Self.cap {
                let drop = pending.count - Self.cap
                pending.removeFirst(drop)
                droppedBytes += drop
            }
            if scheduled { return false }
            scheduled = true
            return true
        }
        func drain() -> (data: Data, dropped: Int) {
            lock.lock(); defer { lock.unlock() }
            let data = pending
            let dropped = droppedBytes
            pending = Data()
            droppedBytes = 0
            scheduled = false
            return (data, dropped)
        }
    }
    private let outputBuffer = OutputBuffer()

    private init() {}

    nonisolated func enqueueOutput(_ data: Data, generation gen: UInt64) {
        // Generation-gated inside the buffer (see acceptedGeneration):
        // a stale incarnation's chunk is dropped whenever it arrives.
        if outputBuffer.append(data, generation: gen) {
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    TerminalSession.shared.flushOutput()
                }
            }
        }
    }

    private func flushOutput() {
        let (data, dropped) = outputBuffer.drain()
        if dropped > 0 { emulator.noteDroppedOutput(bytes: dropped) }
        if !data.isEmpty { emulator.feed(data) }
    }

    func startIfNeeded() {
        if restartInFlight { return }
        switch state {
        case .running, .starting: return
        default: break
        }
        generation &+= 1
        let gen = generation
        state = .starting
        outputBuffer.beginGeneration(gen)
        purgePendingInput(except: gen)
        let cols = emulator.cols, rows = emulator.rows
        let extraEnv = EnvWiring.validEnv(environmentProvider?() ?? [:])
            .map { "\($0.key)=\($0.value)" }
        ISHSandbox.shared.ensureBooted { [weak self] result in
            // Completion on the sandbox queue; bridge launch is
            // synchronous execve+task_start, fine off-main. The
            // generation is re-checked on the main actor before
            // launching: a restart that superseded this attempt
            // while booting must not launch a stale shell.
            switch result {
            case .failure(let error):
                Task { @MainActor in
                    guard let self, self.generation == gen,
                          self.state == .starting else { return }
                    self.state = .failed(error.localizedDescription)
                }
            case .success:
                Task { @MainActor in
                    guard let self, self.generation == gen,
                          self.state == .starting else { return }
                    self.launch(generation: gen, cols: cols, rows: rows,
                                extraEnv: extraEnv)
                }
            }
        }
    }

    /// Launch on the main actor is avoided: the bridge call blocks
    /// for execve+task_start, so hop to a background queue, then
    /// publish .running only if this generation is still current.
    private func launch(generation gen: UInt64, cols: Int, rows: Int,
                        extraEnv: [String]) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                _ = try ISHKernelBridge.shared().startTerminalSession(
                    withColumns: Int32(cols), rows: Int32(rows),
                    generation: gen,
                    extraEnvironment: extraEnv,
                    outputHandler: { data, callbackGen in
                        guard callbackGen == gen else { return }
                        self?.enqueueOutput(
                            data, generation: callbackGen)
                    },
                    exitHandler: { code, callbackGen in
                        DispatchQueue.main.async {
                            MainActor.assumeIsolated {
                                let session = TerminalSession.shared
                                guard session.generation == callbackGen
                                else { return }  // stale incarnation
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
                    guard let self, self.generation == gen else {
                        // Superseded while launching: kill the shell
                        // we just started instead of orphaning it.
                        ISHKernelBridge.shared()
                            .terminateTerminalSession(withGeneration: gen) { _ in }
                        return
                    }
                    self.state = .running
                    self.resize(cols: self.emulator.cols,
                                rows: self.emulator.rows)
                }
            } catch {
                Task { @MainActor in
                    guard let self, self.generation == gen else { return }
                    self.state = .failed(error.localizedDescription)
                }
            }
        }
    }

    func restart() {
        if restartInFlight { return }
        let oldGeneration = generation
        // From .failed, the bridge may still hold a live residual
        // shell under an older generation (unconfirmed kill, then
        // the replacement launch was refused as "already running").
        // Terminating oldGeneration would match nothing, complete
        // YES, and the next launch would be refused again — a
        // restart loop with no way out. Generation 0 terminates
        // whatever session the bridge actually holds.
        let isFailed: Bool
        if case .failed = state { isFailed = true } else { isFailed = false }
        let terminateTarget: UInt64 = isFailed ? 0 : oldGeneration
        // Invalidate the old incarnation immediately: its output,
        // exit and queued input are stale from this moment, whatever
        // the bridge still delivers.
        generation &+= 1
        state = .idle
        outputBuffer.beginGeneration(generation)
        purgePendingInput(except: generation)
        emulator.feed(Data("\r\n[重启会话]\r\n".utf8))
        guard oldGeneration != 0 else {
            startIfNeeded()
            return
        }
        restartInFlight = true
        // Start the new shell only after the bridge confirms the old
        // process group is dead (or its bounded kill deadline
        // expires, reported honestly) — no fixed sleep guessing.
        ISHKernelBridge.shared().terminateTerminalSession(withGeneration: terminateTarget) { [weak self] confirmed in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.restartInFlight = false
                    if !confirmed {
                        self.emulator.feed(Data(
                            "[旧会话未能确认完全终止，可能仍有残留进程]\r\n"
                                .utf8))
                    }
                    self.startIfNeeded()
                }
            }
        }
    }

    private func purgePendingInput(except gen: UInt64) {
        inputBox.purge(except: gen)
    }

    func send(_ data: Data) {
        guard state == .running, !data.isEmpty else { return }
        let gen = generation
        var payload = data
        var truncated = 0
        if payload.count > Self.maxSingleInputBytes {
            truncated = payload.count - Self.maxSingleInputBytes
            payload = payload.prefix(Self.maxSingleInputBytes)
        }
        // Interrupt/suspend keys jump the queue: purge queued paste
        // segments for this generation and send the control byte
        // first, instead of waiting behind megabytes of paste.
        let isInterrupt = payload.count <= 2
            && payload.contains(where: { $0 == 0x03 || $0 == 0x1A })
        let queued = inputBox.enqueue(
            generation: gen, data: payload, isInterrupt: isInterrupt,
            maxQueuedBytes: Self.maxQueuedInputBytes)
        truncated += queued.truncated
        if truncated > 0 {
            emulator.feed(Data(
                "\r\n[输入过长，已截断 \(truncated) 字节]\r\n".utf8))
        }
        if queued.startDrain {
            inputQueue.async { [weak self] in self?.drainInput() }
        }
    }

    /// Runs on inputQueue. Each segment is handed to the bridge with
    /// its generation; the bridge itself is bounded (it reports how
    /// many bytes it dropped instead of blocking for seconds), and a
    /// drop is surfaced in the terminal.
    private nonisolated func drainInput() {
        while let item = inputBox.next() {
            let dropped = ISHKernelBridge.shared().sendTerminalInput(
                item.data, generation: item.generation)
            if dropped > 0 {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        let session = TerminalSession.shared
                        guard session.generation == item.generation
                        else { return }
                        session.emulator.feed(Data(
                            "\r\n[终端输入缓冲已满，丢弃 \(dropped) 字节]\r\n"
                                .utf8))
                    }
                }
            }
        }
    }

    func send(text: String) { send(Data(text.utf8)) }

    func resize(cols: Int, rows: Int) {
        emulator.resize(cols: cols, rows: rows)
        // Off the main actor: the bridge call takes the terminal
        // lock and signals the foreground group (pids_lock inside
        // the engine), so a wedged engine lock would freeze the UI
        // if this ran synchronously from a geometry change. The
        // input queue keeps resizes ordered with keystrokes.
        let cols = Int32(emulator.cols), rows = Int32(emulator.rows)
        let gen = generation
        inputQueue.async {
            ISHKernelBridge.shared().setTerminalColumns(
                cols, rows: rows, generation: gen)
        }
    }
}
