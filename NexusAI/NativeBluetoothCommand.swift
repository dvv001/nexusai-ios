// NativeBluetoothCommand.swift
// Desire — `apple-bluetooth` native tool (Batch A).
//
// CLI/JSON conventions mirror Open Minis' apple-bluetooth (state/scan
// subcommands, peripherals with name/identifier/rssi, JSON envelope,
// --help on stderr, exit codes 0/1/2/3/4); original code, no Minis source
// reproduced. Scope is deliberately read-only: state + scan, NO
// connecting/pairing/writing.
//
// Threading/deadline: run(...) blocks the tool thread. The
// CBCentralManager is created on the main queue (which is also what
// triggers the Bluetooth permission prompt on first use, given
// NSBluetoothAlwaysUsageDescription) and delivers delegate callbacks
// there; the tool thread polls a lock-protected snapshot. Total deadline
// = --seconds (clamped 1-15, default 5) + 10 s. Scanning is always
// stopped before returning, on every path.
//
// Permission: unauthorized -> exit 3 with Chinese guidance. Powered-off /
// unsupported are reported as data for `state` (that IS the answer) and
// as exit 3 for `scan` (cannot scan).

import CoreBluetooth
import Foundation

@objc public final class NativeBluetoothCommand: NSObject {

    private static let tool = "apple-bluetooth"

    /// Keeps the most recent scanner (and its CBCentralManager) alive past
    /// a timeout return so late delegate callbacks stay safe. Replaced on
    /// the next invocation; commands are serial.
    private static var retainedScanner: Scanner?

    private final class Scanner: NSObject, CBCentralManagerDelegate {
        private let lock = NSLock()
        private var manager: CBCentralManager?
        private var state: CBManagerState = .unknown
        private var found: [UUID: [String: Any]] = [:]

        func start() {
            DispatchQueue.main.async { [self] in
                // Creation on the main queue surfaces the permission
                // prompt on first use; delegate callbacks land on main.
                manager = CBCentralManager(delegate: self,
                                           queue: .main,
                                           options: [
                    CBCentralManagerOptionShowPowerAlertKey: false,
                ])
            }
        }

        var currentState: CBManagerState {
            lock.lock(); defer { lock.unlock() }
            return state
        }

        var peripherals: [[String: Any]] {
            lock.lock(); defer { lock.unlock() }
            return found.values.sorted {
                (($0["rssi"] as? Int) ?? -999)
                    > (($1["rssi"] as? Int) ?? -999)
            }
        }

        func beginScan() {
            DispatchQueue.main.async { [self] in
                manager?.scanForPeripherals(
                    withServices: nil,
                    options: [CBCentralManagerScanOptionAllowDuplicatesKey:
                                false])
            }
        }

        func stopScan() {
            DispatchQueue.main.async { [self] in
                if manager?.isScanning == true { manager?.stopScan() }
            }
        }

        func centralManagerDidUpdateState(_ central: CBCentralManager) {
            lock.lock()
            state = central.state
            lock.unlock()
        }

        func centralManager(_ central: CBCentralManager,
                            didDiscover peripheral: CBPeripheral,
                            advertisementData: [String: Any],
                            rssi RSSI: NSNumber) {
            let advName = advertisementData[
                CBAdvertisementDataLocalNameKey] as? String
            var entry: [String: Any] = [
                "identifier": peripheral.identifier.uuidString,
                "rssi": RSSI.intValue,
            ]
            if let name = peripheral.name ?? advName {
                entry["name"] = name
            }
            if let connectable = advertisementData[
                CBAdvertisementDataIsConnectable] as? Bool {
                entry["connectable"] = connectable
            }
            lock.lock()
            // Dedupe by identifier; keep the strongest reading seen.
            if let existing = found[peripheral.identifier],
               let oldRSSI = existing["rssi"] as? Int,
               oldRSSI >= RSSI.intValue,
               existing["name"] != nil {
                lock.unlock()
                return
            }
            found[peripheral.identifier] = entry
            lock.unlock()
        }
    }

    @objc public static func run(arguments: [String],
                                 stdoutFd: Int32,
                                 stderrFd: Int32) -> Int32 {
        let args = NativeToolSupport.parse(arguments,
                                    valueOptions: ["--seconds"])
        let action = args.positionals.first == "scan" ? "scan" : "state"
        if let stop = NativeToolSupport.preamble(tool: tool, action: action,
                                          args: args, stdoutFd: stdoutFd,
                                          stderrFd: stderrFd,
                                          helpText: helpText) {
            return stop
        }
        func fail(_ error: NativeToolSupport.CommandError,
                  help: Bool = false) -> Int32 {
            NativeToolSupport.fail(tool: tool, action: action, stdoutFd: stdoutFd,
                            stderrFd: stderrFd, error: error, args: args,
                            helpText: help ? helpText : nil)
        }
        var rest = args.positionals
        if rest.first == "state" || rest.first == "scan" {
            rest.removeFirst()
        }
        guard rest.isEmpty else {
            return fail(.invalidArgs(
                "未知参数 '\(rest[0])'。用法：apple-bluetooth [state] | apple-bluetooth scan [--seconds 5]"),
                help: true)
        }
        let seconds = min(max(args.intValue("--seconds", default: 5), 1),
                          15)
        let deadline = Date().addingTimeInterval(
            TimeInterval(action == "scan" ? seconds + 10 : 10))

        let scanner = Scanner()
        retainedScanner = scanner
        scanner.start()

        // Wait for the manager to leave .unknown (permission prompt on
        // first use can hold this up; bounded by the deadline).
        while scanner.currentState == .unknown, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.1)
        }
        let state = scanner.currentState
        if state == .unknown {
            return fail(.timeout(
                "蓝牙状态查询超时（可能正在等待蓝牙授权确认）。确认授权后重试。"))
        }
        if state == .unauthorized {
            return fail(.permissionDenied(
                "蓝牙权限未开启。请在 设置 > 隐私与安全性 > 蓝牙 中允许 Desire，然后重试。"))
        }

        if action == "state" {
            return NativeToolSupport.succeed(
                tool: tool, action: action, stdoutFd: stdoutFd,
                data: ["state": stateName(state),
                       "powered_on": state == .poweredOn,
                       "summary_zh": stateSummary(state)],
                args: args)
        }

        // scan
        guard state == .poweredOn else {
            return fail(.unavailable(
                "蓝牙当前不可扫描（状态：\(stateName(state))）。\(stateSummary(state))"))
        }
        scanner.beginScan()
        let scanUntil = min(Date().addingTimeInterval(TimeInterval(seconds)),
                            deadline)
        while Date() < scanUntil {
            Thread.sleep(forTimeInterval: 0.1)
        }
        scanner.stopScan()

        let peripherals = Array(scanner.peripherals.prefix(50))
        let named = peripherals.compactMap { $0["name"] as? String }
        return NativeToolSupport.succeed(
            tool: tool, action: action, stdoutFd: stdoutFd,
            data: ["state": stateName(state),
                   "powered_on": true,
                   "seconds": seconds,
                   "peripherals": peripherals,
                   "count": peripherals.count,
                   "summary_zh": peripherals.isEmpty
                       ? "扫描 \(seconds) 秒，未发现蓝牙外设。"
                       : "扫描 \(seconds) 秒，发现 \(peripherals.count) 个蓝牙外设"
                           + (named.isEmpty ? "。"
                              : "，包括：\(named.prefix(5).joined(separator: "、"))。")],
            args: args)
    }

    private static func stateName(_ state: CBManagerState) -> String {
        switch state {
        case .poweredOn: return "powered_on"
        case .poweredOff: return "powered_off"
        case .unauthorized: return "unauthorized"
        case .unsupported: return "unsupported"
        case .resetting: return "resetting"
        default: return "unknown"
        }
    }

    private static func stateSummary(_ state: CBManagerState) -> String {
        switch state {
        case .poweredOn: return "蓝牙已开启。"
        case .poweredOff: return "蓝牙已关闭，请在控制中心或设置里打开蓝牙。"
        case .unsupported: return "此设备不支持蓝牙低功耗（BLE）。"
        case .resetting: return "蓝牙正在重置，稍后重试。"
        case .unauthorized: return "蓝牙权限未开启。"
        default: return "蓝牙状态未知。"
        }
    }

    private static let helpText = """
    apple-bluetooth - Bluetooth state + BLE scan (read-only)

    USAGE:
      apple-bluetooth [state]
      apple-bluetooth scan [--seconds N]

    COMMANDS:
      state   Bluetooth manager state (default)
      scan    Scan for BLE peripherals (no connecting/pairing)

    OPTIONS:
      --help, -h        Show this help message
      --compact         Minimize JSON output
      -q, --quiet       Output only data field
      --seconds <N>     Scan length, 1-15 (default: 5)

    NOTES:
      First use prompts for Bluetooth permission. Scan results are
      deduplicated by identifier, strongest RSSI first, capped at 50.
      RSSI is in dBm (closer to 0 = stronger/nearer). This command never
      connects to or pairs with anything.

    EXAMPLES:
      apple-bluetooth
      apple-bluetooth scan --seconds 8 -q

    """
}
