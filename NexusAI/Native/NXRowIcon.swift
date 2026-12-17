import SwiftUI

struct NXRowIcon: View {
    let systemName: String
    let color: Color
    var body: some View {
        Image(systemName: systemName)
            .font(.system(size: 14, weight: .semibold))
            .foregroundColor(.white)
            .frame(width: 30, height: 30)
            .background(color)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

/// "1.2k" / "345" token formatting.
func nxTokens(_ n: Int) -> String {
    if n >= 1_000_000 { return String(format: "%.1fM", Double(n) / 1_000_000) }
    if n >= 1_000 { return String(format: "%.1fk", Double(n) / 1_000) }
    return "\(n)"
}

/// Human byte size, e.g. "3.2 MB".
func nxBytes(_ n: Int) -> String {
    ByteCountFormatter.string(fromByteCount: Int64(n), countStyle: .file)
}

/// Models store epoch **milliseconds** (EngineSession.nowMs); tolerate
/// seconds too so legacy/imported rows still group correctly.
func nxDate(epoch: Double) -> Date {
    Date(timeIntervalSince1970: epoch > 100_000_000_000 ? epoch / 1000 : epoch)
}

/// Relative time for session rows: "14:32" / "昨天" / "周一" / "12月3日".
func nxRelativeTime(_ epoch: Double) -> String {
    let date = nxDate(epoch: epoch)
    let cal = Calendar.current
    let fmt = DateFormatter()
    if cal.isDateInToday(date) {
        fmt.dateFormat = "HH:mm"
    } else if cal.isDateInYesterday(date) {
        return "昨天"
    } else if let week = cal.dateInterval(of: .weekOfYear, for: Date()),
              week.contains(date) {
        fmt.dateFormat = "EEEE"
        fmt.locale = Locale(identifier: "zh_CN")
    } else {
        fmt.dateFormat = "M月d日"
    }
    return fmt.string(from: date)
}
