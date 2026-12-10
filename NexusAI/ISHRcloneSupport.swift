// ISHRcloneSupport.swift
// NexusAI — shared plumbing for the Go archive: rclone RPC, the network
// -drive remote store, the Keychain helper, and the Go envelope decoder
// (ISHGo) that ISHProxySupport also uses.
//
// Original code. Conventions mirror Batch A (ISHOffloadSupport): failures
// surface as ISHOffload.CommandError with the usual exit codes.
//
// Threading: MinisRcloneRPC blocks the calling (guest task) thread and
// cannot be interrupted. All RPCs are serialized on one recursive lock so
// config mutations and transfers never interleave; a long transfer therefore
// also delays other apple-drive calls. Timeouts are rclone-side (connect
// 20 s, IO 300 s, retries 1) because nothing on the Swift side can cancel
// a call already inside Go.
//
// Storage split: non-secret remote definitions live in UserDefaults
// ("nexus.drive.remotes"); each remote's password/secret lives only in the
// Keychain (service "com.example.nexusai.drive", account = remote name).
// rclone's own config file is an ephemeral file in tmp/ rebuilt from those
// two stores on demand — it holds obscured (not plaintext) passwords and
// is never the source of truth.

import Foundation
import Security

// MARK: - Keychain (shared by drive remotes and proxy passwords)

enum ISHKeychain {

    /// Store (or replace) a secret. Accessibility is
    /// WhenUnlockedThisDeviceOnly: readable only while the device is
    /// unlocked, never migrated to another device via backup.
    static func set(service: String, account: String,
                    value: String) throws {
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let update: [String: Any] = [
            kSecValueData as String: Data(value.utf8),
            kSecAttrAccessible as String:
                kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
        ]
        var status = SecItemUpdate(base as CFDictionary,
                                   update as CFDictionary)
        if status == errSecItemNotFound {
            var add = base
            for (k, v) in update { add[k] = v }
            status = SecItemAdd(add as CFDictionary, nil)
        }
        guard status == errSecSuccess else {
            throw ISHOffload.CommandError.failed(
                "钥匙串写入失败（OSStatus \(status)）。设备可能处于锁定状态，解锁后重试。")
        }
    }

    /// nil when no item exists; throws only on real Keychain errors.
    static func get(service: String, account: String) throws -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data else {
            throw ISHOffload.CommandError.failed(
                "钥匙串读取失败（OSStatus \(status)）。设备可能处于锁定状态，解锁后重试。")
        }
        return String(decoding: data, as: UTF8.self)
    }

    static func delete(service: String, account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }
}

// MARK: - Go envelope (MinisTs* / MinisNet* / MinisRcloneSetSocks)

enum ISHGo {

    /// Take ownership of a malloc'd Go string, copy it out, free it with
    /// MinisTsFreeString. nil in, nil out.
    static func takeTsString(_ ptr: UnsafeMutablePointer<CChar>?) -> String? {
        guard let ptr else { return nil }
        defer { MinisTsFreeString(ptr) }
        return String(cString: ptr)
    }

    /// Decode {"ok":true[,"result":<value>]} / {"ok":false,"error":"..."}.
    /// Returns the result as a dictionary (empty when absent or not an
    /// object). Defensively also accepts a stringified-JSON result, in
    /// case a future archive build changes the envelope shape.
    static func decodeEnvelope(_ raw: String?) throws -> [String: Any] {
        guard let raw, let data = raw.data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: data))
                  as? [String: Any] else {
            throw ISHOffload.CommandError.failed(
                "Go 网络组件返回了无法解析的结果。")
        }
        if (obj["ok"] as? Bool) != true {
            let message = (obj["error"] as? String)
                ?? "Go 网络组件报告失败（无详情）。"
            throw mapError(message)
        }
        if let result = obj["result"] as? [String: Any] { return result }
        if let text = obj["result"] as? String,
           let data = text.data(using: .utf8),
           let parsed = (try? JSONSerialization.jsonObject(with: data))
               as? [String: Any] {
            return parsed
        }
        return [:]
    }

    /// Timeout-shaped messages get exit 4, everything else exit 1.
    static func mapError(_ message: String) -> ISHOffload.CommandError {
        let lower = message.lowercased()
        if lower.contains("timeout") || lower.contains("timed out")
            || lower.contains("deadline") {
            return .timeout(message)
        }
        return .failed(message)
    }
}

// MARK: - rclone support

enum ISHRcloneSupport {

    struct Remote {
        var name: String
        var type: String            // webdav | sftp | smb | ftp | s3
        var params: [String: String]  // non-secret backend params only
        var insecureTLS: Bool
        var revision: Int

        /// Internal rclone config name; revisioned so re-adding a remote
        /// with new credentials never collides with a cached fs.
        var configName: String { "\(name)__r\(revision)" }
        var fs: String { "\(configName):" }
    }

    static let supportedTypes = ["webdav", "sftp", "smb", "ftp", "s3"]
    private static let defaultsKey = "nexus.drive.remotes"
    private static let keychainService = "com.example.nexusai.drive"

    private static let lock = NSRecursiveLock()
    private static var initialized = false
    /// name -> revision already created in rclone's ephemeral config.
    private static var configured: [String: Int] = [:]

    // MARK: Remote store (UserDefaults + Keychain)

    static func isValidName(_ name: String) -> Bool {
        !name.isEmpty && name.count <= 64 && name.allSatisfy {
            $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_"
        }
    }

    static func loadRemotes() -> [Remote] {
        guard let data = UserDefaults.standard.data(forKey: defaultsKey),
              let raw = (try? JSONSerialization.jsonObject(with: data))
                  as? [[String: Any]] else { return [] }
        return raw.compactMap { entry in
            guard let name = entry["name"] as? String,
                  let type = entry["type"] as? String else { return nil }
            return Remote(
                name: name, type: type,
                params: entry["params"] as? [String: String] ?? [:],
                insecureTLS: entry["insecureTLS"] as? Bool ?? false,
                revision: entry["revision"] as? Int ?? 1)
        }
    }

    static func saveRemotes(_ remotes: [Remote]) {
        let raw: [[String: Any]] = remotes.map {
            ["name": $0.name, "type": $0.type, "params": $0.params,
             "insecureTLS": $0.insecureTLS, "revision": $0.revision]
        }
        if let data = try? JSONSerialization.data(withJSONObject: raw) {
            UserDefaults.standard.set(data, forKey: defaultsKey)
        }
    }

    static func remote(named name: String) -> Remote? {
        loadRemotes().first { $0.name == name }
    }

    /// Insert or replace a remote definition and its secret. The secret
    /// goes to the Keychain first; if that fails nothing is saved.
    /// Returns the stored remote (revision bumped on replace).
    @discardableResult
    static func storeRemote(name: String, type: String,
                            params: [String: String], secret: String,
                            insecureTLS: Bool) throws -> Remote {
        lock.lock()
        defer { lock.unlock() }
        try ISHKeychain.set(service: keychainService, account: name,
                            value: secret)
        var remotes = loadRemotes()
        let revision = (remotes.first { $0.name == name }?.revision ?? 0) + 1
        let remote = Remote(name: name, type: type, params: params,
                            insecureTLS: insecureTLS, revision: revision)
        remotes.removeAll { $0.name == name }
        remotes.append(remote)
        remotes.sort { $0.name < $1.name }
        saveRemotes(remotes)
        configured.removeValue(forKey: name)
        return remote
    }

    /// Remove definition + secret; best-effort delete from rclone's
    /// ephemeral config too. False when no such remote exists.
    static func removeRemote(named name: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        var remotes = loadRemotes()
        guard let existing = remotes.first(where: { $0.name == name })
        else { return false }
        remotes.removeAll { $0.name == name }
        saveRemotes(remotes)
        ISHKeychain.delete(service: keychainService, account: name)
        if configured[name] != nil {
            _ = try? rpc("config/delete", ["name": existing.configName])
            configured.removeValue(forKey: name)
        }
        return true
    }

    // MARK: Initialization + RPC

    /// Initialize the Go rclone library once: ephemeral config in tmp/,
    /// phone-appropriate timeouts. Durations in options/set are int64
    /// nanoseconds (Go time.Duration JSON encoding).
    private static func ensureInitialized() throws {
        if initialized { return }
        MinisRcloneInitialize()
        initialized = true
        let confPath = NSTemporaryDirectory() + "nexus-rclone.conf"
        _ = try rawRPC("config/setpath", ["path": confPath])
        // Best-effort: defaults still work if this is rejected, just
        // with desktop-scale waits. Retries stay at 1 because each retry
        // multiplies the worst-case blocking time on the guest thread.
        _ = try? rawRPC("options/set", ["main": [
            "ConnectTimeout": 20_000_000_000,
            "Timeout": 300_000_000_000,
            "LowLevelRetries": 1,
            "Retries": 1,
        ]])
    }

    /// One rclone RPC. Returns (HTTP-style status, parsed JSON object);
    /// throws CommandError on non-200 (message from rclone's "error"
    /// field when present). Blocking and uninterruptible.
    @discardableResult
    static func rpc(_ method: String,
                    _ params: [String: Any]) throws
        -> (status: Int, result: [String: Any]) {
        lock.lock()
        defer { lock.unlock() }
        try ensureInitialized()
        return try rawRPC(method, params)
    }

    private static func rawRPC(_ method: String,
                               _ params: [String: Any]) throws
        -> (status: Int, result: [String: Any]) {
        let inputData = (try? JSONSerialization.data(
            withJSONObject: params)) ?? Data("{}".utf8)
        let input = String(decoding: inputData, as: UTF8.self)
        var status: Int32 = 0
        let ptr = MinisRcloneRPC(method, input, &status)
        var output = ""
        if let ptr {
            output = String(cString: ptr)
            MinisRcloneFreeString(ptr)
        }
        let parsed = (output.data(using: .utf8)).flatMap {
            (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any]
        } ?? [:]
        guard status == 200 else {
            let message = (parsed["error"] as? String)
                ?? "rclone \(method) 失败（status \(status)）。"
            throw ISHGo.mapError(message)
        }
        return (Int(status), parsed)
    }

    // MARK: Config materialization

    /// Make sure rclone has a config entry for this remote (building it
    /// from UserDefaults + Keychain, obscuring the password via
    /// core/obscure — except S3 secret_access_key, which rclone expects
    /// raw) and return its fs string, e.g. "nas__r2:".
    static func ensureConfigured(_ name: String) throws -> String {
        lock.lock()
        defer { lock.unlock() }
        guard let remote = remote(named: name) else {
            throw ISHOffload.CommandError.notFound(
                "没有名为「\(name)」的网络盘。先用 apple-drive add 添加，"
                + "或用 apple-drive remotes 查看已有列表。")
        }
        if configured[name] == remote.revision { return remote.fs }

        let secret = try ISHKeychain.get(service: keychainService,
                                         account: name) ?? ""
        if remote.type == "s3" && secret.isEmpty {
            throw ISHOffload.CommandError.failed(
                "网络盘「\(name)」的 secret key 不在钥匙串里（可能设备锁定或已被删除）。重新 add 一次。")
        }
        var params: [String: Any] = remote.params
        if remote.type == "s3" {
            params["secret_access_key"] = secret
        } else {
            // Anonymous ftp/webdav/smb also go through obscure with an
            // empty password, per rclone backend expectations.
            let obscured = try rpc("core/obscure", ["clear": secret])
                .result["obscured"] as? String
            guard let obscured else {
                throw ISHOffload.CommandError.failed(
                    "rclone core/obscure 未返回结果。")
            }
            params["pass"] = obscured
        }
        if remote.type == "smb" {
            // Explicit empty user for anonymous/guest SMB; never set
            // "share" (the share is part of the remote path instead).
            if (params["user"] as? String ?? "").isEmpty {
                params["user"] = ""
            }
            params.removeValue(forKey: "share")
        }
        if remote.type == "webdav" && params["vendor"] == nil {
            params["vendor"] = "other"
        }

        // Delete any stale entry under this revisioned name, then create
        // fresh so changed credentials always take effect.
        _ = try? rpc("config/delete", ["name": remote.configName])
        _ = try rpc("config/create", [
            "name": remote.configName,
            "type": remote.type,
            "parameters": params,
            "nonInteractive": true,
        ])
        // InsecureSkipVerify is a GLOBAL rclone option, not per-remote:
        // the most recently configured remote wins for all of them.
        // Acceptable here because drives are used one command at a time,
        // but do not mix a strict-TLS remote with an insecure one and
        // expect isolation.
        _ = try? rpc("options/set",
                     ["main": ["InsecureSkipVerify": remote.insecureTLS]])
        configured[name] = remote.revision
        return remote.fs
    }

    // MARK: Proxy application (called by ISHProxySupport.apply)

    /// Point rclone at the nethub local entry (or clear with nils).
    /// socks is "backup:<password>@127.0.0.1:<port>" and covers the
    /// SFTP/FTP backends; httpProxy is a full URL for the HTTP-based
    /// backends (webdav/s3) via rclone's HTTPProxy option. SMB has no
    /// proxy support in rclone and always connects directly.
    static func applyProxy(socks: String?, httpProxy: String?) throws {
        lock.lock()
        defer { lock.unlock() }
        try ensureInitialized()
        _ = try ISHGo.decodeEnvelope(
            ISHGo.takeTsString(MinisRcloneSetSocks(socks ?? "")))
        _ = try rpc("options/set",
                    ["main": ["HTTPProxy": httpProxy ?? ""]])
        // SetSocks already clears rclone's fs cache on change; drop our
        // configured marks too so the next use rebuilds cleanly.
        configured.removeAll()
    }
}
