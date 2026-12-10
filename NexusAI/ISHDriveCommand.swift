// ISHDriveCommand.swift
// NexusAI — `apple-drive` native offload command: network drives
// (WebDAV / SFTP / SMB / FTP / S3) via the embedded rclone library.
//
// Original code; CLI/JSON conventions follow Batch A (envelope on stdout,
// --help on stderr exit 0, --compact / -q, exit codes 0/1/2/3/4,
// summary_zh in every success payload).
//
// Honest model: there is NO FUSE/kernel mount — the pinned iSH engine has
// no netfs, so a remote cannot appear as a guest directory. Instead this
// is a command + sync-folder model: ls/stat/get/put operate on the remote
// directly, and pull/push sync a remote folder with
// /var/nexus/drives/<name> in the shared workspace, where guest tools can
// then work on plain local files.
//
// Deadline honesty: each rclone RPC blocks the guest thread inside Go and
// cannot be interrupted by guest signals or by us. The soft deadlines here
// are only checked between steps; a single call is bounded by rclone's
// own timeouts (connect 20 s, IO 300 s, retries 1 — see
// ISHRcloneSupport). A huge transfer can therefore block for a long time;
// that is stated in --help rather than hidden.

import Foundation

@objc public final class ISHDriveCommand: NSObject {

    private static let tool = "apple-drive"
    private static let subcommands = [
        "remotes", "add", "remove", "test", "ls", "stat", "get", "put",
        "mkdir", "delete", "pull", "push",
    ]

    @objc public static func run(arguments: [String],
                                 stdoutFd: Int32,
                                 stderrFd: Int32) -> Int32 {
        let args = ISHOffload.parse(
            arguments,
            valueOptions: ["--name", "--type", "--url", "--host", "--port",
                           "--user", "--pass", "--domain", "--endpoint",
                           "--access-key", "--secret-key", "--region",
                           "--path", "--to", "--from"],
            boolFlags: ["--insecure"])
        let action = subcommands.contains(args.positionals.first ?? "")
            ? args.positionals[0] : "remotes"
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
        // Unknown subcommand (a positional that is not one of ours).
        if let first = args.positionals.first,
           !subcommands.contains(first) {
            return fail(.invalidArgs(
                "未知子命令「\(first)」。可用：\(subcommands.joined(separator: " / "))。"),
                help: true)
        }
        if args.positionals.count > 1 {
            return fail(.invalidArgs("多余的参数「\(args.positionals[1])」。"),
                        help: true)
        }

        do {
            switch action {
            case "remotes": return succeed(remotesData())
            case "add": return succeed(try add(args))
            case "remove": return succeed(try remove(args))
            case "test": return succeed(try test(args))
            case "ls": return succeed(try list(args))
            case "stat": return succeed(try stat(args))
            case "get": return succeed(try get(args))
            case "put": return succeed(try put(args))
            case "mkdir": return succeed(try mkdir(args))
            case "delete": return succeed(try delete(args))
            case "pull": return succeed(try sync(args, pull: true))
            case "push": return succeed(try sync(args, pull: false))
            default: return succeed(remotesData())
            }
        } catch let error as ISHOffload.CommandError {
            return fail(error)
        } catch {
            return fail(.failed(error.localizedDescription))
        }
    }

    // MARK: - Shared helpers

    private static func requiredName(
        _ args: ISHOffload.Args) throws -> String {
        guard let name = args.value("--name"), !name.isEmpty else {
            throw ISHOffload.CommandError.invalidArgs(
                "缺少 --name <网络盘名>。用 apple-drive remotes 查看已有列表。")
        }
        return name
    }

    /// Remote paths are relative to the remote root; strip leading "/".
    private static func remotePath(_ args: ISHOffload.Args,
                                   required: Bool = false) throws -> String {
        var path = args.value("--path") ?? ""
        while path.hasPrefix("/") { path.removeFirst() }
        if required && path.isEmpty {
            throw ISHOffload.CommandError.invalidArgs(
                "缺少 --path <远程路径>。")
        }
        return path
    }

    /// Soft deadline checked between RPC steps (a single RPC already
    /// inside Go cannot be interrupted — see header comment).
    private static func checkDeadline(_ deadline: Date,
                                      _ what: String) throws {
        if Date() >= deadline {
            throw ISHOffload.CommandError.timeout(
                "\(what) 超过软时限，已在下一步前停止。已完成的步骤不会回滚。")
        }
    }

    private static func entryData(_ item: [String: Any]) -> [String: Any] {
        [
            "name": item["Name"] as? String ?? "",
            "path": item["Path"] as? String ?? "",
            "size": (item["Size"] as? NSNumber)?.int64Value ?? -1,
            "is_dir": item["IsDir"] as? Bool ?? false,
            "mod_time": item["ModTime"] as? String ?? "",
            "mime_type": item["MimeType"] as? String ?? "",
        ]
    }

    /// Resolve a guest path (under /var/nexus) to a host path, accepting
    /// an already-translated host path under the workspace too.
    private static func hostPath(forGuestPath path: String) -> String? {
        if let resolved = ISHOffload.hostPath(forGuestPath: path) {
            return resolved
        }
        let base = ISHOffload.workspaceHostURL.standardizedFileURL.path
        let standardized = URL(fileURLWithPath: path)
            .standardizedFileURL.path
        if standardized == base || standardized.hasPrefix(base + "/") {
            return standardized
        }
        return nil
    }

    // MARK: - remotes / add / remove

    private static func remotesData() -> [String: Any] {
        let remotes = ISHRcloneSupport.loadRemotes()
        let list: [[String: Any]] = remotes.map { remote in
            var entry: [String: Any] = [
                "name": remote.name,
                "type": remote.type,
                "insecure_tls": remote.insecureTLS,
            ]
            // Non-secret params only; passwords never leave the Keychain.
            for key in ["url", "host", "port", "user", "domain",
                        "endpoint", "region", "access_key_id"] {
                if let value = remote.params[key] { entry[key] = value }
            }
            return entry
        }
        return [
            "remotes": list,
            "count": list.count,
            "supported_types": ISHRcloneSupport.supportedTypes,
            "summary_zh": list.isEmpty
                ? "还没有配置任何网络盘。用 apple-drive add 添加（支持 webdav/sftp/smb/ftp/s3）。"
                : "共 \(list.count) 个网络盘：\(remotes.map { $0.name }.joined(separator: "、"))。",
        ]
    }

    private static func add(_ args: ISHOffload.Args) throws
        -> [String: Any] {
        let name = try requiredName(args)
        guard ISHRcloneSupport.isValidName(name) else {
            throw ISHOffload.CommandError.invalidArgs(
                "名字「\(name)」不合法：只能用字母、数字、- 和 _，最长 64 字。")
        }
        guard let type = args.value("--type")?.lowercased(),
              ISHRcloneSupport.supportedTypes.contains(type) else {
            throw ISHOffload.CommandError.invalidArgs(
                "缺少或不支持的 --type。可用：\(ISHRcloneSupport.supportedTypes.joined(separator: " / "))。")
        }
        func require(_ option: String, _ what: String) throws -> String {
            guard let value = args.value(option), !value.isEmpty else {
                throw ISHOffload.CommandError.invalidArgs(
                    "\(type) 需要 \(option) <\(what)>。")
            }
            return value
        }
        func port(default fallback: Int?) throws -> String? {
            guard let raw = args.value("--port") else {
                return fallback.map(String.init)
            }
            guard let value = Int(raw), (1...65535).contains(value) else {
                throw ISHOffload.CommandError.invalidArgs(
                    "--port 必须是 1-65535 的整数，收到「\(raw)」。")
            }
            return String(value)
        }

        var params: [String: String] = [:]
        var secret = ""
        switch type {
        case "webdav":
            let url = try require("--url", "WebDAV 地址")
            guard url.hasPrefix("http://") || url.hasPrefix("https://")
            else {
                throw ISHOffload.CommandError.invalidArgs(
                    "--url 必须以 http:// 或 https:// 开头。")
            }
            params["url"] = url
            params["vendor"] = "other"
            if let user = args.value("--user") { params["user"] = user }
            secret = args.value("--pass") ?? ""
        case "sftp":
            params["host"] = try require("--host", "服务器地址")
            params["user"] = try require("--user", "用户名")
            if let p = try port(default: 22) { params["port"] = p }
            secret = args.value("--pass") ?? ""
        case "smb":
            params["host"] = try require("--host", "服务器地址")
            // Explicit "" for anonymous/guest; share goes in --path.
            params["user"] = args.value("--user") ?? ""
            if let domain = args.value("--domain") {
                params["domain"] = domain
            }
            if let p = try port(default: nil) { params["port"] = p }
            secret = args.value("--pass") ?? ""
        case "ftp":
            params["host"] = try require("--host", "服务器地址")
            params["user"] = args.value("--user") ?? "anonymous"
            if let p = try port(default: 21) { params["port"] = p }
            secret = args.value("--pass") ?? ""
        case "s3":
            params["access_key_id"] = try require("--access-key",
                                                  "Access Key ID")
            secret = try require("--secret-key", "Secret Access Key")
            if let endpoint = args.value("--endpoint") {
                params["endpoint"] = endpoint
                params["provider"] = "Other"
            } else {
                params["provider"] = "AWS"
            }
            if let region = args.value("--region") {
                params["region"] = region
            }
        default:
            break
        }

        let insecure = args.flags.contains("--insecure")
        let remote = try ISHRcloneSupport.storeRemote(
            name: name, type: type, params: params, secret: secret,
            insecureTLS: insecure)
        return [
            "name": remote.name,
            "type": remote.type,
            "insecure_tls": insecure,
            "summary_zh": "已保存网络盘「\(name)」（\(type)），密码存入钥匙串。"
                + "注意：密码是经命令行参数传入的，会出现在 shell 历史里，建议事后清理历史记录。"
                + (insecure ? "已开启 --insecure：不校验证书（全局生效，见 --help）。" : "")
                + "用 apple-drive test --name \(name) 验证连通性。",
        ]
    }

    private static func remove(_ args: ISHOffload.Args) throws
        -> [String: Any] {
        let name = try requiredName(args)
        guard ISHRcloneSupport.removeRemote(named: name) else {
            throw ISHOffload.CommandError.notFound(
                "没有名为「\(name)」的网络盘。")
        }
        return [
            "name": name,
            "removed": true,
            "summary_zh": "已删除网络盘「\(name)」的配置与钥匙串密码（远程文件未动）。",
        ]
    }

    // MARK: - test / ls / stat

    private static func test(_ args: ISHOffload.Args) throws
        -> [String: Any] {
        let name = try requiredName(args)
        let deadline = Date().addingTimeInterval(60)
        let fs = try ISHRcloneSupport.ensureConfigured(name)
        try checkDeadline(deadline, "连接测试")
        let started = Date()
        let result = try ISHRcloneSupport.rpc(
            "operations/list", ["fs": fs, "remote": ""]).result
        let count = (result["list"] as? [[String: Any]])?.count ?? 0
        let ms = Int(Date().timeIntervalSince(started) * 1000)
        return [
            "name": name,
            "reachable": true,
            "root_entries": count,
            "elapsed_ms": ms,
            "summary_zh": "网络盘「\(name)」连接正常，根目录有 \(count) 项（耗时 \(ms) ms）。",
        ]
    }

    private static func list(_ args: ISHOffload.Args) throws
        -> [String: Any] {
        let name = try requiredName(args)
        let path = try remotePath(args)
        let deadline = Date().addingTimeInterval(120)
        let fs = try ISHRcloneSupport.ensureConfigured(name)
        try checkDeadline(deadline, "列目录")
        let result = try ISHRcloneSupport.rpc(
            "operations/list", ["fs": fs, "remote": path]).result
        let entries = (result["list"] as? [[String: Any]] ?? [])
            .map(entryData)
        return [
            "name": name,
            "path": path,
            "entries": entries,
            "count": entries.count,
            "summary_zh": "「\(name)」\(path.isEmpty ? "根目录" : "的 \(path)") 共 \(entries.count) 项。",
        ]
    }

    private static func stat(_ args: ISHOffload.Args) throws
        -> [String: Any] {
        let name = try requiredName(args)
        let path = try remotePath(args, required: true)
        let deadline = Date().addingTimeInterval(60)
        let fs = try ISHRcloneSupport.ensureConfigured(name)
        try checkDeadline(deadline, "stat")
        let result = try ISHRcloneSupport.rpc(
            "operations/stat", ["fs": fs, "remote": path]).result
        guard let item = result["item"] as? [String: Any] else {
            throw ISHOffload.CommandError.notFound(
                "「\(name)」上没有「\(path)」。")
        }
        let entry = entryData(item)
        let isDir = entry["is_dir"] as? Bool ?? false
        let size = entry["size"] as? Int64 ?? -1
        return [
            "name": name,
            "entry": entry,
            "summary_zh": isDir
                ? "「\(path)」是目录。"
                : "「\(path)」是文件，\(size) 字节。",
        ]
    }

    // MARK: - get / put

    private static func get(_ args: ISHOffload.Args) throws
        -> [String: Any] {
        let name = try requiredName(args)
        let path = try remotePath(args, required: true)
        let basename = (path as NSString).lastPathComponent
        guard !basename.isEmpty else {
            throw ISHOffload.CommandError.invalidArgs(
                "--path 必须指向一个文件。")
        }
        var guestDest = args.value("--to") ?? "/var/nexus/\(basename)"
        if guestDest.hasSuffix("/") { guestDest += basename }
        guard let hostDest = hostPath(forGuestPath: guestDest) else {
            throw ISHOffload.CommandError.invalidArgs(
                "--to 必须在共享目录内（如 /var/nexus/\(basename)），收到「\(guestDest)」。")
        }
        let hostDir = (hostDest as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(
            atPath: hostDir, withIntermediateDirectories: true)
        let deadline = Date().addingTimeInterval(1800)
        let fs = try ISHRcloneSupport.ensureConfigured(name)
        try checkDeadline(deadline, "下载")
        _ = try ISHRcloneSupport.rpc("operations/copyfile", [
            "srcFs": fs, "srcRemote": path,
            "dstFs": hostDir,
            "dstRemote": (hostDest as NSString).lastPathComponent,
        ])
        let size = (try? FileManager.default.attributesOfItem(
            atPath: hostDest)[.size] as? NSNumber)?.int64Value ?? -1
        return [
            "name": name,
            "path": path,
            "saved_to": guestDest,
            "size": size,
            "summary_zh": "已下载「\(path)」到 \(guestDest)（\(size) 字节）。",
        ]
    }

    private static func put(_ args: ISHOffload.Args) throws
        -> [String: Any] {
        let name = try requiredName(args)
        guard let guestSrc = args.value("--from"), !guestSrc.isEmpty else {
            throw ISHOffload.CommandError.invalidArgs(
                "缺少 --from <共享目录内的文件，如 /var/nexus/report.pdf>。")
        }
        guard let hostSrc = hostPath(forGuestPath: guestSrc) else {
            throw ISHOffload.CommandError.invalidArgs(
                "--from 必须在共享目录内（如 /var/nexus/report.pdf），收到「\(guestSrc)」。先把文件 cp 到 /var/nexus/。")
        }
        guard FileManager.default.fileExists(atPath: hostSrc) else {
            throw ISHOffload.CommandError.notFound(
                "共享目录里没有「\(guestSrc)」。")
        }
        let basename = (hostSrc as NSString).lastPathComponent
        var dest = try remotePath(args)
        if dest.isEmpty || dest.hasSuffix("/") { dest += basename }
        let hostDir = (hostSrc as NSString).deletingLastPathComponent
        let deadline = Date().addingTimeInterval(1800)
        let fs = try ISHRcloneSupport.ensureConfigured(name)
        try checkDeadline(deadline, "上传")
        _ = try ISHRcloneSupport.rpc("operations/copyfile", [
            "srcFs": hostDir, "srcRemote": basename,
            "dstFs": fs, "dstRemote": dest,
        ])
        return [
            "name": name,
            "from": guestSrc,
            "path": dest,
            "summary_zh": "已上传 \(guestSrc) 到「\(name)」的 \(dest)。",
        ]
    }

    // MARK: - mkdir / delete

    private static func mkdir(_ args: ISHOffload.Args) throws
        -> [String: Any] {
        let name = try requiredName(args)
        let path = try remotePath(args, required: true)
        let deadline = Date().addingTimeInterval(60)
        let fs = try ISHRcloneSupport.ensureConfigured(name)
        try checkDeadline(deadline, "建目录")
        _ = try ISHRcloneSupport.rpc(
            "operations/mkdir", ["fs": fs, "remote": path])
        return [
            "name": name,
            "path": path,
            "summary_zh": "已在「\(name)」创建目录 \(path)。",
        ]
    }

    private static func delete(_ args: ISHOffload.Args) throws
        -> [String: Any] {
        let name = try requiredName(args)
        let path = try remotePath(args, required: true)
        let deadline = Date().addingTimeInterval(300)
        let fs = try ISHRcloneSupport.ensureConfigured(name)
        try checkDeadline(deadline, "删除")
        // Stat first: files go through deletefile, directories through
        // purge (recursive). No stat result = nothing to delete.
        let statResult = try ISHRcloneSupport.rpc(
            "operations/stat", ["fs": fs, "remote": path]).result
        guard let item = statResult["item"] as? [String: Any] else {
            throw ISHOffload.CommandError.notFound(
                "「\(name)」上没有「\(path)」，未删除任何东西。")
        }
        let isDir = item["IsDir"] as? Bool ?? false
        try checkDeadline(deadline, "删除")
        _ = try ISHRcloneSupport.rpc(
            isDir ? "operations/purge" : "operations/deletefile",
            ["fs": fs, "remote": path])
        return [
            "name": name,
            "path": path,
            "was_dir": isDir,
            "summary_zh": "已删除「\(name)」的 \(path)\(isDir ? "（目录，含全部内容）" : "")。",
        ]
    }

    // MARK: - pull / push (sync-folder model)

    private static func sync(_ args: ISHOffload.Args, pull: Bool) throws
        -> [String: Any] {
        let name = try requiredName(args)
        let path = try remotePath(args)
        guard !path.split(separator: "/").contains("..") else {
            throw ISHOffload.CommandError.invalidArgs(
                "--path 不能包含 ..。")
        }
        // Local side mirrors the remote sub-path under drives/<name>/.
        var localURL = ISHOffload.workspaceHostURL
            .appendingPathComponent("drives", isDirectory: true)
            .appendingPathComponent(name, isDirectory: true)
        if !path.isEmpty {
            for component in path.split(separator: "/") {
                localURL = localURL.appendingPathComponent(
                    String(component), isDirectory: true)
            }
        }
        try FileManager.default.createDirectory(
            at: localURL, withIntermediateDirectories: true)
        let guestLocal = "/var/nexus/drives/\(name)"
            + (path.isEmpty ? "" : "/\(path)")
        let deadline = Date().addingTimeInterval(3600)
        let fs = try ISHRcloneSupport.ensureConfigured(name)
        let remoteFs = path.isEmpty ? fs : fs + path
        try checkDeadline(deadline, pull ? "pull 同步" : "push 同步")
        // sync/sync makes the destination match the source, INCLUDING
        // deleting destination files that the source does not have.
        _ = try ISHRcloneSupport.rpc("sync/sync", pull
            ? ["srcFs": remoteFs, "dstFs": localURL.path]
            : ["srcFs": localURL.path, "dstFs": remoteFs])
        return [
            "name": name,
            "path": path,
            "local": guestLocal,
            "direction": pull ? "pull" : "push",
            "summary_zh": pull
                ? "已把「\(name)」\(path.isEmpty ? "" : "的 \(path)") 同步到 \(guestLocal)（本地多余文件会被删除，与远程保持一致）。"
                : "已把 \(guestLocal) 同步回「\(name)」\(path.isEmpty ? "" : "的 \(path)")（远程多余文件会被删除，与本地保持一致）。",
        ]
    }

    // MARK: - Help

    private static let helpText = """
    apple-drive - 网络盘（WebDAV / SFTP / SMB / FTP / S3，经内置 rclone）

    用法:
      apple-drive remotes
      apple-drive add --name <名> --type <webdav|sftp|smb|ftp|s3> [连接参数]
      apple-drive remove --name <名>
      apple-drive test --name <名>
      apple-drive ls --name <名> [--path <远程目录>]
      apple-drive stat --name <名> --path <远程路径>
      apple-drive get --name <名> --path <远程文件> [--to /var/nexus/<文件>]
      apple-drive put --name <名> --from /var/nexus/<文件> [--path <远程路径>]
      apple-drive mkdir --name <名> --path <远程目录>
      apple-drive delete --name <名> --path <远程路径>
      apple-drive pull --name <名> [--path <远程目录>]
      apple-drive push --name <名> [--path <远程目录>]

    add 的连接参数（按类型）:
      webdav  --url https://host/dav [--user U] [--pass P] [--insecure]
      sftp    --host H --user U [--port 22] [--pass P]
      smb     --host H [--user U] [--pass P] [--domain D] [--port 445]
              （共享名写在 --path 里，如 --path share/docs；不填 user 为匿名）
      ftp     --host H [--user U] [--pass P] [--port 21]（不填 user 为 anonymous）
      s3      --access-key K --secret-key S [--endpoint URL] [--region R]
              （填 endpoint 为 S3 兼容存储，不填为 AWS）
      --insecure  不校验证书。注意这是 rclone 全局开关：最近配置的
                  网络盘决定所有盘是否校验，不要混用严格与不严格的盘。

    通用选项:
      --help, -h   显示本帮助
      --compact    紧凑 JSON
      -q, --quiet  只输出 data

    说明（重要）:
      - 没有 FUSE 挂载：当前 iSH 引擎没有 netfs，远程盘不会变成 guest
        目录。用 ls/stat/get/put 直接操作远程，或用 pull 把远程目录
        同步到 /var/nexus/drives/<名> 再用本地工具处理，改完 push 回去。
      - pull/push 是镜像同步：目标端多余的文件会被删除，与源端保持
        一致。执行前确认方向没写反。
      - 密码存在 iOS 钥匙串，不进配置文件；但 add 时密码经命令行参数
        传入，会留在 shell 历史里，事后请清理。
      - 每次远程调用在 Go 里阻塞执行、无法中断（Ctrl-C 无效）：连接
        超时 20 秒、IO 超时 300 秒。大文件传输期间命令会长时间无输出，
        这是正常现象，不要重复执行同一命令。
      - 代理：nexus-proxy 的 backup 路由决定网络盘流量走向（SFTP/FTP
        走 SOCKS，WebDAV/S3 走 HTTP 代理）；SMB 不支持代理，永远直连。

    示例:
      apple-drive add --name nas --type smb --host 192.168.1.10 --user me --pass secret
      apple-drive ls --name nas --path share/docs
      apple-drive pull --name nas --path share/docs
      apple-drive get --name nas --path share/report.pdf

    """
}
