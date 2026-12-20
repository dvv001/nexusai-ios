// NativeRemindersCommand.swift
// Desire — `apple-reminders` native tool (Batch A).
//
// CLI/JSON conventions mirror Open Minis' apple-reminders (subcommands
// list/create/complete/delete/lists, --compact/-q, JSON envelope on
// stdout, help on stderr, exit codes 0/1/2/3/4). Original implementation
// on EventKit; no Minis source is reproduced.
//
// Threading: run(arguments:stdoutFd:stderrFd:) blocks the tool thread and cannot be killed by cancellation, so every wait (permission
// prompt, fetchReminders callback) is bounded by a 20 s total deadline.
// Permission is requested lazily on first use; denial is exit 3.

import EventKit
import Foundation

@objc public final class NativeRemindersCommand: NSObject {

    private static let tool = "apple-reminders"
    private typealias CommandError = NativeToolSupport.CommandError

    @objc public static func run(arguments: [String],
                                 stdoutFd: Int32,
                                 stderrFd: Int32) -> Int32 {
        let deadline = Date().addingTimeInterval(20)
        let args = NativeToolSupport.parse(
            arguments,
            valueOptions: ["--title", "--due", "--notes", "--list", "--id",
                           "--priority", "--limit"],
            boolFlags: ["--all"])
        let subcommands: Set<String> = ["list", "create", "complete",
                                        "delete", "lists"]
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
            case "create": data = try create(args: args, deadline: deadline)
            case "complete":
                data = try complete(args: args, deadline: deadline)
            case "delete": data = try delete(args: args, deadline: deadline)
            case "lists": data = try lists(deadline: deadline)
            default: data = try list(args: args, deadline: deadline)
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

    private static func authorizedStore(deadline: Date) throws -> EKEventStore {
        let store = EKEventStore()
        switch EKEventStore.authorizationStatus(for: .reminder) {
        case .fullAccess:
            return store
        case .notDetermined:
            let granted = NativeToolSupport.awaitValue(
                deadline: min(deadline, Date().addingTimeInterval(15))
            ) { (done: @escaping (Bool) -> Void) in
                if #available(iOS 17, *) {
                    store.requestFullAccessToReminders { ok, _ in done(ok) }
                } else {
                    store.requestAccess(to: .reminder) { ok, _ in done(ok) }
                }
            }
            guard let granted else {
                throw CommandError.timeout(
                    "等待提醒事项授权确认超时。请在手机上确认授权弹窗后重试。")
            }
            if granted { return store }
            throw deniedError()
        default:
            throw deniedError()
        }
    }

    private static func deniedError() -> CommandError {
        .permissionDenied(
            "提醒事项权限未开启。请在 设置 > 隐私与安全性 > 提醒事项 中允许 Desire 访问。")
    }

    /// Resolve --list NAME to a reminder calendar, or throw notFound.
    private static func resolveList(_ name: String,
                                    store: EKEventStore) throws -> EKCalendar {
        guard let match = store.calendars(for: .reminder)
            .first(where: { $0.title == name }) else {
            let names = store.calendars(for: .reminder)
                .map(\.title).joined(separator: "、")
            throw CommandError.notFound(
                "找不到提醒列表「\(name)」。现有列表：\(names.isEmpty ? "（无）" : names)。")
        }
        return match
    }

    // MARK: - Subcommands

    private static func list(args: NativeToolSupport.Args,
                             deadline: Date) throws -> [String: Any] {
        let store = try authorizedStore(deadline: deadline)
        var calendars: [EKCalendar]? = nil
        if let name = args.value("--list") {
            calendars = [try resolveList(name, store: store)]
        }
        let predicate: NSPredicate
        if args.flags.contains("--all") {
            predicate = store.predicateForReminders(in: calendars)
        } else {
            predicate = store.predicateForIncompleteReminders(
                withDueDateStarting: nil, ending: nil, calendars: calendars)
        }
        let fetched = NativeToolSupport.awaitValue(deadline: deadline) {
            (done: @escaping ([EKReminder]?) -> Void) in
            store.fetchReminders(matching: predicate) { done($0) }
        }
        guard let reminders = fetched ?? nil else {
            throw CommandError.timeout("读取提醒事项超时。稍后重试。")
        }
        // Due-date order, undated last; completed sink below incomplete.
        let sorted = reminders.sorted { a, b in
            if a.isCompleted != b.isCompleted { return !a.isCompleted }
            switch (a.dueDateComponents?.date, b.dueDateComponents?.date) {
            case let (x?, y?): return x < y
            case (_?, nil): return true
            case (nil, _?): return false
            case (nil, nil): return (a.title ?? "") < (b.title ?? "")
            }
        }
        let limit = min(max(args.intValue("--limit", default: 200), 1), 500)
        let shown = Array(sorted.prefix(limit))
        let incomplete = sorted.filter { !$0.isCompleted }
        let now = Date()
        let overdue = incomplete.filter {
            ($0.dueDateComponents?.date ?? .distantFuture) < now
        }.count
        var summary = "共 \(incomplete.count) 条未完成提醒"
        if overdue > 0 { summary += "，其中 \(overdue) 条已逾期" }
        if let next = incomplete.first {
            summary += "；最近一条：「\(next.title ?? "（无标题）")」"
            if let due = next.dueDateComponents?.date {
                summary += "（\(dayTimeString(due))到期）"
            }
        }
        summary += "。"
        return [
            "reminders": shown.map(reminderDict),
            "count": sorted.count,
            "incomplete_count": incomplete.count,
            "overdue_count": overdue,
            "truncated": sorted.count > limit,
            "summary_zh": summary,
        ]
    }

    private static func create(args: NativeToolSupport.Args,
                               deadline: Date) throws -> [String: Any] {
        guard let title = args.value("--title"), !title.isEmpty else {
            throw CommandError.invalidArgs("create 需要 --title <标题>。")
        }
        var due: Date? = nil
        if let dueArg = args.value("--due") {
            guard let parsed = parseDate(dueArg) else {
                throw CommandError.invalidArgs(
                    "--due 不是有效时间：'\(dueArg)'（用 ISO 8601，如 2026-12-12T09:00:00+08:00）")
            }
            due = parsed
        }
        var priority: Int? = nil
        if let priorityArg = args.value("--priority") {
            guard let parsed = Int(priorityArg), (0...9).contains(parsed)
            else {
                throw CommandError.invalidArgs(
                    "--priority 需为 0-9 的整数（0 无，1 最高，5 中，9 低）。")
            }
            priority = parsed
        }
        let store = try authorizedStore(deadline: deadline)
        let reminder = EKReminder(eventStore: store)
        reminder.title = title
        if let name = args.value("--list") {
            reminder.calendar = try resolveList(name, store: store)
        } else if let fallback = store.defaultCalendarForNewReminders() {
            reminder.calendar = fallback
        } else {
            throw CommandError.unavailable(
                "没有可用的提醒列表。请先在系统「提醒事项」App 中创建一个列表。")
        }
        if let notes = args.value("--notes") { reminder.notes = notes }
        if let due {
            var components = Calendar.current.dateComponents(
                [.year, .month, .day, .hour, .minute, .second], from: due)
            components.timeZone = .current
            reminder.dueDateComponents = components
            // An alarm at the due time is what makes a reminder notify;
            // without it the due date is silent. Match the Reminders app.
            reminder.addAlarm(EKAlarm(absoluteDate: due))
        }
        if let priority { reminder.priority = priority }
        do {
            try store.save(reminder, commit: true)
        } catch {
            throw CommandError.failed("创建提醒失败：\(error.localizedDescription)")
        }
        var data = reminderDict(reminder)
        data["summary_zh"] = "已创建提醒「\(title)」" +
            (due.map { "，\(dayTimeString($0))到期" } ?? "") + "。"
        return data
    }

    private static func complete(args: NativeToolSupport.Args,
                                 deadline: Date) throws -> [String: Any] {
        let (store, reminder) = try lookup(args: args, deadline: deadline)
        let title = reminder.title ?? "（无标题）"
        if reminder.isCompleted {
            var data = reminderDict(reminder)
            data["already_completed"] = true
            data["summary_zh"] = "提醒「\(title)」此前已完成。"
            return data
        }
        reminder.isCompleted = true
        do {
            try store.save(reminder, commit: true)
        } catch {
            throw CommandError.failed("完成提醒失败：\(error.localizedDescription)")
        }
        var data = reminderDict(reminder)
        data["summary_zh"] = "已完成提醒「\(title)」。"
        return data
    }

    private static func delete(args: NativeToolSupport.Args,
                               deadline: Date) throws -> [String: Any] {
        let (store, reminder) = try lookup(args: args, deadline: deadline)
        let title = reminder.title ?? "（无标题）"
        let id = reminder.calendarItemIdentifier
        do {
            try store.remove(reminder, commit: true)
        } catch {
            throw CommandError.failed("删除提醒失败：\(error.localizedDescription)")
        }
        return [
            "deleted": true,
            "id": id,
            "title": title,
            "summary_zh": "已删除提醒「\(title)」。",
        ]
    }

    private static func lists(deadline: Date) throws -> [String: Any] {
        let store = try authorizedStore(deadline: deadline)
        let defaultID = store.defaultCalendarForNewReminders()?
            .calendarIdentifier
        let list: [[String: Any]] = store.calendars(for: .reminder)
            .map { cal in
                [
                    "id": cal.calendarIdentifier,
                    "title": cal.title,
                    "source": cal.source.title,
                    "allows_modify": cal.allowsContentModifications,
                    "is_default": cal.calendarIdentifier == defaultID,
                ]
            }
        return [
            "lists": list,
            "count": list.count,
            "summary_zh": "共 \(list.count) 个提醒列表：" +
                list.compactMap { $0["title"] as? String }
                    .joined(separator: "、") + "。",
        ]
    }

    private static func lookup(args: NativeToolSupport.Args,
                               deadline: Date) throws -> (EKEventStore, EKReminder) {
        guard let id = args.value("--id"), !id.isEmpty else {
            throw CommandError.invalidArgs("需要 --id <提醒 id>（先用 list 查）。")
        }
        let store = try authorizedStore(deadline: deadline)
        guard let item = store.calendarItem(withIdentifier: id),
              let reminder = item as? EKReminder else {
            throw CommandError.notFound("找不到 id 为 '\(id)' 的提醒。")
        }
        return (store, reminder)
    }

    // MARK: - Shaping / helpers

    private static func reminderDict(_ reminder: EKReminder) -> [String: Any] {
        var dict: [String: Any] = [
            "id": reminder.calendarItemIdentifier,
            "title": reminder.title ?? "",
            "completed": reminder.isCompleted,
            "list": reminder.calendar?.title ?? NSNull(),
            "notes": reminder.notes ?? NSNull(),
            "priority": reminder.priority,
        ]
        if let due = reminder.dueDateComponents?.date {
            dict["due"] = NativeToolSupport.iso(due)
        } else {
            dict["due"] = NSNull()
        }
        if let completed = reminder.completionDate {
            dict["completed_at"] = NativeToolSupport.iso(completed)
        }
        return dict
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

    private static func dayTimeString(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "M月d日 HH:mm"
        return formatter.string(from: date)
    }

    private static let helpText = """
    apple-reminders - Read and write reminders (EventKit)

    USAGE:
      apple-reminders [command] [options]

    COMMANDS:
      list        Incomplete reminders (default; --all includes completed)
      create      Create a reminder
      complete    Mark a reminder completed by --id
      delete      Delete a reminder by --id
      lists       List reminder lists

    OPTIONS:
      --help, -h          Show this help message
      --compact           Minimize JSON output
      -q, --quiet         Output only data field
      --all               list: include completed reminders
      --list <name>       list/create: restrict to / create in this list
      --limit <N>         list: max reminders returned (default: 200)
      --title <T>         create: reminder title (required)
      --due <ISO>         create: due time (ISO 8601; also sets an alarm)
      --notes <N>         create: notes
      --priority <0-9>    create: 0 none, 1 highest, 5 medium, 9 low
      --id <ID>           complete/delete: reminder id from list output

    NOTES:
      Times are ISO 8601 with offset, e.g. 2026-12-12T09:00:00+08:00;
      naive times are read as local time. Reminder fields: id, title, due,
      completed, list, notes, priority. summary_zh is a ready-to-relay
      Chinese one-liner. First use asks for reminders permission.

    EXAMPLES:
      apple-reminders
      apple-reminders list --all --compact -q
      apple-reminders create --title 买牛奶 --due 2026-12-12T18:00:00+08:00
      apple-reminders complete --id <id>

    """
}
