// NativeMapsCommand.swift
// Desire — `apple-maps` native tool (Batch A).
//
// CLI/JSON conventions mirror Open Minis' apple-maps (subcommands
// search/geocode/reverse/directions, --near/--lat/--lng/--from/--to/
// --mode/--limit/--compact/-q, JSON envelope on stdout, help on stderr,
// exit codes 0/1/2/3/4). Original implementation on MapKit +
// CLGeocoder; no Minis source is reproduced. No location permission is
// needed: search/geocode/directions work on explicit places/coords.
//
// Threading: run(arguments:stdoutFd:stderrFd:) blocks the tool thread and cannot be killed by cancellation, so every MapKit /
// geocoder callback is awaited with a bounded slice of the 25 s total
// deadline, and in-flight searches are cancelled on timeout. Network
// failures are exit 4; "no such place" is exit 1 — never fake results.

import CoreLocation
import Foundation
import MapKit

@objc public final class NativeMapsCommand: NSObject {

    private static let tool = "apple-maps"
    private typealias CommandError = NativeToolSupport.CommandError

    @objc public static func run(arguments: [String],
                                 stdoutFd: Int32,
                                 stderrFd: Int32) -> Int32 {
        let deadline = Date().addingTimeInterval(25)
        let args = NativeToolSupport.parse(
            arguments,
            valueOptions: ["--near", "--limit", "--lat", "--lng", "--lon",
                           "--from", "--to", "--mode", "--query"])
        let subcommands: Set<String> = ["search", "geocode", "reverse",
                                        "directions", "route"]
        var action = "search"
        var rest = args.positionals
        if let first = rest.first {
            if subcommands.contains(first) {
                action = first == "route" ? "directions" : first
                rest.removeFirst()
            } else if !args.help {
                // Bare place name reads naturally as a search.
                action = "search"
            }
        }
        if let stop = NativeToolSupport.preamble(
            tool: tool, action: action, args: args, stdoutFd: stdoutFd,
            stderrFd: stderrFd, helpText: helpText) {
            return stop
        }
        do {
            let data: [String: Any]
            switch action {
            case "geocode":
                let place = args.value("--query")
                    ?? rest.joined(separator: " ")
                data = try geocode(place: place, deadline: deadline)
            case "reverse":
                data = try reverse(args: args, deadline: deadline)
            case "directions":
                data = try directions(args: args, deadline: deadline)
            default:
                let query = args.value("--query")
                    ?? rest.joined(separator: " ")
                data = try search(query: query, args: args,
                                  deadline: deadline)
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

    // MARK: - search (MKLocalSearch)

    private static func search(query: String, args: NativeToolSupport.Args,
                               deadline: Date) throws -> [String: Any] {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else {
            throw CommandError.invalidArgs(
                "search 需要查询词，如 apple-maps search 咖啡 --near 22.54,114.05。")
        }
        var near: CLLocationCoordinate2D? = nil
        if let nearArg = args.value("--near") {
            guard let parsed = parseCoordinate(nearArg) else {
                throw CommandError.invalidArgs(
                    "--near 需为 '纬度,经度'，如 22.5431,114.0579。")
            }
            near = parsed
        }
        let limit = min(max(args.intValue("--limit", default: 10), 1), 25)
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = trimmed
        request.resultTypes = [.pointOfInterest, .address]
        if let near {
            request.region = MKCoordinateRegion(
                center: near,
                span: MKCoordinateSpan(latitudeDelta: 0.1,
                                       longitudeDelta: 0.1))
        }
        let search = MKLocalSearch(request: request)
        typealias Outcome = Result<[MKMapItem], CommandError>
        let outcome = NativeToolSupport.awaitValue(deadline: deadline) {
            (done: @escaping (Outcome) -> Void) in
            search.start { response, error in
                if let error {
                    done(.failure(mapError(error, context: "地点搜索")))
                } else {
                    done(.success(response?.mapItems ?? []))
                }
            }
        }
        guard let outcome else {
            search.cancel()
            throw CommandError.timeout("地点搜索超时。稍后重试。")
        }
        let items = try outcome.get()
        let shown = Array(items.prefix(limit))
        let results: [[String: Any]] = shown.map { item in
            var dict = placemarkDict(item.placemark)
            dict["name"] = item.name ?? dict["name"] ?? NSNull()
            if let phone = item.phoneNumber { dict["phone"] = phone }
            if let category = item.pointOfInterestCategory {
                dict["category"] = category.rawValue
            }
            if let near {
                let here = CLLocation(latitude: near.latitude,
                                      longitude: near.longitude)
                let there = CLLocation(
                    latitude: item.placemark.coordinate.latitude,
                    longitude: item.placemark.coordinate.longitude)
                dict["distance_m"] = here.distance(from: there)
            }
            return dict
        }
        let names = results.prefix(3)
            .compactMap { $0["name"] as? String }
            .joined(separator: "、")
        return [
            "results": results,
            "count": results.count,
            "query": trimmed,
            "summary_zh": results.isEmpty
                ? "没有找到与「\(trimmed)」匹配的地点。"
                : "找到 \(results.count) 个地点：\(names)\(results.count > 3 ? " 等" : "")。",
        ]
    }

    // MARK: - geocode / reverse (CLGeocoder)

    private static func geocode(place: String,
                                deadline: Date) throws -> [String: Any] {
        let trimmed = place.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else {
            throw CommandError.invalidArgs(
                "geocode 需要地名，如 apple-maps geocode 深圳北站。")
        }
        let marks = try geocodeAddress(trimmed, deadline: deadline)
        let results = marks.prefix(5).map(placemarkDict)
        guard let first = results.first else {
            throw CommandError.notFound("找不到地名「\(trimmed)」。换个写法试试。")
        }
        return [
            "results": Array(results),
            "count": results.count,
            "query": trimmed,
            "latitude": first["latitude"] ?? NSNull(),
            "longitude": first["longitude"] ?? NSNull(),
            "summary_zh": "「\(trimmed)」位于 \(first["address"] as? String ?? "未知地址")"
                + "（\(first["latitude"] ?? "?"), \(first["longitude"] ?? "?")）。",
        ]
    }

    private static func reverse(args: NativeToolSupport.Args,
                                deadline: Date) throws -> [String: Any] {
        guard let lat = args.doubleValue("--lat"),
              let lng = args.doubleValue("--lng", "--lon") else {
            throw CommandError.invalidArgs(
                "reverse 需要 --lat <纬度> --lng <经度>。")
        }
        guard (-90...90).contains(lat), (-180...180).contains(lng) else {
            throw CommandError.invalidArgs("纬度需在 -90…90、经度需在 -180…180。")
        }
        let location = CLLocation(latitude: lat, longitude: lng)
        let marks = try reverseGeocode(location, deadline: deadline)
        guard let mark = marks.first else {
            throw CommandError.notFound(
                "坐标 (\(lat), \(lng)) 没有对应的地名信息（可能在海上或无人区）。")
        }
        var data = placemarkDict(mark)
        data["summary_zh"] =
            "坐标 (\(lat), \(lng)) 位于 \(data["address"] as? String ?? "未知地址")。"
        return data
    }

    private static func geocodeAddress(
        _ place: String, deadline: Date) throws -> [CLPlacemark] {
        let geocoder = CLGeocoder()
        typealias Outcome = Result<[CLPlacemark], CommandError>
        let outcome = NativeToolSupport.awaitValue(deadline: deadline) {
            (done: @escaping (Outcome) -> Void) in
            geocoder.geocodeAddressString(place) { marks, error in
                if let error {
                    done(.failure(geocodeError(error, place: place)))
                } else {
                    done(.success(marks ?? []))
                }
            }
        }
        guard let outcome else {
            geocoder.cancelGeocode()
            throw CommandError.timeout("地名解析超时。稍后重试。")
        }
        return try outcome.get()
    }

    private static func reverseGeocode(
        _ location: CLLocation, deadline: Date) throws -> [CLPlacemark] {
        let geocoder = CLGeocoder()
        typealias Outcome = Result<[CLPlacemark], CommandError>
        let outcome = NativeToolSupport.awaitValue(deadline: deadline) {
            (done: @escaping (Outcome) -> Void) in
            geocoder.reverseGeocodeLocation(location) { marks, error in
                if let error {
                    done(.failure(geocodeError(error, place: nil)))
                } else {
                    done(.success(marks ?? []))
                }
            }
        }
        guard let outcome else {
            geocoder.cancelGeocode()
            throw CommandError.timeout("坐标解析超时。稍后重试。")
        }
        return try outcome.get()
    }

    // MARK: - directions (MKDirections)

    private static func directions(args: NativeToolSupport.Args,
                                   deadline: Date) throws -> [String: Any] {
        guard let fromArg = args.value("--from"), !fromArg.isEmpty,
              let toArg = args.value("--to"), !toArg.isEmpty else {
            throw CommandError.invalidArgs(
                "directions 需要 --from <起点> --to <终点>（地名或 '纬度,经度'）。")
        }
        let modeName = (args.value("--mode") ?? "driving").lowercased()
        let transport: MKDirectionsTransportType
        let modeZh: String
        switch modeName {
        case "driving", "car": transport = .automobile; modeZh = "驾车"
        case "walking", "walk": transport = .walking; modeZh = "步行"
        case "transit": transport = .transit; modeZh = "公交"
        default:
            throw CommandError.invalidArgs(
                "--mode 需为 driving / walking / transit。")
        }
        let source = try resolveEndpoint(fromArg, deadline: deadline)
        let destination = try resolveEndpoint(toArg, deadline: deadline)

        let request = MKDirections.Request()
        request.source = source
        request.destination = destination
        request.transportType = transport
        request.requestsAlternateRoutes = true
        let directions = MKDirections(request: request)
        typealias Outcome = Result<MKDirections.Response, CommandError>
        let outcome = NativeToolSupport.awaitValue(deadline: deadline) {
            (done: @escaping (Outcome) -> Void) in
            directions.calculate { response, error in
                if let error {
                    done(.failure(mapError(error, context: "路线规划")))
                } else if let response {
                    done(.success(response))
                } else {
                    done(.failure(.failed("路线规划没有返回结果。")))
                }
            }
        }
        guard let outcome else {
            directions.cancel()
            throw CommandError.timeout("路线规划超时。稍后重试。")
        }
        let response = try outcome.get()
        guard let route = response.routes.first else {
            throw CommandError.notFound(
                "从「\(fromArg)」到「\(toArg)」没有可用的\(modeZh)路线。")
        }
        let stepCap = 30
        let steps: [[String: Any]] = route.steps.prefix(stepCap).map {
            ["instruction": $0.instructions, "distance_m": $0.distance]
        }
        let minutes = Int((route.expectedTravelTime / 60).rounded())
        let km = route.distance / 1_000
        return [
            "from": endpointDict(source, label: fromArg),
            "to": endpointDict(destination, label: toArg),
            "mode": modeName,
            "distance_m": route.distance,
            "duration_s": route.expectedTravelTime,
            "route_name": route.name,
            "steps": steps,
            "steps_count": route.steps.count,
            "steps_truncated": route.steps.count > stepCap,
            "alternate_routes": max(0, response.routes.count - 1),
            "summary_zh": String(
                format: "从「%@」到「%@」%@约 %.1f 公里，预计 %d 分钟。",
                fromArg, toArg, modeZh, km, minutes),
        ]
    }

    /// "lat,lng" parses directly; anything else is geocoded.
    private static func resolveEndpoint(_ text: String,
                                        deadline: Date) throws -> MKMapItem {
        if let coordinate = parseCoordinate(text) {
            return MKMapItem(placemark: MKPlacemark(coordinate: coordinate))
        }
        let marks = try geocodeAddress(text, deadline: deadline)
        guard let mark = marks.first else {
            throw CommandError.notFound("找不到地点「\(text)」。换个写法试试。")
        }
        return MKMapItem(placemark: MKPlacemark(placemark: mark))
    }

    private static func endpointDict(_ item: MKMapItem,
                                     label: String) -> [String: Any] {
        [
            "label": label,
            "name": item.name ?? NSNull(),
            "latitude": item.placemark.coordinate.latitude,
            "longitude": item.placemark.coordinate.longitude,
            "address": addressString(item.placemark) ?? NSNull(),
        ]
    }

    // MARK: - Shaping / errors / helpers

    private static func placemarkDict(_ mark: CLPlacemark) -> [String: Any] {
        [
            "name": mark.name ?? NSNull(),
            "address": addressString(mark) ?? NSNull(),
            "latitude": mark.location?.coordinate.latitude ?? NSNull(),
            "longitude": mark.location?.coordinate.longitude ?? NSNull(),
            "locality": mark.locality ?? NSNull(),
            "administrative_area": mark.administrativeArea ?? NSNull(),
            "country": mark.country ?? NSNull(),
            "postal_code": mark.postalCode ?? NSNull(),
        ]
    }

    private static func addressString(_ mark: CLPlacemark) -> String? {
        let parts = [mark.country, mark.administrativeArea, mark.locality,
                     mark.subLocality, mark.thoroughfare,
                     mark.subThoroughfare]
            .compactMap { $0 }
        var seen = Set<String>()
        let joined = parts.filter { seen.insert($0).inserted }
            .joined(separator: " ")
        return joined.isEmpty ? nil : joined
    }

    private static func parseCoordinate(
        _ text: String) -> CLLocationCoordinate2D? {
        let parts = text.split(separator: ",")
        guard parts.count == 2,
              let lat = Double(parts[0].trimmingCharacters(in: .whitespaces)),
              let lng = Double(parts[1].trimmingCharacters(in: .whitespaces)),
              (-90...90).contains(lat), (-180...180).contains(lng)
        else { return nil }
        return CLLocationCoordinate2D(latitude: lat, longitude: lng)
    }

    private static func geocodeError(_ error: Error,
                                     place: String?) -> CommandError {
        if let clError = error as? CLError {
            switch clError.code {
            case .geocodeFoundNoResult:
                return .notFound(place.map { "找不到地名「\($0)」。换个写法试试。" }
                                 ?? "该坐标没有对应的地名信息。")
            case .network:
                return CommandError("network", 4,
                                    "地名解析需要网络，当前网络不可用。")
            case .geocodeFoundPartialResult:
                return .notFound("地名信息不完整，无法精确定位。补充城市名再试。")
            default:
                break
            }
        }
        return CommandError("network", 4,
                            "地名解析失败：\(error.localizedDescription)")
    }

    private static func mapError(_ error: Error,
                                 context: String) -> CommandError {
        if let mkError = error as? MKError {
            switch mkError.code {
            case .placemarkNotFound, .directionsNotFound:
                return .notFound("\(context)：找不到对应地点或路线。")
            case .loadingThrottled:
                return CommandError("network", 4,
                                    "\(context)请求过于频繁被限流，稍后再试。")
            default:
                break
            }
        }
        return CommandError("network", 4,
                            "\(context)失败：\(error.localizedDescription)")
    }

    private static let helpText = """
    apple-maps - Place search, geocoding and directions (MapKit)

    USAGE:
      apple-maps [command] [options]

    COMMANDS:
      search <query>   Search places (default; bare query also works)
      geocode <place>  Place name -> coordinates
      reverse          Coordinates -> place (--lat/--lng)
      directions       Route between --from and --to

    OPTIONS:
      --help, -h          Show this help message
      --compact           Minimize JSON output
      -q, --quiet         Output only data field
      --near <lat,lng>    search: bias results near this coordinate
      --limit <N>         search: max results (default: 10, max: 25)
      --lat <latitude>    reverse: latitude
      --lng <longitude>   reverse: longitude
      --from <place>      directions: start (place name or 'lat,lng')
      --to <place>        directions: destination (place or 'lat,lng')
      --mode <mode>       directions: driving (default) | walking | transit

    NOTES:
      No location permission needed — everything works on explicit
      places/coordinates. directions returns distance_m, duration_s
      and up to 30 steps. Transit routing is not available in every
      region; when MapKit cannot route it, the error says so instead
      of inventing a route.

    EXAMPLES:
      apple-maps search 咖啡 --near 22.5431,114.0579
      apple-maps geocode 深圳北站
      apple-maps reverse --lat 22.5431 --lng 114.0579
      apple-maps directions --from 深圳北站 --to 宝安机场 --mode driving

    """
}
