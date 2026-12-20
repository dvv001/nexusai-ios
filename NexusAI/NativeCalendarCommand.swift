// NativeCalendarCommand.swift
// Desire — `apple-calendar` native tool (Batch A).
//
// CLI/JSON conventions mirror Open Minis' apple-calendar (subcommands,
// --title/--start/--end/--location/--notes/--all-day/--days/--compact/-q,
// JSON envelope on stdout, help on stderr, exit codes 0/1/2/3/4) so agent
// skills written against Minis keep working. Original implementation on
// EventKit; no Minis source is reproduced.
//
// Threading: run(arguments:stdoutFd:stderrFd:) is called synchronously on
// the tool thread and blocks it; it cannot be force-killed, so every wait is bounded by a 20 s total deadline. Permission
// is requested lazily on first use (system prompt may appear while the
// agent waits); denial is exit 3 with guidance. EventKit calls themselves
// are synchronous and fast once authorized.

import EventKit
import Foundation

@objc public final class NativeCalendarCommand: NSObject {

    private static let tool = "apple-calendar"
    private typealias CommandError = NativeToolSupport.CommandError

    @objc public static func run(arguments: [String],
                                 stdoutFd: Int32,
                                 stderrFd: Int32) -> Int32 {
        let deadline = Date().addingTimeInterval(20)
        let args = NativeToolSupport.parse(
            arguments,
            valueOptions: ["--days", "--from", "--to", "--title", "--start",
                           "--end", "--location", "--notes", "--id",
                           "--calendar", "--limit"],
            boolFlags: ["--all-day", "--today"])
        let subcommands: Set<String> = ["today", "list", "create", "delete",
                                        "calendars"]
        var action = "today"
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
        if args.flags.contains("--today") { action = "today" }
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
            case "list": data = try list(args: args, deadline: deadline)
            case "create": data = try create(args: args, deadline: deadline)
            case "delete": data = try delete(args: args, deadline: deadline)
            case "calendars":
                data = try calendars(deadline: deadline)
            default: data = try today(deadline: deadline)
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

    /// Returns an authorized store or throws. `writeOnlyOK` is for create:
    /// iOS 17+ write-only access can add events but not read them back.
    private static func authorizedStore(writeOnlyOK: Bool,
                                        deadline: Date) throws -> EKEventStore {
        let store = EKEventStore()
        switch EKEventStore.authorizationStatus(for: .event) {
        case .fullAccess:
            return store
        case .writeOnly where writeOnlyOK:
            return store
        case .notDetermined:
            let granted = NativeToolSupport.awaitValue(
                deadline: min(deadline, Date().addingTimeInterval(15))
            ) { (done: @escaping (Bool) -> Void) in
                if #available(iOS 17, *) {
                    store.requestFullAccessToEvents { ok, _ in done(ok) }
                } else {
                    store.requestAccess(to: .event) { ok, _ in done(ok) }
                }
            }
            guard let granted else {
                throw CommandError.timeout(
                    "等待日历授权确认超时。请在手机上确认授权弹窗后重试。")
            }
            if granted { return store }
            // User may have granted write-only; re-check for create.
            if writeOnlyOK, #available(iOS 17, *),
               EKEventStore.authorizationStatus(for: .event) == .writeOnly {
                return store
            }
            throw deniedError()
        default:
            throw deniedError()
        }
    }

    private static func deniedError() -> CommandError {
        .permissionDenied(
            "日历权限未开启。请在 设置 > 隐私与安全性 > 日历 中允许 Desire 访问日历（读取日程需要「完全访问」）。")
    }

    // MARK: - Subcommands

    private static func today(deadline: Date) throws -> [String: Any] {
        let store = try authorizedStore(writeOnlyOK: false, deadline: deadline)
        let cal = Calendar.current
        let start = cal.startOfDay(for: Date())
        let end = cal.date(byAdding: .day, value: 1, to: start)
            ?? start.addingTimeInterval(86_400)
        return eventsData(store: store, from: start, to: end,
                          label: "今天")
    }

    private static func list(args: NativeToolSupport.Args,
                             deadline: Date) throws -> [String: Any] {
        let cal = Calendar.current
        var from = cal.startOfDay(for: Date())
        var to: Date? = nil
        if let fromArg = args.value("--from") {
            guard let parsed = parseDate(fromArg) else {
                throw CommandError.invalidArgs(
                    "--from 不是有效时间：'\(fromArg)'（用 ISO 8601，如 2026-12-11T09:00:00+08:00）")
            }
            from = parsed
        }
        if let toArg = args.value("--to") {
            guard let parsed = parseDate(toArg) else {
                throw CommandError.invalidArgs(
                    "--to 不是有效时间：'\(toArg)'（用 ISO 8601）")
            }
            to = parsed
        }
        if to == nil {
            let days = min(max(args.intValue("--days", default: 7), 1), 366)
            to = cal.date(byAdding: .day, value: days, to: from)
        }
        guard let end = to, end > from else {
            throw CommandError.invalidArgs("结束时间必须晚于开始时间。")
        }
        guard end.timeIntervalSince(from) <= 366 * 86_400 else {
            throw CommandError.invalidArgs("查询范围不能超过 366 天。")
        }
        let store = try authorizedStore(writeOnlyOK: false, deadline: deadline)
        return eventsData(store: store, from: from, to: end, label: "该时段")
    }

    private static func eventsData(store: EKEventStore, from: Date,
                                   to: Date, label: String) -> [String: Any] {
        let predicate = store.predicateForEvents(withStart: from, end: to,
                                                 calendars: nil)
        let events = store.events(matching: predicate)
            .sorted { $0.startDate < $1.startDate }
        let cap = 200
        let shown = Array(events.prefix(cap))
        var summary: String
        if events.isEmpty {
            summary = "\(label)没有日程。"
        } else {
            let parts = shown.prefix(5).map { event -> String in
                let when = event.isAllDay ? "全天"
                    : timeString(event.startDate)
                return "\(when) \(event.title ?? "（无标题）")"
            }
            summary = "\(label)共 \(events.count) 个日程：" +
                parts.joined(separator: "；") +
                (events.count > 5 ? " 等" : "") + "。"
        }
        return [
            "events": shown.map(eventDict),
            "count": events.count,
            "truncated": events.count > cap,
            "from": NativeToolSupport.iso(from),
            "to": NativeToolSupport.iso(to),
            "summary_zh": summary,
        ]
    }

    private static func create(args: NativeToolSupport.Args,
                               deadline: Date) throws -> [String: Any] {
        guard let title = args.value("--title"), !title.isEmpty else {
            throw CommandError.invalidArgs("create 需要 --title <标题>。")
        }
        guard let startArg = args.value("--start"),
              let start = parseDate(startArg) else {
            throw CommandError.invalidArgs(
                "create 需要 --start <ISO 时间>，如 2026-12-12T09:00:00+08:00。")
        }
        let allDay = args.flags.contains("--all-day")
        var end: Date
        if let endArg = args.value("--end") {
            guard let parsed = parseDate(endArg) else {
                throw CommandError.invalidArgs(
                    "--end 不是有效时间：'\(endArg)'（用 ISO 8601）")
            }
            end = parsed
        } else {
            end = start.addingTimeInterval(allDay ? 86_400 : 3_600)
        }
        // All-day with end == start (same date given twice) means one day.
        guard end > start || (allDay && end == start) else {
            throw CommandError.invalidArgs("--end 必须晚于 --start。")
        }
        let store = try authorizedStore(writeOnlyOK: true, deadline: deadline)
        let event = EKEvent(eventStore: store)
        event.title = title
        if allDay {
            let cal = Calendar.current
            event.isAllDay = true
            event.startDate = cal.startOfDay(for: start)
            let endDay = cal.startOfDay(for: end)
            event.endDate = endDay > event.startDate
                ? endDay
                : cal.date(byAdding: .day, value: 1, to: event.startDate)
                    ?? event.startDate.addingTimeInterval(86_400)
        } else {
            event.startDate = start
            event.endDate = end
        }
        if let location = args.value("--location") {
            event.location = location
        }
        if let notes = args.value("--notes") { event.notes = notes }
        if let calendarName = args.value("--calendar") {
            guard let match = store.calendars(for: .event).first(where: {
                $0.title == calendarName && $0.allowsContentModifications
            }) else {
                throw CommandError.notFound(
                    "找不到可写的日历「\(calendarName)」。用 calendars 子命令查看可用日历。")
            }
            event.calendar = match
        } else {
            guard let fallback = store.defaultCalendarForNewEvents else {
                throw CommandError.unavailable(
                    "没有可用的默认日历，无法创建日程。请先在系统「日历」App 中添加一个日历账户。")
            }
            event.calendar = fallback
        }
        do {
            try store.save(event, span: .thisEvent)
        } catch {
            throw CommandError.failed("创建日程失败：\(error.localizedDescription)")
        }
        var data = eventDict(event)
        data["summary_zh"] =
            "已创建日程「\(title)」（\(dayTimeString(event.startDate))" +
            (allDay ? "，全天" : " – \(timeString(event.endDate))") + "）。"
        return data
    }

    private static func delete(args: NativeToolSupport.Args,
                               deadline: Date) throws -> [String: Any] {
        guard let id = args.value("--id"), !id.isEmpty else {
            throw CommandError.invalidArgs("delete 需要 --id <日程 id>（先用 list 查）。")
        }
        let store = try authorizedStore(writeOnlyOK: false, deadline: deadline)
        guard let event = store.event(withIdentifier: id) else {
            throw CommandError.notFound("找不到 id 为 '\(id)' 的日程。")
        }
        let title = event.title ?? "（无标题）"
        do {
            // .thisEvent: for a recurring series this removes only the
            // occurrence the id points at, not the whole series.
            try store.remove(event, span: .thisEvent, commit: true)
        } catch {
            throw CommandError.failed("删除日程失败：\(error.localizedDescription)")
        }
        return [
            "deleted": true,
            "id": id,
            "title": title,
            "summary_zh": "已删除日程「\(title)」。",
        ]
    }

    private static func calendars(deadline: Date) throws -> [String: Any] {
        let store = try authorizedStore(writeOnlyOK: false, deadline: deadline)
        let defaultID = store.defaultCalendarForNewEvents?.calendarIdentifier
        let list: [[String: Any]] = store.calendars(for: .event).map { cal in
            [
                "id": cal.calendarIdentifier,
                "title": cal.title,
                "source": cal.source.title,
                "type": calendarTypeName(cal.type),
                "allows_modify": cal.allowsContentModifications,
                "is_default": cal.calendarIdentifier == defaultID,
            ]
        }
        return [
            "calendars": list,
            "count": list.count,
            "summary_zh": "共 \(list.count) 个日历：" +
                list.compactMap { $0["title"] as? String }
                    .joined(separator: "、") + "。",
        ]
    }

    // MARK: - Shaping / helpers

    private static func eventDict(_ event: EKEvent) -> [String: Any] {
        [
            "id": event.eventIdentifier ?? "",
            "title": event.title ?? "",
            "start": NativeToolSupport.iso(event.startDate),
            "end": NativeToolSupport.iso(event.endDate),
            "all_day": event.isAllDay,
            "location": event.location ?? NSNull(),
            "notes": event.notes ?? NSNull(),
            "calendar": event.calendar?.title ?? NSNull(),
            "calendar_id": event.calendar?.calendarIdentifier ?? NSNull(),
        ]
    }

    private static func calendarTypeName(_ type: EKCalendarType) -> String {
        switch type {
        case .local: return "local"
        case .calDAV: return "caldav"
        case .exchange: return "exchange"
        case .subscription: return "subscription"
        case .birthday: return "birthday"
        @unknown default: return "unknown"
        }
    }

    /// ISO 8601 (with/without fractional seconds, with offset) preferred;
    /// naive "yyyy-MM-dd[ T]HH:mm[:ss]" and date-only are read as local time.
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

    private static let helpText = """
    apple-calendar - Read and write calendar events (EventKit)

    USAGE:
      apple-calendar [command] [options]

    COMMANDS:
      today       Today's events (default when no command given)
      list        Events in a range (--days N from today, or --from/--to)
      create      Create an event
      delete      Delete an event by --id (recurring: this occurrence only)
      calendars   List calendars

    OPTIONS:
      --help, -h          Show this help message
      --compact           Minimize JSON output
      -q, --quiet         Output only data field
      --days <N>          list: days from today (default: 7, max: 366)
      --from <ISO>        list: range start (ISO 8601)
      --to <ISO>          list: range end (ISO 8601)
      --title <T>         create: event title (required)
      --start <ISO>       create: start time (required)
      --end <ISO>         create: end time (default: start + 1h, all-day +1d)
      --location <L>      create: location
      --notes <N>         create: notes
      --all-day           create: all-day event
      --calendar <name>   create: target calendar by name (default calendar)
      --id <ID>           delete: event id from list/today output

    NOTES:
      Times are ISO 8601 with offset, e.g. 2026-12-12T09:00:00+08:00;
      naive times are read as local time. Event fields: id, title, start,
      end, all_day, location, notes, calendar. summary_zh is a ready-to-
      relay Chinese one-liner. First use asks for calendar permission;
      reading needs full access (write-only can only create).

    EXAMPLES:
      apple-calendar
      apple-calendar list --days 3 --compact -q
      apple-calendar create --title 开会 --start 2026-12-12T09:00:00+08:00 --end 2026-12-12T10:00:00+08:00
      apple-calendar delete --id <id>

    """
}
