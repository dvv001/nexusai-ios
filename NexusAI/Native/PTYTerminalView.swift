// TerminalView.swift — NexusAI native (build 25, PTY)
// Interactive terminal: guest login shell on a real PTY (see
// ISHKernelBridge terminal API + PTYTerminal.swift emulator).
// Keystrokes go straight to the PTY line discipline, so vim/top/less,
// Ctrl-C/Z, tab completion and job control all work. The session is
// owned by TerminalSession and survives leaving this page.

import SwiftUI
import UIKit

struct PTYTerminalView: View {
    @ObservedObject private var session = TerminalSession.shared
    @ObservedObject private var emulator = TerminalSession.shared.emulator
    @Environment(\.colorScheme) private var colorScheme

    @State private var scrollOffset = 0        // lines above the live screen
    @State private var lastScrollbackCount = 0
    /// Baseline for emulator.totalAppendedLines (monotonic count
    /// of lines ever appended to scrollback). scrollbackCount
    /// alone cannot anchor once the ring is full: it stops
    /// growing while each append evicts the oldest line, so the
    /// scrolled-up view drifted one line per append.
    @State private var lastTotalAppendedLines = 0
    @State private var dragAccumulator: CGFloat = 0
    @State private var lastDragHeight: CGFloat = 0
    @State private var ctrlArmed = false
    @State private var focusToken = 0          // bump to (re)focus input
    @State private var resignToken = 0
    @State private var resizeWork: DispatchWorkItem?

    private let fontSize: CGFloat = 13

    var body: some View {
        VStack(spacing: 0) {
            terminalCanvas
            keyBar
        }
        .background(backgroundColor.ignoresSafeArea())
        .navigationTitle("终端")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .navigationBarTrailing) {
                Button {
                    UIPasteboard.general.string = emulator.plainText()
                } label: { Image(systemName: "doc.on.doc") }
                    .accessibilityLabel("复制全部输出")
                Button {
                    scrollOffset = 0
                    lastScrollbackCount = emulator.scrollbackCount
                    lastTotalAppendedLines = emulator.totalAppendedLines
                    session.restart()
                    // Same as the exited banner's restart: the
                    // keyboard was resigned when the shell died,
                    // restarting must bring it back.
                    focusToken += 1
                } label: { Image(systemName: "arrow.clockwise") }
                    .accessibilityLabel("重启会话")
                Button {
                    resignToken += 1
                } label: { Image(systemName: "keyboard.chevron.compact.down") }
                    .accessibilityLabel("收起键盘")
            }
        }
        .onAppear {
            // Fix 37: recalibrate the scrollback anchor on entry.
            // scrollOffset is view state (reset on re-push) while
            // scrollback lives in the session; without this the
            // first output burst after re-entering shifts the
            // view by the whole pre-existing scrollback.
            lastScrollbackCount = emulator.scrollbackCount
            lastTotalAppendedLines = emulator.totalAppendedLines
            scrollOffset = min(scrollOffset, lastScrollbackCount)
            // An exited shell stays exited until the user taps
            // restart in the banner — re-entering must not
            // silently relaunch it and hide the exit.
            if case .idle = session.state {
                session.startIfNeeded()
            }
            switch session.state {
            case .exited, .failed:
                // No keyboard for a dead shell.
                break
            case .idle, .starting, .running:
                focusToken += 1
            }
        }
        .onChange(of: emulator.version) { _ in
            // Keep the scrolled-up view anchored while new output
            // pushes lines into scrollback. Anchor by lines
            // APPENDED (totalAppendedLines), not by scrollbackCount
            // growth: once the ring is full the count stops growing
            // while appends evict the oldest lines, and a
            // count-based anchor drifted with every new line. The
            // max() keeps the old behaviour for count growth that
            // appends don't explain (e.g. resize reflow).
            let count = emulator.scrollbackCount
            let appended = emulator.totalAppendedLines
            let appendedDelta = appended - lastTotalAppendedLines
            if appendedDelta < 0 || count < lastScrollbackCount {
                // Scrollback cleared/reset: clamp, don't anchor
                // into lines that no longer exist.
                scrollOffset = min(scrollOffset, count)
            } else if scrollOffset > 0 {
                scrollOffset = min(
                    scrollOffset + max(
                        appendedDelta,
                        count - lastScrollbackCount),
                    count)
            }
            lastScrollbackCount = count
            lastTotalAppendedLines = appended
        }
        .onChange(of: session.state) { state in
            // Shell died under an open keyboard: drop it, or
            // keystrokes vanish into send()'s running guard.
            switch state {
            case .exited, .failed:
                resignToken += 1
            case .idle, .starting, .running:
                break
            }
        }
        .onDisappear {
            // A debounced resize must not fire SIGWINCH with
            // this page's size after popping back to chat, and
            // the keyboard catcher must not stay first
            // responder under the chat composer.
            resizeWork?.cancel()
            resizeWork = nil
            resignToken += 1
        }
    }

    // MARK: - Canvas

    private var backgroundColor: Color {
        colorScheme == .dark ? .black : .white
    }
    private var foregroundColor: Color {
        colorScheme == .dark
            ? Color(red: 0.90, green: 0.90, blue: 0.90)
            : Color(red: 0.10, green: 0.10, blue: 0.10)
    }

    /// Measured once: cellSize is read on every draw/gesture,
    /// and font metrics for a fixed size never change.
    private static let measuredCellSize: CGSize = {
        let font = UIFont.monospacedSystemFont(ofSize: 13,
                                               weight: .regular)
        let width = ("M" as NSString)
            .size(withAttributes: [.font: font]).width
        return CGSize(width: ceil(width),
                      height: ceil(font.lineHeight))
    }()
    private var cellSize: CGSize { Self.measuredCellSize }

    private var terminalCanvas: some View {
        GeometryReader { geo in
            ZStack(alignment: .topLeading) {
                Canvas { context, size in
                    draw(context: context, size: size)
                }
                // Invisible key-input catcher.
                TerminalInputView(
                    focusToken: focusToken,
                    resignToken: resignToken,
                    keyboardAppearance: colorScheme == .dark
                        ? .dark : .light,
                    onInsert: handleInsert,
                    onDelete: {
                        ctrlArmed = false
                        session.send(Data([0x7F]))
                    },
                    onKeyCommand: handleKeyCommand)
                    .frame(width: 1, height: 1)
                    .opacity(0.01)
                if case .starting = session.state {
                    statusOverlay("正在启动沙盒终端…")
                } else if case .failed(let message) = session.state {
                    statusOverlay(message)
                } else if case .exited(let code) = session.state {
                    exitedBanner(code: code)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture {
                // No keyboard for a dead shell (same guard as
                // the key bar): tapping the exited/failed
                // canvas — including its banner outside the
                // restart button — must not summon a keyboard
                // whose keystrokes go nowhere.
                switch session.state {
                case .exited, .failed:
                    break
                case .idle, .starting, .running:
                    focusToken += 1
                }
            }
            .gesture(scrollGesture)
            .onAppear { scheduleResize(size: geo.size) }
            .onChange(of: geo.size) { scheduleResize(size: $0) }
        }
    }

    /// Fix 37: shell exit is explicit, with a restart entry —
    /// a bottom banner so scrollback stays readable/copyable
    /// instead of a full-screen cover.
    private func exitedBanner(code: Int) -> some View {
        VStack {
            Spacer()
            HStack(spacing: 10) {
                Image(systemName: "terminal")
                    .foregroundColor(.orange)
                Text("会话已结束（退出码 \(code)）")
                    .font(.footnote.weight(.semibold))
                    .foregroundColor(.primary)
                Spacer()
                Button("重启会话") {
                    scrollOffset = 0
                    lastScrollbackCount = emulator.scrollbackCount
                    lastTotalAppendedLines = emulator.totalAppendedLines
                    session.restart()
                    focusToken += 1
                }
                .font(.footnote.weight(.semibold))
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(Color(.secondarySystemBackground))
            .clipShape(RoundedRectangle(cornerRadius: 14,
                                        style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14,
                                 style: .continuous)
                    .stroke(Color.primary.opacity(0.10),
                            lineWidth: 1))
            .shadow(color: .black.opacity(0.18), radius: 12, y: 4)
            .padding(.horizontal, 12)
            .padding(.bottom, 12)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func statusOverlay(_ text: String) -> some View {
        VStack(spacing: 10) {
            if case .starting = session.state { ProgressView() }
            Text(text)
                .font(.footnote)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
            if case .failed = session.state {
                Button("重试") { session.startIfNeeded() }
            }
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(backgroundColor.opacity(0.85))
    }

    private var scrollGesture: some Gesture {
        DragGesture(minimumDistance: 8)
            .onChanged { value in
                guard !emulator.isAltScreen else { return }
                dragAccumulator += value.translation.height - lastDragHeight
                lastDragHeight = value.translation.height
                let lineHeight = cellSize.height
                let lines = Int(dragAccumulator / lineHeight)
                if lines != 0 {
                    // Drag down = look at older output.
                    scrollOffset = min(
                        max(0, scrollOffset + lines),
                        emulator.scrollbackCount)
                    dragAccumulator -= CGFloat(lines) * lineHeight
                }
            }
            .onEnded { _ in
                dragAccumulator = 0
                lastDragHeight = 0
            }
    }

    private func scheduleResize(size: CGSize) {
        let cell = cellSize
        let cols = max(10, Int(size.width / cell.width))
        let rows = max(4, Int(size.height / cell.height))
        resizeWork?.cancel()
        let work = DispatchWorkItem { session.resize(cols: cols, rows: rows) }
        resizeWork = work
        // Debounce: keyboard animation resizes repeatedly; each real
        // resize sends SIGWINCH to the guest foreground group.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
    }

    // MARK: - Drawing

    private func draw(context: GraphicsContext, size: CGSize) {
        let cell = cellSize
        let total = emulator.totalLines
        // Alt screen (vim/top) always shows the live screen,
        // even if the user had scrolled up in the main screen
        // before it started. Clamp both ends: a stale offset
        // past a cleared scrollback must never form start..<end
        // with end < start (crash) before onChange clamps it.
        let offset = emulator.isAltScreen ? 0 : scrollOffset
        let end = min(total, max(0, total - offset))  // exclusive
        let start = max(0, end - emulator.rows)
        context.fill(Path(CGRect(origin: .zero, size: size)),
                     with: .color(backgroundColor))
        for index in start..<end {
            guard let cells = emulator.line(at: index) else { continue }
            let y = CGFloat(index - start) * cell.height
            drawRow(cells, y: y, cell: cell, context: context)
        }
        // Cursor (live screen only).
        if offset == 0, emulator.cursorVisible {
            let x = CGFloat(emulator.cursorCol) * cell.width
            let y = CGFloat(emulator.cursorRow) * cell.height
            let rect = CGRect(x: x, y: y, width: cell.width,
                              height: cell.height)
            context.fill(Path(rect),
                         with: .color(foregroundColor.opacity(0.85)))
            if let cells = emulator.line(at: total - emulator.rows
                                         + emulator.cursorRow),
               emulator.cursorCol < cells.count {
                let glyph = cells[emulator.cursorCol].glyph
                if glyph != " ", !glyph.isEmpty {
                    let text = Text(glyph)
                        .font(.system(size: fontSize, design: .monospaced))
                        .foregroundColor(backgroundColor)
                    context.draw(text, at: CGPoint(x: x, y: y),
                                 anchor: .topLeading)
                }
            }
        }
    }

    private func drawRow(_ cells: [TermCell], y: CGFloat, cell: CGSize,
                         context: GraphicsContext) {
        var col = 0
        while col < cells.count {
            let first = cells[col]
            if first.width == 0 { col += 1; continue }
            // Background run (any width).
            let bg = resolvedBackground(first.attrs)
            if bg != backgroundColor {
                var endCol = col + first.width
                while endCol < cells.count,
                      resolvedBackground(cells[endCol].attrs) == bg {
                    endCol += max(cells[endCol].width, 1)
                }
                let rect = CGRect(x: CGFloat(col) * cell.width, y: y,
                                  width: CGFloat(endCol - col) * cell.width,
                                  height: cell.height)
                context.fill(Path(rect), with: .color(bg))
            }
            if first.width == 2 {
                drawText(first.glyph, attrs: first.attrs,
                         x: CGFloat(col) * cell.width, y: y,
                         context: context)
                col += 2
                continue
            }
            // Text run of same-attrs width-1 cells.
            var text = ""
            var endCol = col
            while endCol < cells.count, cells[endCol].width == 1,
                  cells[endCol].attrs == first.attrs {
                text += cells[endCol].glyph
                endCol += 1
            }
            // Manual trailing-space trim: this runs per text run
            // per redraw, a regex here is pure hot-path waste.
            var trimmed = Substring(text)
            while trimmed.last == " " { trimmed.removeLast() }
            if !trimmed.isEmpty {
                drawText(String(trimmed), attrs: first.attrs,
                         x: CGFloat(col) * cell.width, y: y,
                         context: context)
                if first.attrs.underline {
                    let rect = CGRect(
                        x: CGFloat(col) * cell.width,
                        y: y + cell.height - 2,
                        width: CGFloat(trimmed.count) * cell.width,
                        height: 1)
                    context.fill(Path(rect),
                                 with: .color(resolvedForeground(first.attrs)))
                }
            }
            col = endCol
        }
    }

    private func drawText(_ string: String, attrs: TermAttrs,
                          x: CGFloat, y: CGFloat,
                          context: GraphicsContext) {
        var font = Font.system(size: fontSize,
                               weight: attrs.bold ? .bold : .regular,
                               design: .monospaced)
        if attrs.italic { font = font.italic() }
        var color = resolvedForeground(attrs)
        if attrs.dim { color = color.opacity(0.55) }
        let text = Text(string).font(font).foregroundColor(color)
        context.draw(text, at: CGPoint(x: x, y: y), anchor: .topLeading)
    }

    private func resolvedForeground(_ attrs: TermAttrs) -> Color {
        if attrs.inverse { return color(attrs.bg, isBackground: true) }
        return color(attrs.fg, isBackground: false)
    }

    private func resolvedBackground(_ attrs: TermAttrs) -> Color {
        if attrs.inverse { return color(attrs.fg, isBackground: false) }
        return color(attrs.bg, isBackground: true)
    }

    private func color(_ termColor: TermColor, isBackground: Bool) -> Color {
        switch termColor {
        case .default:
            return isBackground ? backgroundColor : foregroundColor
        case .rgb(let r, let g, let b):
            return readable(red: Double(r) / 255,
                            green: Double(g) / 255,
                            blue: Double(b) / 255,
                            isBackground: isBackground)
        case .ansi(let index):
            let c = Self.paletteRGB(index)
            return readable(red: c.0, green: c.1, blue: c.2,
                            isBackground: isBackground)
        }
    }

    /// Fix 58: ANSI/RGB colors are authored for dark terminals;
    /// bright yellow/cyan/white text is unreadable on the light
    /// background. In light mode, foreground colors above a
    /// luminance ceiling are scaled down (hue preserved) until
    /// they read on white. Backgrounds are left as authored.
    private func readable(red: Double, green: Double, blue: Double,
                          isBackground: Bool) -> Color {
        guard !isBackground, colorScheme != .dark else {
            return Color(red: red, green: green, blue: blue)
        }
        let luminance = 0.2126 * red + 0.7152 * green + 0.0722 * blue
        let ceiling = 0.45
        guard luminance > ceiling, luminance > 0 else {
            return Color(red: red, green: green, blue: blue)
        }
        let scale = ceiling / luminance
        return Color(red: red * scale, green: green * scale,
                     blue: blue * scale)
    }

    /// xterm 256-color palette as RGB triples.
    /// Static: paletteRGB is called per cell run per redraw;
    /// rebuilding this table each call was hot-path waste.
    private static let basePalette: [(Double, Double, Double)] = [
        (0, 0, 0), (0.80, 0, 0), (0, 0.80, 0), (0.80, 0.50, 0),
        (0, 0, 0.93), (0.80, 0, 0.80), (0, 0.80, 0.80), (0.75, 0.75, 0.75),
        (0.50, 0.50, 0.50), (1, 0.33, 0.33), (0.33, 1, 0.33),
        (1, 1, 0.33), (0.33, 0.33, 1), (1, 0.33, 1),
        (0.33, 1, 1), (1, 1, 1),
    ]

    static func paletteRGB(
        _ index: Int) -> (Double, Double, Double) {
        if index < 16 {
            return basePalette[max(0, index)]
        }
        if index < 232 {
            let n = index - 16
            func component(_ v: Int) -> Double {
                v == 0 ? 0 : Double(55 + v * 40) / 255
            }
            return (component(n / 36),
                    component((n / 6) % 6),
                    component(n % 6))
        }
        let gray = Double(8 + (index - 232) * 10) / 255
        return (gray, gray, gray)
    }

    // MARK: - Input

    private func handleInsert(_ text: String) {
        scrollOffset = 0
        if ctrlArmed, text.count == 1, let scalar = text.unicodeScalars.first {
            ctrlArmed = false
            let v = scalar.value
            if (0x40...0x5F).contains(v) || (0x61...0x7A).contains(v) {
                session.send(Data([UInt8(v & 0x1F)]))
                return
            }
        }
        if text.count > 1 {
            // Paste. A ctrl arm does not survive a paste.
            ctrlArmed = false
            let normalized = text.replacingOccurrences(of: "\r\n", with: "\r")
                .replacingOccurrences(of: "\n", with: "\r")
            if emulator.bracketedPaste {
                // Strip ESC so pasted content cannot forge the
                // closing bracket and inject raw keystrokes.
                let safe = normalized.replacingOccurrences(
                    of: "\u{1B}", with: "")
                session.send(text: "\u{1B}[200~" + safe + "\u{1B}[201~")
            } else {
                session.send(text: normalized)
            }
            return
        }
        if text == "\n" {
            session.send(Data([0x0D]))   // Return sends CR; ICRNL maps it
        } else {
            session.send(text: text)
        }
    }

    private func handleKeyCommand(_ command: TerminalKeyCommand) {
        scrollOffset = 0
        switch command {
        case .up: sendArrow("A")
        case .down: sendArrow("B")
        case .right: sendArrow("C")
        case .left: sendArrow("D")
        case .escape: session.send(Data([0x1B]))
        case .tab: session.send(Data([0x09]))
        }
    }

    private func sendArrow(_ letter: String) {
        if emulator.applicationCursorKeys {
            session.send(text: "\u{1B}O" + letter)
        } else {
            session.send(text: "\u{1B}[" + letter)
        }
    }

    // MARK: - Key bar

    private var keyBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                keyButton("esc") { session.send(Data([0x1B])) }
                keyButton("tab") { session.send(Data([0x09])) }
                keyButton("ctrl", armed: ctrlArmed) { ctrlArmed.toggle() }
                keyButton("^C") { session.send(Data([0x03])) }
                keyButton("^D") { session.send(Data([0x04])) }
                keyButton("^Z") { session.send(Data([0x1A])) }
                keyButton("|") { session.send(text: "|") }
                keyButton("/") { session.send(text: "/") }
                keyButton("-") { session.send(text: "-") }
                keyButton("~") { session.send(text: "~") }
                keyButton("←") { sendArrow("D") }
                keyButton("↑") { sendArrow("A") }
                keyButton("↓") { sendArrow("B") }
                keyButton("→") { sendArrow("C") }
                keyButton("Home") { session.send(text: "\u{1B}[H") }
                keyButton("End") { session.send(text: "\u{1B}[F") }
                keyButton("PgUp") { session.send(text: "\u{1B}[5~") }
                keyButton("PgDn") { session.send(text: "\u{1B}[6~") }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
        }
        .background(Color(.secondarySystemGroupedBackground))
    }

    private func keyButton(_ label: String, armed: Bool = false,
                           action: @escaping () -> Void) -> some View {
        Button {
            scrollOffset = 0
            action()
            // No keyboard summon for a dead shell.
            switch session.state {
            case .exited, .failed:
                break
            case .idle, .starting, .running:
                focusToken += 1
            }
        } label: {
            Text(label)
                .font(.system(size: 14, design: .monospaced))
                .foregroundColor(armed ? .white : .primary)
                .padding(.horizontal, 10)
                .frame(height: 34)
                .background(armed ? Color.accentColor
                                  : Color(.tertiarySystemGroupedBackground))
                .cornerRadius(7)
        }
        .buttonStyle(.plain)
    }
}

enum TerminalKeyCommand {
    case up, down, left, right, escape, tab
}

/// Invisible UIKeyInput catcher: software keyboard text, delete, and
/// hardware-keyboard arrows/esc/tab go straight to the PTY.
struct TerminalInputView: UIViewRepresentable {
    var focusToken: Int
    var resignToken: Int
    var keyboardAppearance: UIKeyboardAppearance = .dark
    var onInsert: (String) -> Void
    var onDelete: () -> Void
    var onKeyCommand: (TerminalKeyCommand) -> Void

    func makeUIView(context: Context) -> KeyCatcherView {
        let view = KeyCatcherView()
        view.backgroundColor = .clear
        return view
    }

    func updateUIView(_ view: KeyCatcherView, context: Context) {
        if view.keyboardAppearance != keyboardAppearance {
            view.keyboardAppearance = keyboardAppearance
            if view.isFirstResponder {
                view.reloadInputViews()
            }
        }
        view.onInsert = onInsert
        view.onDelete = onDelete
        view.onKeyCommand = onKeyCommand
        if context.coordinator.focusToken != focusToken {
            context.coordinator.focusToken = focusToken
            DispatchQueue.main.async { view.becomeFirstResponder() }
        }
        if context.coordinator.resignToken != resignToken {
            context.coordinator.resignToken = resignToken
            DispatchQueue.main.async { view.resignFirstResponder() }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator {
        var focusToken = -1
        var resignToken = -1
    }

    final class KeyCatcherView: UIView, UIKeyInput {
        var onInsert: ((String) -> Void)?
        var onDelete: (() -> Void)?
        var onKeyCommand: ((TerminalKeyCommand) -> Void)?

        override var canBecomeFirstResponder: Bool { true }

        // UITextInputTraits: raw terminal input, no assistance.
        var autocapitalizationType: UITextAutocapitalizationType = .none
        var autocorrectionType: UITextAutocorrectionType = .no
        var spellCheckingType: UITextSpellCheckingType = .no
        var smartQuotesType: UITextSmartQuotesType = .no
        var smartDashesType: UITextSmartDashesType = .no
        var smartInsertDeleteType: UITextSmartInsertDeleteType = .no
        var keyboardType: UIKeyboardType = .asciiCapable
        var keyboardAppearance: UIKeyboardAppearance = .dark
        var returnKeyType: UIReturnKeyType = .default

        var hasText: Bool { true }
        func insertText(_ text: String) { onInsert?(text) }
        func deleteBackward() { onDelete?() }

        override var keyCommands: [UIKeyCommand]? {
            [
                UIKeyCommand(input: UIKeyCommand.inputUpArrow,
                             modifierFlags: [], action: #selector(arrowUp)),
                UIKeyCommand(input: UIKeyCommand.inputDownArrow,
                             modifierFlags: [], action: #selector(arrowDown)),
                UIKeyCommand(input: UIKeyCommand.inputLeftArrow,
                             modifierFlags: [], action: #selector(arrowLeft)),
                UIKeyCommand(input: UIKeyCommand.inputRightArrow,
                             modifierFlags: [], action: #selector(arrowRight)),
                UIKeyCommand(input: UIKeyCommand.inputEscape,
                             modifierFlags: [], action: #selector(escapeKey)),
                UIKeyCommand(input: "\t", modifierFlags: [],
                             action: #selector(tabKey)),
            ]
        }

        @objc private func arrowUp() { onKeyCommand?(.up) }
        @objc private func arrowDown() { onKeyCommand?(.down) }
        @objc private func arrowLeft() { onKeyCommand?(.left) }
        @objc private func arrowRight() { onKeyCommand?(.right) }
        @objc private func escapeKey() { onKeyCommand?(.escape) }
        @objc private func tabKey() { onKeyCommand?(.tab) }
    }
}
