import SwiftUI

struct FloatingTerminalView: View {
    let command: String
    let output: String
    let startedAt: Date
    /// Non-nil once the command has finished: the timer stops
    /// and shows the total elapsed time instead of ticking on.
    let finishedAt: Date?
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text("$ \(command)")
                    .font(.caption.monospaced())
                    .lineLimit(1)
                    .foregroundStyle(.white)
                Spacer()
                if let finishedAt {
                    Text(String(format: "%.1fs",
                                max(0, finishedAt.timeIntervalSince(startedAt))))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.teal)
                } else {
                    TimelineView(.periodic(from: startedAt, by: 0.2)) { context in
                        let elapsed = max(0, context.date.timeIntervalSince(startedAt))
                        Text(String(format: "%.1fs", elapsed))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.teal)
                    }
                }
                Button(action: onClose) {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.white.opacity(0.75))
                }
                .accessibilityLabel("关闭浮窗终端")
            }

            if !output.isEmpty {
                ScrollView {
                    Text(output)
                        .font(.caption2.monospaced())
                        .foregroundStyle(Color(red: 0.75, green: 0.91, blue: 0.87))
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 110)
            }
        }
        .padding(12)
        .background(Color(red: 0.05, green: 0.09, blue: 0.10), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}
