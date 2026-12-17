// ISHWeatherCommand.swift
// NexusAI — `apple-weather` native offload command (phase 2, first item).
//
// CLI surface mirrors Open Minis' apple-weather (subcommands
// current/hourly/minute/daily/alerts/report, --lat/--lng/--hours/--days/
// --minutes/--compact/-q/--help, JSON envelope {ok,tool,action,data,
// timestamp} on stdout, help on stderr, exit codes 0/1/2/3/4) so agent
// skills written against Minis keep working. One extension Minis does not
// have: a place name (positional or --place) resolved through Open-Meteo
// geocoding.
//
// Data source is NOT WeatherKit: WeatherKit needs a paid Apple Developer
// Program membership with the capability enabled on the App ID, and this
// app is sideloaded with a free provisioning profile, which cannot carry
// that entitlement. Equivalent route (user-visible capability identical,
// data source different): CoreLocation for position + Open-Meteo
// (keyless) for forecast/geocoding. This is the recorded entitlement
// verification result for the apple-weather parity item.
//
// Threading: run(arguments:stdoutFd:stderrFd:) is called synchronously on
// the guest task thread by the offload handler in ISHKernelBridge.m and
// blocks it, exactly like a slow native program. Every wait inside is
// bounded (location, geocoding, forecast, and a 25 s total deadline) —
// a native handler cannot be killed by guest signals, so it must never
// hang. CLLocationManager is created and driven on the main queue; the
// guest thread semaphore-waits. Nothing here blocks the main thread.

import CoreLocation
import Foundation

@objc public final class ISHWeatherCommand: NSObject {

    // MARK: - Entry point (called from ISHKernelBridge.m offload handler)

    /// arguments excludes argv[0]. Returns the guest exit code.
    @objc public static func run(arguments: [String],
                                 stdoutFd: Int32,
                                 stderrFd: Int32) -> Int32 {
        let started = Date()
        let deadline = started.addingTimeInterval(25)

        if arguments.contains("--help") || arguments.contains("-h") {
            writeAll(stderrFd, helpText)
            return 0
        }
        let compact = arguments.contains("--compact")
        let quiet = arguments.contains("-q") || arguments.contains("--quiet")

        // Parse: first positional that names a subcommand is the subcommand;
        // any other positionals form the place name (Minis has no place
        // arg; this is our extension, so `apple-weather 深圳` and
        // `apple-weather daily 深圳` both work).
        let validCommands: Set<String> = ["current", "hourly", "minute",
                                          "daily", "alerts", "report"]
        var subcommand: String? = nil
        var placeParts: [String] = []
        var latArg: Double? = nil
        var lngArg: Double? = nil
        var placeArg: String? = nil
        var hours = 24
        var days = 7
        var minutes = 60

        var i = 0
        while i < arguments.count {
            let arg = arguments[i]
            func value() -> String? {
                guard i + 1 < arguments.count else { return nil }
                i += 1
                return arguments[i]
            }
            switch arg {
            case "--compact", "-q", "--quiet":
                break
            case "--lat":
                latArg = value().flatMap(Double.init)
            case "--lng", "--lon":
                lngArg = value().flatMap(Double.init)
            case "--place", "--city":
                placeArg = value()
            case "--hours":
                hours = value().flatMap(Int.init) ?? hours
            case "--days":
                days = value().flatMap(Int.init) ?? days
            case "--minutes":
                minutes = value().flatMap(Int.init) ?? minutes
            default:
                if arg.hasPrefix("-") {
                    return fail(stdoutFd: stdoutFd, stderrFd: stderrFd,
                                action: subcommand ?? "current",
                                code: "invalid_args", exit: 2,
                                message: "未知选项 '\(arg)'。用 --help 查看详情。",
                                compact: compact, quiet: quiet, showHelp: true)
                }
                if subcommand == nil && validCommands.contains(arg) {
                    subcommand = arg
                } else {
                    placeParts.append(arg)
                }
            }
            i += 1
        }
        let action = subcommand ?? "current"
        hours = min(max(hours, 1), 384)
        days = min(max(days, 1), 16)
        minutes = min(max(minutes, 1), 240)
        let placeName = placeArg ?? (placeParts.isEmpty ? nil
                                     : placeParts.joined(separator: " "))

        // Resolve coordinates: explicit --lat/--lng > place name > device.
        var latitude: Double
        var longitude: Double
        var resolvedName: String? = nil
        var resolvedRegion: String? = nil

        if let lat = latArg, let lng = lngArg {
            latitude = lat
            longitude = lng
        } else if (latArg == nil) != (lngArg == nil) {
            return fail(stdoutFd: stdoutFd, stderrFd: stderrFd, action: action,
                        code: "invalid_args", exit: 2,
                        message: "--lat 与 --lng 必须成对给出。",
                        compact: compact, quiet: quiet, showHelp: false)
        } else if let placeName {
            switch geocode(placeName: placeName, deadline: deadline) {
            case .success(let hit):
                latitude = hit.latitude
                longitude = hit.longitude
                resolvedName = hit.name
                resolvedRegion = hit.region
            case .failure(let error):
                return fail(stdoutFd: stdoutFd, stderrFd: stderrFd,
                            action: action, code: error.code, exit: error.exit,
                            message: error.message,
                            compact: compact, quiet: quiet, showHelp: false)
            }
        } else {
            switch currentLocation(deadline: deadline) {
            case .success(let fix):
                latitude = fix.coordinate.latitude
                longitude = fix.coordinate.longitude
                // Best-effort locality name; never fatal, tightly bounded.
                resolvedName = reverseGeocodeName(fix, deadline: deadline)
            case .failure(let error):
                return fail(stdoutFd: stdoutFd, stderrFd: stderrFd,
                            action: action, code: error.code, exit: error.exit,
                            message: error.message,
                            compact: compact, quiet: quiet, showHelp: false)
            }
        }

        // Fetch forecast (one request covers every subcommand).
        let forecastDays = min(16, max(days, (hours + 23) / 24, 2))
        let payload: [String: Any]
        switch fetchForecast(latitude: latitude, longitude: longitude,
                             forecastDays: forecastDays, deadline: deadline) {
        case .success(let dict):
            payload = dict
        case .failure(let error):
            return fail(stdoutFd: stdoutFd, stderrFd: stderrFd, action: action,
                        code: error.code, exit: error.exit,
                        message: error.message,
                        compact: compact, quiet: quiet, showHelp: false)
        }

        let shaped = shape(payload: payload, action: action,
                           latitude: latitude, longitude: longitude,
                           placeName: resolvedName, region: resolvedRegion,
                           hours: hours, days: days, minutes: minutes)
        emit(stdoutFd, envelope(action: action, data: shaped),
             compact: compact, quiet: quiet)
        return 0
    }

    // MARK: - Errors

    private struct CommandError: Error {
        let code: String
        let exit: Int32
        let message: String
    }

    private static func fail(stdoutFd: Int32, stderrFd: Int32, action: String,
                             code: String, exit: Int32, message: String,
                             compact: Bool, quiet: Bool,
                             showHelp: Bool) -> Int32 {
        if showHelp { writeAll(stderrFd, helpText) }
        let body: [String: Any] = [
            "ok": false,
            "tool": "apple-weather",
            "action": action,
            "error": ["code": code, "message": message],
            "timestamp": isoNow(),
        ]
        emit(stdoutFd, body, compact: compact, quiet: quiet)
        return exit
    }

    // MARK: - Location

    private final class LocationWaiter: NSObject, CLLocationManagerDelegate {
        let semaphore = DispatchSemaphore(value: 0)
        var location: CLLocation?
        var failure: CommandError?
        private var manager: CLLocationManager?
        private var finished = false

        func start() {
            // CLLocationManager must be created/driven on a runloop thread;
            // main queue is the reliable one. The guest thread waits on the
            // semaphore in currentLocation(deadline:).
            DispatchQueue.main.async { [self] in
                let manager = CLLocationManager()
                self.manager = manager
                manager.delegate = self
                manager.desiredAccuracy = kCLLocationAccuracyKilometer
                switch manager.authorizationStatus {
                case .notDetermined:
                    // First use: system prompt appears while the agent
                    // waits. didChangeAuthorization resumes the flow.
                    manager.requestWhenInUseAuthorization()
                case .authorizedWhenInUse, .authorizedAlways:
                    // A recent cached fix is enough for weather
                    // and avoids a cold requestLocation() failing
                    // with locationUnknown (seen on the voice
                    // path, where no typed request had warmed it).
                    if let cached = manager.location,
                       Date().timeIntervalSince(cached.timestamp) < 600 {
                        finish(location: cached)
                    } else {
                        manager.requestLocation()
                    }
                default:
                    finish(error: Self.deniedError())
                }
            }
        }

        func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
            switch manager.authorizationStatus {
            case .authorizedWhenInUse, .authorizedAlways:
                manager.requestLocation()
            case .denied, .restricted:
                finish(error: Self.deniedError())
            default:
                break // still deciding; keep waiting until deadline
            }
        }

        func locationManager(_ manager: CLLocationManager,
                             didUpdateLocations locations: [CLLocation]) {
            if let fix = locations.last { finish(location: fix) }
        }

        func locationManager(_ manager: CLLocationManager,
                             didFailWithError error: Error) {
            if let clError = error as? CLError, clError.code == .denied {
                finish(error: Self.deniedError())
            } else if let clError = error as? CLError,
                      clError.code == .locationUnknown {
                // Transient: requestLocation() commonly reports
                // locationUnknown first, then delivers a fix.
                // Keep waiting until the deadline instead of
                // failing the whole weather query at once.
                return
            } else {
                finish(error: CommandError(
                    code: "not_available", exit: 4,
                    message: "定位失败：\(error.localizedDescription)。可改用 --place <地名> 或 --lat/--lng 指定位置。"))
            }
        }

        private func finish(location: CLLocation? = nil,
                            error: CommandError? = nil) {
            guard !finished else { return }
            finished = true
            self.location = location
            self.failure = error
            manager?.delegate = nil
            semaphore.signal()
        }

        private static func deniedError() -> CommandError {
            CommandError(
                code: "authorization_denied", exit: 3,
                message: "定位权限未开启。请在 设置 > 隐私与安全性 > 定位服务 中允许 NexusAI 使用定位，或改用 --place <地名> 查天气。")
        }
    }

    /// Keeps the most recent waiter (and its CLLocationManager) alive even
    /// after a timeout return, so a late delegate callback can never land
    /// on a deallocated object. Replaced on the next location request;
    /// commands are serial, so at most one waiter is ever active.
    private static var retainedWaiter: LocationWaiter?

    private static func currentLocation(deadline: Date)
        -> Result<CLLocation, CommandError> {
        guard CLLocationManager.locationServicesEnabled() else {
            return .failure(CommandError(
                code: "not_available", exit: 4,
                message: "系统定位服务已关闭。可改用 --place <地名> 或 --lat/--lng 指定位置。"))
        }
        let waiter = LocationWaiter()
        retainedWaiter = waiter
        waiter.start()
        // First-use permission prompt can take a while; give location the
        // bulk of the budget but always leave time for the forecast fetch.
        let waitUntil = min(deadline.addingTimeInterval(-6),
                            Date().addingTimeInterval(15))
        let timeout = max(1, waitUntil.timeIntervalSinceNow)
        if waiter.semaphore.wait(timeout: .now() + timeout) == .timedOut {
            return .failure(CommandError(
                code: "not_available", exit: 4,
                message: "定位超时（可能正在等待定位授权确认）。确认授权后重试，或改用 --place <地名>。"))
        }
        if let fix = waiter.location { return .success(fix) }
        return .failure(waiter.failure ?? CommandError(
            code: "not_available", exit: 4, message: "无法确定当前位置。"))
    }

    private static func reverseGeocodeName(_ location: CLLocation,
                                           deadline: Date) -> String? {
        let semaphore = DispatchSemaphore(value: 0)
        var name: String? = nil
        CLGeocoder().reverseGeocodeLocation(location) { placemarks, _ in
            if let mark = placemarks?.first {
                name = mark.locality ?? mark.subLocality
                    ?? mark.administrativeArea ?? mark.name
            }
            semaphore.signal()
        }
        let budget = min(3, max(0, deadline.timeIntervalSinceNow - 6))
        guard budget > 0.2 else { return nil }
        _ = semaphore.wait(timeout: .now() + budget)
        return name
    }

    // MARK: - Open-Meteo

    private struct GeocodeHit {
        let name: String
        let region: String?
        let latitude: Double
        let longitude: Double
    }

    private static func geocode(placeName: String, deadline: Date)
        -> Result<GeocodeHit, CommandError> {
        var components = URLComponents(
            string: "https://geocoding-api.open-meteo.com/v1/search")!
        components.queryItems = [
            URLQueryItem(name: "name", value: placeName),
            URLQueryItem(name: "count", value: "1"),
            URLQueryItem(name: "language", value: "zh"),
            URLQueryItem(name: "format", value: "json"),
        ]
        switch getJSON(components.url!, deadline: deadline) {
        case .failure(let error):
            return .failure(error)
        case .success(let dict):
            guard let results = dict["results"] as? [[String: Any]],
                  let first = results.first,
                  let lat = number(first["latitude"]),
                  let lng = number(first["longitude"]) else {
                return .failure(CommandError(
                    code: "no_data", exit: 4,
                    message: "找不到地名「\(placeName)」。换个写法，或用 --lat/--lng 指定坐标。"))
            }
            let region = [first["admin1"] as? String,
                          first["country"] as? String]
                .compactMap { $0 }.joined(separator: " ")
            return .success(GeocodeHit(
                name: (first["name"] as? String) ?? placeName,
                region: region.isEmpty ? nil : region,
                latitude: lat, longitude: lng))
        }
    }

    private static func fetchForecast(latitude: Double, longitude: Double,
                                      forecastDays: Int, deadline: Date)
        -> Result<[String: Any], CommandError> {
        var components = URLComponents(
            string: "https://api.open-meteo.com/v1/forecast")!
        components.queryItems = [
            URLQueryItem(name: "latitude", value: String(latitude)),
            URLQueryItem(name: "longitude", value: String(longitude)),
            URLQueryItem(name: "current", value:
                "temperature_2m,relative_humidity_2m,apparent_temperature,"
                + "is_day,precipitation,weather_code,cloud_cover,"
                + "pressure_msl,wind_speed_10m,wind_direction_10m,"
                + "wind_gusts_10m"),
            URLQueryItem(name: "hourly", value:
                "temperature_2m,apparent_temperature,relative_humidity_2m,"
                + "precipitation_probability,precipitation,weather_code,"
                + "cloud_cover,wind_speed_10m,wind_direction_10m,"
                + "wind_gusts_10m,is_day,uv_index,visibility,dew_point_2m"),
            URLQueryItem(name: "daily", value:
                "weather_code,temperature_2m_max,temperature_2m_min,"
                + "precipitation_probability_max,precipitation_sum,"
                + "wind_speed_10m_max,wind_gusts_10m_max,uv_index_max,"
                + "sunrise,sunset"),
            URLQueryItem(name: "minutely_15", value:
                "precipitation,precipitation_probability"),
            URLQueryItem(name: "timezone", value: "auto"),
            URLQueryItem(name: "forecast_days", value: String(forecastDays)),
        ]
        return getJSON(components.url!, deadline: deadline)
    }

    private static func getJSON(_ url: URL, deadline: Date)
        -> Result<[String: Any], CommandError> {
        let remaining = deadline.timeIntervalSinceNow
        guard remaining > 1 else {
            return .failure(CommandError(
                code: "not_available", exit: 4,
                message: "天气查询超时（总时限 25 秒）。稍后重试。"))
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = min(12, remaining)
        request.setValue("NexusAI/1.3 (apple-weather offload)",
                         forHTTPHeaderField: "User-Agent")
        let semaphore = DispatchSemaphore(value: 0)
        var outcome: Result<[String: Any], CommandError> = .failure(
            CommandError(code: "internal_error", exit: 1,
                         message: "天气请求未完成。"))
        URLSession.shared.dataTask(with: request) { data, response, error in
            defer { semaphore.signal() }
            if let error {
                outcome = .failure(CommandError(
                    code: "not_available", exit: 4,
                    message: "天气服务请求失败：\(error.localizedDescription)"))
                return
            }
            guard let data,
                  let object = try? JSONSerialization.jsonObject(with: data),
                  let dict = object as? [String: Any] else {
                outcome = .failure(CommandError(
                    code: "not_available", exit: 4,
                    message: "天气服务返回了无法解析的数据。"))
                return
            }
            if let reason = dict["reason"] as? String {
                outcome = .failure(CommandError(
                    code: "not_available", exit: 4,
                    message: "天气服务拒绝请求：\(reason)"))
                return
            }
            outcome = .success(dict)
        }.resume()
        if semaphore.wait(timeout: .now() + min(13, remaining + 1))
            == .timedOut {
            return .failure(CommandError(
                code: "not_available", exit: 4,
                message: "天气服务请求超时。稍后重试。"))
        }
        return outcome
    }

    // MARK: - Shaping (field names follow Minis' WeatherOffloadBridge)

    private static func shape(payload: [String: Any], action: String,
                              latitude: Double, longitude: Double,
                              placeName: String?, region: String?,
                              hours: Int, days: Int,
                              minutes: Int) -> [String: Any] {
        let timezone = payload["timezone"] as? String ?? "UTC"
        let current = shapeCurrent(payload, latitude: latitude,
                                   longitude: longitude,
                                   placeName: placeName, region: region,
                                   timezone: timezone)
        switch action {
        case "hourly":
            let list = shapeHourly(payload, limit: hours)
            return ["hourly": list, "count": list.count]
        case "daily":
            let list = shapeDaily(payload, limit: days)
            return ["daily": list, "count": list.count]
        case "minute":
            return shapeMinute(payload, limit: minutes)
        case "alerts":
            // Open-Meteo publishes no government weather alerts; say so
            // explicitly instead of implying "no alerts in effect".
            return ["alerts": [], "count": 0, "available": false,
                    "reason": "数据源 Open-Meteo 不提供气象预警（与 WeatherKit 的数据源差异），空列表不代表当前无预警。"]
        case "report":
            var report: [String: Any] = [
                "current": current,
                "hourly": shapeHourly(payload, limit: hours),
                "daily": shapeDaily(payload, limit: days),
                "alerts": [],
                "location": ["latitude": latitude, "longitude": longitude],
            ]
            if let placeName { report["location_name"] = placeName }
            return report
        default: // current
            return current
        }
    }

    private static func shapeCurrent(_ payload: [String: Any],
                                     latitude: Double, longitude: Double,
                                     placeName: String?, region: String?,
                                     timezone: String) -> [String: Any] {
        let cur = payload["current"] as? [String: Any] ?? [:]
        let code = int(cur["weather_code"]) ?? -1
        var out: [String: Any] = [
            "condition": conditionName(code),
            "condition_code": code,
            "source": "open-meteo",
            "timezone": timezone,
            "location": ["latitude": latitude, "longitude": longitude],
        ]
        if let placeName { out["location_name"] = placeName }
        if let region { out["region"] = region }
        if let time = cur["time"] as? String { out["observed_at"] = time }
        if let v = number(cur["temperature_2m"]) {
            out["temperature_c"] = v
        }
        if let v = number(cur["apparent_temperature"]) {
            out["apparent_temperature_c"] = v
        }
        if let v = number(cur["relative_humidity_2m"]) {
            out["humidity"] = v / 100.0 // Minis/WeatherKit: 0-1 fraction
        }
        if let v = number(cur["wind_speed_10m"]) { out["wind_speed_kmh"] = v }
        if let v = number(cur["wind_gusts_10m"]) { out["wind_gust_kmh"] = v }
        if let v = number(cur["wind_direction_10m"]) {
            out["wind_direction"] = compass(v)
            out["wind_direction_deg"] = v
        }
        if let v = number(cur["pressure_msl"]) { out["pressure_hpa"] = v }
        if let v = number(cur["cloud_cover"]) { out["cloud_cover"] = v / 100.0 }
        if let v = number(cur["precipitation"]) { out["precip_mm"] = v }
        if let v = int(cur["is_day"]) { out["is_daylight"] = (v != 0) }

        // UV / visibility / dew point are hourly-only on Open-Meteo; take
        // the current hour's values so `current` keeps Minis' field set.
        if let hourly = payload["hourly"] as? [String: Any],
           let idx = currentHourIndex(hourly, payload: payload) {
            if let v = arrayNumber(hourly["uv_index"], idx) {
                out["uv_index"] = v
            }
            if let v = arrayNumber(hourly["visibility"], idx) {
                out["visibility_km"] = v / 1000.0
            }
            if let v = arrayNumber(hourly["dew_point_2m"], idx) {
                out["dew_point_c"] = v
            }
        }

        // Human-readable one-liner for agents that just relay the answer.
        var summary = ""
        if let placeName { summary += "\(placeName)：" }
        summary += conditionNameZh(code)
        if let v = number(cur["temperature_2m"]) {
            summary += String(format: "，%.0f°C", v)
        }
        if let v = number(cur["apparent_temperature"]) {
            summary += String(format: "（体感 %.0f°C）", v)
        }
        if let v = number(cur["relative_humidity_2m"]) {
            summary += String(format: "，湿度 %.0f%%", v)
        }
        if let v = number(cur["wind_speed_10m"]) {
            summary += String(format: "，风速 %.0f km/h", v)
        }
        if let daily = payload["daily"] as? [String: Any],
           let high = arrayNumber(daily["temperature_2m_max"], 0),
           let low = arrayNumber(daily["temperature_2m_min"], 0) {
            summary += String(format: "；今日 %.0f–%.0f°C", low, high)
        }
        out["summary_zh"] = summary
        return out
    }

    private static func shapeHourly(_ payload: [String: Any],
                                    limit: Int) -> [[String: Any]] {
        guard let hourly = payload["hourly"] as? [String: Any],
              let times = hourly["time"] as? [String] else { return [] }
        let start = currentHourIndex(hourly, payload: payload) ?? 0
        var out: [[String: Any]] = []
        var idx = start
        while idx < times.count && out.count < limit {
            let code = arrayInt(hourly["weather_code"], idx) ?? -1
            var entry: [String: Any] = [
                "hour": String(times[idx].suffix(5)),
                "date": times[idx],
                "condition": conditionName(code),
                "condition_code": code,
            ]
            if let v = arrayNumber(hourly["temperature_2m"], idx) {
                entry["temp_c"] = v
            }
            if let v = arrayNumber(hourly["apparent_temperature"], idx) {
                entry["apparent_temp_c"] = v
            }
            if let v = arrayNumber(hourly["relative_humidity_2m"], idx) {
                entry["humidity"] = v / 100.0
            }
            if let v = arrayNumber(hourly["precipitation_probability"], idx) {
                entry["precip_chance"] = v / 100.0 // probability, not amount
            }
            if let v = arrayNumber(hourly["precipitation"], idx) {
                entry["precip_amount_mm"] = v
            }
            if let v = arrayNumber(hourly["wind_speed_10m"], idx) {
                entry["wind_speed_kmh"] = v
            }
            if let v = arrayNumber(hourly["wind_gusts_10m"], idx) {
                entry["wind_gust_kmh"] = v
            }
            if let v = arrayNumber(hourly["wind_direction_10m"], idx) {
                entry["wind_direction"] = compass(v)
            }
            if let v = arrayNumber(hourly["uv_index"], idx) {
                entry["uv_index"] = v
            }
            if let v = arrayNumber(hourly["cloud_cover"], idx) {
                entry["cloud_cover"] = v / 100.0
            }
            if let v = arrayInt(hourly["is_day"], idx) {
                entry["is_daylight"] = (v != 0)
            }
            out.append(entry)
            idx += 1
        }
        return out
    }

    private static func shapeDaily(_ payload: [String: Any],
                                   limit: Int) -> [[String: Any]] {
        guard let daily = payload["daily"] as? [String: Any],
              let dates = daily["time"] as? [String] else { return [] }
        var out: [[String: Any]] = []
        for idx in 0..<min(dates.count, limit) {
            let code = arrayInt(daily["weather_code"], idx) ?? -1
            var entry: [String: Any] = [
                "date": dates[idx],
                "condition": conditionName(code),
                "condition_code": code,
            ]
            if let v = arrayNumber(daily["temperature_2m_max"], idx) {
                entry["high_c"] = v
            }
            if let v = arrayNumber(daily["temperature_2m_min"], idx) {
                entry["low_c"] = v
            }
            if let v = arrayNumber(daily["precipitation_probability_max"], idx) {
                entry["precip_chance"] = v / 100.0
            }
            if let v = arrayNumber(daily["precipitation_sum"], idx) {
                entry["precip_amount_mm"] = v
            }
            if let v = arrayNumber(daily["wind_speed_10m_max"], idx) {
                entry["wind_speed_kmh"] = v
            }
            if let v = arrayNumber(daily["wind_gusts_10m_max"], idx) {
                entry["wind_gust_kmh"] = v
            }
            if let v = arrayNumber(daily["uv_index_max"], idx) {
                entry["uv_index"] = v
            }
            if let v = arrayString(daily["sunrise"], idx) {
                entry["sunrise"] = v
            }
            if let v = arrayString(daily["sunset"], idx) {
                entry["sunset"] = v
            }
            out.append(entry)
        }
        return out
    }

    private static func shapeMinute(_ payload: [String: Any],
                                    limit: Int) -> [String: Any] {
        // Open-Meteo has no true minute-by-minute feed; closest is
        // minutely_15. Report the granularity honestly via interval_minutes
        // instead of fabricating per-minute entries.
        guard let block = payload["minutely_15"] as? [String: Any],
              let times = block["time"] as? [String],
              !times.isEmpty else {
            return ["available": false,
                    "reason": "数据源 Open-Meteo 未返回 15 分钟级降水数据。",
                    "minutes": [], "count": 0]
        }
        let nowString = (payload["current"] as? [String: Any])?["time"]
            as? String ?? ""
        var start = times.firstIndex { $0 >= nowString } ?? 0
        if start > 0 { start -= 1 } // include the interval we are inside
        var entries: [[String: Any]] = []
        var idx = start
        let wanted = max(1, (limit + 14) / 15)
        while idx < times.count && entries.count < wanted {
            var entry: [String: Any] = [
                "date": times[idx],
                "minute": String(times[idx].suffix(5)),
                "interval_minutes": 15,
            ]
            if let mm = arrayNumber(block["precipitation"], idx) {
                entry["precip_amount_mm"] = mm
                entry["precip_intensity_mmh"] = mm * 4.0
            }
            if let v = arrayNumber(block["precipitation_probability"], idx) {
                entry["precip_chance"] = v / 100.0
            }
            entries.append(entry)
            idx += 1
        }
        let anyRain = entries.contains {
            (number($0["precip_amount_mm"]) ?? 0) > 0
        }
        return ["available": true,
                "summary": anyRain ? "未来一小时有降水（15 分钟粒度）"
                                   : "未来一小时无降水（15 分钟粒度）",
                "minutes": entries, "count": entries.count]
    }

    // MARK: - Helpers

    private static func currentHourIndex(_ hourly: [String: Any],
                                         payload: [String: Any]) -> Int? {
        guard let times = hourly["time"] as? [String],
              let now = (payload["current"] as? [String: Any])?["time"]
                  as? String else { return nil }
        // Both are local ISO strings ("2026-12-11T02:45" vs "...T02:00"),
        // so lexicographic comparison is chronological here.
        var best: Int? = nil
        for (idx, time) in times.enumerated() where time <= now {
            best = idx
        }
        return best
    }

    private static func number(_ value: Any?) -> Double? {
        (value as? NSNumber)?.doubleValue
    }

    private static func int(_ value: Any?) -> Int? {
        (value as? NSNumber)?.intValue
    }

    private static func arrayNumber(_ value: Any?, _ idx: Int) -> Double? {
        guard let array = value as? [Any], idx < array.count else {
            return nil
        }
        return number(array[idx])
    }

    private static func arrayInt(_ value: Any?, _ idx: Int) -> Int? {
        guard let array = value as? [Any], idx < array.count else {
            return nil
        }
        return int(array[idx])
    }

    private static func arrayString(_ value: Any?, _ idx: Int) -> String? {
        guard let array = value as? [Any], idx < array.count else {
            return nil
        }
        return array[idx] as? String
    }

    private static func compass(_ degrees: Double) -> String {
        let points = ["north", "northeast", "east", "southeast",
                      "south", "southwest", "west", "northwest"]
        let normalized = degrees.truncatingRemainder(dividingBy: 360)
        let idx = Int(((normalized < 0 ? normalized + 360 : normalized)
                       + 22.5) / 45.0) % 8
        return points[idx]
    }

    /// WMO weather-code table (Open-Meteo) → WeatherKit-ish condition name.
    private static func conditionName(_ code: Int) -> String {
        switch code {
        case 0: return "Clear"
        case 1: return "Mostly Clear"
        case 2: return "Partly Cloudy"
        case 3: return "Cloudy"
        case 45, 48: return "Foggy"
        case 51, 53, 55: return "Drizzle"
        case 56, 57: return "Freezing Drizzle"
        case 61: return "Light Rain"
        case 63: return "Rain"
        case 65: return "Heavy Rain"
        case 66, 67: return "Freezing Rain"
        case 71: return "Light Snow"
        case 73: return "Snow"
        case 75: return "Heavy Snow"
        case 77: return "Snow Grains"
        case 80, 81, 82: return "Rain Showers"
        case 85, 86: return "Snow Showers"
        case 95: return "Thunderstorms"
        case 96, 99: return "Thunderstorms with Hail"
        default: return "Unknown"
        }
    }

    private static func conditionNameZh(_ code: Int) -> String {
        switch code {
        case 0: return "晴"
        case 1: return "晴间多云"
        case 2: return "多云"
        case 3: return "阴"
        case 45, 48: return "雾"
        case 51, 53, 55: return "毛毛雨"
        case 56, 57: return "冻毛毛雨"
        case 61: return "小雨"
        case 63: return "中雨"
        case 65: return "大雨"
        case 66, 67: return "冻雨"
        case 71: return "小雪"
        case 73: return "中雪"
        case 75: return "大雪"
        case 77: return "雪粒"
        case 80, 81, 82: return "阵雨"
        case 85, 86: return "阵雪"
        case 95: return "雷阵雨"
        case 96, 99: return "雷阵雨伴冰雹"
        default: return "天气未知"
        }
    }

    // MARK: - Output

    private static func envelope(action: String,
                                 data: [String: Any]) -> [String: Any] {
        ["ok": true, "tool": "apple-weather", "action": action,
         "data": data, "timestamp": isoNow()]
    }

    private static func emit(_ fd: Int32, _ body: [String: Any],
                             compact: Bool, quiet: Bool) {
        // quiet: data only on success, error only on failure (Minis shape).
        let payload: Any = quiet ? (body["data"] ?? body["error"] ?? body)
                                 : body
        var options: JSONSerialization.WritingOptions = [.sortedKeys]
        if !compact { options.insert(.prettyPrinted) }
        guard let data = try? JSONSerialization.data(
                withJSONObject: payload, options: options) else {
            writeAll(fd, "{\"ok\":false,\"error\":{\"code\":\"internal_error\","
                         + "\"message\":\"JSON 序列化失败\"}}\n")
            return
        }
        writeAll(fd, data)
        writeAll(fd, "\n")
    }

    private static func writeAll(_ fd: Int32, _ string: String) {
        writeAll(fd, Data(string.utf8))
    }

    private static func writeAll(_ fd: Int32, _ data: Data) {
        guard fd >= 0 else { return }
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < data.count {
                let written = Darwin.write(fd, base + offset,
                                           data.count - offset)
                if written <= 0 {
                    if errno == EINTR { continue }
                    break
                }
                offset += written
            }
        }
    }

    private static func isoNow() -> String {
        ISO8601DateFormatter().string(from: Date())
    }

    private static let helpText = """
    apple-weather - Query weather data (CoreLocation + Open-Meteo)

    USAGE:
      apple-weather [command] [place] [options]

    COMMANDS:
      current    Current weather conditions (default when no command given)
      hourly     Hourly forecast
      minute     Precipitation for the next hour (15-minute granularity)
      daily      Daily forecast
      alerts     Weather alerts (not provided by this data source)
      report     Combined report (current + hourly + daily)

    OPTIONS:
      --help, -h          Show this help message
      --compact           Minimize JSON output
      -q, --quiet         Output only data field
      --place <name>      Place name to geocode (or bare positional, e.g. 深圳)
      --lat <latitude>    Location latitude (default: current location)
      --lng <longitude>   Location longitude
      --hours <N>         Number of hourly forecasts (default: 24)
      --minutes <N>       Minutes of precipitation outlook (default: 60)
      --days <N>          Number of daily forecasts (default: 7)

    FIELD NOTES:
      precip_chance is a PROBABILITY (0-1), not an amount. For how much rain
      is expected, use precip_amount_mm (per forecast interval), present on
      `hourly` and `daily`. humidity and cloud_cover are 0-1 fractions.
      current.summary_zh is a ready-to-relay Chinese one-liner.
      Data source is Open-Meteo (not WeatherKit); alerts are unavailable
      and minute data is 15-minute granularity — both say so in-band.

    EXAMPLES:
      apple-weather                  (current location, same as: current)
      apple-weather 深圳
      apple-weather hourly --hours 12 --compact -q
      apple-weather minute                 (is it about to rain?)
      apple-weather report --lat 22.5431 --lng 114.0579
      apple-weather daily --days 10

    """
}
