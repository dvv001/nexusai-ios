import Foundation
import UIKit
import BackgroundTasks
import UserNotifications

/// ISHScheduler —— 定时任务（Minis 式 scheduled tasks 的 iOS 诚实版）。
///
/// 「iOS 的真实限制，先说清」
/// 1. 没有任何「保证后台执行」的机制。BGAppRefreshTask 只是向系统「申请」
///    一次后台唤醒机会，唤醒时机完全由系统决定（电量、用量习惯、网络等），
///    可能提前、延后数小时，甚至整天不给。earliestBeginDate 只是下限。
/// 2. prompt 类任务需要前台 Web UI 才能真正跑模型。后台到时的 prompt
///    不会假装执行：它进 ISHInbox 持久化队列 + 发本地通知，
///    用户打开 NexusAI 后由收件箱消费执行。
/// 3. shell 类任务可以在 BGAppRefresh 的窗口里真跑，但窗口很短
///    （系统通常只给约 30 秒），所以这里给后台收尾设了 25 秒上限；
///    超时未跑完的 shell 在进程被挂起后大概率中断，不保证跑完。
/// 4. 因此整体语义是「到时尽量跑 + 打开 app 时补跑」，不是闹钟级准时。
///    补跑只补一次（不按错过的天数逐天补），并在结果里标注「补跑」。
///
/// 「接线要求（coordinator 负责）」
/// - ISHScheduler.registerBackgroundTasks() 必须在
///   application(_:didFinishLaunchingWithOptions:) 返回之前调用，
///   否则 BGTaskScheduler 注册无效、后台唤醒永远不会来。
/// - Info.plist 必须包含 BGTaskSchedulerPermittedIdentifiers，
///   其中列出 "com.example.nexusai.refresh"，且 UIBackgroundModes
///   包含 "fetch"；缺任何一项，submit 会抛错、register 返回 false。
/// - ISHScheduler.shared.start() 在 app 进入前台时调用（可重复调用，
///   内部幂等）；它负责加载、补跑、武装前台定时器、提交下一次刷新申请。
///
/// 「线程模型」
/// 所有状态（tasks 数组、定时器、持久化）只在主队列上访问。
/// CRUD 接口可从任意队列调用，内部会同步跳到主队列执行；
/// 但从主队列调用时直接执行，不会死锁。ISHSandbox 的 completion
/// 在沙盒串行队列回调，本类收到后立刻跳回主队列再改状态。
final class ISHScheduler {

    static let shared = ISHScheduler()

    /// BGAppRefreshTask 的标识符，必须与 Info.plist 里
    /// BGTaskSchedulerPermittedIdentifiers 的条目逐字一致。
    static let refreshTaskIdentifier = "com.example.nexusai.refresh"

    /// 一条定时任务。kind 为 "prompt"（投递到收件箱跑模型）
    /// 或 "shell"（在沙盒里直接执行命令）。
    /// weekdays 为 Calendar 的 weekday 编号：1=周日 … 7=周六；
    /// 空数组表示每天。hour/minute 为本地时间。
    struct ScheduledTask: Codable, Identifiable {
        var id: String
        var title: String
        var kind: String
        var payload: String
        var hour: Int
        var minute: Int
        var weekdays: [Int]
        var enabled: Bool
        var lastRunAt: TimeInterval?
        var lastResult: String?
        var createdAt: TimeInterval
    }

    /// 全部任务（创建顺序）。仅主队列访问。
    private var tasks: [ScheduledTask] = []

    /// 前台 60 秒巡检定时器。仅主队列访问。
    private var timer: Timer?

    /// start() 是否已执行过（定时器与前台观察者只装一次）。
    private var started = false

    /// 回前台通知的 block 观察者 token（必须持有，否则观察者失效）。
    private var foregroundObserver: NSObjectProtocol?

    /// 通知权限是否已申请过（首次 create 时懒申请）。
    private var didRequestNotificationPermission = false

    /// registerBackgroundTasks() 是否已调用（重复注册同一标识符无意义）。
    private static var didRegisterBackgroundTasks = false

    private init() {
        load()
    }

    // MARK: - 持久化

    private var storeURL: URL {
        let docs = FileManager.default.urls(for: .documentDirectory,
                                            in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return docs.appendingPathComponent("schedules.json")
    }

    /// 从 Documents/schedules.json 加载。文件不存在视为空表；
    /// 文件损坏也视为空表（记日志），但不会立刻覆盖原文件，
    /// 等下一次正常变更时才写回，给人工抢救留机会。
    /// 仅主队列调用。
    private func load() {
        guard let data = try? Data(contentsOf: storeURL) else {
            tasks = []
            return
        }
        do {
            tasks = try JSONDecoder().decode([ScheduledTask].self, from: data)
        } catch {
            NSLog("[ISHScheduler] schedules.json 解析失败，按空表处理：%@",
                  String(describing: error))
            tasks = []
        }
    }

    /// 原子写回 schedules.json。仅主队列调用。
    private func persist() {
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(tasks)
            try data.write(to: storeURL, options: [.atomic])
        } catch {
            NSLog("[ISHScheduler] schedules.json 写入失败：%@",
                  String(describing: error))
        }
    }

    // MARK: - 后台刷新注册与申请

    /// 注册 BGAppRefreshTask 处理器。必须在 app 完成启动之前调用
    /// （didFinishLaunchingWithOptions 内），重复调用只生效第一次。
    static func registerBackgroundTasks() {
        guard !didRegisterBackgroundTasks else { return }
        didRegisterBackgroundTasks = true
        let ok = BGTaskScheduler.shared.register(
            forTaskWithIdentifier: refreshTaskIdentifier,
            using: nil
        ) { task in
            // handler 的回调队列不做假设，统一跳主队列处理。
            guard let refreshTask = task as? BGAppRefreshTask else {
                task.setTaskCompleted(success: false)
                return
            }
            DispatchQueue.main.async {
                ISHScheduler.shared.handleRefresh(task: refreshTask)
            }
        }
        if !ok {
            NSLog("[ISHScheduler] BGTask 注册失败，检查 Info.plist 的 BGTaskSchedulerPermittedIdentifiers 是否包含 %@",
                  refreshTaskIdentifier)
        }
    }

    /// 向系统申请下一次后台刷新：最早 15 分钟后。
    /// 注意这只是「最早」，系统实际给不给、何时给，不由我们决定。
    /// 每次 handleRefresh 开始时和 start() 时都重新申请，
    /// 因为一次申请只对应一次唤醒机会。
    static func submitRefresh() {
        let request = BGAppRefreshTaskRequest(identifier: refreshTaskIdentifier)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            // 常见原因：Info.plist 缺标识符/后台模式，或模拟器不支持。
            // 不致命：前台巡检 + 打开 app 补跑仍然有效。
            NSLog("[ISHScheduler] 提交后台刷新申请失败：%@",
                  String(describing: error))
        }
    }

    /// 后台被唤醒时的处理：先申请下一次机会，再补跑到期任务，
    /// shell 全部跑完（或 25 秒上限先到）后向系统报完成。
    /// 系统发出过期警告（expirationHandler）时立刻报未完成，
    /// 避免被系统强杀并影响今后的唤醒配额。
    /// 注意：ISHSandbox 没有取消接口，过期时正在跑的 shell 无法真取消，
    /// 只能放弃等待；进程被挂起后它大概率中断，lastRunAt 已提前落盘，
    /// 所以不会在下次打开时重复执行同一期。
    private func handleRefresh(task: BGAppRefreshTask) {
        // 先申请下一次，再干活：即使本次被系统掐断，链条也不断。
        Self.submitRefresh()

        var finished = false
        let finish: (Bool) -> Void = { success in
            // 只在主队列调用，保证 setTaskCompleted 恰好一次。
            guard !finished else { return }
            finished = true
            task.setTaskCompleted(success: success)
        }

        task.expirationHandler = {
            DispatchQueue.main.async { finish(false) }
        }

        // 25 秒收尾上限：BGAppRefresh 窗口通常约 30 秒，
        // 留一点余量给系统回收。
        DispatchQueue.main.asyncAfter(deadline: .now() + 25) {
            finish(true)
        }

        catchUpMissedRuns {
            finish(true)
        }
    }

    // MARK: - 启动与前台巡检

    /// 进入前台时调用（可重复调用，幂等）：
    /// 重新加载落盘状态、补跑到期任务、武装 60 秒巡检定时器、
    /// 提交下一次后台刷新申请。
    func start() {
        onMain {
            load()
            catchUpMissedRuns()
            if !started {
                started = true
                let t = Timer(timeInterval: 60, repeats: true) { [weak self] _ in
                    self?.catchUpMissedRuns()
                }
                // .common 模式保证滚动等 runloop 模式下巡检也不停。
                RunLoop.main.add(t, forMode: .common)
                timer = t
                // start 若只在启动时调一次，这里也能覆盖之后每次回前台；
                // 若 coordinator 每次回前台都调 start，lastRunAt 提前落盘
                // 保证两条路径不会重复执行同一期。
                foregroundObserver = NotificationCenter.default.addObserver(
                    forName: UIApplication.didBecomeActiveNotification,
                    object: nil,
                    queue: .main) { [weak self] _ in
                    self?.catchUpMissedRuns()
                }
            }
            Self.submitRefresh()
        }
    }

    // MARK: - 到期判定与补跑

    /// 今天的触发时刻（本地时间 hour:minute:00）。
    private func fireTimeToday(for task: ScheduledTask, now: Date) -> Date? {
        Calendar.current.date(bySettingHour: task.hour,
                              minute: task.minute,
                              second: 0,
                              of: now)
    }

    /// 到期判定：任务启用、今天星期匹配（weekdays 为空=每天）、
    /// 现在已过今天的触发时刻、且上一期运行时间早于今天的触发时刻。
    /// 因此错过多少天都只补跑一次；星期不匹配的日子不补
    /// （例如只周一跑的任务，周二打开 app 不会补周一那期）。
    private func isDue(_ task: ScheduledTask, now: Date) -> Bool {
        guard task.enabled else { return false }
        if !task.weekdays.isEmpty {
            let weekday = Calendar.current.component(.weekday, from: now)
            guard task.weekdays.contains(weekday) else { return false }
        }
        guard let fire = fireTimeToday(for: task, now: now), now >= fire else {
            return false
        }
        if let last = task.lastRunAt, last >= fire.timeIntervalSince1970 {
            return false
        }
        return true
    }

    /// 补跑全部到期任务（每条只跑一次）。
    /// completion 在全部 shell 跑完后于主队列调用；
    /// 无到期任务或只有 prompt 时几乎立即调用。
    /// 仅主队列调用。
    private func catchUpMissedRuns(completion: (() -> Void)? = nil) {
        let now = Date()
        let due = tasks.filter { isDue($0, now: now) }
        guard !due.isEmpty else {
            completion?()
            return
        }
        let group = DispatchGroup()
        for task in due {
            // 超过触发时刻 2 分钟以上才算「补跑」；
            // 前台巡检 60 秒一 tick，正常到点触发不标注。
            let fire = fireTimeToday(for: task, now: now) ?? now
            let isCatchUp = now.timeIntervalSince(fire) > 120
            group.enter()
            run(task, isCatchUp: isCatchUp) {
                group.leave()
            }
        }
        if let completion = completion {
            group.notify(queue: .main, execute: completion)
        }
    }

    // MARK: - 执行一条任务

    /// 执行一条到期任务。先把 lastRunAt 更新并落盘，再真正运行，
    /// 防止巡检/补跑/后台唤醒多条路径重复触发同一期，
    /// 也防止 shell 跑到一半 app 被杀后下次打开重复执行。
    /// completion 恰好调用一次（主队列）：prompt 立即调用，
    /// shell 等命令结束（或失败）后调用。
    /// 仅主队列调用。
    private func run(_ task: ScheduledTask,
                     isCatchUp: Bool,
                     completion: @escaping () -> Void) {
        guard let idx = tasks.firstIndex(where: { $0.id == task.id }) else {
            completion()
            return
        }
        tasks[idx].lastRunAt = Date().timeIntervalSince1970
        persist()
        let current = tasks[idx]
        let catchUpTag = isCatchUp ? "（补跑）" : ""

        if current.kind == "shell" {
            ISHSandbox.shared.exec(command: current.payload, timeout: 120) { [weak self] result in
                // completion 在沙盒串行队列，跳回主队列改状态。
                DispatchQueue.main.async {
                    guard let self = self else {
                        completion()
                        return
                    }
                    let summary: String
                    switch result {
                    case .success(let shell):
                        let tail = String(shell.stdout.suffix(500))
                        var text = "退出码 \(shell.exitCode)\(catchUpTag)"
                        if shell.timedOut { text += "（超时被终止）" }
                        if !tail.isEmpty { text += "\n" + tail }
                        summary = text
                    case .failure(let error):
                        summary = "执行失败\(catchUpTag)：\(error.localizedDescription)"
                    }
                    self.recordResult(id: current.id, result: summary)
                    self.notify(title: self.displayTitle(current),
                                body: self.notificationBody(summary))
                    completion()
                }
            }
        } else {
            // prompt：无论前台后台都进收件箱持久化队列。
            // 前台时收件箱立刻消费执行；后台时排队等打开 app，
            // 并发通知提醒用户——绝不假装已在后台跑完。
            ISHInbox.shared.enqueuePrompt(current.payload,
                                          source: "schedule",
                                          autoRun: true,
                                          attachmentGuestPaths: [])
            if UIApplication.shared.applicationState == .active {
                recordResult(id: current.id,
                             result: "已投递执行\(catchUpTag)")
            } else {
                recordResult(id: current.id,
                             result: "已排队，打开 NexusAI 后执行\(catchUpTag)")
                notify(title: displayTitle(current),
                       body: "定时任务已到时，打开 NexusAI 执行")
            }
            completion()
        }
    }

    /// 把运行结果写回任务并落盘。仅主队列调用。
    /// 任务可能在 shell 运行期间被删除，此时静默丢弃结果。
    private func recordResult(id: String, result: String) {
        guard let idx = tasks.firstIndex(where: { $0.id == id }) else { return }
        tasks[idx].lastResult = result
        persist()
    }

    private func displayTitle(_ task: ScheduledTask) -> String {
        task.title.isEmpty ? "NexusAI 定时任务" : task.title
    }

    /// 通知正文：结果摘要压成一行、截到 120 字。
    private func notificationBody(_ result: String) -> String {
        let oneLine = result
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespaces)
        return String(oneLine.prefix(120))
    }

    /// 发一条立即本地通知。用户未授权时系统会静默丢弃，
    /// 不影响任务本身的执行与落盘记录。
    private func notify(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let request = UNNotificationRequest(
            identifier: "nexusai-schedule-\(UUID().uuidString)",
            content: content,
            trigger: nil)
        UNUserNotificationCenter.current().add(request) { error in
            if let error = error {
                NSLog("[ISHScheduler] 本地通知发送失败：%@",
                      String(describing: error))
            }
        }
    }

    // MARK: - CRUD（供 NativeBridge 调用）

    /// 新建任务并落盘。hour/minute 自动夹到合法范围；
    /// weekdays 只保留 1...7 并去重排序，空数组=每天；
    /// kind 不是 "shell" 的一律按 "prompt" 处理。
    /// 首次创建时懒申请通知权限。
    /// 可从任意队列调用，内部同步跳主队列。
    @discardableResult
    func create(title: String,
                kind: String,
                payload: String,
                hour: Int,
                minute: Int,
                weekdays: [Int]) -> ScheduledTask {
        onMain {
            if !didRequestNotificationPermission {
                didRequestNotificationPermission = true
                UNUserNotificationCenter.current()
                    .requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
            }
            let task = ScheduledTask(
                id: UUID().uuidString,
                title: title,
                kind: kind == "shell" ? "shell" : "prompt",
                payload: payload,
                hour: min(max(hour, 0), 23),
                minute: min(max(minute, 0), 59),
                weekdays: Array(Set(weekdays.filter { (1...7).contains($0) })).sorted(),
                enabled: true,
                lastRunAt: nil,
                lastResult: nil,
                createdAt: Date().timeIntervalSince1970)
            tasks.append(task)
            persist()
            return task
        }
    }

    /// 全部任务（创建顺序）。可从任意队列调用。
    func list() -> [ScheduledTask] {
        onMain { tasks }
    }

    /// 删除任务，返回是否真的删掉了一条。可从任意队列调用。
    @discardableResult
    func delete(id: String) -> Bool {
        onMain {
            guard let idx = tasks.firstIndex(where: { $0.id == id }) else {
                return false
            }
            tasks.remove(at: idx)
            persist()
            return true
        }
    }

    /// 启用/停用任务，返回任务是否存在。可从任意队列调用。
    /// 注意：重新启用一条今天触发时刻已过、且本期未跑的任务，
    /// 下一次巡检（≤60 秒）或回前台时就会补跑本期——这是到期判定
    /// 的直接结果，不是 bug。
    @discardableResult
    func setEnabled(id: String, enabled: Bool) -> Bool {
        onMain {
            guard let idx = tasks.firstIndex(where: { $0.id == id }) else {
                return false
            }
            tasks[idx].enabled = enabled
            persist()
            return true
        }
    }

    // MARK: - 主队列工具

    /// 在主队列同步执行并返回结果；已在主队列时直接执行，避免死锁。
    private func onMain<T>(_ work: () -> T) -> T {
        if Thread.isMainThread {
            return work()
        }
        return DispatchQueue.main.sync(execute: work)
    }
}
