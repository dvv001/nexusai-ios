import Foundation

/// Bridge from the v2 frontend to the direct native tools
/// (4.0 direct tools). Native apple-* tools run
/// in-process through NativeToolDispatcher; this bridge carries
/// the UI-facing pieces: presenting the built-in browser and
/// scheduled tasks.
protocol NativeToolBridge: Sendable {
    func showBrowser() async throws
    func listSchedules() async throws -> [ScheduledTaskItem]
    func createSchedule(title: String, cronOrText: String, prompt: String) async throws -> ScheduledTaskItem
    func deleteSchedule(id: String) async throws
}

final class RealNativeToolBridge: NativeToolBridge, @unchecked Sendable {
    func showBrowser() async throws {
        await MainActor.run {
            _ = NativeBrowserManager.shared.present()
        }
    }

    func listSchedules() async throws -> [ScheduledTaskItem] {
        NativeScheduler.shared.list().map { task in
            ScheduledTaskItem(
                id: task.id,
                title: task.title,
                scheduleText: Self.scheduleText(task),
                prompt: task.payload)
        }
    }

    func createSchedule(title: String, cronOrText: String,
                        prompt: String) async throws -> ScheduledTaskItem {
        let (hour, minute) = Self.parseTime(cronOrText)
        let task = NativeScheduler.shared.create(
            title: title, kind: "prompt", payload: prompt,
            hour: hour, minute: minute, weekdays: [])
        return ScheduledTaskItem(
            id: task.id, title: task.title,
            scheduleText: Self.scheduleText(task), prompt: task.payload)
    }

    func deleteSchedule(id: String) async throws {
        _ = NativeScheduler.shared.delete(id: id)
    }

    private static func scheduleText(
        _ task: NativeScheduler.ScheduledTask) -> String {
        let time = String(format: "%02d:%02d", task.hour, task.minute)
        if task.weekdays.isEmpty { return "每天 \(time)" }
        let names = ["", "周日", "周一", "周二", "周三", "周四", "周五", "周六"]
        let days = task.weekdays.map { names[min(max($0, 1), 7)] }
            .joined(separator: "、")
        return "\(days) \(time)"
    }

    /// Accept "08:30", "每天 08:30", "8点30" style text; default 08:30.
    private static func parseTime(_ text: String) -> (Int, Int) {
        let digits = text.components(separatedBy: CharacterSet.decimalDigits.inverted)
            .filter { !$0.isEmpty }
        if digits.count >= 2,
           let h = Int(digits[0]), let m = Int(digits[1]),
           (0...23).contains(h), (0...59).contains(m) {
            return (h, m)
        }
        if digits.count == 1, let h = Int(digits[0]), (0...23).contains(h) {
            return (h, 0)
        }
        return (8, 30)
    }
}
