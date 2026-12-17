import SwiftUI

/// v2 message bubble with wiring: real markdown, expandable
/// tool pills, attachment chips, and Muse-style in-place
/// selection (long press swaps the text for a selectable
/// UITextView in the bubble — drag handles, no separate page).
/// Tool-result messages show only their image previews.
struct MessageBubbleView: View {
    let message: ChatMessage
    var selectionActive: Bool = false
    var selectionController: InlineSelectionController? = nil
    var onLongPress: () -> Void = {}

    private var isSelecting: Bool {
        selectionActive && selectionController != nil
    }

    var body: some View {
        HStack(alignment: .top) {
            if message.role == .user {
                Spacer(minLength: 48)
            }

            VStack(alignment: message.role == .user ? .trailing : .leading,
                   spacing: 6) {
                if !message.toolCalls.isEmpty {
                    ForEach(message.toolCalls) { call in
                        ToolCallPill(call: call)
                            .allowsHitTesting(!selectionActive)
                    }
                } else if !message.toolRecords.isEmpty {
                    ForEach(message.toolRecords) { rec in
                        HStack(spacing: 6) {
                            Image(systemName: rec.succeeded
                                  ? "checkmark.circle.fill"
                                  : "exclamationmark.triangle.fill")
                                .foregroundStyle(rec.succeeded ? .green : .orange)
                                .font(.caption)
                            Text(rec.title)
                                .font(.caption.monospaced())
                                .lineLimit(1)
                            Spacer(minLength: 8)
                            Text("\(rec.elapsedMs) ms")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Color(.tertiarySystemFill),
                                    in: RoundedRectangle(cornerRadius: 10,
                                                         style: .continuous))
                    }
                }

                if !message.attachments.isEmpty {
                    if message.role == .tool {
                        // Tool-produced images (photos, screenshots)
                        // show as big inline previews, tap fullscreen.
                        SandboxImagePreviews(
                            paths: message.attachments
                                .filter { $0.kind == "image" }
                                .map { $0.guestPath })
                            .allowsHitTesting(!selectionActive)
                    } else {
                        AttachmentChips(records: message.attachments)
                            .allowsHitTesting(!selectionActive)
                    }
                }

                if let quote = message.quoteText, !quote.isEmpty,
                   message.role == .user {
                    Text("引用：\(quote)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Color(.tertiarySystemFill),
                                    in: RoundedRectangle(cornerRadius: 10,
                                                         style: .continuous))
                }

                if message.role == .tool {
                    EmptyView()
                } else if let errorText = message.errorText {
                    Label(errorText, systemImage: "exclamationmark.circle")
                        .font(.subheadline)
                        .foregroundStyle(.red)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(Color.red.opacity(0.1),
                                    in: RoundedRectangle(cornerRadius: 12,
                                                         style: .continuous))
                } else if message.content.isEmpty && message.isStreaming {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("思考中…")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Color(.secondarySystemBackground),
                                in: RoundedRectangle(cornerRadius: 16,
                                                     style: .continuous))
                } else if !message.content.isEmpty || isSelecting {
                    bubbleText
                }

                if let reaction = message.reaction, !reaction.isEmpty {
                    Text(reaction).font(.caption)
                }
            }

            if message.role != .user {
                Spacer(minLength: 24)
            }
        }
        .contentShape(Rectangle())
        .onLongPressGesture(minimumDuration: 0.45) {
            onLongPress()
        }
    }

    @ViewBuilder
    private var bubbleText: some View {
        if message.role == .user {
            Group {
                if isSelecting, let selectionController {
                    InlineSelectableText(
                        markdown: message.content, onAccent: true,
                        controller: selectionController)
                } else {
                    Text(message.content).foregroundColor(.white)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(Color.accentColor,
                        in: RoundedRectangle(cornerRadius: 16,
                                             style: .continuous))
        } else {
            Group {
                if isSelecting, let selectionController {
                    InlineSelectableText(
                        markdown: message.content, onAccent: false,
                        controller: selectionController)
                } else if message.isStreaming {
                    StreamingMarkdownText(text: message.content)
                } else {
                    MarkdownText(text: message.content)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(Color(.secondarySystemBackground),
                        in: RoundedRectangle(cornerRadius: 16,
                                             style: .continuous))
            .overlay {
                if isSelecting {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .stroke(Color.accentColor.opacity(0.5), lineWidth: 1)
                }
            }
        }
    }
}
