// NativeAlarmCommand.swift
// Desire — `apple-alarm` native tool (Batch A).
//
// CLI/JSON conventions mirror Open Minis' apple-alarm (subcommands
// set/list/cancel, --time/--label/--id/--compact/-q, JSON envelope on
// stdout, help on stderr, exit codes 0/1/2/3/4). Original implementation;
// no Minis source is reproduced.
//
// IMPORTANT implementation note: Minis uses AlarmKit (iOS 26 + special
// entitlement), which a free-provisioning sideload cannot carry. This
// command is therefore NOTIFICATION-BASED (UNUserNotificationCenter):
// alarms fire as a banner + default sound, respect silent switch /
// Focus, and do not ring through like the Clock app. Help text and
// summary_zh say so plainly — never presented as a true alarm clock.
//
// Alarm metadata (id/title/fire_date) persists in UserDefaults under
// "nexus.alarms.v1" so list/cancel stay accurate; notification
// identifiers carry the "nexus-alarm-" prefix. list reconciles the
// store against pending notification requests and prunes fired alarms.
//
// Threading: run(arguments:stdoutFd:stderrFd:) blocks the tool thread and cannot be killed by cancellation; every notification-
// center callback is awaited within a 15 s total deadline. Permission
// is requested lazily on first set; denial is exit 3 with guidance.

import Foundation
import UserNotifications

@objc public final class NativeAlarmCommand: NSObject {

    private static let tool = "apple-alarm"
    private typealias CommandError = NativeToolSupport.CommandError
    private static let storeKey = "nexus.alarms.v1"
    private static let identifierPrefix = "nexus-alarm-"

    @objc public static func run(arguments: [String],
                                 stdoutFd: Int32,
                                 stderrFd: Int32) -> Int32 {
        let deadline = Date().addingTimeInterval(15)
        let args = NativeToolSupport.parse(
            arguments,
            valueOptions: ["--at", "--in-minutes", "--in-seconds",
                           "--time", "--title", "--label", "--id"],
            boolFlags: ["--all"])
        let subcommands: Set<String> = ["set", "list", "cancel",
                                        "cancel-all"]
        var action = "list"
        var rest = args.positionals
        if let first = rest.first {
            if subcommands.contains(first) {
                action = first
                rest.removeFirst()
            } else if !args.help {
                return NativeToolSupport.fail(
                    tool: tool, action: action, stdoutFd: stdoutFd,
                    stderrFd: stderrFd,
                    error: .invalidArgs("未知子命令 '\(first)'。用 --help 查看详情。"),
                    args: args, helpText: helpText)
            }
        }
        if action == "cancel", args.flags.contains("--all") {
            action = "cancel-all"
        }
        if let stop = NativeToolSupport.preamble(
            tool: tool, action: action, args: args, stdoutFd: stdoutFd,
            stderrFd: stderrFd, helpText: helpText) {
            return stop
        }
        guard rest.isEmpty else {
            return NativeToolSupport.fail(
                tool: tool, action: action, stdoutFd: stdoutFd,
                stderrFd: stderrFd,
                error: .invalidArgs("多余的参数：\(rest.joined(separator: " "))"),
                args: args, helpText: helpText)
        }
        do {
            let data: [String: Any]
            switch action {
            case "set": data = try set(args: args, deadline: deadline)
            case "cancel": data = try cancel(args: args, deadline: deadline)
            case "cancel-all": data = try cancelAll(deadline: deadline)
            default: data = try list(deadline: deadline)
            }
            return NativeToolSupport.succeed(tool: tool, action: action,
                                      stdoutFd: stdoutFd, data: data,
                                      args: args)
        } catch let error as CommandError {
            return NativeToolSupport.fail(tool: tool, action: action,
                                   stdoutFd: stdoutFd, stderrFd: stderrFd,
                                   error: error, args: args)
        } catch {
            return NativeToolSupport.fail(tool: tool, action: action,
                                   stdoutFd: stdoutFd, stderrFd: stderrFd,
                                   error: .failed(error.localizedDescription),
                                   args: args)
        }
    }

    // MARK: - Authorization

    private static func ensureAuthorized(deadline: Date) throws {
        let center = UNUserNotificationCenter.current()
        let status = NativeToolSupport.awaitValue(deadline: deadline) {
            (done: @escaping (UNAuthorizationStatus) -> Void) in
            center.getNotificationSettings { done($0.authorizationStatus) }
        }
        guard let status else {
            throw CommandError.timeout("读取通知权限状态超时。稍后重试。")
        }
        switch status {
        case .authorized, .provisional, .ephemeral:
            return
        case .notDetermined:
            let granted = NativeToolSupport.awaitValue(
                deadline: min(deadline, Date().addingTimeInterval(12))
            ) { (done: @escaping (Bool) -> Void) in
                center.requestAuthorization(
                    options: [.alert, .sound, .badge]) { ok, _ in done(ok) }
            }
            guard let granted else {
                throw CommandError.timeout(
                    "等待通知授权确认超时。请在手机上确认授权弹窗后重试。")
            }
            if granted { return }
            throw deniedError()
        default:
            throw deniedError()
        }
    }

    private static func deniedError() -> CommandError {
        .permissionDenied(
            "通知权限未开启，提醒无法送达。请在 设置 > 通知 > Desire 中允许通知。")
    }

    // MARK: - Metadata store (UserDefaults)

    private struct AlarmRecord {
        var id: String
        var title: String
        var fireDate: Date
        var createdAt: Date
    }

    private static func loadRecords() -> [AlarmRecord] {
        let raw = UserDefaults.standard
            .array(forKey: storeKey) as? [[String: Any]] ?? []
        return raw.compactMap { entry in
            guard let id = entry["id"] as? String,
                  let fire = (entry["fire_date"] as? String)
                      .flatMap(parseDate) else { return nil }
            return AlarmRecord(
                id: id,
                title: entry["title"] as? String ?? "提醒",
                fireDate: fire,
                createdAt: (entry["created_at"] as? String)
                    .flatMap(parseDate) ?? fire)
        }
    }

    private static func saveRecords(_ records: [AlarmRecord]) {
        let raw: [[String: Any]] = records.map {
            [
                "id": $0.id,
                "title": $0.title,
                "fire_date": NativeToolSupport.iso($0.fireDate),
                "created_at": NativeToolSupport.iso($0.createdAt),
            ]
        }
        UserDefaults.standard.set(raw, forKey: storeKey)
    }

    private static func pendingIdentifiers(
        deadline: Date) throws -> Set<String> {
        let center = UNUserNotificationCenter.current()
        let identifiers = NativeToolSupport.awaitValue(deadline: deadline) {
            (done: @escaping ([String]) -> Void) in
            center.getPendingNotificationRequests {
                done($0.map(\.identifier))
            }
        }
        guard let identifiers else {
            throw CommandError.timeout("读取待送达通知超时。稍后重试。")
        }
        return Set(identifiers)
    }

    // MARK: - Subcommands

    private static func set(args: NativeToolSupport.Args,
                            deadline: Date) throws -> [String: Any] {
        let now = Date()
        let fireDate: Date
        let given = [args.value("--at") != nil,
                     args.value("--in-minutes") != nil,
                     args.value("--in-seconds") != nil,
                     args.value("--time") != nil].filter { $0 }.count
        guard given == 1 else {
            throw CommandError.invalidArgs(
                "set 需要且只能给一种时间：--at <ISO> / --in-minutes <N> / --time <HH:MM>。")
        }
        if let atArg = args.value("--at") {
            guard let parsed = parseDate(atArg) else {
                throw CommandError.invalidArgs(
                    "--at 不是有效时间：'\(atArg)'（用 ISO 8601，如 2026-12-12T07:30:00+08:00）")
            }
            fireDate = parsed
        } else if let minutesArg = args.value("--in-minutes") {
            guard let minutes = Double(minutesArg), minutes > 0 else {
                throw CommandError.invalidArgs("--in-minutes 需为正数。")
            }
            fireDate = now.addingTimeInterval(minutes * 60)
        } else if let secondsArg = args.value("--in-seconds") {
            guard let seconds = Double(secondsArg), seconds > 0 else {
                throw CommandError.invalidArgs("--in-seconds 需为正数。")
            }
            fireDate = now.addingTimeInterval(seconds)
        } else {
            fireDate = try nextOccurrence(ofTime: args.value("--time") ?? "",
                                          now: now)
        }
        guard fireDate > now.addingTimeInterval(1) else {
            throw CommandError.invalidArgs(
                "提醒时间已过去（\(dayTimeString(fireDate))），请给一个未来的时间。")
        }
        guard fireDate < now.addingTimeInterval(366 * 86_400) else {
            throw CommandError.invalidArgs("提醒时间不能超过一年后。")
        }
        let title = args.value("--title", "--label") ?? "提醒"

        try ensureAuthorized(deadline: deadline)

        let id = UUID().uuidString
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = "时间到了（\(timeString(fireDate))）"
        content.sound = .default
        // No time-sensitive interruption level: that needs an entitlement
        // a free sideload cannot carry; claiming it would be dishonest.
        var components = Calendar.current.dateComponents(
            [.year, .month, .day, .hour, .minute, .second], from: fireDate)
        components.timeZone = .current
        let trigger = UNCalendarNotificationTrigger(
            dateMatching: components, repeats: false)
        let request = UNNotificationRequest(
            identifier: identifierPrefix + id, content: content,
            trigger: trigger)
        let center = UNUserNotificationCenter.current()
        let addError = NativeToolSupport.awaitValue(deadline: deadline) {
            (done: @escaping (String?) -> Void) in
            center.add(request) { done($0?.localizedDescription) }
        }
        guard let addError else {
            throw CommandError.timeout("设置提醒超时。稍后重试。")
        }
        if let message = addError {
            throw CommandError.failed("设置提醒失败：\(message)")
        }
        let record = AlarmRecord(id: id, title: title,
                                 fireDate: fireDate, createdAt: now)
        var records = loadRecords().filter { $0.fireDate > now }
        records.append(record)
        saveRecords(records)

        var data = alarmDict(record, now: now, scheduled: true)
        data["backend"] = "notification"
        data["summary_zh"] =
            "已设置提醒「\(title)」：\(dayLabel(fireDate, now: now)) " +
            "\(timeString(fireDate))（约 \(minutesUntil(fireDate, now: now)) 分钟后）。"
            + "注意：这是通知式提醒，静音或勿扰时可能无声，不等同于时钟闹钟。"
        return data
    }

    private static func list(deadline: Date) throws -> [String: Any] {
        let now = Date()
        let pending = try pendingIdentifiers(deadline: deadline)
        // Reconcile: drop fired alarms; a future record whose request is
        // no longer pending was removed outside the app — drop it too so
        // list never promises a reminder that will not fire.
        let records = loadRecords()
            .filter { $0.fireDate > now }
            .filter { pending.contains(identifierPrefix + $0.id) }
            .sorted { $0.fireDate < $1.fireDate }
        saveRecords(records)
        let alarms = records.map {
            alarmDict($0, now: now, scheduled: true)
        }
        var summary: String
        if let next = records.first {
            summary = "共 \(records.count) 个待响提醒；最近一个：「\(next.title)」" +
                "\(dayLabel(next.fireDate, now: now)) \(timeString(next.fireDate))" +
                "（约 \(minutesUntil(next.fireDate, now: now)) 分钟后）。"
        } else {
            summary = "没有待响的提醒。"
        }
        return [
            "alarms": alarms,
            "count": alarms.count,
            "backend": "notification",
            "summary_zh": summary,
        ]
    }

    private static func cancel(args: NativeToolSupport.Args,
                               deadline: Date) throws -> [String: Any] {
        guard var id = args.value("--id"), !id.isEmpty else {
            throw CommandError.invalidArgs("cancel 需要 --id <提醒 id>（先用 list 查）。")
        }
        if id.hasPrefix(identifierPrefix) {
            id = String(id.dropFirst(identifierPrefix.count))
        }
        var records = loadRecords()
        // Accept a unique id prefix for convenience.
        let matches = records.filter { $0.id == id || $0.id.hasPrefix(id) }
        guard matches.count == 1, let target = matches.first else {
            throw CommandError.notFound(
                matches.isEmpty
                    ? "找不到 id 为 '\(id)' 的提醒。"
                    : "id 前缀 '\(id)' 匹配到多个提醒，请给出完整 id。")
        }
        UNUserNotificationCenter.current()
            .removePendingNotificationRequests(
                withIdentifiers: [identifierPrefix + target.id])
        records.removeAll { $0.id == target.id }
        saveRecords(records)
        return [
            "cancelled": true,
            "id": target.id,
            "title": target.title,
            "summary_zh": "已取消提醒「\(target.title)」（原定 " +
                "\(dayTimeString(target.fireDate))）。",
        ]
    }

    private static func cancelAll(deadline: Date) throws -> [String: Any] {
        let pending = try pendingIdentifiers(deadline: deadline)
        let ours = pending.filter { $0.hasPrefix(identifierPrefix) }
        UNUserNotificationCenter.current()
            .removePendingNotificationRequests(withIdentifiers: Array(ours))
        let count = loadRecords().count
        saveRecords([])
        return [
            "cancelled": true,
            "count": max(count, ours.count),
            "summary_zh": "已取消全部 \(max(count, ours.count)) 个提醒。",
        ]
    }

    // MARK: - Helpers

    private static func alarmDict(_ record: AlarmRecord, now: Date,
                                  scheduled: Bool) -> [String: Any] {
        [
            "id": record.id,
            "title": record.title,
            "fire_date": NativeToolSupport.iso(record.fireDate),
            "in_minutes": minutesUntil(record.fireDate, now: now),
            "scheduled": scheduled,
        ]
    }

    private static func minutesUntil(_ date: Date, now: Date) -> Int {
        max(0, Int((date.timeIntervalSince(now) / 60).rounded()))
    }

    /// "HH:MM" (24h) → today at that time, or tomorrow if already past.
    private static func nextOccurrence(ofTime text: String,
                                       now: Date) throws -> Date {
        let parts = text.split(separator: ":")
        guard parts.count == 2,
              let hour = Int(parts[0]), (0...23).contains(hour),
              let minute = Int(parts[1]), (0...59).contains(minute)
        else {
            throw CommandError.invalidArgs(
                "--time 需为 HH:MM（24 小时制），如 07:30。")
        }
        let cal = Calendar.current
        var components = cal.dateComponents([.year, .month, .day], from: now)
        components.hour = hour
        components.minute = minute
        components.second = 0
        guard var fire = cal.date(from: components) else {
            throw CommandError.invalidArgs("无法计算提醒时间。")
        }
        if fire <= now {
            fire = cal.date(byAdding: .day, value: 1, to: fire)
                ?? fire.addingTimeInterval(86_400)
        }
        return fire
    }

    /// ISO 8601 preferred; naive times read as local time.
    private static func parseDate(_ string: String) -> Date? {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        if let date = iso.date(from: string) { return date }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime,
                                     .withFractionalSeconds]
        if let date = fractional.date(from: string) { return date }
        for format in ["yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd'T'HH:mm",
                       "yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd HH:mm",
                       "yyyy-MM-dd"] {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = .current
            formatter.dateFormat = format
            if let date = formatter.date(from: string) { return date }
        }
        return nil
    }

    private static func timeString(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "HH:mm"
        return formatter.string(from: date)
    }

    private static func dayTimeString(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "M月d日 HH:mm"
        return formatter.string(from: date)
    }

    private static func dayLabel(_ date: Date, now: Date) -> String {
        let cal = Calendar.current
        if cal.isDateInToday(date) { return "今天" }
        if cal.isDateInTomorrow(date) { return "明天" }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "M月d日"
        return formatter.string(from: date)
    }

    private static let helpText = """
    apple-alarm - Notification-based reminders (UNUserNotificationCenter)

    USAGE:
      apple-alarm [command] [options]

    COMMANDS:
      set          Set a reminder (one time option required)
      list         Pending reminders (default)
      cancel       Cancel one reminder by --id (unique prefix works)
      cancel-all   Cancel every reminder set by this command

    OPTIONS:
      --help, -h          Show this help message
      --compact           Minimize JSON output
      -q, --quiet         Output only data field
      --at <ISO>          set: absolute time (ISO 8601)
      --in-minutes <N>    set: N minutes from now
      --in-seconds <N>    set: N seconds from now
      --time <HH:MM>      set: next occurrence of this clock time
      --title <T>         set: reminder title (alias --label)
      --id <ID>           cancel: reminder id from list output
      --all               cancel --all = cancel-all

    NOTES:
      This is a NOTIFICATION-based reminder, not an AlarmKit/Clock
      alarm: AlarmKit needs iOS 26 plus an entitlement a free sideload
      cannot carry. Reminders arrive as a banner + default sound and
      respect the silent switch and Focus modes. Fields: id, title,
      fire_date, in_minutes, scheduled; backend is "notification".
      First set asks for notification permission.

    EXAMPLES:
      apple-alarm set --time 07:30 --title 起床
      apple-alarm set --in-minutes 25 --title 番茄钟结束
      apple-alarm list --compact -q
      apple-alarm cancel --id <id>

    """
}
