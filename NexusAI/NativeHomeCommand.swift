// NativeHomeCommand.swift
// Desire — `apple-home` native tool (Batch A, group 3).
// Coordinator registers this handler as "apple-home" and also under the
// Minis-compatible alias "apple-homekit"; envelope tool name stays
// "apple-home".
//
// ENTITLEMENT VERDICT (free-profile sideload): HomeKit requires the
// com.apple.developer.homekit capability entitlement, which only a paid
// Apple Developer Program account can provision. This file compiles with
// NO entitlement in project.yml. Without it, HMHomeManager typically
// loads with zero homes (and may never prompt), which is indistinguishable
// from "user has no HomeKit home" or "permission denied" — so the empty
// case exits 3 and says all three possibilities plainly instead of
// pretending the home is empty. Requires NSHomeKitUsageDescription in
// Info.plist (coordinator owns plist/project.yml).
//
// Threading: HMHomeManager loads homes asynchronously and its delegate
// callbacks arrive on the main queue. The manager+waiter are retained
// statically for the whole wait; the tool thread blocks in
// NativeToolSupport.awaitValue under a 20 s deadline. Nothing blocks main.

import Foundation
import HomeKit

@objc public final class NativeHomeCommand: NSObject {

    private static let tool = "apple-home"

    private static let entitlementNote =
        "HomeKit 需要能力授权（com.apple.developer.homekit），"
        + "免费开发者账号的侧载签名无法携带该 entitlement，"
        + "需付费 Apple Developer Program 账号重新签名后才能访问家庭配件。"

    /// Retained across the bounded wait (and past a timeout, so a late
    /// delegate callback can never land on a deallocated object).
    private static var retainedWaiter: HomeWaiter?

    @objc public static func run(arguments: [String],
                                 stdoutFd: Int32,
                                 stderrFd: Int32) -> Int32 {
        let deadline = Date().addingTimeInterval(20)
        let args = NativeToolSupport.parse(
            arguments,
            valueOptions: ["--id"],
            boolFlags: ["--on", "--off"])
        let action = args.positionals.first ?? "list"
        if let stop = NativeToolSupport.preamble(
            tool: tool, action: action, args: args,
            stdoutFd: stdoutFd, stderrFd: stderrFd, helpText: helpText) {
            return stop
        }
        let valid: Set<String> = ["list", "get", "set"]
        guard valid.contains(action), args.positionals.count <= 1 else {
            return fail(action, stdoutFd, stderrFd, args,
                        .invalidArgs("未知子命令 '\(action)'。有效子命令：list、get、set。用 --help 查看详情。"),
                        help: true)
        }
        var targetID: UUID? = nil
        if action == "get" || action == "set" {
            guard let raw = args.value("--id"), let uuid = UUID(uuidString: raw) else {
                return fail(action, stdoutFd, stderrFd, args,
                            .invalidArgs("\(action) 需要 --id <UUID>（先用 apple-home list 查配件 id）。"))
            }
            targetID = uuid
        }
        if action == "set" {
            let on = args.flags.contains("--on")
            let off = args.flags.contains("--off")
            guard on != off else {
                return fail(action, stdoutFd, stderrFd, args,
                            .invalidArgs("set 需要 --on 或 --off（二选一）。"))
            }
        }

        let homes: [HMHome]
        switch loadHomes(deadline: deadline) {
        case .failure(let error):
            return fail(action, stdoutFd, stderrFd, args, error)
        case .success(let loaded):
            homes = loaded
        }
        guard !homes.isEmpty else {
            return fail(action, stdoutFd, stderrFd, args,
                        .unavailable("没有读到任何 HomeKit 家庭。可能是：本机未设置家庭、"
                                     + "HomeKit 权限未授予，或当前签名缺少 HomeKit entitlement。"
                                     + entitlementNote))
        }

        switch action {
        case "list":
            let shaped = homes.map(shapeHome)
            let accessoryCount = homes.reduce(0) { $0 + $1.accessories.count }
            let reachable = homes.reduce(0) {
                $0 + $1.accessories.filter(\.isReachable).count
            }
            let data: [String: Any] = [
                "homes": shaped,
                "home_count": homes.count,
                "accessory_count": accessoryCount,
                "summary_zh": "共 \(homes.count) 个家庭、\(accessoryCount) 个配件（\(reachable) 个在线）。",
            ]
            return NativeToolSupport.succeed(tool: tool, action: action,
                                      stdoutFd: stdoutFd, data: data, args: args)
        case "get":
            guard let found = find(id: targetID!, in: homes) else {
                return fail(action, stdoutFd, stderrFd, args,
                            .notFound("找不到 id 为 \(targetID!.uuidString) 的家庭或配件。用 apple-home list 核对。"))
            }
            return NativeToolSupport.succeed(tool: tool, action: action,
                                      stdoutFd: stdoutFd, data: found, args: args)
        default: // set
            return setPower(id: targetID!, on: args.flags.contains("--on"),
                            homes: homes, deadline: deadline,
                            stdoutFd: stdoutFd, stderrFd: stderrFd, args: args)
        }
    }

    // MARK: - Loading homes (async delegate, bounded)

    private final class HomeWaiter: NSObject, HMHomeManagerDelegate {
        var manager: HMHomeManager?
        private var completion: (([HMHome]) -> Void)?
        private var finished = false

        func start(completion: @escaping ([HMHome]) -> Void) {
            self.completion = completion
            // HMHomeManager must be created on a runloop thread; main is
            // the reliable one. First use may show the system permission
            // prompt while the tool thread waits.
            DispatchQueue.main.async { [self] in
                let manager = HMHomeManager()
                self.manager = manager
                manager.delegate = self
                // If homes were already loaded synchronously, the delegate
                // may still fire; the finished flag dedupes either path.
                if !manager.homes.isEmpty {
                    finish(manager.homes)
                }
            }
        }

        func homeManagerDidUpdateHomes(_ manager: HMHomeManager) {
            finish(manager.homes)
        }

        private func finish(_ homes: [HMHome]) {
            guard !finished else { return }
            finished = true
            completion?(homes)
            completion = nil
        }
    }

    private static func loadHomes(
        deadline: Date
    ) -> Result<[HMHome], NativeToolSupport.CommandError> {
        let waiter = HomeWaiter()
        retainedWaiter = waiter
        let homes: [HMHome]? = NativeToolSupport.awaitValue(deadline: deadline) { done in
            waiter.start(completion: done)
        }
        guard let homes else {
            return .failure(.timeout(
                "读取 HomeKit 家庭超时（20 秒）。若系统弹出了 HomeKit 授权窗，"
                + "请确认后重试；若一直超时，可能是当前签名缺少 HomeKit entitlement。"
                + entitlementNote))
        }
        return .success(homes)
    }

    // MARK: - Shaping

    private static func shapeHome(_ home: HMHome) -> [String: Any] {
        [
            "id": home.uniqueIdentifier.uuidString,
            "name": home.name,
            "is_primary": home.isPrimary,
            "rooms": home.rooms.map {
                ["id": $0.uniqueIdentifier.uuidString, "name": $0.name]
            },
            "accessories": home.accessories.map(shapeAccessory),
        ]
    }

    private static func shapeAccessory(_ accessory: HMAccessory) -> [String: Any] {
        var out: [String: Any] = [
            "id": accessory.uniqueIdentifier.uuidString,
            "name": accessory.name,
            "reachable": accessory.isReachable,
            "category": accessory.category.categoryType,
            "services": accessory.services.map(shapeService),
        ]
        if let room = accessory.room {
            out["room"] = room.name
            out["room_id"] = room.uniqueIdentifier.uuidString
        }
        if let manufacturer = accessory.manufacturer {
            out["manufacturer"] = manufacturer
        }
        if let model = accessory.model {
            out["model"] = model
        }
        if let power = powerCharacteristic(of: accessory),
           let value = power.value as? Bool {
            out["power_on"] = value
        }
        return out
    }

    private static func shapeService(_ service: HMService) -> [String: Any] {
        [
            "id": service.uniqueIdentifier.uuidString,
            "name": service.name,
            "type": service.serviceType,
            "characteristic_count": service.characteristics.count,
            "has_power": service.characteristics.contains {
                $0.characteristicType == HMCharacteristicTypePowerState
            },
        ]
    }

    /// get --id matches a home first, then an accessory in any home.
    private static func find(id: UUID, in homes: [HMHome]) -> [String: Any]? {
        if let home = homes.first(where: { $0.uniqueIdentifier == id }) {
            var data = shapeHome(home)
            data["kind"] = "home"
            data["summary_zh"] = "家庭「\(home.name)」：\(home.rooms.count) 个房间、"
                + "\(home.accessories.count) 个配件。"
            return data
        }
        for home in homes {
            if let accessory = home.accessories.first(
                where: { $0.uniqueIdentifier == id }) {
                var data = shapeAccessory(accessory)
                data["kind"] = "accessory"
                data["home"] = home.name
                let power = (data["power_on"] as? Bool).map {
                    $0 ? "，当前开启" : "，当前关闭"
                } ?? ""
                data["summary_zh"] = "配件「\(accessory.name)」"
                    + (accessory.isReachable ? "在线" : "离线") + power + "。"
                return data
            }
        }
        return nil
    }

    // MARK: - set --on/--off

    private static func powerCharacteristic(
        of accessory: HMAccessory
    ) -> HMCharacteristic? {
        for service in accessory.services {
            if let characteristic = service.characteristics.first(where: {
                $0.characteristicType == HMCharacteristicTypePowerState
            }) {
                return characteristic
            }
        }
        return nil
    }

    private static func setPower(id: UUID, on: Bool, homes: [HMHome],
                                 deadline: Date, stdoutFd: Int32,
                                 stderrFd: Int32,
                                 args: NativeToolSupport.Args) -> Int32 {
        var target: HMAccessory? = nil
        for home in homes {
            if let accessory = home.accessories.first(
                where: { $0.uniqueIdentifier == id }) {
                target = accessory
                break
            }
        }
        guard let accessory = target else {
            return fail("set", stdoutFd, stderrFd, args,
                        .notFound("找不到 id 为 \(id.uuidString) 的配件。用 apple-home list 核对。"))
        }
        guard accessory.isReachable else {
            return fail("set", stdoutFd, stderrFd, args,
                        .failed("配件「\(accessory.name)」当前离线（不可达），无法写入开关状态。"))
        }
        guard let characteristic = powerCharacteristic(of: accessory) else {
            return fail("set", stdoutFd, stderrFd, args,
                        .failed("配件「\(accessory.name)」没有电源开关特征（power state），不支持 --on/--off。"))
        }
        let outcome: Result<Void, Error>? =
            NativeToolSupport.awaitValue(deadline: deadline) { done in
                characteristic.writeValue(on) { error in
                    if let error {
                        done(.failure(error))
                    } else {
                        done(.success(()))
                    }
                }
            }
        guard let outcome else {
            return fail("set", stdoutFd, stderrFd, args,
                        .timeout("写入「\(accessory.name)」开关状态超时（20 秒总时限）。"))
        }
        switch outcome {
        case .failure(let error):
            return fail("set", stdoutFd, stderrFd, args,
                        .failed("写入「\(accessory.name)」失败：\(error.localizedDescription)"))
        case .success:
            let data: [String: Any] = [
                "id": accessory.uniqueIdentifier.uuidString,
                "name": accessory.name,
                "power_on": on,
                "summary_zh": "已\(on ? "打开" : "关闭")「\(accessory.name)」。",
            ]
            return NativeToolSupport.succeed(tool: tool, action: "set",
                                      stdoutFd: stdoutFd, data: data, args: args)
        }
    }

    // MARK: - Helpers

    private static func fail(_ action: String, _ stdoutFd: Int32,
                             _ stderrFd: Int32, _ args: NativeToolSupport.Args,
                             _ error: NativeToolSupport.CommandError,
                             help: Bool = false) -> Int32 {
        NativeToolSupport.fail(tool: tool, action: action, stdoutFd: stdoutFd,
                        stderrFd: stderrFd, error: error, args: args,
                        helpText: help ? helpText : nil)
    }

    private static let helpText = """
    apple-home - List and control HomeKit accessories
    (also registered as apple-homekit)

    USAGE:
      apple-home [command] [options]

    COMMANDS:
      list    Homes, rooms and accessories (default)
      get     One home or accessory by --id
      set     Turn an accessory on/off via its power characteristic

    OPTIONS:
      --help, -h      Show this help message
      --compact       Minimize JSON output
      -q, --quiet     Output only data field
      --id <UUID>     Home/accessory id from `list` (get/set)
      --on / --off    Desired power state (set, exactly one)

    NOTES:
      HomeKit needs a paid-account capability entitlement; on a
      free-profile sideload no homes can be read and this command exits 3
      with an explanation (empty also covers no-home / permission-denied,
      which HomeKit does not distinguish). summary_zh is a ready-to-relay
      Chinese one-liner.

    EXAMPLES:
      apple-home
      apple-home list --compact -q
      apple-home get --id <UUID>
      apple-home set --id <UUID> --off

    """
}
