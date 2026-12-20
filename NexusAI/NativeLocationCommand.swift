// NativeLocationCommand.swift
// Desire — `apple-location` native tool (Batch A).
//
// CLI/JSON conventions mirror Open Minis' apple-location (current by
// default, --accuracy/--compact/-q, JSON envelope on stdout, help on
// stderr, exit codes 0/1/2/3/4) and the apple-weather location pattern
// proven on device in build 13 (CLLocationManager driven on the main
// queue, tool thread semaphore-waits). Original implementation; no
// Minis source is reproduced.
//
// Unlike weather (kilometer accuracy is enough for a forecast), this
// command targets hundred-meter accuracy: it streams updates and
// finishes early once a fix at or under the target accuracy arrives,
// otherwise returns the best fix seen when the location budget runs
// out — the horizontal_accuracy_m field always says how good the fix
// actually is. Reverse geocoding is best-effort and never fatal.
// Total deadline 20 s; the handler cannot be killed by cancellation.

import CoreLocation
import Foundation

@objc public final class NativeLocationCommand: NSObject {

    private static let tool = "apple-location"
    private typealias CommandError = NativeToolSupport.CommandError

    @objc public static func run(arguments: [String],
                                 stdoutFd: Int32,
                                 stderrFd: Int32) -> Int32 {
        let deadline = Date().addingTimeInterval(20)
        let args = NativeToolSupport.parse(
            arguments,
            valueOptions: ["--accuracy"])
        let action = "current"
        var rest = args.positionals
        if let first = rest.first {
            if first == "current" {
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
            let target = try targetAccuracy(args.value("--accuracy"))
            let fix = try currentLocation(targetAccuracy: target,
                                          deadline: deadline)
            let place = reverseGeocode(fix, deadline: deadline)
            return NativeToolSupport.succeed(
                tool: tool, action: action, stdoutFd: stdoutFd,
                data: shape(fix: fix, place: place), args: args)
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

    private static func targetAccuracy(_ value: String?) throws -> Double {
        switch value?.lowercased() {
        case nil, "hundred", "100": return 100
        case "best", "ten", "10": return 10
        case "kilometer", "1000": return 1_000
        default:
            throw CommandError.invalidArgs(
                "--accuracy 需为 best / hundred / kilometer（默认 hundred）。")
        }
    }

    // MARK: - Location waiter

    private final class LocationWaiter: NSObject, CLLocationManagerDelegate {
        let semaphore = DispatchSemaphore(value: 0)
        private let targetAccuracy: Double
        private var manager: CLLocationManager?
        private var bestFix: CLLocation?
        private var failure: CommandError?
        private var finished = false
        private let lock = NSLock()

        /// Locked snapshots for the tool thread (delegate writes happen
        /// on the main queue, possibly after a caller timeout).
        func snapshot() -> (fix: CLLocation?, failure: CommandError?) {
            lock.lock()
            defer { lock.unlock() }
            return (bestFix, failure)
        }

        init(targetAccuracy: Double) {
            self.targetAccuracy = targetAccuracy
        }

        func start() {
            DispatchQueue.main.async { [self] in
                let manager = CLLocationManager()
                self.manager = manager
                manager.delegate = self
                manager.desiredAccuracy = targetAccuracy <= 10
                    ? kCLLocationAccuracyBest
                    : kCLLocationAccuracyHundredMeters
                switch manager.authorizationStatus {
                case .notDetermined:
                    // First use: system prompt; didChangeAuthorization
                    // resumes the flow.
                    manager.requestWhenInUseAuthorization()
                case .authorizedWhenInUse, .authorizedAlways:
                    manager.startUpdatingLocation()
                default:
                    finish(error: Self.deniedError())
                }
            }
        }

        func locationManagerDidChangeAuthorization(
            _ manager: CLLocationManager) {
            switch manager.authorizationStatus {
            case .authorizedWhenInUse, .authorizedAlways:
                manager.startUpdatingLocation()
            case .denied, .restricted:
                finish(error: Self.deniedError())
            default:
                break // still deciding; deadline bounds the wait
            }
        }

        func locationManager(_ manager: CLLocationManager,
                             didUpdateLocations locations: [CLLocation]) {
            lock.lock()
            for fix in locations where fix.horizontalAccuracy >= 0 {
                if bestFix == nil
                    || fix.horizontalAccuracy < bestFix!.horizontalAccuracy
                    || (fix.horizontalAccuracy
                        <= bestFix!.horizontalAccuracy + 20
                        && fix.timestamp > bestFix!.timestamp) {
                    bestFix = fix
                }
            }
            let goodEnough = bestFix.map {
                $0.horizontalAccuracy <= targetAccuracy
                    && Date().timeIntervalSince($0.timestamp) < 30
            } ?? false
            lock.unlock()
            if goodEnough { finish() }
        }

        func locationManager(_ manager: CLLocationManager,
                             didFailWithError error: Error) {
            if let clError = error as? CLError, clError.code == .denied {
                finish(error: Self.deniedError())
            } else {
                // Transient errors (e.g. locationUnknown) keep coming
                // while updates run; only the deadline ends the wait.
                // Record the latest as context for a timeout report.
                lock.lock()
                if bestFix == nil {
                    failure = CommandError.timeout(
                        "定位失败：\(error.localizedDescription)。到开阔处重试。")
                }
                lock.unlock()
            }
        }

        /// Stop updates; called on finish and on caller timeout.
        func stop() {
            DispatchQueue.main.async { [self] in
                manager?.stopUpdatingLocation()
                manager?.delegate = nil
            }
        }

        private func finish(error: CommandError? = nil) {
            lock.lock()
            guard !finished else { lock.unlock(); return }
            finished = true
            if let error { failure = error }
            lock.unlock()
            stop()
            semaphore.signal()
        }

        private static func deniedError() -> CommandError {
            .permissionDenied(
                "定位权限未开启。请在 设置 > 隐私与安全性 > 定位服务 中允许 Desire 使用定位。")
        }
    }

    /// Keeps the latest waiter alive past a timeout return so a late
    /// delegate callback never lands on a deallocated object. Commands
    /// are serial, so at most one waiter is ever active.
    private static var retainedWaiter: LocationWaiter?

    private static func currentLocation(targetAccuracy: Double,
                                        deadline: Date) throws -> CLLocation {
        guard CLLocationManager.locationServicesEnabled() else {
            throw CommandError.unavailable(
                "系统定位服务已关闭。请在 设置 > 隐私与安全性 > 定位服务 中开启。")
        }
        let waiter = LocationWaiter(targetAccuracy: targetAccuracy)
        retainedWaiter = waiter
        waiter.start()
        // Leave ~4 s for reverse geocoding; first-use permission prompt
        // shares this budget.
        let waitUntil = min(deadline.addingTimeInterval(-4),
                            Date().addingTimeInterval(15))
        let timeout = max(1, waitUntil.timeIntervalSinceNow)
        if waiter.semaphore.wait(timeout: .now() + timeout) == .timedOut {
            waiter.stop()
            let snapshot = waiter.snapshot()
            if let fix = snapshot.fix { return fix }
            throw snapshot.failure ?? CommandError.timeout(
                "定位超时（可能正在等待定位授权确认，或信号太弱）。确认授权后到开阔处重试。")
        }
        let snapshot = waiter.snapshot()
        if let fix = snapshot.fix { return fix }
        throw snapshot.failure ?? CommandError.timeout("无法确定当前位置。")
    }

    // MARK: - Reverse geocoding (best-effort)

    private struct Place {
        var name: String?
        var address: String?
    }

    private static func reverseGeocode(_ location: CLLocation,
                                       deadline: Date) -> Place {
        let budget = min(4, NativeToolSupport.remaining(deadline) - 0.5)
        guard budget > 0.3 else { return Place() }
        let geocoder = CLGeocoder()
        let result = NativeToolSupport.awaitValue(
            deadline: Date().addingTimeInterval(budget)
        ) { (done: @escaping (Place) -> Void) in
            geocoder.reverseGeocodeLocation(location) { placemarks, _ in
                guard let mark = placemarks?.first else {
                    done(Place())
                    return
                }
                let parts = [mark.country, mark.administrativeArea,
                             mark.locality, mark.subLocality,
                             mark.thoroughfare, mark.subThoroughfare]
                    .compactMap { $0 }
                var seen = Set<String>()
                let address = parts.filter { seen.insert($0).inserted }
                    .joined(separator: " ")
                done(Place(
                    name: mark.name ?? mark.locality ?? mark.subLocality,
                    address: address.isEmpty ? nil : address))
            }
        }
        if result == nil { geocoder.cancelGeocode() }
        return result ?? Place()
    }

    // MARK: - Shaping

    private static func shape(fix: CLLocation, place: Place) -> [String: Any] {
        var data: [String: Any] = [
            "latitude": fix.coordinate.latitude,
            "longitude": fix.coordinate.longitude,
            "altitude_m": fix.altitude,
            "horizontal_accuracy_m": fix.horizontalAccuracy,
            "timestamp": NativeToolSupport.iso(fix.timestamp),
            "place_name": place.name ?? NSNull(),
            "address": place.address ?? NSNull(),
        ]
        // Negative speed/course mean "invalid" in CoreLocation.
        data["speed_mps"] = fix.speed >= 0 ? fix.speed : NSNull()
        data["course_deg"] = fix.course >= 0 ? fix.course : NSNull()
        if fix.verticalAccuracy >= 0 {
            data["vertical_accuracy_m"] = fix.verticalAccuracy
        }
        var summary = "当前位置"
        if let address = place.address {
            summary += "：\(address)"
        } else if let name = place.name {
            summary += "：\(name)"
        }
        summary += String(
            format: "（%.6f, %.6f，精度约 %.0f 米）。",
            fix.coordinate.latitude, fix.coordinate.longitude,
            fix.horizontalAccuracy)
        data["summary_zh"] = summary
        return data
    }

    private static let helpText = """
    apple-location - Current device location (CoreLocation)

    USAGE:
      apple-location [current] [options]

    OPTIONS:
      --help, -h          Show this help message
      --compact           Minimize JSON output
      -q, --quiet         Output only data field
      --accuracy <level>  best | hundred (default) | kilometer

    NOTES:
      Fields: latitude, longitude, altitude_m, speed_mps, course_deg,
      horizontal_accuracy_m, timestamp, place_name, address,
      summary_zh. speed_mps/course_deg are null when CoreLocation has
      no valid value (e.g. standing still). place_name/address come
      from reverse geocoding and are null if it fails — coordinates are
      always the real fix, with its true accuracy. First use asks for
      location permission.

    EXAMPLES:
      apple-location
      apple-location --accuracy best --compact -q

    """
}
