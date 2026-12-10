import Foundation
import EventKit
import UserNotifications
import AVFoundation
import UIKit
import UniformTypeIdentifiers

/// Native capability bridge for the bundled web app (handler name "nativeBridge").
///
/// Fixed contract with js/native.js:
///   request  { "api": "calendar"|"reminders"|"notify"|"speak"|"shell"|"workspace",
///              "action": String, "params": { ... } }
///   success  reply value { "ok": true,  "data": ... }
///   failure  reply value { "ok": false, "error": "<message>" }
/// Malformed payloads reply with an error string instead (promise rejects).
/// Permissions are requested lazily on first use of each API; a denial
/// replies { "ok": false, "error": "permission_denied" }.
final class NativeBridge {
    private let eventStore = EKEventStore()
    private let synthesizer = AVSpeechSynthesizer()

    private static let isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    private static let isoFractionalFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    // MARK: - Entry point

    func handle(body: [String: Any], replyHandler: @escaping (Any?, String?) -> Void) {
        guard let api = body["api"] as? String,
              let action = body["action"] as? String else {
            replyHandler(nil, "invalid native bridge payload")
            return
        }
        let params = body["params"] as? [String: Any] ?? [:]

        switch (api, action) {
        case ("calendar", "today"):
            calendarToday(replyHandler)
        case ("calendar", "create"):
            calendarCreate(params: params, replyHandler)
        case ("reminders", "list"):
            remindersList(replyHandler)
        case ("reminders", "create"):
            remindersCreate(params: params, replyHandler)
        case ("notify", "now"):
            notify(title: params["title"] as? String,
                   body: params["body"] as? String,
                   delay: 1,
                   replyHandler)
        case ("notify", "schedule"):
            let delay = (params["delaySeconds"] as? NSNumber)?.doubleValue ?? 0
            notify(title: params["title"] as? String,
                   body: params["body"] as? String,
                   delay: delay,
                   replyHandler)
        case ("speak", "say"):
            speak(text: params["text"] as? String,
                  lang: params["lang"] as? String,
                  replyHandler)
        case ("shell", "exec"):
            shellExec(params: params, replyHandler)
        case ("workspace", "pickFolder"):
            workspacePickFolder(replyHandler)
        case ("workspace", "folderStatus"):
            workspaceFolderStatus(replyHandler)
        case ("browser", "show"):
            browserShow(replyHandler)
        case ("browser", "hide"):
            browserHide(replyHandler)
        case ("browser", "status"):
            browserStatus(replyHandler)
        case ("schedule", "create"):
            scheduleCreate(params: params, replyHandler)
        case ("schedule", "list"):
            scheduleList(replyHandler)
        case ("schedule", "delete"):
            scheduleDelete(params: params, replyHandler)
        case ("schedule", "setEnabled"):
            scheduleSetEnabled(params: params, replyHandler)
        case ("pip", "toggle"):
            pipToggle(replyHandler)
        case ("pip", "status"):
            pipStatus(replyHandler)
        default:
            replyFail(replyHandler, "unsupported: \(api)/\(action)")
        }
    }

    // MARK: - Reply helpers

    private func replyOK(_ replyHandler: @escaping (Any?, String?) -> Void, _ data: Any) {
        replyHandler(["ok": true, "data": data], nil)
    }

    private func replyFail(_ replyHandler: @escaping (Any?, String?) -> Void, _ message: String) {
        replyHandler(["ok": false, "error": message], nil)
    }

    // MARK: - Permissions (lazy, per API)

    private func ensureEventsAccess(_ completion: @escaping (Bool) -> Void) {
        switch EKEventStore.authorizationStatus(for: .event) {
        case .fullAccess:
            completion(true)
        case .notDetermined:
            if #available(iOS 17, *) {
                eventStore.requestFullAccessToEvents { granted, _ in completion(granted) }
            } else {
                eventStore.requestAccess(to: .event) { granted, _ in completion(granted) }
            }
        default:
            completion(false)
        }
    }

    private func ensureRemindersAccess(_ completion: @escaping (Bool) -> Void) {
        switch EKEventStore.authorizationStatus(for: .reminder) {
        case .fullAccess:
            completion(true)
        case .notDetermined:
            if #available(iOS 17, *) {
                eventStore.requestFullAccessToReminders { granted, _ in completion(granted) }
            } else {
                eventStore.requestAccess(to: .reminder) { granted, _ in completion(granted) }
            }
        default:
            completion(false)
        }
    }

    private func ensureNotifyAccess(_ completion: @escaping (Bool) -> Void) {
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            switch settings.authorizationStatus {
            case .authorized, .provisional, .ephemeral:
                completion(true)
            case .notDetermined:
                center.requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
                    completion(granted)
                }
            default:
                completion(false)
            }
        }
    }

    // MARK: - Calendar

    private func calendarToday(_ replyHandler: @escaping (Any?, String?) -> Void) {
        ensureEventsAccess { [self] granted in
            guard granted else {
                replyFail(replyHandler, "permission_denied")
                return
            }
            let cal = Calendar.current
            let start = cal.startOfDay(for: Date())
            let end = cal.date(byAdding: .day, value: 1, to: start) ?? start.addingTimeInterval(86_400)
            let predicate = eventStore.predicateForEvents(withStart: start, end: end, calendars: nil)
            let events = eventStore.events(matching: predicate)
                .sorted { $0.startDate < $1.startDate }
            let data: [[String: Any]] = events.map { ev in
                var item: [String: Any] = [
                    "title": ev.title ?? "",
                    "startISO": Self.isoFormatter.string(from: ev.startDate),
                    "endISO": Self.isoFormatter.string(from: ev.endDate),
                    "allDay": ev.isAllDay
                ]
                if let location = ev.location, !location.isEmpty {
                    item["location"] = location
                } else {
                    item["location"] = NSNull()
                }
                return item
            }
            replyOK(replyHandler, data)
        }
    }

    private func calendarCreate(params: [String: Any],
                                _ replyHandler: @escaping (Any?, String?) -> Void) {
        guard let title = params["title"] as? String, !title.isEmpty,
              let start = Self.parseISO(params["startISO"] as? String),
              let end = Self.parseISO(params["endISO"] as? String) else {
            replyFail(replyHandler, "invalid_params")
            return
        }
        ensureEventsAccess { [self] granted in
            guard granted else {
                replyFail(replyHandler, "permission_denied")
                return
            }
            let event = EKEvent(eventStore: eventStore)
            event.title = title
            event.startDate = start
            event.endDate = end
            if let notes = params["notes"] as? String { event.notes = notes }
            event.calendar = eventStore.defaultCalendarForNewEvents
            do {
                try eventStore.save(event, span: .thisEvent)
                replyOK(replyHandler, ["id": event.eventIdentifier ?? ""])
            } catch {
                replyFail(replyHandler, error.localizedDescription)
            }
        }
    }

    // MARK: - Reminders

    private func remindersList(_ replyHandler: @escaping (Any?, String?) -> Void) {
        ensureRemindersAccess { [self] granted in
            guard granted else {
                replyFail(replyHandler, "permission_denied")
                return
            }
            let predicate = eventStore.predicateForIncompleteReminders(
                withDueDateStarting: nil, ending: nil, calendars: nil)
            eventStore.fetchReminders(matching: predicate) { [self] reminders in
                let items: [[String: Any]] = (reminders ?? []).prefix(100).map { reminder in
                    var item: [String: Any] = [
                        "id": reminder.calendarItemIdentifier,
                        "title": reminder.title ?? "",
                        "list": reminder.calendar?.title ?? ""
                    ]
                    if let due = reminder.dueDateComponents?.date {
                        item["dueISO"] = Self.isoFormatter.string(from: due)
                    } else {
                        item["dueISO"] = NSNull()
                    }
                    return item
                }
                replyOK(replyHandler, items)
            }
        }
    }

    private func remindersCreate(params: [String: Any],
                                 _ replyHandler: @escaping (Any?, String?) -> Void) {
        guard let title = params["title"] as? String, !title.isEmpty else {
            replyFail(replyHandler, "invalid_params")
            return
        }
        ensureRemindersAccess { [self] granted in
            guard granted else {
                replyFail(replyHandler, "permission_denied")
                return
            }
            guard let calendar = eventStore.defaultCalendarForNewReminders() else {
                replyFail(replyHandler, "no_reminder_calendar")
                return
            }
            let reminder = EKReminder(eventStore: eventStore)
            reminder.title = title
            reminder.calendar = calendar
            if let notes = params["notes"] as? String { reminder.notes = notes }
            if let due = Self.parseISO(params["dueISO"] as? String) {
                reminder.dueDateComponents = Calendar.current.dateComponents(
                    [.year, .month, .day, .hour, .minute], from: due)
            }
            do {
                try eventStore.save(reminder, commit: true)
                replyOK(replyHandler, ["id": reminder.calendarItemIdentifier])
            } catch {
                replyFail(replyHandler, error.localizedDescription)
            }
        }
    }

    // MARK: - Notifications

    private func notify(title: String?, body: String?, delay: TimeInterval,
                        _ replyHandler: @escaping (Any?, String?) -> Void) {
        guard let title = title, let body = body, delay > 0 else {
            replyFail(replyHandler, "invalid_params")
            return
        }
        ensureNotifyAccess { [self] granted in
            guard granted else {
                replyFail(replyHandler, "permission_denied")
                return
            }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.sound = .default
            let trigger = UNTimeIntervalNotificationTrigger(timeInterval: delay, repeats: false)
            let request = UNNotificationRequest(
                identifier: UUID().uuidString, content: content, trigger: trigger)
            UNUserNotificationCenter.current().add(request) { [self] error in
                if let error = error {
                    replyFail(replyHandler, error.localizedDescription)
                } else {
                    replyOK(replyHandler, ["scheduled": true])
                }
            }
        }
    }

    // MARK: - Speech

    private func speak(text: String?, lang: String?,
                       _ replyHandler: @escaping (Any?, String?) -> Void) {
        guard let text = text, !text.isEmpty else {
            replyFail(replyHandler, "invalid_params")
            return
        }
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = AVSpeechSynthesisVoice(language: lang ?? "zh-CN")
        // AVSpeechSynthesizer is retained on self: a deallocated synthesizer
        // stops mid-utterance, so speak through the long-lived instance.
        DispatchQueue.main.async { [self] in
            // The default audio session (.soloAmbient) is muted by the
            // silent switch, which swallowed speech entirely (build 8 and
            // earlier: speak returned success but nothing was audible).
            // .playback ignores the silent switch; .spokenAudio is the
            // TTS-tuned mode; duckOthers lowers the run music meanwhile.
            let session = AVAudioSession.sharedInstance()
            try? session.setCategory(.playback, mode: .spokenAudio,
                                     options: [.duckOthers])
            try? session.setActive(true, options: [])
            synthesizer.speak(utterance)
        }
        replyOK(replyHandler, ["speaking": true])
    }

    // MARK: - Shell (iSH Alpine sandbox)

    private func shellExec(params: [String: Any],
                           _ replyHandler: @escaping (Any?, String?) -> Void) {
        guard let command = params["command"] as? String,
              !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            replyFail(replyHandler, "invalid_params")
            return
        }
        // Clamp natively regardless of what the model asks for: short
        // commands only, the sandbox shares the app's jetsam budget.
        // ISHSandbox clamps again (defense in depth).
        let requested = (params["timeoutSeconds"] as? NSNumber)?.doubleValue ?? 60
        let timeout = min(max(requested, 1), 300)
        ISHSandbox.shared.exec(command: command, timeout: timeout) { [self] result in
            switch result {
            case .success(let shell):
                // Non-zero exit is data, not a bridge failure: the model
                // must see stdout/stderr/exitCode to react. Only sandbox
                // engine failures (install/boot) replyFail below.
                replyOK(replyHandler, [
                    "stdout": shell.stdout,
                    "stderr": shell.stderr,
                    "exitCode": shell.exitCode,
                    "timedOut": shell.timedOut,
                    "durationMs": shell.durationMs,
                    "truncated": shell.truncated
                ])
            case .failure(let error):
                replyFail(replyHandler, error.localizedDescription)
            }
        }
    }

    // MARK: - Workspace (Batch A group 3: external folder bind)

    /// Retained while the document picker is on screen; the picker holds
    /// its delegate weakly.
    private var folderPickerDelegate: FolderPickerDelegate?

    private final class FolderPickerDelegate: NSObject, UIDocumentPickerDelegate {
        var completion: ((URL?) -> Void)?
        func documentPicker(_ controller: UIDocumentPickerViewController,
                            didPickDocumentsAt urls: [URL]) {
            completion?(urls.first)
            completion = nil
        }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            completion?(nil)
            completion = nil
        }
    }

    /// Present the folder picker, save a security-scoped bookmark for the
    /// chosen folder, and reply {path, takesEffectNextBoot}. The bind
    /// mount itself happens in ISHKernelBridge at kernel boot, so if the
    /// sandbox already booted the folder appears at /var/external only
    /// after the next app launch — reported, not hidden.
    private func workspacePickFolder(_ replyHandler: @escaping (Any?, String?) -> Void) {
        DispatchQueue.main.async { [self] in
            guard let presenter = Self.topViewController() else {
                replyFail(replyHandler, "no_presenter")
                return
            }
            let picker = UIDocumentPickerViewController(
                forOpeningContentTypes: [.folder], asCopy: false)
            picker.allowsMultipleSelection = false
            let delegate = FolderPickerDelegate()
            folderPickerDelegate = delegate
            picker.delegate = delegate
            delegate.completion = { [self] url in
                folderPickerDelegate = nil
                guard let url else {
                    replyFail(replyHandler, "cancelled")
                    return
                }
                let accessing = url.startAccessingSecurityScopedResource()
                defer { if accessing { url.stopAccessingSecurityScopedResource() } }
                let bookmark: Data
                do {
                    bookmark = try url.bookmarkData(
                        options: .withSecurityScope,
                        includingResourceValuesForKeys: nil, relativeTo: nil)
                } catch {
                    // Some providers reject security-scope bookmark
                    // creation; a plain bookmark still resolves in-app.
                    do {
                        bookmark = try url.bookmarkData(
                            options: [],
                            includingResourceValuesForKeys: nil, relativeTo: nil)
                    } catch {
                        replyFail(replyHandler, error.localizedDescription)
                        return
                    }
                }
                let takesEffectNextBoot =
                    ISHKernelBridge.setExternalFolderBookmarkData(bookmark)
                replyOK(replyHandler, [
                    "path": url.path,
                    "guestPath": "/var/external",
                    "takesEffectNextBoot": takesEffectNextBoot
                ])
            }
            presenter.present(picker, animated: true)
        }
    }

    private func workspaceFolderStatus(_ replyHandler: @escaping (Any?, String?) -> Void) {
        // Touching workspaceHostURL also creates Documents/workspace.
        _ = ISHOffload.workspaceHostURL
        var data: [String: Any] = [
            "workspaceGuestPath": "/var/nexus",
            "workspaceGuestPathAlt": "/root/workspace",
            "externalGuestPath": "/var/external",
            "externalMounted": ISHKernelBridge.workspaceExternalMounted(),
            "sandboxBooted": ISHKernelBridge.shared().booted
        ]
        if let path = ISHKernelBridge.workspaceExternalPath() {
            data["externalPath"] = path
        } else {
            data["externalPath"] = NSNull()
        }
        replyOK(replyHandler, data)
    }

    // MARK: - Local browser (Batch C)

    /// Present the takeover browser UI. The same tabs are driven by
    /// the `minis-browser-use` shell command; closing the sheet hands
    /// control back without tearing anything down.
    private func browserShow(_ replyHandler: @escaping (Any?, String?) -> Void) {
        DispatchQueue.main.async { [self] in
            let ok = ISHBrowserManager.shared.present()
            if ok {
                replyOK(replyHandler, ISHBrowserManager.shared.stateInfo())
            } else {
                replyFail(replyHandler, "no_presenter")
            }
        }
    }

    private func browserHide(_ replyHandler: @escaping (Any?, String?) -> Void) {
        DispatchQueue.main.async { [self] in
            ISHBrowserManager.shared.dismiss()
            replyOK(replyHandler, ISHBrowserManager.shared.stateInfo())
        }
    }

    private func browserStatus(_ replyHandler: @escaping (Any?, String?) -> Void) {
        DispatchQueue.main.async { [self] in
            replyOK(replyHandler, ISHBrowserManager.shared.stateInfo())
        }
    }

    // MARK: - Scheduled tasks + PiP terminal (Batch D)

    private func scheduleCreate(params: [String: Any],
                                _ replyHandler: @escaping (Any?, String?) -> Void) {
        guard let title = params["title"] as? String, !title.isEmpty,
              let kind = params["kind"] as? String, kind == "prompt" || kind == "shell",
              let payload = params["payload"] as? String, !payload.isEmpty,
              let hour = (params["hour"] as? NSNumber)?.intValue, (0...23).contains(hour),
              let minute = (params["minute"] as? NSNumber)?.intValue, (0...59).contains(minute)
        else {
            replyFail(replyHandler, "invalid_params")
            return
        }
        let weekdays = (params["weekdays"] as? [Any])?
            .compactMap { ($0 as? NSNumber)?.intValue }
            .filter { (1...7).contains($0) } ?? []
        DispatchQueue.main.async { [self] in
            let task = ISHScheduler.shared.create(
                title: title, kind: kind, payload: payload,
                hour: hour, minute: minute, weekdays: weekdays)
            replyOK(replyHandler, Self.scheduleDict(task))
        }
    }

    private func scheduleList(_ replyHandler: @escaping (Any?, String?) -> Void) {
        DispatchQueue.main.async { [self] in
            replyOK(replyHandler, ISHScheduler.shared.list().map(Self.scheduleDict))
        }
    }

    private func scheduleDelete(params: [String: Any],
                                _ replyHandler: @escaping (Any?, String?) -> Void) {
        guard let id = params["id"] as? String, !id.isEmpty else {
            replyFail(replyHandler, "invalid_params")
            return
        }
        DispatchQueue.main.async { [self] in
            replyOK(replyHandler, ["deleted": ISHScheduler.shared.delete(id: id)])
        }
    }

    private func scheduleSetEnabled(params: [String: Any],
                                    _ replyHandler: @escaping (Any?, String?) -> Void) {
        guard let id = params["id"] as? String, !id.isEmpty,
              let enabled = (params["enabled"] as? NSNumber)?.boolValue else {
            replyFail(replyHandler, "invalid_params")
            return
        }
        DispatchQueue.main.async { [self] in
            replyOK(replyHandler,
                    ["updated": ISHScheduler.shared.setEnabled(id: id, enabled: enabled)])
        }
    }

    private static func scheduleDict(_ task: ISHScheduler.ScheduledTask) -> [String: Any] {
        var dict: [String: Any] = [
            "id": task.id, "title": task.title, "kind": task.kind,
            "payload": task.payload, "hour": task.hour, "minute": task.minute,
            "weekdays": task.weekdays, "enabled": task.enabled
        ]
        dict["lastRunAt"] = task.lastRunAt.map { NSNumber(value: $0) } ?? NSNull()
        dict["lastResult"] = task.lastResult ?? NSNull()
        return dict
    }

    private func pipToggle(_ replyHandler: @escaping (Any?, String?) -> Void) {
        DispatchQueue.main.async { [self] in
            let active = ISHPiPTerminal.shared.toggle()
            replyOK(replyHandler, ["active": active,
                                   "supported": ISHPiPTerminal.shared.isSupported])
        }
    }

    private func pipStatus(_ replyHandler: @escaping (Any?, String?) -> Void) {
        DispatchQueue.main.async { [self] in
            replyOK(replyHandler, ["active": ISHPiPTerminal.shared.isActive,
                                   "supported": ISHPiPTerminal.shared.isSupported])
        }
    }

    /// Key-window root view controller, walked to the topmost presented
    /// one. Coordinator verifies this presentation point against the
    /// WebView host; kept self-contained here per Batch A group 3.
    private static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
        let window = scenes.flatMap(\.windows).first(where: \.isKeyWindow)
            ?? scenes.flatMap(\.windows).first
        var top = window?.rootViewController
        while let presented = top?.presentedViewController {
            top = presented
        }
        return top
    }


    // MARK: - Helpers

    private static func parseISO(_ string: String?) -> Date? {
        guard let string = string, !string.isEmpty else { return nil }
        return isoFormatter.date(from: string) ?? isoFractionalFormatter.date(from: string)
    }
}
