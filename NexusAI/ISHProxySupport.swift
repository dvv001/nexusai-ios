// ISHProxySupport.swift
// NexusAI — upstream-proxy settings + nethub local-entry application.
//
// Original code. The model: a Go "nethub" entry listens on 127.0.0.1
// (SOCKS5 front + HTTP-proxy front, authenticated by policy tag as the
// username) and routes each connection direct / via Tailscale / via an
// upstream proxy. Two tags exist here: "shell" (guest programs, reached
// through proxy environment variables) and "backup" (apple-drive rclone
// traffic). Settings persist in UserDefaults ("network.settings.v1");
// upstream passwords live only in the Keychain
// ("com.example.nexusai.network.proxy", account = proxy id) and are
// injected into the nethub config JSON at apply() time.
//
// Honest limits: environment variables only cover proxy-aware programs —
// there is no transparent forwarding of arbitrary guest sockets, and SMB
// (apple-drive) cannot be proxied at all. Both are stated in
// nexus-proxy --help.

import Foundation

@objc public final class ISHProxySupport: NSObject {

    struct ProxyEntry {
        var id: String
        var name: String
        var type: String          // socks5 | http | https
        var host: String
        var port: Int
        var username: String
        var bypass: [String]
    }

    struct Settings {
        var defaultRoute: String = "direct"  // direct|tailscale|proxy:<id>
        var shellRoute: String = "direct"
        var backupRoute: String = "direct"
        var proxies: [ProxyEntry] = []
        var tailscaleEnabled: Bool = false
        var hostname: String = "nexusai"

        var anyRouteActive: Bool {
            shellRoute != "direct" || backupRoute != "direct"
                || defaultRoute != "direct"
        }
    }

    /// Listening local entry (password deliberately not exposed here;
    /// it stays in the private cache and only reaches the guest via
    /// guestEnvironment()).
    struct Entry {
        var addr: String
        var port: Int        // SOCKS5 front
        var httpPort: Int    // HTTP-proxy front, 0 = unavailable
    }

    static let supportedTypes = ["socks5", "http", "https"]
    private static let defaultsKey = "network.settings.v1"
    private static let keychainService =
        "com.example.nexusai.network.proxy"

    private static let lock = NSRecursiveLock()
    private static var cachedEntry: Entry?
    private static var cachedPassword: String = ""
    private static var rcloneProxyApplied = false
    /// Precomputed guestEnvironment() result, refreshed by apply()
    /// / stopEntry() only. Guarded by its own brief lock, never by
    /// `lock`: guestEnvironment() is called with current == guest
    /// task (kernel bridge env build during execve), where taking
    /// the heavy lock — held across Go nethub calls in apply() —
    /// or triggering a lazy apply() is unsafe.
    private static let guestEnvLock = NSLock()
    private static var cachedGuestEnvironment: [String] = []

    private static func setCachedGuestEnvironment(_ env: [String]) {
        guestEnvLock.lock()
        cachedGuestEnvironment = env
        guestEnvLock.unlock()
    }

    // MARK: - Settings persistence

    static func loadSettings() -> Settings {
        var settings = Settings()
        guard let data = UserDefaults.standard.data(forKey: defaultsKey),
              let raw = (try? JSONSerialization.jsonObject(with: data))
                  as? [String: Any] else { return settings }
        settings.defaultRoute = raw["defaultRoute"] as? String ?? "direct"
        settings.shellRoute = raw["shellRoute"] as? String ?? "direct"
        settings.backupRoute = raw["backupRoute"] as? String ?? "direct"
        settings.tailscaleEnabled = raw["tailscaleEnabled"] as? Bool
            ?? false
        settings.hostname = raw["hostname"] as? String ?? "nexusai"
        settings.proxies = (raw["proxies"] as? [[String: Any]] ?? [])
            .compactMap { entry in
                guard let id = entry["id"] as? String,
                      let type = entry["type"] as? String,
                      let host = entry["host"] as? String,
                      let port = entry["port"] as? Int else { return nil }
                return ProxyEntry(
                    id: id,
                    name: entry["name"] as? String ?? id,
                    type: type, host: host, port: port,
                    username: entry["username"] as? String ?? "",
                    bypass: entry["bypass"] as? [String] ?? [])
            }
        return settings
    }

    static func saveSettings(_ settings: Settings) {
        let raw: [String: Any] = [
            "defaultRoute": settings.defaultRoute,
            "shellRoute": settings.shellRoute,
            "backupRoute": settings.backupRoute,
            "tailscaleEnabled": settings.tailscaleEnabled,
            "hostname": settings.hostname,
            "proxies": settings.proxies.map { proxy in
                ["id": proxy.id, "name": proxy.name, "type": proxy.type,
                 "host": proxy.host, "port": proxy.port,
                 "username": proxy.username, "bypass": proxy.bypass]
                    as [String: Any]
            },
        ]
        if let data = try? JSONSerialization.data(withJSONObject: raw) {
            UserDefaults.standard.set(data, forKey: defaultsKey)
        }
    }

    static func isValidID(_ id: String) -> Bool {
        ISHRcloneSupport.isValidName(id)
    }

    /// nil when valid; otherwise a Chinese explanation. Route syntax:
    /// "direct" | "tailscale" | "proxy:<existing id>".
    static func routeProblem(_ route: String,
                             settings: Settings) -> String? {
        if route == "direct" || route == "tailscale" { return nil }
        if route.hasPrefix("proxy:") {
            let id = String(route.dropFirst("proxy:".count))
            if settings.proxies.contains(where: { $0.id == id }) {
                return nil
            }
            return "路由「\(route)」指向不存在的代理「\(id)」。先用 nexus-proxy set 添加。"
        }
        return "路由「\(route)」不合法：只能是 direct、tailscale 或 proxy:<id>。"
    }

    // MARK: - Proxy passwords (Keychain)

    static func setProxyPassword(id: String, password: String) throws {
        try ISHKeychain.set(service: keychainService, account: id,
                            value: password)
    }

    static func proxyPassword(id: String) throws -> String {
        try ISHKeychain.get(service: keychainService, account: id) ?? ""
    }

    static func deleteProxyPassword(id: String) {
        ISHKeychain.delete(service: keychainService, account: id)
    }

    // MARK: - Apply to nethub (+ rclone for the backup tag)

    /// Push current settings into the Go nethub entry and, for the
    /// backup tag, into rclone. When every route is direct (and
    /// Tailscale is off) the entry is stopped instead and nil returned.
    /// Blocking (local Go calls; normally fast).
    @discardableResult
    static func apply() throws -> Entry? {
        lock.lock()
        defer { lock.unlock() }
        let settings = loadSettings()
        // Shell back to direct takes effect for new guests at once,
        // even if the entry reconfigure below then throws.
        if settings.shellRoute == "direct" {
            setCachedGuestEnvironment([])
        }

        if !settings.anyRouteActive && !settings.tailscaleEnabled {
            _ = try ISHGo.decodeEnvelope(
                ISHGo.takeTsString(MinisNetStop()))
            cachedEntry = nil
            cachedPassword = ""
            setCachedGuestEnvironment([])
            if rcloneProxyApplied {
                try ISHRcloneSupport.applyProxy(socks: nil, httpProxy: nil)
                rcloneProxyApplied = false
            }
            return nil
        }

        var upstreams: [[String: Any]] = []
        for proxy in settings.proxies {
            upstreams.append([
                "id": proxy.id,
                "name": proxy.name,
                "type": proxy.type,
                "host": proxy.host,
                "port": proxy.port,
                "username": proxy.username,
                "password": try proxyPassword(id: proxy.id),
                "bypass": proxy.bypass,
            ])
        }
        let config: [String: Any] = [
            "defaultRoute": settings.defaultRoute,
            "tags": ["shell": settings.shellRoute,
                     "backup": settings.backupRoute],
            "upstreams": upstreams,
            "tailscale": settings.tailscaleEnabled,
        ]
        let configData = try JSONSerialization.data(withJSONObject: config)
        let configJSON = String(decoding: configData, as: UTF8.self)
        let result = try ISHGo.decodeEnvelope(
            ISHGo.takeTsString(MinisNetConfigure(configJSON)))
        let entry = Entry(
            addr: result["addr"] as? String ?? "",
            port: (result["port"] as? NSNumber)?.intValue ?? 0,
            httpPort: (result["httpPort"] as? NSNumber)?.intValue ?? 0)
        guard entry.port > 0 else {
            throw ISHOffload.CommandError.failed(
                "本地代理入口启动失败（未返回监听端口）。")
        }
        cachedEntry = entry
        cachedPassword = result["password"] as? String ?? ""
        // Refresh the guest-env cache now (before the rclone step,
        // which may throw): the entry is already listening with
        // these credentials.
        setCachedGuestEnvironment(
            makeGuestEnvironment(settings: settings, entry: entry,
                                 password: cachedPassword))

        // apple-drive follows the backup tag through the same entry,
        // authenticating as user "backup".
        if settings.backupRoute != "direct" {
            let socks = "backup:\(cachedPassword)@127.0.0.1:\(entry.port)"
            let httpProxy = entry.httpPort > 0
                ? "http://backup:\(urlEscaped(cachedPassword))"
                    + "@127.0.0.1:\(entry.httpPort)"
                : nil
            try ISHRcloneSupport.applyProxy(socks: socks,
                                            httpProxy: httpProxy)
            rcloneProxyApplied = true
        } else if rcloneProxyApplied {
            try ISHRcloneSupport.applyProxy(socks: nil, httpProxy: nil)
            rcloneProxyApplied = false
        }
        return entry
    }

    /// Stop the entry and clear cached state (routes are the caller's
    /// responsibility — nexus-proxy off resets them first).
    static func stopEntry() throws {
        lock.lock()
        defer { lock.unlock() }
        setCachedGuestEnvironment([])
        _ = try ISHGo.decodeEnvelope(ISHGo.takeTsString(MinisNetStop()))
        cachedEntry = nil
        cachedPassword = ""
        if rcloneProxyApplied {
            try ISHRcloneSupport.applyProxy(socks: nil, httpProxy: nil)
            rcloneProxyApplied = false
        }
    }

    static func currentEntry() -> Entry? {
        lock.lock()
        defer { lock.unlock() }
        return cachedEntry
    }

    // MARK: - Guest environment

    /// Proxy environment for a newly spawned guest shell, as
    /// "KEY=value" strings. Empty unless the shell route is non-direct
    /// AND the local entry is listening. Cache-only read: the result
    /// is precomputed by apply()/stopEntry() (see
    /// cachedGuestEnvironment), so this never triggers apply() and
    /// never takes the heavy lock — it runs with current == guest
    /// task while the kernel builds the execve environment. Until
    /// the first apply() after an app restart it therefore returns
    /// [] (guest connects direct) instead of lazily applying.
    /// Note this only covers proxy-aware programs (curl, wget, apk,
    /// Python requests, ...); arbitrary sockets are NOT forwarded.
    @objc public static func guestEnvironment() -> [String] {
        guestEnvLock.lock()
        defer { guestEnvLock.unlock() }
        return cachedGuestEnvironment
    }

    /// Pure builder for the cached guest environment; called from
    /// apply() under `lock` with the just-configured entry.
    private static func makeGuestEnvironment(
        settings: Settings, entry: Entry, password rawPassword: String
    ) -> [String] {
        guard settings.shellRoute != "direct",
              entry.port > 0, !rawPassword.isEmpty else { return [] }
        let password = urlEscaped(rawPassword)
        let socks = "socks5h://shell:\(password)@127.0.0.1:\(entry.port)"
        var env = [
            "ALL_PROXY=\(socks)",
            "all_proxy=\(socks)",
            "NO_PROXY=localhost,127.0.0.1,::1",
            "no_proxy=localhost,127.0.0.1,::1",
        ]
        if entry.httpPort > 0 {
            let http = "http://shell:\(password)@127.0.0.1:\(entry.httpPort)"
            env += [
                "HTTP_PROXY=\(http)",
                "http_proxy=\(http)",
                "HTTPS_PROXY=\(http)",
                "https_proxy=\(http)",
            ]
        }
        return env
    }

    private static func urlEscaped(_ value: String) -> String {
        let allowed = CharacterSet.alphanumerics
            .union(CharacterSet(charactersIn: "-._~"))
        return value.addingPercentEncoding(
            withAllowedCharacters: allowed) ?? value
    }

    // MARK: - Status / test / Tailscale (thin Go wrappers)

    static func netStatus() throws -> [String: Any] {
        try ISHGo.decodeEnvelope(ISHGo.takeTsString(MinisNetStatus()))
    }

    /// Connect through one configured upstream to a fixed target;
    /// returns elapsed milliseconds. Blocking, bounded by timeoutMs
    /// on the Go side.
    static func testUpstream(_ proxy: ProxyEntry,
                             target: String = "www.apple.com:443",
                             timeoutMs: Int32 = 8000) throws -> Int {
        let upstream: [String: Any] = [
            "id": proxy.id,
            "name": proxy.name,
            "type": proxy.type,
            "host": proxy.host,
            "port": proxy.port,
            "username": proxy.username,
            "password": try proxyPassword(id: proxy.id),
            "bypass": proxy.bypass,
        ]
        let data = try JSONSerialization.data(withJSONObject: upstream)
        let json = String(decoding: data, as: UTF8.self)
        let result = try ISHGo.decodeEnvelope(ISHGo.takeTsString(
            MinisNetTestUpstream(json, target, timeoutMs)))
        return (result["ms"] as? NSNumber)?.intValue ?? -1
    }

    /// Documents/tsnet — persistent Tailscale node state.
    static var tailscaleStateDir: String {
        let docs = FileManager.default.urls(for: .documentDirectory,
                                            in: .userDomainMask)[0]
        let url = docs.appendingPathComponent("tsnet", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: true)
        return url.path
    }

    static func tailscaleStart(authKey: String,
                               hostname: String) throws {
        _ = try ISHGo.decodeEnvelope(ISHGo.takeTsString(
            MinisTsStart(authKey, hostname, tailscaleStateDir)))
    }

    static func tailscaleStop() throws {
        _ = try ISHGo.decodeEnvelope(ISHGo.takeTsString(MinisTsStop()))
    }

    static func tailscaleStatus() throws -> [String: Any] {
        try ISHGo.decodeEnvelope(ISHGo.takeTsString(MinisTsStatus()))
    }
}
