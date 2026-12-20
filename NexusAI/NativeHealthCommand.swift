// NativeHealthCommand.swift
// Desire — `apple-health` native tool (Batch A, group 3).
// Coordinator registers this handler as "apple-health" and also under the
// Minis-compatible alias "apple-healthkit"; the envelope tool name stays
// "apple-health" either way.
//
// ENTITLEMENT VERDICT (free-profile sideload): HealthKit requires the
// com.apple.developer.healthkit capability entitlement, which only a paid
// Apple Developer Program account can provision. This file deliberately
// compiles with NO entitlement added to project.yml. At runtime the
// missing entitlement typically surfaces as an error from
// requestAuthorization (or, on some iOS versions, as authorization that
// "succeeds" while every query returns no samples). We map the error path
// to exit 3 with an explicit Chinese explanation, and we NEVER present
// fabricated zeros as data: days/samples with no data carry has_data=false
// plus an authorization_note saying empty can mean denied-or-no-data.
// Requires NSHealthShareUsageDescription in Info.plist (coordinator owns
// plist/project.yml); without it the system may terminate the app when
// authorization is requested — that is a packaging requirement, not
// something this file can defend against.
//
// Threading: run() blocks the tool thread; every HealthKit callback
// wait is bounded via NativeToolSupport.awaitValue under a 25 s total deadline.

import Foundation
import HealthKit

@objc public final class NativeHealthCommand: NSObject {

    private static let tool = "apple-health"

    /// Retained so HealthKit callbacks never land on a dead store.
    private static var retainedStore: HKHealthStore?

    private static let entitlementNote =
        "健康数据需要 HealthKit 能力授权（com.apple.developer.healthkit），"
        + "免费开发者账号的侧载签名无法携带该 entitlement，"
        + "需付费 Apple Developer Program 账号重新签名后才能读取。"

    @objc public static func run(arguments: [String],
                                 stdoutFd: Int32,
                                 stderrFd: Int32) -> Int32 {
        let deadline = Date().addingTimeInterval(25)
        let args = NativeToolSupport.parse(
            arguments,
            valueOptions: ["--days", "--limit"],
            boolFlags: ["--today"])
        let action = args.positionals.first ?? "summary"
        if let stop = NativeToolSupport.preamble(
            tool: tool, action: action, args: args,
            stdoutFd: stdoutFd, stderrFd: stderrFd, helpText: helpText) {
            return stop
        }
        let valid: Set<String> = ["steps", "sleep", "heart-rate", "summary"]
        guard valid.contains(action), args.positionals.count <= 1 else {
            return fail(action, stdoutFd, stderrFd, args,
                        .invalidArgs("未知子命令 '\(action)'。有效子命令：steps、sleep、heart-rate、summary。用 --help 查看详情。"),
                        help: true)
        }
        // Validate numeric options strictly (parse() keeps raw strings).
        for name in ["--days", "--limit"] {
            if let raw = args.values[name], Int(raw) == nil {
                return fail(action, stdoutFd, stderrFd, args,
                            .invalidArgs("\(name) 需要整数，收到 '\(raw)'。"))
            }
        }

        guard HKHealthStore.isHealthDataAvailable() else {
            return fail(action, stdoutFd, stderrFd, args,
                        .unavailable("本机不支持健康数据（isHealthDataAvailable=false）。" + entitlementNote))
        }

        let store = HKHealthStore()
        retainedStore = store
        if let error = authorize(store: store, deadline: deadline) {
            return fail(action, stdoutFd, stderrFd, args, error)
        }

        let result: Result<[String: Any], NativeToolSupport.CommandError>
        switch action {
        case "steps":
            let days = clamp(args.intValue("--days", default: 1), 1, 90)
            result = steps(store: store, days: days, deadline: deadline)
        case "sleep":
            let days = clamp(args.intValue("--days", default: 1), 1, 30)
            result = sleep(store: store, days: days, deadline: deadline)
        case "heart-rate":
            let limit = clamp(args.intValue("--limit", default: 10), 1, 100)
            result = heartRate(store: store, limit: limit, deadline: deadline)
        default: // summary
            result = summary(store: store, deadline: deadline)
        }
        switch result {
        case .success(let data):
            return NativeToolSupport.succeed(tool: tool, action: action,
                                      stdoutFd: stdoutFd, data: data, args: args)
        case .failure(let error):
            return fail(action, stdoutFd, stderrFd, args, error)
        }
    }

    // MARK: - Authorization

    /// Returns nil on success. Any authorization error is treated as
    /// capability-unavailable (exit 3): without the entitlement this is
    /// where HealthKit refuses, and even a genuine user denial cannot be
    /// distinguished reliably for READ types (HealthKit hides read-denial
    /// by design), so the message covers both honestly.
    private static func authorize(store: HKHealthStore,
                                  deadline: Date) -> NativeToolSupport.CommandError? {
        let readTypes: Set<HKObjectType> = [
            HKQuantityType(.stepCount),
            HKCategoryType(.sleepAnalysis),
            HKQuantityType(.heartRate),
        ]
        let outcome: Result<Void, Error>? = NativeToolSupport.awaitValue(deadline: deadline) { done in
            store.requestAuthorization(toShare: nil, read: readTypes) { success, error in
                if let error {
                    done(.failure(error))
                } else if success {
                    done(.success(()))
                } else {
                    done(.failure(NSError(
                        domain: "NativeHealthCommand", code: -1,
                        userInfo: [NSLocalizedDescriptionKey:
                            "requestAuthorization 返回 success=false 且无错误详情"])))
                }
            }
        }
        guard let outcome else {
            return .timeout("健康数据授权请求超时（25 秒总时限）。若系统弹出了授权窗，请确认后重试。")
        }
        switch outcome {
        case .success:
            return nil
        case .failure(let error):
            return .unavailable(
                "无法获得健康数据读取授权：\(error.localizedDescription)。" + entitlementNote)
        }
    }

    private static let emptyNote =
        "无数据：可能是该时段确实没有记录，也可能是读取授权被拒绝"
        + "（HealthKit 出于隐私不区分两者），或当前签名缺少 HealthKit entitlement。"

    // MARK: - steps

    private static func steps(store: HKHealthStore, days: Int,
                              deadline: Date) -> Result<[String: Any], NativeToolSupport.CommandError> {
        let cal = Calendar.current
        let todayStart = cal.startOfDay(for: Date())
        guard let start = cal.date(byAdding: .day, value: -(days - 1), to: todayStart) else {
            return .failure(.failed("日期计算失败。"))
        }
        let type = HKQuantityType(.stepCount)
        let predicate = HKQuery.predicateForSamples(
            withStart: start, end: Date(), options: .strictStartDate)
        var interval = DateComponents()
        interval.day = 1
        let query = HKStatisticsCollectionQuery(
            quantityType: type, quantitySamplePredicate: predicate,
            options: .cumulativeSum, anchorDate: start, intervalComponents: interval)

        let outcome: Result<[HKStatistics], Error>? =
            NativeToolSupport.awaitValue(deadline: deadline) { done in
                query.initialResultsHandler = { _, collection, error in
                    if let error {
                        done(.failure(error))
                    } else if let collection {
                        var all: [HKStatistics] = []
                        collection.enumerateStatistics(from: start, to: Date()) { stat, _ in
                            all.append(stat)
                        }
                        done(.success(all))
                    } else {
                        done(.success([]))
                    }
                }
                store.execute(query)
            }
        guard let outcome else { return .failure(.timeout("步数查询超时。")) }
        switch outcome {
        case .failure(let error):
            return .failure(mapQueryError(error, what: "步数"))
        case .success(let stats):
            let fmt = DateFormatter()
            fmt.calendar = cal
            fmt.dateFormat = "yyyy-MM-dd"
            var entries: [[String: Any]] = []
            var total = 0
            var anyData = false
            // Emit one entry per requested day even if the collection is
            // sparse, so missing days are explicit, not silently dropped.
            for offset in 0..<days {
                guard let day = cal.date(byAdding: .day, value: offset, to: start)
                else { continue }
                let stat = stats.first {
                    cal.isDate($0.startDate, inSameDayAs: day)
                }
                if let sum = stat?.sumQuantity() {
                    let count = Int(sum.doubleValue(for: .count()).rounded())
                    total += count
                    anyData = true
                    entries.append(["date": fmt.string(from: day),
                                    "steps": count, "has_data": true])
                } else {
                    entries.append(["date": fmt.string(from: day),
                                    "steps": NSNull(), "has_data": false])
                }
            }
            var data: [String: Any] = [
                "days": entries,
                "count": entries.count,
                "has_data": anyData,
            ]
            if anyData {
                data["total_steps"] = total
                let today = entries.last?["steps"] as? Int
                data["summary_zh"] = days == 1
                    ? "今日步数 \(today ?? total) 步。"
                    : "近 \(days) 天共 \(total) 步，今日 \(today.map(String.init) ?? "无数据") 步。"
            } else {
                data["authorization_note"] = emptyNote
                data["summary_zh"] = "近 \(days) 天没有步数数据（见 authorization_note）。"
            }
            return .success(data)
        }
    }

    // MARK: - sleep

    /// Sleep samples in the trailing `days`×24h window. Asleep total sums
    /// asleep/asleepCore/asleepDeep/asleepREM/asleepUnspecified; in-bed and
    /// awake are reported separately. Overlapping samples from multiple
    /// sources (iPhone + Watch) are NOT de-duplicated — noted in-band.
    private static func sleep(store: HKHealthStore, days: Int,
                              deadline: Date) -> Result<[String: Any], NativeToolSupport.CommandError> {
        let end = Date()
        let start = end.addingTimeInterval(-Double(days) * 86_400)
        switch sleepSamples(store: store, start: start, end: end, deadline: deadline) {
        case .failure(let error):
            return .failure(error)
        case .success(let samples):
            return .success(shapeSleep(samples: samples, days: days))
        }
    }

    private static func sleepSamples(
        store: HKHealthStore, start: Date, end: Date, deadline: Date
    ) -> Result<[HKCategorySample], NativeToolSupport.CommandError> {
        let type = HKCategoryType(.sleepAnalysis)
        let predicate = HKQuery.predicateForSamples(
            withStart: start, end: end, options: .strictStartDate)
        let sort = NSSortDescriptor(key: HKSampleSortIdentifierStartDate,
                                    ascending: true)
        let outcome: Result<[HKCategorySample], Error>? =
            NativeToolSupport.awaitValue(deadline: deadline) { done in
                let q = HKSampleQuery(
                    sampleType: type, predicate: predicate, limit: 1000,
                    sortDescriptors: [sort]) { _, samples, error in
                    if let error {
                        done(.failure(error))
                    } else {
                        done(.success((samples as? [HKCategorySample]) ?? []))
                    }
                }
                store.execute(q)
            }
        guard let outcome else { return .failure(.timeout("睡眠查询超时。")) }
        switch outcome {
        case .failure(let error):
            return .failure(mapQueryError(error, what: "睡眠"))
        case .success(let samples):
            return .success(samples)
        }
    }

    private static func shapeSleep(samples: [HKCategorySample],
                                   days: Int) -> [String: Any] {
        var asleepSeconds = 0.0
        var inBedSeconds = 0.0
        var awakeSeconds = 0.0
        var entries: [[String: Any]] = []
        for sample in samples {
            let duration = sample.endDate.timeIntervalSince(sample.startDate)
            let stage: String
            switch HKCategoryValueSleepAnalysis(rawValue: sample.value) {
            case .inBed:
                stage = "in_bed"; inBedSeconds += duration
            case .awake:
                stage = "awake"; awakeSeconds += duration
            case .asleepCore:
                stage = "core"; asleepSeconds += duration
            case .asleepDeep:
                stage = "deep"; asleepSeconds += duration
            case .asleepREM:
                stage = "rem"; asleepSeconds += duration
            case .asleepUnspecified:
                stage = "asleep"; asleepSeconds += duration
            default:
                stage = "unknown_\(sample.value)"
            }
            entries.append([
                "stage": stage,
                "start": NativeToolSupport.iso(sample.startDate),
                "end": NativeToolSupport.iso(sample.endDate),
                "minutes": (duration / 60 * 10).rounded() / 10,
                "source": sample.sourceRevision.source.name,
            ])
        }
        var data: [String: Any] = [
            "window_days": days,
            "samples": entries,
            "count": entries.count,
            "has_data": !entries.isEmpty,
            "note": "多来源（iPhone/Watch）重叠样本未去重，总时长可能偏高。",
        ]
        if entries.isEmpty {
            data["authorization_note"] = emptyNote
            data["summary_zh"] = "近 \(days) 天没有睡眠数据（见 authorization_note）。"
        } else {
            let hours = (asleepSeconds / 3600 * 100).rounded() / 100
            data["asleep_hours"] = hours
            data["in_bed_hours"] = (inBedSeconds / 3600 * 100).rounded() / 100
            data["awake_minutes"] = (awakeSeconds / 60 * 10).rounded() / 10
            data["summary_zh"] = String(
                format: "近 %d 天睡眠合计 %.1f 小时（%d 段样本）。",
                days, hours, entries.count)
        }
        return data
    }

    // MARK: - heart-rate

    private static func heartRate(store: HKHealthStore, limit: Int,
                                  deadline: Date) -> Result<[String: Any], NativeToolSupport.CommandError> {
        let type = HKQuantityType(.heartRate)
        let sort = NSSortDescriptor(key: HKSampleSortIdentifierEndDate,
                                    ascending: false)
        let outcome: Result<[HKQuantitySample], Error>? =
            NativeToolSupport.awaitValue(deadline: deadline) { done in
                let q = HKSampleQuery(
                    sampleType: type, predicate: nil, limit: limit,
                    sortDescriptors: [sort]) { _, samples, error in
                    if let error {
                        done(.failure(error))
                    } else {
                        done(.success((samples as? [HKQuantitySample]) ?? []))
                    }
                }
                store.execute(q)
            }
        guard let outcome else { return .failure(.timeout("心率查询超时。")) }
        switch outcome {
        case .failure(let error):
            return .failure(mapQueryError(error, what: "心率"))
        case .success(let samples):
            let unit = HKUnit.count().unitDivided(by: .minute())
            let entries: [[String: Any]] = samples.map { sample in
                [
                    "bpm": (sample.quantity.doubleValue(for: unit) * 10).rounded() / 10,
                    "date": NativeToolSupport.iso(sample.endDate),
                    "source": sample.sourceRevision.source.name,
                ]
            }
            var data: [String: Any] = [
                "samples": entries,
                "count": entries.count,
                "has_data": !entries.isEmpty,
            ]
            if let latest = entries.first, let bpm = latest["bpm"] as? Double {
                data["latest_bpm"] = bpm
                data["summary_zh"] = String(format: "最近心率 %.0f bpm（共 %d 条）。",
                                            bpm, entries.count)
            } else {
                data["authorization_note"] = emptyNote
                data["summary_zh"] = "没有心率数据（见 authorization_note）。"
            }
            return .success(data)
        }
    }

    // MARK: - summary

    /// Today steps + last-night sleep (trailing 24h window) + latest HR.
    /// Each leg degrades independently: a leg with no data is explicit
    /// (has_data=false), never a fabricated zero.
    private static func summary(store: HKHealthStore,
                                deadline: Date) -> Result<[String: Any], NativeToolSupport.CommandError> {
        var data: [String: Any] = [:]
        var parts: [String] = []

        switch steps(store: store, days: 1, deadline: deadline) {
        case .success(let leg):
            data["steps_today"] = leg
            if let n = (leg["days"] as? [[String: Any]])?.first?["steps"] as? Int {
                parts.append("今日 \(n) 步")
            } else {
                parts.append("今日步数无数据")
            }
        case .failure(let error):
            return .failure(error)
        }

        switch sleep(store: store, days: 1, deadline: deadline) {
        case .success(let leg):
            data["sleep_last_24h"] = leg
            if let h = leg["asleep_hours"] as? Double {
                parts.append(String(format: "近24小时睡眠 %.1f 小时", h))
            } else {
                parts.append("睡眠无数据")
            }
        case .failure(let error):
            return .failure(error)
        }

        switch heartRate(store: store, limit: 1, deadline: deadline) {
        case .success(let leg):
            data["heart_rate_latest"] = leg
            if let bpm = leg["latest_bpm"] as? Double {
                parts.append(String(format: "最近心率 %.0f bpm", bpm))
            } else {
                parts.append("心率无数据")
            }
        case .failure(let error):
            return .failure(error)
        }

        data["summary_zh"] = parts.joined(separator: "；") + "。"
        return .success(data)
    }

    // MARK: - Helpers

    private static func mapQueryError(_ error: Error,
                                      what: String) -> NativeToolSupport.CommandError {
        // HKError.errorAuthorizationDenied / notAuthorized surface when the
        // entitlement or user grant is missing.
        if let hk = error as? HKError,
           hk.code == .errorAuthorizationDenied
            || hk.code == .errorAuthorizationNotDetermined {
            return .unavailable("\(what)查询被拒绝：\(error.localizedDescription)。" + entitlementNote)
        }
        return .failed("\(what)查询失败：\(error.localizedDescription)")
    }

    private static func clamp(_ value: Int, _ lo: Int, _ hi: Int) -> Int {
        min(max(value, lo), hi)
    }

    private static func fail(_ action: String, _ stdoutFd: Int32,
                             _ stderrFd: Int32, _ args: NativeToolSupport.Args,
                             _ error: NativeToolSupport.CommandError,
                             help: Bool = false) -> Int32 {
        NativeToolSupport.fail(tool: tool, action: action, stdoutFd: stdoutFd,
                        stderrFd: stderrFd, error: error, args: args,
                        helpText: help ? helpText : nil)
    }

    private static let helpText = """
    apple-health - Query iOS HealthKit data (steps / sleep / heart rate)
    (also registered as apple-healthkit)

    USAGE:
      apple-health [command] [options]

    COMMANDS:
      summary      Today steps + last-24h sleep + latest heart rate (default)
      steps        Daily step totals
      sleep        Sleep samples and asleep total (trailing window)
      heart-rate   Most recent heart-rate samples

    OPTIONS:
      --help, -h      Show this help message
      --compact       Minimize JSON output
      -q, --quiet     Output only data field
      --days <N>      steps: days incl. today (default 1, max 90);
                      sleep: trailing N*24h window (default 1, max 30)
      --limit <N>     heart-rate samples to return (default 10, max 100)

    NOTES:
      No-data is explicit: has_data=false and steps=null, never a fake 0.
      HealthKit hides read-denial, so empty results carry an
      authorization_note. HealthKit needs a paid-account capability
      entitlement; on a free-profile sideload this command exits 3 with
      an explanation instead of returning data. summary_zh is a
      ready-to-relay Chinese one-liner.

    EXAMPLES:
      apple-health
      apple-health steps --days 7 --compact -q
      apple-health sleep --days 1
      apple-health heart-rate --limit 5

    """
}
