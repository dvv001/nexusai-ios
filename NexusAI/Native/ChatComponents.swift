import SwiftUI
import PhotosUI
import ImageIO
import UniformTypeIdentifiers
import UIKit
import AVFoundation

// Extracted from build-31 ChatView during full skeleton swap:
// in-place selection, markdown, tool/attachment rendering kept verbatim.

/// Copy a PhotosPicker-materialized file to our own staging file
/// (the received file is only valid inside the importing closure),
/// size-checked against the Attach cap before copying.
private func nxStagePickedFile(at url: URL, prefix: String,
                               fallbackExt: String) throws -> URL {
    let size = (try? url.resourceValues(
        forKeys: [.fileSizeKey]))?.fileSize ?? 0
    if size > AttachProcessor.maxAttachmentBytes {
        throw AttachRejection.tooLarge(
            bytes: size,
            limit: AttachProcessor.maxAttachmentBytes)
    }
    let ext = url.pathExtension.isEmpty
        ? fallbackExt : url.pathExtension
    let staging = FileManager.default.temporaryDirectory
        .appendingPathComponent(
            "\(prefix)-\(UUID().uuidString).\(ext)")
    try FileManager.default.copyItem(at: url, to: staging)
    return staging
}

/// File-backed movie transfer for PhotosPicker (fix 6): the system
/// materializes the movie as a file, we copy it to a staging file,
/// and AttachProcessor copies it into the inbox. At no point is
/// the movie held in memory.
struct PickedMovieFile: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { movie in
            SentTransferredFile(movie.url)
        } importing: { received in
            PickedMovieFile(url: try nxStagePickedFile(
                at: received.file, prefix: "picked-movie",
                fallbackExt: "mov"))
        }
    }
}

/// File-backed image transfer for PhotosPicker: same staging as
/// the movie path, so a full-resolution photo is downsampled from
/// disk by AttachProcessor.saveResult(fileAt:) instead of being
/// loaded whole via loadTransferable(Data).
struct PickedImageFile: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .image) { image in
            SentTransferredFile(image.url)
        } importing: { received in
            PickedImageFile(url: try nxStagePickedFile(
                at: received.file, prefix: "photo",
                fallbackExt: "jpg"))
        }
    }
}

// MARK: - Message rendering


final class InlineSelectionController: ObservableObject {
    @Published private(set) var hasSelection = false
    @Published private(set) var copied = false
    private weak var textView: UITextView?

    func reset() {
        hasSelection = false
        copied = false
    }

    func attach(_ view: UITextView) {
        // updateUIView calls this on every SwiftUI update
        // (streaming ticks included); re-attaching the same
        // view only risks publishing during a view update.
        guard textView !== view else { return }
        textView = view
        refresh()
    }

    func isAttached(to view: UITextView) -> Bool {
        textView === view
    }

    func detach() {
        textView?.resignFirstResponder()
        textView = nil
        if hasSelection { hasSelection = false }
        if copied { copied = false }
    }

    func refresh() {
        // Guard every publish: refresh runs from makeUIView /
        // updateUIView, and publishing during a view update
        // warns (and can loop) even when the value is unchanged.
        let selected = (textView?.selectedRange.length ?? 0) > 0
        if hasSelection != selected { hasSelection = selected }
        // Any selection change after a copy (dragging a
        // handle, collapsing to a cursor) retires 已复制.
        if copied { copied = false }
    }

    func copySelected() {
        guard let view = textView,
              view.selectedRange.length > 0,
              let range = Range(view.selectedRange,
                                in: view.text) else { return }
        UIPasteboard.general.string = String(view.text[range])
        copied = true
    }

    func selectAll() {
        guard let view = textView else { return }
        view.becomeFirstResponder()
        view.selectAll(nil)
        refresh()
    }
}

/// In-place selectable message text (build 27): a non-editable,
/// non-scrolling UITextView sized to its content inside the
/// chat list, so passage picking happens right in the bubble —
/// drag handles, magnifier, system edit menu — instead of a
/// separate page. Non-scrolling is what lets it live inside
/// the outer ScrollView: the list scrolls, the handles drag.
struct InlineSelectableText: UIViewRepresentable {
    let markdown: String
    var onAccent = false
    let controller: InlineSelectionController

    func makeCoordinator() -> Coordinator {
        Coordinator(controller: controller)
    }

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.isEditable = false
        view.isSelectable = true
        view.isScrollEnabled = false
        view.backgroundColor = .clear
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        view.dataDetectorTypes = []
        view.delegate = context.coordinator
        // White handles/highlight on the blue user bubble; the
        // default blue selection would vanish into it.
        view.tintColor = onAccent ? .white : nil
        let rendered = context.coordinator.rendered(
            markdown: markdown, onAccent: onAccent)
        view.attributedText = rendered
        context.coordinator.appliedRendered = rendered
        controller.attach(view)
        // Enter with everything selected: handles are visible
        // at once (the mode reads instantly) and the user drags
        // them inward to the passage — Muse's flow. Deferred:
        // first-responder during makeUIView races the panel
        // dismissal and the scroll-to-row animation. Guarded:
        // exiting selection (or switching rows) inside the
        // deferral must not let this stale view steal first
        // responder from the composer / the new selection.
        DispatchQueue.main.async { [weak view] in
            guard let view, view.window != nil,
                  controller.isAttached(to: view) else { return }
            view.becomeFirstResponder()
            view.selectAll(nil)
            controller.refresh()
        }
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        // Only touch the text when it actually changed: resetting
        // it on every SwiftUI update would clear the user's
        // in-progress selection. The rendered string comes from
        // the coordinator cache, so re-renders with the same
        // message neither re-parse the markdown (streaming
        // ticks re-render the list ~12x/s; a long tool result
        // re-parsed per tick is pure jank) nor touch the view.
        let rendered = context.coordinator.rendered(
            markdown: markdown, onAccent: onAccent)
        // Compare against what we last applied, not
        // view.attributedText: UITextView copies the string,
        // so identity against the view never matches and the
        // text (and selection) would reset every update.
        if context.coordinator.appliedRendered !== rendered {
            context.coordinator.appliedRendered = rendered
            let selected = view.selectedRange
            view.attributedText = rendered
            let length = (view.text as NSString).length
            if selected.location + selected.length <= length {
                view.selectedRange = selected
            }
        }
        let tint: UIColor? = onAccent ? .white : nil
        if view.tintColor !== tint { view.tintColor = tint }
        // Idempotent; keeps the toolbar wired if the row was
        // recycled mid-selection.
        controller.attach(view)
    }

    static func dismantleUIView(_ view: UITextView,
                                coordinator: Coordinator) {
        // Row recycled off-screen / selection ended / chat
        // popped: drop first responder and unwire the toolbar
        // instead of leaving it pointing at a dead view with
        // a stale hasSelection. Only when this view is still
        // the attached one — a newer selection may already
        // have replaced it.
        view.resignFirstResponder()
        view.delegate = nil
        if coordinator.controller.isAttached(to: view) {
            // Deferred: detach publishes toolbar state, and
            // dismantle runs inside a SwiftUI update.
            let controller = coordinator.controller
            DispatchQueue.main.async {
                if controller.isAttached(to: view) {
                    controller.detach()
                }
            }
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize,
                      uiView: UITextView,
                      context: Context) -> CGSize? {
        let cap = proposal.width ?? 320
        guard cap > 0, cap.isFinite else { return nil }
        return context.coordinator.fittedSize(
            markdown: markdown, onAccent: onAccent, cap: cap)
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        let controller: InlineSelectionController
        init(controller: InlineSelectionController) {
            self.controller = controller
        }
        func textViewDidChangeSelection(_ textView: UITextView) {
            controller.refresh()
        }

        // Render + measure caches: updateUIView/sizeThatFits
        // run on every list re-render, and both the markdown
        // parse and the bounding-rect layout of a long message
        // are far too heavy to repeat per streaming tick.
        private var cachedMarkdown: String? = nil
        private var cachedOnAccent = false
        private var cachedFontSize: CGFloat = 0
        private var cachedRendered: NSAttributedString? = nil
        private var cachedCap: CGFloat = 0
        private var cachedSize: CGSize? = nil
        var appliedRendered: NSAttributedString? = nil

        func rendered(markdown: String,
                      onAccent: Bool) -> NSAttributedString {
            // Font size in the key: a Dynamic Type change
            // mid-selection must re-render, not serve the
            // stale-size cache forever.
            let fontSize = UIFont.preferredFont(
                forTextStyle: .body).pointSize
            if let cachedRendered,
               cachedMarkdown == markdown,
               cachedOnAccent == onAccent,
               cachedFontSize == fontSize {
                return cachedRendered
            }
            let rendered = InlineSelectableText.attributed(
                markdown: markdown, onAccent: onAccent)
            cachedMarkdown = markdown
            cachedOnAccent = onAccent
            cachedFontSize = fontSize
            cachedRendered = rendered
            cachedSize = nil
            return rendered
        }

        func fittedSize(markdown: String, onAccent: Bool,
                        cap: CGFloat) -> CGSize {
            let text = rendered(markdown: markdown,
                                onAccent: onAccent)
            if let cachedSize, cachedCap == cap {
                return cachedSize
            }
            // Shrink-wrap like Text: measure the laid-out text
            // at the cap, then take its real width (short user
            // bubbles must not stretch full-width in selection
            // mode) and re-measure height at that width.
            // Measured from the rendered string, not the
            // UITextView, whose text may lag a prop change.
            let options: NSStringDrawingOptions = [
                .usesLineFragmentOrigin, .usesFontLeading]
            let bounds = text.boundingRect(
                with: CGSize(width: cap,
                             height: .greatestFiniteMagnitude),
                options: options, context: nil)
            let width = min(cap, ceil(bounds.width) + 2)
            let fitted = text.boundingRect(
                with: CGSize(width: width,
                             height: .greatestFiniteMagnitude),
                options: options, context: nil)
            let size = CGSize(width: width,
                              height: ceil(fitted.height))
            cachedCap = cap
            cachedSize = size
            return size
        }
    }

    /// Markdown -> NSAttributedString close to the bubble's
    /// MarkdownText rendering: block markers stripped per line
    /// (bullets become •, fences drop), then inline markdown
    /// parsed and its runs mapped to UIKit fonts — bold, italic,
    /// code (mono + tint), strikethrough, links (colored, not
    /// tappable: tapping must place the cursor, not navigate).
    /// Copying therefore yields clean text, no ** symbols.
    static func attributed(markdown: String,
                           onAccent: Bool) -> NSAttributedString {
        let baseColor: UIColor = onAccent ? .white : .label
        let baseFont = UIFont.preferredFont(forTextStyle: .body)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 2
        let base: [NSAttributedString.Key: Any] = [
            .font: baseFont,
            .foregroundColor: baseColor,
            .paragraphStyle: paragraph,
        ]
        let prepared = nxSelectionMarkdown(markdown)
        guard let parsed = try? AttributedString(
            markdown: prepared,
            options: AttributedString.MarkdownParsingOptions(
                interpretedSyntax:
                    .inlineOnlyPreservingWhitespace))
        else {
            return NSAttributedString(
                string: nxPlainText(fromMarkdown: markdown),
                attributes: base)
        }
        let out = NSMutableAttributedString()
        for run in parsed.runs {
            let piece = String(parsed[run.range].characters)
            var attrs = base
            let intent = run.inlinePresentationIntent ?? []
            var traits: UIFontDescriptor.SymbolicTraits = []
            if intent.contains(.stronglyEmphasized) {
                traits.insert(.traitBold)
            }
            if intent.contains(.emphasized) {
                traits.insert(.traitItalic)
            }
            if intent.contains(.code) {
                attrs[.font] = UIFont.monospacedSystemFont(
                    ofSize: baseFont.pointSize - 1, weight: .regular)
                attrs[.backgroundColor] = onAccent
                    ? UIColor.white.withAlphaComponent(0.22)
                    : UIColor.secondarySystemFill
            } else if !traits.isEmpty,
                      let descriptor = baseFont.fontDescriptor
                          .withSymbolicTraits(traits) {
                attrs[.font] = UIFont(
                    descriptor: descriptor,
                    size: baseFont.pointSize)
            }
            if intent.contains(.strikethrough) {
                attrs[.strikethroughStyle] =
                    NSUnderlineStyle.single.rawValue
            }
            if run.link != nil {
                attrs[.foregroundColor] = onAccent
                    ? UIColor.white : UIColor.link
                attrs[.underlineStyle] =
                    NSUnderlineStyle.single.rawValue
            }
            out.append(NSAttributedString(
                string: piece, attributes: attrs))
        }
        return out
    }
}

/// Line-level markdown prep for inline selection: same block
/// handling as nxPlainText (fences drop, headings/quotes lose
/// markers, bullets become •) but inline markers survive for
/// the AttributedString parse in InlineSelectableText.
private func nxSelectionMarkdown(_ raw: String) -> String {
    var lines: [String] = []
    var inFence = false
    for rawLine in raw.components(separatedBy: "\n") {
        let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
            inFence.toggle()
            continue
        }
        lines.append(inFence ? rawLine
                             : nxStripBlockMarkers(rawLine))
    }
    return lines.joined(separator: "\n")
        .trimmingCharacters(in: .whitespacesAndNewlines)
}


/// Strip markdown symbols down to readable plain text, keeping
/// line structure: headings/blockquotes lose their markers,
/// bullets become •, code fences drop (code content stays),
/// links keep their label, emphasis/code markers unwrap.
/// Underscore emphasis only unwraps at word boundaries so
/// snake_case identifiers survive intact.
private func nxPlainText(fromMarkdown raw: String) -> String {
    var lines: [String] = []
    var inFence = false
    for rawLine in raw.components(separatedBy: "\n") {
        let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
            inFence.toggle()
            continue
        }
        lines.append(inFence ? rawLine : nxStripBlockMarkers(rawLine))
    }
    var text = lines.joined(separator: "\n")
    let patterns: [(String, String)] = [
        ("!\\[([^\\]]*)\\]\\([^)]*\\)", "$1"),
        ("\\[([^\\]]+)\\]\\([^)]*\\)", "$1"),
        ("\\*\\*(?=\\S)([\\s\\S]*?\\S)\\*\\*", "$1"),
        ("__(?=\\S)([\\s\\S]*?\\S)__", "$1"),
        ("~~(?=\\S)([\\s\\S]*?\\S)~~", "$1"),
        ("`([^`\\n]+)`", "$1"),
        ("\\*(?=\\S)([^\\*\\n]*?\\S)\\*", "$1"),
        ("(?<![A-Za-z0-9_])_(?=\\S)([^_\\n]*?\\S)_(?![A-Za-z0-9_])",
         "$1"),
    ]
    for (pattern, template) in patterns {
        text = text.replacingOccurrences(
            of: pattern, with: template, options: .regularExpression)
    }
    return text.trimmingCharacters(in: .whitespacesAndNewlines)
}

/// Per-line block markers: heading #, blockquote >, horizontal
/// rules and table separator rows drop out, task/bullet markers
/// become •, table rows lose their outer pipes.
private func nxStripBlockMarkers(_ rawLine: String) -> String {
    var line = rawLine
    let trimmed = line.trimmingCharacters(in: .whitespaces)
    if trimmed.range(of: "^[-*_](\\s*[-*_]){2,}$",
                     options: .regularExpression) != nil {
        return ""
    }
    if trimmed.hasPrefix("|"),
       trimmed.range(of: "^[|:\\-\\s]+$",
                     options: .regularExpression) != nil {
        return ""
    }
    line = line.replacingOccurrences(
        of: "^\\s{0,3}#{1,6}\\s+", with: "",
        options: .regularExpression)
    while line.range(of: "^\\s{0,3}>\\s?",
                     options: .regularExpression) != nil {
        line = line.replacingOccurrences(
            of: "^\\s{0,3}>\\s?", with: "",
            options: .regularExpression)
    }
    line = line.replacingOccurrences(
        of: "^(\\s*)[-*+]\\s+\\[[ xX]\\]\\s+", with: "$1• ",
        options: .regularExpression)
    line = line.replacingOccurrences(
        of: "^(\\s*)[-*+]\\s+", with: "$1• ",
        options: .regularExpression)
    if line.trimmingCharacters(in: .whitespaces).hasPrefix("|") {
        line = line.trimmingCharacters(in: .whitespaces)
        if line.hasPrefix("|") { line.removeFirst() }
        if line.hasSuffix("|") { line.removeLast() }
        line = line.replacingOccurrences(of: "|", with: " · ")
            .trimmingCharacters(in: .whitespaces)
    }
    return line
}

/// Per-message TTS for the long-press 朗读 action. Same audio
/// session setup as apple-speak (.playback ignores silent switch);
/// tapping 朗读 on the message already speaking stops it.

struct MarkdownText: View {
    let text: String
    var useCache = true
    var body: some View {
        if let attributed = useCache
            ? NXMarkdownCache.attributed(for: text)
            : NXMarkdownCache.parse(text) {
            Text(attributed)
                .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            Text(useCache ? NXMarkdownCache.plain(for: text)
                          : nxPlainText(fromMarkdown: text))
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// Parse-once markdown cache (fix 35): row bodies re-render on
/// every streaming tick, so re-parsing every message each time
/// was quadratic. Keyed by the full text; NSCache evicts under
/// memory pressure.
enum NXMarkdownCache {
    private final class Box {
        let value: AttributedString?
        init(_ value: AttributedString?) { self.value = value }
    }
    private static let attributedCache: NSCache<NSString, Box> = {
        let cache = NSCache<NSString, Box>()
        cache.countLimit = 240
        // Cost is text.count per entry; without a total cap 240
        // huge messages could pin tens of MB of AttributedString.
        cache.totalCostLimit = 4_000_000
        return cache
    }()
    private static let plainCache: NSCache<NSString, NSString> = {
        let cache = NSCache<NSString, NSString>()
        cache.countLimit = 240
        cache.totalCostLimit = 4_000_000
        return cache
    }()

    static func attributed(for text: String) -> AttributedString? {
        let key = text as NSString
        if let box = attributedCache.object(forKey: key) {
            return box.value
        }
        let parsed = try? AttributedString(
            markdown: text,
            options: AttributedString.MarkdownParsingOptions(
                interpretedSyntax: .inlineOnlyPreservingWhitespace))
        attributedCache.setObject(Box(parsed), forKey: key,
                                  cost: text.count)
        return parsed
    }

    static func parse(_ text: String) -> AttributedString? {
        try? AttributedString(
            markdown: text,
            options: AttributedString.MarkdownParsingOptions(
                interpretedSyntax: .inlineOnlyPreservingWhitespace))
    }

    static func plain(for text: String) -> String {
        let key = text as NSString
        if let cached = plainCache.object(forKey: key) {
            return cached as String
        }
        let plain = nxPlainText(fromMarkdown: text)
        plainCache.setObject(plain as NSString, forKey: key,
                             cost: text.count)
        return plain
    }
}

/// Streaming markdown, throttled (fix 35): the full text grows
/// every token; re-parsing it each tick is O(n^2). The displayed
/// copy updates at most ~4x/second and always lands on the final
/// text when streaming stops changing.
struct StreamingMarkdownText: View {
    let text: String
    @State private var displayed = ""
    @State private var pending = ""
    @State private var lastUpdate = Date.distantPast

    var body: some View {
        MarkdownText(text: displayed, useCache: false)
            .onAppear {
                displayed = text
                pending = text
            }
            .onChange(of: text) { newText in
                pending = newText
                // Text shrank: a new step reset the stream.
                // Show it at once — the old length guard kept
                // the previous step's text until the new one
                // outgrew it.
                if newText.count < displayed.count {
                    displayed = newText
                    lastUpdate = Date()
                    return
                }
                // Longer text parses slower; throttle harder so
                // a huge reply is not re-parsed 4x/second.
                let interval = newText.count > 8_000 ? 1.0 : 0.25
                let now = Date()
                if now.timeIntervalSince(lastUpdate) >= interval {
                    lastUpdate = now
                    displayed = newText
                } else {
                    // Trailing edge: render the LATEST pending
                    // text, not a stale snapshot, even if no
                    // further token arrives.
                    DispatchQueue.main.asyncAfter(
                        deadline: .now() + interval + 0.05) {
                        if displayed != pending {
                            displayed = pending
                            lastUpdate = Date()
                        }
                    }
                }
            }
    }
}

/// Expandable pill for one tool call: title + status, tap to see
/// arguments and result preview.
struct ToolCallPill: View {
    let call: ToolCallRecord
    @State private var expanded = false

    private var displayTitle: String {
        if call.title.isEmpty || call.title == call.name {
            return AgentTools.defaultTitle(for: call.name)
        }
        return call.title
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            pillHeader
            if expanded {
                pillDetail
            }
        }
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16,
                                    style: .continuous))
    }

    private var pillHeader: some View {
        Button {
            withAnimation(.easeInOut(duration: 0.2)) {
                expanded.toggle()
            }
        } label: {
            HStack(spacing: 8) {
                statusIcon
                Text(displayTitle)
                    .font(.footnote)
                    .foregroundColor(.primary)
                    .lineLimit(1)
                if let ms = call.durationMs, call.status != "running" {
                    Text(durationText(ms))
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
                Image(systemName: expanded
                      ? "chevron.up" : "chevron.down")
                    .font(.caption2.weight(.semibold))
                    .foregroundColor(.secondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    private var pillDetail: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !call.argumentsJSON.isEmpty {
                detailBlock(title: "参数", body: call.argumentsJSON)
            }
            if let result = call.resultPreview, !result.isEmpty {
                detailBlock(title: "结果", body: result)
            }
            if call.argumentsJSON.isEmpty
                && (call.resultPreview ?? "").isEmpty {
                Text("暂无详情")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 10)
    }

    @ViewBuilder
    private var statusIcon: some View {
        switch call.status {
        case "running":
            ProgressView().controlSize(.small)
        case "error", "blocked":
            Image(systemName: "exclamationmark.circle.fill")
                .foregroundColor(.orange)
                .font(.footnote)
        default:
            Image(systemName: "checkmark.circle.fill")
                .foregroundColor(.green)
                .font(.footnote)
        }
    }

    private func detailBlock(title: String, body: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.caption2.weight(.semibold))
                .foregroundColor(.secondary)
            Text(body)
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func durationText(_ ms: Int) -> String {
        ms < 1000 ? "\(ms)ms" : String(format: "%.1fs", Double(ms) / 1000)
    }
}

/// Expandable pill for a standalone tool-result message.
struct ToolResultPill: View {
    let name: String
    let text: String
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.easeInOut(duration: 0.2)) { expanded.toggle() }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "wrench.and.screwdriver")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                    Text(AgentTools.defaultTitle(for: name))
                        .font(.footnote)
                        .foregroundColor(.primary)
                        .lineLimit(1)
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                        .font(.caption2.weight(.semibold))
                        .foregroundColor(.secondary)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            if expanded {
                Text(text.isEmpty ? "（无输出）" : text)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 10)
            }
        }
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}

/// Sent-attachment chips inside a message; image thumbnails load from
/// the workspace inbox when the file is still there.
struct AttachmentChips: View {
    let refs: [AttachmentRef]
    @State private var viewerItem: ImagePreviewItem? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(refs) { ref in
                HStack(spacing: 8) {
                    thumbnail(for: ref)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(ref.name)
                            .font(.caption)
                            .lineLimit(1)
                        Text("\(nxBytes(ref.sizeBytes)) · \(ref.guestPath)")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    }
                }
                .padding(6)
                .background(Color(.secondarySystemGroupedBackground))
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .contentShape(Rectangle())
                .onTapGesture {
                    if ref.kind == "image" {
                        viewerItem = ImagePreviewItem(
                            path: ref.guestPath)
                    }
                }
            }
        }
        .fullScreenCover(item: $viewerItem) { item in
            SandboxImageViewer(item: item)
        }
    }

    @ViewBuilder
    private func thumbnail(for ref: AttachmentRef) -> some View {
        if ref.kind == "image" {
            // Fix 35: bounded ImageIO thumbnail, decoded once and
            // cached — never a full-file decode inside body.
            NXFileThumbnail(guestPath: ref.guestPath, maxPixel: 120)
                .frame(width: 40, height: 40)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        } else {
            Image(systemName: ref.kind == "video" ? "film" : "doc")
                .foregroundColor(.secondary)
                .frame(width: 40, height: 40)
        }
    }
}

// MARK: - Sandbox image previews (build 25)

struct ImagePreviewItem: Identifiable {
    let path: String
    /// Fix 36: identity includes the file stamp, so a replaced
    /// image at the same path re-presents/reloads instead of
    /// showing the frozen old bitmap. Captured once at tap
    /// time — a computed id stat'ed the file on every binding
    /// get (every streaming tick for visible rows).
    let id: String
    init(path: String) {
        self.path = path
        self.id = path + "|" + nxFileStamp(forGuestPath: path)
    }
}

/// "mtime-size" stamp for a guest path, "missing" when absent.
func nxFileStamp(forGuestPath guestPath: String) -> String {
    guard let host = ISHOffload.hostPath(forGuestPath: guestPath),
          let attrs = try? FileManager.default
              .attributesOfItem(atPath: host) else {
        return "missing"
    }
    let mtime = (attrs[.modificationDate] as? Date)?
        .timeIntervalSince1970 ?? 0
    let size = attrs[.size] as? Int ?? 0
    return "\(mtime)-\(size)"
}

/// Inline previews for sandbox images (browser screenshots, generated
/// pictures). Tap opens the fullscreen viewer.
struct SandboxImagePreviews: View {
    let paths: [String]
    @State private var viewerItem: ImagePreviewItem? = nil

    var body: some View {
        if !paths.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(paths, id: \.self) { path in
                    SandboxImageThumbnail(guestPath: path)
                        .onTapGesture {
                            viewerItem = ImagePreviewItem(path: path)
                        }
                }
            }
            .fullScreenCover(item: $viewerItem) { item in
                SandboxImageViewer(item: item)
            }
        }
    }
}

private struct SandboxImageThumbnail: View {
    let guestPath: String
    @State private var image: UIImage? = nil
    @State private var missing = false

    /// Recomputed per render (one stat) so a replaced file changes
    /// the task identity and reloads (fix 36).
    private var stamp: String { nxFileStamp(forGuestPath: guestPath) }

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    // Fixed box matching the placeholder below so
                    // the row height never jumps when the decode
                    // lands (a jump pushed the preview/final
                    // reply out of the pinned viewport).
                    .frame(width: 280, height: 320,
                           alignment: .leading)
                    .clipShape(RoundedRectangle(cornerRadius: 14,
                                                style: .continuous))
                    .overlay(alignment: .bottomTrailing) {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.caption2.weight(.semibold))
                            .foregroundColor(.white)
                            .padding(6)
                            .background(Color.black.opacity(0.45))
                            .clipShape(Circle())
                            .padding(8)
                    }
            } else if missing {
                Label("图片文件已不在沙盒：\((guestPath as NSString).lastPathComponent)",
                      systemImage: "photo.badge.exclamationmark")
                    .font(.caption)
                    .foregroundColor(.secondary)
            } else {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(Color(.secondarySystemGroupedBackground))
                    .frame(width: 280, height: 320)
                    .overlay { ProgressView() }
            }
        }
        .task(id: guestPath + "|" + stamp) {
            image = nil
            missing = false
            // Fix 36: the file may still be flushing when the
            // message lands; retry with backoff before declaring
            // it missing.
            for attempt in 0..<4 {
                if Task.isCancelled { return }
                if let host = ISHOffload.hostPath(
                    forGuestPath: guestPath),
                   FileManager.default.fileExists(atPath: host) {
                    // Decode off the main actor: several visible
                    // previews decoding serially on main janks
                    // scrolling and streaming.
                    let thumb = await Task.detached(
                        priority: .userInitiated) {
                        NXThumbnailCache.thumbnail(
                            atPath: host, maxPixel: 840)
                    }.value
                    if Task.isCancelled { return }
                    if let thumb {
                        image = thumb
                        return
                    }
                }
                if attempt < 3 {
                    try? await Task.sleep(
                        nanoseconds: UInt64(attempt + 1) * 700_000_000)
                }
            }
            if !Task.isCancelled { missing = true }
        }
    }
}

/// Shared bounded-thumbnail cache (fix 35): ImageIO decodes a
/// capped copy once per (path, mtime, size, maxPixel); bodies
/// only ever read the cache.
enum NXThumbnailCache {
    private static let cache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 160
        return cache
    }()

    static func thumbnail(atPath path: String,
                          maxPixel: Int) -> UIImage? {
        let attrs = try? FileManager.default
            .attributesOfItem(atPath: path)
        let mtime = (attrs?[.modificationDate] as? Date)?
            .timeIntervalSince1970 ?? 0
        let size = attrs?[.size] as? Int ?? 0
        let key = "\(path)|\(mtime)|\(size)|\(maxPixel)" as NSString
        if let cached = cache.object(forKey: key) { return cached }
        guard let image = decode(atPath: path, maxPixel: maxPixel)
        else { return nil }
        cache.setObject(image, forKey: key)
        return image
    }

    static func thumbnail(fromData data: Data, cacheKey: String,
                          maxPixel: Int) -> UIImage? {
        let key = "data|\(cacheKey)|\(data.count)|\(maxPixel)" as NSString
        if let cached = cache.object(forKey: key) { return cached }
        guard let source = CGImageSourceCreateWithData(
            data as CFData, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(
                source, 0, thumbnailOptions(maxPixel)) else {
            // No UIImage(data:) fallback: that is an unbounded
            // full-resolution decode, the exact thing the
            // thumbnail path exists to avoid.
            return nil
        }
        let image = UIImage(cgImage: cg)
        cache.setObject(image, forKey: key)
        return image
    }

    private static func thumbnailOptions(
        _ maxPixel: Int) -> CFDictionary {
        [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
        ] as CFDictionary
    }

    private static func decode(atPath path: String,
                               maxPixel: Int) -> UIImage? {
        let url = URL(fileURLWithPath: path)
        guard let source = CGImageSourceCreateWithURL(
            url as CFURL, nil) else {
            return nil
        }
        guard let cg = CGImageSourceCreateThumbnailAtIndex(
            source, 0, thumbnailOptions(maxPixel)) else {
            return nil
        }
        return UIImage(cgImage: cg)
    }
}

/// Small file thumbnail for attachment chips (fix 35).
private struct NXFileThumbnail: View {
    let guestPath: String
    let maxPixel: Int
    @State private var image: UIImage? = nil

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                Image(systemName: "photo")
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color(.secondarySystemGroupedBackground))
            }
        }
        .task(id: guestPath + "|"
              + nxFileStamp(forGuestPath: guestPath)) {
            guard let host = ISHOffload.hostPath(
                forGuestPath: guestPath) else { return }
            let pixel = maxPixel
            let thumb = await Task.detached(
                priority: .userInitiated) {
                NXThumbnailCache.thumbnail(
                    atPath: host, maxPixel: pixel)
            }.value
            if !Task.isCancelled { image = thumb }
        }
    }
}

/// Staged-attachment thumbnail from inline data (fix 35).
private struct NXDataThumbnail: View {
    let data: Data
    let cacheKey: String
    @State private var image: UIImage? = nil

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                Image(systemName: "photo")
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color(.secondarySystemGroupedBackground))
            }
        }
        .task(id: cacheKey) {
            let payload = data
            let key = cacheKey
            let thumb = await Task.detached(
                priority: .userInitiated) {
                NXThumbnailCache.thumbnail(
                    fromData: payload, cacheKey: key, maxPixel: 144)
            }.value
            if !Task.isCancelled { image = thumb }
        }
    }
}

/// Content height for hug-content scroll panels (fix 34).
struct NXContentHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat,
                       nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

/// Preference carrying the chat-bottom sentinel's Y in the scroll
/// coordinate space (fix 33 pin detection).
struct ChatBottomKey: PreferenceKey {
    static var defaultValue: CGFloat = .greatestFiniteMagnitude
    static func reduce(value: inout CGFloat,
                       nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

/// Delete inbox files for `refs` that no session message still
/// references (fix 52). `alsoReferenced` covers refs held outside
/// sessions — still-pending chips — which must keep their file
/// even when no message references it yet. Only
/// /var/nexus/inbox/ paths are touched.
func nxRemoveUnreferencedInboxFiles(_ refs: [AttachmentRef],
                                    sessions: [EngineSession],
                                    alsoReferenced: [AttachmentRef] = []) {
    guard !refs.isEmpty else { return }
    var referenced = Set(alsoReferenced.map { $0.guestPath })
    for session in sessions {
        for message in session.messages {
            for ref in message.attachments {
                referenced.insert(ref.guestPath)
            }
        }
    }
    // Containment after symlink resolution, not just the guest
    // prefix: a crafted/imported ref like
    // /var/nexus/inbox/../secret passes the prefix check and
    // hostPath only guarantees "inside workspace", so without
    // this it would delete arbitrary workspace files.
    guard let inboxHost = ISHOffload.hostPath(
        forGuestPath: "/var/nexus/inbox") else { return }
    let inboxResolved = URL(fileURLWithPath: inboxHost)
        .standardizedFileURL.resolvingSymlinksInPath().path
    for ref in refs
    where ref.guestPath.hasPrefix("/var/nexus/inbox/")
        && !referenced.contains(ref.guestPath) {
        guard let host = ISHOffload.hostPath(
            forGuestPath: ref.guestPath) else { continue }
        let resolved = URL(fileURLWithPath: host)
            .standardizedFileURL.resolvingSymlinksInPath().path
        guard resolved.hasPrefix(inboxResolved + "/") else {
            continue
        }
        try? FileManager.default.removeItem(atPath: host)
    }
}

/// Fullscreen image viewer: pinch/drag/double-tap zoom, share,
/// save to photo library.
private struct SandboxImageViewer: View {
    let item: ImagePreviewItem
    private var guestPath: String { item.path }
    @Environment(\.dismiss) private var dismiss
    @State private var image: UIImage? = nil
    @State private var scale: CGFloat = 1
    @State private var lastScale: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var lastOffset: CGSize = .zero
    @State private var saveNote: String? = nil
    @State private var saveNoteToken = 0
    @State private var loadFailed = false

    private var hostURL: URL? {
        ISHOffload.hostPath(forGuestPath: guestPath)
            .map { URL(fileURLWithPath: $0) }
    }

    var body: some View {
        NavigationStack {
            viewerContent
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { viewerToolbar }
                .toolbarBackground(.visible, for: .navigationBar)
        }
        // Fix 36: identity carries the file stamp and a missing /
        // still-flushing file is retried before giving up. Decode
        // is ImageIO-bounded so a huge screenshot cannot spike
        // memory in the viewer.
        .task(id: item.id) {
            image = nil
            loadFailed = false
            for attempt in 0..<4 {
                if Task.isCancelled { return }
                if let hostURL {
                    // 2400px decode off the main actor.
                    let path = hostURL.path
                    let loaded = await Task.detached(
                        priority: .userInitiated) {
                        NXThumbnailCache.thumbnail(
                            atPath: path, maxPixel: 2400)
                    }.value
                    if Task.isCancelled { return }
                    if let loaded {
                        image = loaded
                        return
                    }
                }
                if attempt < 3 {
                    try? await Task.sleep(
                        nanoseconds: UInt64(attempt + 1) * 700_000_000)
                }
            }
            if !Task.isCancelled { loadFailed = true }
        }
    }

    private var viewerContent: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let image {
                zoomableImage(image)
            } else if loadFailed {
                missingImageView
            } else {
                ProgressView().tint(.white)
            }
            if let saveNote {
                saveNoteView(saveNote)
            }
        }
    }

    private func zoomableImage(_ image: UIImage) -> some View {
        GeometryReader { geo in
            Image(uiImage: image)
                .resizable()
                .scaledToFit()
                .frame(width: geo.size.width, height: geo.size.height)
                .scaleEffect(scale)
                .offset(offset)
                .gesture(magnification(container: geo.size,
                                       image: image))
                .simultaneousGesture(drag(container: geo.size,
                                          image: image))
                .onTapGesture(count: 2) { toggleZoom() }
        }
    }

    /// Largest legal pan offset (fix 60): the scaled, aspect-fit
    /// image may not be dragged past its own edges.
    private func maxOffset(container: CGSize,
                           image: UIImage) -> CGSize {
        guard image.size.width > 0, image.size.height > 0 else {
            return .zero
        }
        let fit = min(container.width / image.size.width,
                      container.height / image.size.height)
        let fitted = CGSize(width: image.size.width * fit,
                            height: image.size.height * fit)
        return CGSize(
            width: max(0, (fitted.width * scale - container.width) / 2),
            height: max(0, (fitted.height * scale
                            - container.height) / 2))
    }

    private func clamped(_ value: CGSize, container: CGSize,
                         image: UIImage) -> CGSize {
        let limit = maxOffset(container: container, image: image)
        return CGSize(
            width: min(limit.width, max(-limit.width, value.width)),
            height: min(limit.height,
                        max(-limit.height, value.height)))
    }

    private var missingImageView: some View {
        VStack(spacing: 12) {
            Image(systemName: "photo.badge.exclamationmark")
                .font(.largeTitle)
                .foregroundColor(.secondary)
            Text("图片文件已不在沙盒里")
                .foregroundColor(.secondary)
            Text(guestPath)
                .font(.caption.monospaced())
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
        }
    }

    private func saveNoteView(_ note: String) -> some View {
        VStack {
            Spacer()
            Text(note)
                .font(.footnote.weight(.semibold))
                .foregroundColor(.white)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(Color.black.opacity(0.65))
                .clipShape(Capsule())
                .padding(.bottom, 28)
        }
    }

    @ToolbarContentBuilder
    private var viewerToolbar: some ToolbarContent {
        ToolbarItem(placement: .navigationBarLeading) {
            Button("完成") { dismiss() }
        }
        ToolbarItem(placement: .principal) {
            Text((guestPath as NSString).lastPathComponent)
                .font(.caption)
                .foregroundColor(.secondary)
                .lineLimit(1)
        }
        ToolbarItem(placement: .navigationBarTrailing) {
            viewerActions
        }
    }

    private var viewerActions: some View {
        HStack(spacing: 18) {
            if let hostURL, !loadFailed {
                ShareLink(item: hostURL) {
                    Image(systemName: "square.and.arrow.up")
                }
                .accessibilityLabel("分享图片")
            }
            Button {
                saveToLibrary()
            } label: {
                Image(systemName: "square.and.arrow.down")
            }
            .disabled(image == nil)
            .accessibilityLabel("存到相册")
        }
    }

    private func magnification(container: CGSize,
                               image: UIImage) -> some Gesture {
        MagnificationGesture()
            .onChanged { value in
                scale = min(6, max(1, lastScale * value))
                offset = clamped(offset, container: container,
                                 image: image)
            }
            .onEnded { _ in
                lastScale = scale
                if scale <= 1 {
                    resetTransform()
                } else {
                    offset = clamped(offset, container: container,
                                     image: image)
                    lastOffset = offset
                }
            }
    }

    private func drag(container: CGSize,
                      image: UIImage) -> some Gesture {
        DragGesture()
            .onChanged { value in
                guard scale > 1 else { return }
                offset = clamped(
                    CGSize(
                        width: lastOffset.width
                            + value.translation.width,
                        height: lastOffset.height
                            + value.translation.height),
                    container: container, image: image)
            }
            .onEnded { _ in lastOffset = offset }
    }

    private func toggleZoom() {
        withAnimation(.easeInOut(duration: 0.2)) {
            if scale > 1 {
                resetTransform()
            } else {
                scale = 2.5
                lastScale = 2.5
            }
        }
    }

    private func resetTransform() {
        scale = 1
        lastScale = 1
        offset = .zero
        lastOffset = .zero
    }

    /// Show the save result briefly, then fade it out (fix 60);
    /// the token keeps an older timer from clearing a newer note.
    private func showSaveNote(_ note: String) {
        saveNote = note
        saveNoteToken += 1
        let token = saveNoteToken
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
            if saveNoteToken == token {
                withAnimation(.easeOut(duration: 0.25)) {
                    saveNote = nil
                }
            }
        }
    }

    private func saveToLibrary() {
        guard let hostURL else { return }
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else {
                DispatchQueue.main.async {
                    showSaveNote("没有相册权限，可用分享保存")
                }
                return
            }
            PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest
                    .creationRequestForAssetFromImage(atFileURL: hostURL)
            } completionHandler: { success, _ in
                DispatchQueue.main.async {
                    showSaveNote(success ? "已存到相册"
                                         : "保存失败，可用分享保存")
                }
            }
        }
    }
}

