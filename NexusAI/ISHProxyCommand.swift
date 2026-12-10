// ISHProxyCommand.swift
// NexusAI — `nexus-proxy` native offload command: upstream proxies,
// per-tag routing (shell / backup / default), and the embedded
// Tailscale node, all backed by the Go nethub entry (ISHProxySupport).
//
// Original code; Batch A conventions (envelope, --help on stderr,
// --compact / -q, exit codes 0/1/2/3/4, summary_zh). Passwords and the
// local entry's generated password are never echoed in output — status
// reports environment variable NAMES only.
//
// Effect timing, stated plainly in output: route changes apply to the
// nethub entry immediately, but guest shells pick up proxy environment
// variables when they start, so an already-running shell keeps its old
// environment until the next command/session spawn.

import Foundation

@objc public final class ISHProxyCommand: NSObject {

    private static let tool = "nexus-proxy"
    private static let subcommands = [
        "status", "set", "remove", "route", "test", "off", "tailscale",
    ]

    @objc public static func run(arguments: [String],
                                 stdoutFd: Int32,
                                 stderrFd: Int32) -> Int32 {
        let args = ISHOffload.parse(
            arguments,
            valueOptions: ["--id", "--type", "--host", "--port", "--user",
                           "--pass", "--name", "--bypass", "--shell",
                           "--default", "--backup", "--auth-key",
                           "--hostname"])
        var action = subcommands.contains(args.positionals.first ?? "")
            ? args.positionals[0] : "status"
        if action == "tailscale" {
            let sub = args.positionals.count > 1
                ? args.positionals[1] : "status"
            action = "tailscale_\(sub)"
        }
        if let stop = ISHOffload.preamble(tool: tool, action: action,
                                          args: args, stdoutFd: stdoutFd,
                                          stderrFd: stderrFd,
                                          helpText: helpText) {
            return stop
        }
        func fail(_ error: ISHOffload.CommandError,
                  help: Bool = false) -> Int32 {
            ISHOffload.fail(tool: tool, action: action, stdoutFd: stdoutFd,
                            stderrFd: stderrFd, error: error, args: args,
                            helpText: help ? helpText : nil)
        }
        func succeed(_ data: [String: Any]) -> Int32 {
            ISHOffload.succeed(tool: tool, action: action,
                               stdoutFd: stdoutFd, data: data, args: args)
        }
        if let first = args.positionals.first,
           !subcommands.contains(first) {
            return fail(.invalidArgs(
                "未知子命令「\(first)」。可用：\(subcommands.joined(separator: " / "))。"),
                help: true)
        }
        let maxPositionals = action.hasPrefix("tailscale") ? 2 : 1
        if args.positionals.count > maxPositionals {
            return fail(.invalidArgs(
                "多余的参数「\(args.positionals[maxPositionals])」。"),
                help: true)
        }

        do {
            switch action {
            case "status": return succeed(try status())
            case "set": return succeed(try set(args))
            case "remove": return succeed(try remove(args))
            case "route": return succeed(try route(args))
            case "test": return succeed(try test(args))
            case "off": return succeed(try off())
            case "tailscale_start":
                return succeed(try tailscaleStart(args))
            case "tailscale_status":
                return succeed(try tailscaleStatus())
            case "tailscale_stop":
                return succeed(try tailscaleStop())
            default:
                return fail(.invalidArgs(
                    "tailscale 子命令只能是 start / status / stop。"),
                    help: true)
            }
        } catch let error as ISHOffload.CommandError {
            return fail(error)
        } catch {
            return fail(.failed(error.localizedDescription))
        }
    }

    // MARK: - Shared output shapes (never any password)

    private static func settingsData(
        _ settings: ISHProxySupport.Settings) -> [String: Any] {
        [
            "routes": [
                "shell": settings.shellRoute,
                "backup": settings.backupRoute,
                "default": settings.defaultRoute,
            ],
            "proxies": settings.proxies.map { proxy in
                ["id": proxy.id, "name": proxy.name, "type": proxy.type,
                 "host": proxy.host, "port": proxy.port,
                 "username": proxy.username,
                 "bypass": proxy.bypass] as [String: Any]
            },
            "tailscale_enabled": settings.tailscaleEnabled,
            "hostname": settings.hostname,
        ]
    }

    /// Names only — values contain the entry password.
    private static func guestEnvNames() -> [String] {
        ISHProxySupport.guestEnvironment().map {
            String($0.split(separator: "=", maxSplits: 1).first ?? "")
        }
    }

    private static func requiredID(
        _ args: ISHOffload.Args) throws -> String {
        guard let id = args.value("--id"), !id.isEmpty else {
            throw ISHOffload.CommandError.invalidArgs("缺少 --id <代理 id>。")
        }
        return id
    }

    // MARK: - status

    private static func status() throws -> [String: Any] {
        let settings = ISHProxySupport.loadSettings()
        var data = settingsData(settings)
        // Best-effort live entry state; settings are reported regardless.
        if let net = try? ISHProxySupport.netStatus() {
            data["entry"] = [
                "listening": net["listening"] as? Bool ?? false,
                "addr": net["addr"] as? String ?? "",
                "http_addr": net["httpAddr"] as? String ?? "",
                "connections": (net["connections"] as? NSNumber)?
                    .intValue ?? 0,
                "failures": (net["failures"] as? NSNumber)?.intValue ?? 0,
            ]
        } else {
            data["entry"] = ["listening": false]
        }
        let envNames = guestEnvNames()
        data["guest_env"] = envNames
        data["summary_zh"] = settings.anyRouteActive
            ? "shell 路由 \(settings.shellRoute)，backup（网络盘）路由 \(settings.backupRoute)；"
                + "新开的 guest 命令会带 \(envNames.isEmpty ? "0" : "\(envNames.count)") 个代理环境变量。"
            : "全部直连，未启用代理。shell 与网络盘流量都不走代理。"
        return data
    }

    // MARK: - set / remove

    private static func set(_ args: ISHOffload.Args) throws
        -> [String: Any] {
        let id = try requiredID(args)
        guard ISHProxySupport.isValidID(id) else {
            throw ISHOffload.CommandError.invalidArgs(
                "id「\(id)」不合法：只能用字母、数字、- 和 _，最长 64 字。")
        }
        guard let type = args.value("--type")?.lowercased(),
              ISHProxySupport.supportedTypes.contains(type) else {
            throw ISHOffload.CommandError.invalidArgs(
                "缺少或不支持的 --type。可用：socks5 / http / https。")
        }
        guard let host = args.value("--host"), !host.isEmpty else {
            throw ISHOffload.CommandError.invalidArgs(
                "缺少 --host <代理服务器地址>。")
        }
        let port = args.intValue("--port", default: 0)
        guard (1...65535).contains(port) else {
            throw ISHOffload.CommandError.invalidArgs(
                "--port 必须是 1-65535 的整数。")
        }
        var settings = ISHProxySupport.loadSettings()
        let existing = settings.proxies.first { $0.id == id }
        let bypass = args.value("--bypass").map {
            $0.split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
        } ?? existing?.bypass ?? []
        let proxy = ISHProxySupport.ProxyEntry(
            id: id,
            name: args.value("--name") ?? existing?.name ?? id,
            type: type, host: host, port: port,
            username: args.value("--user") ?? existing?.username ?? "",
            bypass: bypass)
        // Password first (Keychain); omitting --pass on update keeps the
        // stored one, on first add it means "no password".
        var passwordNote = ""
        if let password = args.value("--pass") {
            try ISHProxySupport.setProxyPassword(id: id, password: password)
            passwordNote = "密码已存入钥匙串（经命令行传入，会留在 shell 历史里，建议事后清理）。"
        }
        settings.proxies.removeAll { $0.id == id }
        settings.proxies.append(proxy)
        settings.proxies.sort { $0.id < $1.id }
        ISHProxySupport.saveSettings(settings)
        // Refresh the entry so a changed upstream takes effect now.
        if settings.anyRouteActive || settings.tailscaleEnabled {
            _ = try ISHProxySupport.apply()
        }
        return [
            "proxy": ["id": proxy.id, "name": proxy.name,
                      "type": proxy.type, "host": proxy.host,
                      "port": proxy.port, "username": proxy.username,
                      "bypass": proxy.bypass] as [String: Any],
            "summary_zh": "已保存代理「\(id)」（\(type) \(host):\(port)）。"
                + passwordNote
                + "用 nexus-proxy test --id \(id) 测试，再用 route 指定谁走它。",
        ]
    }

    private static func remove(_ args: ISHOffload.Args) throws
        -> [String: Any] {
        let id = try requiredID(args)
        var settings = ISHProxySupport.loadSettings()
        guard settings.proxies.contains(where: { $0.id == id }) else {
            throw ISHOffload.CommandError.notFound(
                "没有 id 为「\(id)」的代理。")
        }
        settings.proxies.removeAll { $0.id == id }
        // Routes pointing at the removed proxy fall back to direct
        // rather than dangling.
        var reset: [String] = []
        if settings.shellRoute == "proxy:\(id)" {
            settings.shellRoute = "direct"; reset.append("shell")
        }
        if settings.backupRoute == "proxy:\(id)" {
            settings.backupRoute = "direct"; reset.append("backup")
        }
        if settings.defaultRoute == "proxy:\(id)" {
            settings.defaultRoute = "direct"; reset.append("default")
        }
        ISHProxySupport.saveSettings(settings)
        ISHProxySupport.deleteProxyPassword(id: id)
        _ = try ISHProxySupport.apply()
        return [
            "id": id,
            "removed": true,
            "routes_reset_to_direct": reset,
            "summary_zh": "已删除代理「\(id)」与钥匙串密码"
                + (reset.isEmpty ? "。"
                   : "；\(reset.joined(separator: "/")) 路由已改回直连。"),
        ]
    }

    // MARK: - route / off / test

    private static func route(_ args: ISHOffload.Args) throws
        -> [String: Any] {
        var settings = ISHProxySupport.loadSettings()
        var changed = false
        if let value = args.value("--shell") {
            settings.shellRoute = value; changed = true
        }
        if let value = args.value("--backup") {
            settings.backupRoute = value; changed = true
        }
        if let value = args.value("--default") {
            settings.defaultRoute = value; changed = true
        }
        guard changed else {
            // No flags: report current routes without touching anything.
            var data = settingsData(settings)
            data["guest_env"] = guestEnvNames()
            data["summary_zh"] = "当前路由：shell=\(settings.shellRoute)，"
                + "backup=\(settings.backupRoute)，default=\(settings.defaultRoute)。"
                + "用 --shell/--backup/--default 修改（direct、tailscale 或 proxy:<id>）。"
            return data
        }
        for value in [settings.shellRoute, settings.backupRoute,
                      settings.defaultRoute] {
            if let problem = ISHProxySupport.routeProblem(
                value, settings: settings) {
                throw ISHOffload.CommandError.invalidArgs(problem)
            }
        }
        if [settings.shellRoute, settings.backupRoute,
            settings.defaultRoute].contains("tailscale") {
            settings.tailscaleEnabled = true
        }
        ISHProxySupport.saveSettings(settings)
        let entry = try ISHProxySupport.apply()
        var data = settingsData(settings)
        data["entry_listening"] = entry != nil
        data["guest_env"] = guestEnvNames()
        data["summary_zh"] = "路由已生效：shell=\(settings.shellRoute)，"
            + "backup=\(settings.backupRoute)，default=\(settings.defaultRoute)。"
            + "guest 的代理环境变量从下一条新命令/新会话开始生效，"
            + "已在运行的 shell 不受影响。"
            + (settings.shellRoute == "tailscale"
                || settings.backupRoute == "tailscale"
                ? "Tailscale 节点需已启动（nexus-proxy tailscale status 查看）。"
                : "")
        return data
    }

    private static func off() throws -> [String: Any] {
        var settings = ISHProxySupport.loadSettings()
        settings.shellRoute = "direct"
        settings.backupRoute = "direct"
        settings.defaultRoute = "direct"
        ISHProxySupport.saveSettings(settings)
        try ISHProxySupport.stopEntry()
        var data = settingsData(settings)
        data["guest_env"] = [String]()
        data["summary_zh"] = "已全部改回直连并停止本地代理入口。"
            + "代理配置与 Tailscale 登录状态保留，route 即可重新启用；"
            + "已在运行的 shell 仍带着旧环境变量，新会话起恢复直连。"
        return data
    }

    private static func test(_ args: ISHOffload.Args) throws
        -> [String: Any] {
        let id = try requiredID(args)
        let settings = ISHProxySupport.loadSettings()
        guard let proxy = settings.proxies.first(where: { $0.id == id })
        else {
            throw ISHOffload.CommandError.notFound(
                "没有 id 为「\(id)」的代理。先用 nexus-proxy set 添加。")
        }
        do {
            let ms = try ISHProxySupport.testUpstream(proxy)
            return [
                "id": id,
                "reachable": true,
                "target": "www.apple.com:443",
                "elapsed_ms": ms,
                "summary_zh": "代理「\(id)」可用：经它连接 www.apple.com:443 成功，耗时 \(ms) ms。",
            ]
        } catch let error as ISHOffload.CommandError {
            // A failed upstream test is a network failure (exit 4),
            // whatever shape the Go error message took.
            throw ISHOffload.CommandError.timeout(
                "代理「\(id)」测试失败：\(error.message)")
        }
    }

    // MARK: - Tailscale

    private static func tailscaleStart(_ args: ISHOffload.Args) throws
        -> [String: Any] {
        var settings = ISHProxySupport.loadSettings()
        if let hostname = args.value("--hostname"), !hostname.isEmpty {
            settings.hostname = hostname
        }
        settings.tailscaleEnabled = true
        ISHProxySupport.saveSettings(settings)
        let authKey = args.value("--auth-key") ?? ""
        try ISHProxySupport.tailscaleStart(authKey: authKey,
                                           hostname: settings.hostname)
        // Refresh the entry config so its tailscale flag is current.
        if settings.anyRouteActive {
            _ = try ISHProxySupport.apply()
        }
        let status = (try? ISHProxySupport.tailscaleStatus()) ?? [:]
        return [
            "hostname": settings.hostname,
            "tailscale": status,
            "summary_zh": "Tailscale 节点已启动（主机名 \(settings.hostname)）。"
                + (authKey.isEmpty
                    ? "未提供 auth key：如需登录，查看 tailscale 字段里的 AuthURL 并在浏览器打开授权。"
                    : "auth key 经命令行传入，会留在 shell 历史里，建议事后清理。")
                + "把路由设为 tailscale 后流量才走节点：nexus-proxy route --shell tailscale。",
        ]
    }

    private static func tailscaleStatus() throws -> [String: Any] {
        let settings = ISHProxySupport.loadSettings()
        let status = try ISHProxySupport.tailscaleStatus()
        return [
            "tailscale_enabled": settings.tailscaleEnabled,
            "hostname": settings.hostname,
            "tailscale": status,
            "summary_zh": "Tailscale 状态见 tailscale 字段"
                + (settings.tailscaleEnabled
                    ? "（设置中已启用）。" : "（设置中未启用）。"),
        ]
    }

    private static func tailscaleStop() throws -> [String: Any] {
        try ISHProxySupport.tailscaleStop()
        var settings = ISHProxySupport.loadSettings()
        settings.tailscaleEnabled = false
        ISHProxySupport.saveSettings(settings)
        // Routes still naming tailscale now have no node behind them;
        // re-apply so the entry config matches, and say so plainly.
        let orphaned = [settings.shellRoute, settings.backupRoute,
                        settings.defaultRoute].contains("tailscale")
        if settings.anyRouteActive {
            _ = try? ISHProxySupport.apply()
        }
        return [
            "stopped": true,
            "summary_zh": "Tailscale 节点已停止（登录状态保留，下次 start 无需重新授权）。"
                + (orphaned
                    ? "注意：仍有路由指向 tailscale，这些流量现在会失败；改回 direct 或重新 start。"
                    : ""),
        ]
    }

    // MARK: - Help

    private static let helpText = """
    nexus-proxy - 上游代理与路由（shell / 网络盘 / Tailscale）

    用法:
      nexus-proxy status
      nexus-proxy set --id <id> --type <socks5|http|https> --host <H> --port <P>
                      [--user U] [--pass P] [--name 显示名] [--bypass a.com,*.b.com]
      nexus-proxy remove --id <id>
      nexus-proxy route [--shell <路由>] [--backup <路由>] [--default <路由>]
      nexus-proxy test --id <id>
      nexus-proxy off
      nexus-proxy tailscale start [--auth-key K] [--hostname H]
      nexus-proxy tailscale status
      nexus-proxy tailscale stop

    路由取值: direct（直连）| tailscale | proxy:<id>
      shell    guest 程序的流量（经代理环境变量）
      backup   apple-drive 网络盘的流量
      default  其他未分类流量

    通用选项:
      --help, -h   显示本帮助
      --compact    紧凑 JSON
      -q, --quiet  只输出 data

    说明（重要）:
      - shell 路由靠环境变量（ALL_PROXY / HTTP_PROXY / HTTPS_PROXY 等）
        实现，只覆盖认代理的程序（curl、wget、apk、pip、git 等）；
        不认代理的程序仍直连，没有透明转发。变量在新命令/新会话启动
        时注入，已运行的 shell 不受 route 变更影响。
      - backup 路由覆盖 apple-drive 的 SFTP/FTP（SOCKS）与 WebDAV/S3
        （HTTP 代理）；SMB 不支持代理，永远直连。
      - 代理密码与 Tailscale auth key 存钥匙串/节点状态目录，不回显；
        但经命令行参数传入时会留在 shell 历史里，事后请清理。
      - off 只把路由改回直连并停本地入口，代理配置和 Tailscale 登录
        状态都保留。tailscale stop 同理保留登录状态。
      - bypass 是不走该代理的直连名单：域名、*.后缀、IP 或 CIDR，
        逗号分隔。

    示例:
      nexus-proxy set --id home --type socks5 --host 1.2.3.4 --port 1080 --user me --pass secret
      nexus-proxy test --id home
      nexus-proxy route --shell proxy:home --backup direct
      nexus-proxy tailscale start --auth-key tskey-auth-xxxx
      nexus-proxy route --shell tailscale

    """
}
