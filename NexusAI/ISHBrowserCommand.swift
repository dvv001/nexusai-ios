// ISHBrowserCommand.swift
// NexusAI — `minis-browser-use` native offload command (Batch C).
//
// Drives the local multi-tab WKWebView browser (ISHBrowserManager)
// from the shell. CLI surface mirrors Open Minis' minis-browser-use:
// `<action> --flag value` or `--json '<obj>'`, JSON envelope
// {ok,tool,action,data,timestamp} on stdout, help on stderr exit 0,
// --compact / -q, exit codes 0/1/2/3/4. NexusAI additions: `show` /
// `hide` (present/dismiss the takeover UI), `snapshot` with element
// refs (e1, e2, ...) usable via --ref, `extract`, `wait`.
// Original implementation; no Minis source is reproduced.
//
// Threading: handler blocks the guest thread; all WKWebView work is
// dispatched to the main queue and awaited with a hard deadline
// (navigate 60 s, others 30 s, screenshot 45 s). shell_exec defaults
// to 60 s — pass timeoutSeconds for navigate/screenshot chains.
//
// Screenshots/downloads land in /var/nexus/browser/ (host
// Documents/workspace/browser) and the guest path is returned;
// base64 only with --with-base64. execute_js is deliberately
// available (agent automation needs it) but bounded: script length
// cap, result must JSON-serialize, errors reported honestly.

import Foundation
import UIKit
import WebKit

@objc public final class ISHBrowserCommand: NSObject {

    private static let tool = "minis-browser-use"
    private typealias CommandError = ISHOffload.CommandError

    private static let actions: Set<String> = [
        "navigate", "open", "screenshot", "click", "type", "fill",
        "get_text", "extract", "scroll", "get_page_info", "execute_js",
        "find_elements", "snapshot", "hover", "get_readable",
        "set_user_agent", "set_viewport", "get_backbone", "fetch",
        "new_tab", "close_tab", "list_tabs", "switch_tab",
        "get_cookies", "set_cookies", "scroll_and_collect",
        "wait_for_dom_stable", "wait", "back", "forward", "reload",
        "show", "hide", "status",
    ]

    @objc public static func run(arguments: [String],
                                 stdoutFd: Int32,
                                 stderrFd: Int32) -> Int32 {
        // Bare invocation -> help (Minis discovery behaviour).
        if arguments.isEmpty {
            ISHOffload.writeAll(stderrFd, helpText)
            return 0
        }
        let args = ISHOffload.parse(
            arguments,
            valueOptions: [
                "--url", "--selector", "--ref", "--text", "--direction",
                "--script", "--item-selector", "--item_selector",
                "--user-agent", "--ua", "--coordinate-x", "--x",
                "--coordinate-y", "--y", "--amount", "--max-depth",
                "--max_depth", "--tab-id", "--tab_id", "--scroll-count",
                "--scroll_count", "--timeout", "--width", "--height",
                "--keywords", "--cookies", "--cookies-file", "--json",
                "--output", "--wait-ms",
            ],
            boolFlags: ["--fuzzy", "--reset", "--full-page",
                        "--full_page", "--fullpage", "--with-base64",
                        "--submit", "--html"])
        if args.help {
            ISHOffload.writeAll(stderrFd, helpText)
            return 0
        }
        if let unknown = args.unknown {
            return ISHOffload.fail(
                tool: tool, action: "execute", stdoutFd: stdoutFd,
                stderrFd: stderrFd,
                error: .invalidArgs(
                    "未知选项 '\(unknown)'。用 --help 查看详情。"),
                args: args, helpText: helpText)
        }

        // Resolve action + parameters (argv flags, or --json object).
        var params: [String: Any] = [:]
        var action: String?
        if let jsonRaw = args.value("--json") {
            guard let data = jsonRaw.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data),
                  let dict = obj as? [String: Any] else {
                return ISHOffload.fail(
                    tool: tool, action: "execute", stdoutFd: stdoutFd,
                    stderrFd: stderrFd,
                    error: .invalidArgs("--json 必须是 JSON 对象。"),
                    args: args)
            }
            params = dict
            action = dict["action"] as? String
        } else {
            action = args.positionals.first
            for (flag, key) in [
                ("--url", "url"), ("--selector", "selector"),
                ("--ref", "ref"), ("--text", "text"),
                ("--direction", "direction"), ("--script", "script"),
                ("--item-selector", "item_selector"),
                ("--item_selector", "item_selector"),
                ("--user-agent", "user_agent"), ("--ua", "user_agent"),
                ("--keywords", "keywords"),
                ("--cookies", "cookies"),
                ("--cookies-file", "cookies_file"),
                ("--output", "output"),
            ] {
                if let v = args.value(flag) { params[key] = v }
            }
            for (flag, key) in [
                ("--coordinate-x", "coordinate_x"), ("--x", "coordinate_x"),
                ("--coordinate-y", "coordinate_y"), ("--y", "coordinate_y"),
                ("--amount", "amount"), ("--max-depth", "max_depth"),
                ("--max_depth", "max_depth"), ("--tab-id", "tab_id"),
                ("--tab_id", "tab_id"), ("--scroll-count", "scroll_count"),
                ("--scroll_count", "scroll_count"),
                ("--timeout", "timeout"), ("--width", "width"),
                ("--height", "height"), ("--wait-ms", "wait_ms"),
            ] {
                if let v = args.value(flag) {
                    // An unparseable/non-finite number used to be
                    // silently dropped, so e.g. --tab-id abc quietly
                    // targeted the active tab instead of erroring.
                    guard let n = Double(v), n.isFinite else {
                        return ISHOffload.fail(
                            tool: tool, action: "execute",
                            stdoutFd: stdoutFd, stderrFd: stderrFd,
                            error: .invalidArgs(
                                "\(flag) 需要有限数值，收到 '\(v)'。"),
                            args: args, helpText: helpText)
                    }
                    params[key] = n
                }
            }
            if args.flags.contains("--fuzzy") { params["fuzzy"] = true }
            if args.flags.contains("--reset") { params["reset"] = true }
            if args.flags.contains("--full-page")
                || args.flags.contains("--full_page")
                || args.flags.contains("--fullpage") {
                params["full_page"] = true
            }
            if args.flags.contains("--with-base64") {
                params["with_base64"] = true
            }
            if args.flags.contains("--submit") { params["submit"] = true }
            if args.flags.contains("--html") { params["html"] = true }
            // Positional URL sugar: navigate https://example.com
            if params["url"] == nil, args.positionals.count > 1 {
                params["url"] = args.positionals[1]
            }
        }

        guard let actionName = action, !actionName.isEmpty else {
            return ISHOffload.fail(
                tool: tool, action: "execute", stdoutFd: stdoutFd,
                stderrFd: stderrFd,
                error: .invalidArgs("缺少 <action>。用 --help 查看详情。"),
                args: args, helpText: helpText)
        }
        guard actions.contains(actionName) else {
            return ISHOffload.fail(
                tool: tool, action: actionName, stdoutFd: stdoutFd,
                stderrFd: stderrFd,
                error: .invalidArgs(
                    "未知 action '\(actionName)'。用 --help 查看详情。"),
                args: args, helpText: helpText)
        }

        let budget: TimeInterval =
            ["navigate", "open", "new_tab", "fetch", "scroll_and_collect"]
                .contains(actionName) ? 75
            : actionName == "screenshot" ? 50 : 35
        let deadline = Date().addingTimeInterval(budget)

        // Serialize browser actions across guest threads: the agent
        // exec path and a terminal-shell invocation can otherwise
        // interleave async actions on the same tab (navigate vs
        // screenshot, waiter cross-talk). The slot is released when
        // perform actually finishes — not when this caller times
        // out — so a late completion cannot overlap the next action.
        guard acquireBrowserSlot(deadline: deadline) else {
            return ISHOffload.fail(
                tool: tool, action: actionName, stdoutFd: stdoutFd,
                stderrFd: stderrFd,
                error: .timeout(
                    "另一个浏览器动作仍在执行，本次未排队执行；稍后重试。"),
                args: args)
        }
        let outcome: Result<[String: Any], CommandError>? =
            ISHOffload.awaitValue(deadline: deadline) { done in
                DispatchQueue.main.async {
                    perform(action: actionName, params: params,
                            deadline: deadline) { result in
                        releaseBrowserSlot()
                        done(result)
                    }
                }
            }
        guard let outcome else {
            return ISHOffload.fail(
                tool: tool, action: actionName, stdoutFd: stdoutFd,
                stderrFd: stderrFd,
                error: .timeout(
                    "浏览器动作超时（\(Int(budget)) 秒）。标签页状态未重置，"
                    + "先跑 list_tabs 确认，再重试；navigate 链请给 "
                    + "shell_exec 更大的 timeoutSeconds。"),
                args: args)
        }
        switch outcome {
        case .success(let data):
            return ISHOffload.succeed(tool: tool, action: actionName,
                                      stdoutFd: stdoutFd, data: data,
                                      args: args)
        case .failure(let error):
            return ISHOffload.fail(tool: tool, action: actionName,
                                   stdoutFd: stdoutFd, stderrFd: stderrFd,
                                   error: error, args: args)
        }
    }

    // MARK: - Action serialization

    private static let slotCondition = NSCondition()
    private static var slotBusy = false

    private static func acquireBrowserSlot(deadline: Date) -> Bool {
        slotCondition.lock()
        defer { slotCondition.unlock() }
        while slotBusy {
            if !slotCondition.wait(until: deadline) { return false }
        }
        slotBusy = true
        return true
    }

    private static func releaseBrowserSlot() {
        slotCondition.lock()
        slotBusy = false
        slotCondition.broadcast()
        slotCondition.unlock()
    }

    // MARK: - Parameter helpers

    private static func str(_ params: [String: Any],
                            _ key: String) -> String? {
        if let s = params[key] as? String, !s.isEmpty { return s }
        return nil
    }

    private static func num(_ params: [String: Any],
                            _ key: String) -> Double? {
        // Finite only: NaN/Inf from --json used to flow into JS
        // interpolation and Int() conversions (the latter traps).
        // Numeric strings are accepted (--json clients send both).
        if let n = (params[key] as? NSNumber)?.doubleValue {
            return n.isFinite ? n : nil
        }
        if let s = params[key] as? String,
           let n = Double(s), n.isFinite {
            return n
        }
        return nil
    }

    /// Clamped integer parameter; Int(Double) traps on huge values,
    /// so never convert an unclamped num() directly.
    private static func intParam(_ params: [String: Any],
                                 _ key: String,
                                 range: ClosedRange<Int>) -> Int? {
        guard let n = num(params, key) else { return nil }
        return Int(min(max(n, Double(range.lowerBound)),
                       Double(range.upperBound)))
    }

    private static func flag(_ params: [String: Any],
                             _ key: String) -> Bool {
        if let b = (params[key] as? NSNumber)?.boolValue { return b }
        if let s = params[key] as? String {
            return s == "true" || s == "1"
        }
        return false
    }

    private static func requireURL(_ params: [String: Any]) throws -> URL {
        guard let raw = str(params, "url") else {
            throw CommandError.invalidArgs("缺少 --url。")
        }
        guard raw.count <= 8192 else {
            throw CommandError.invalidArgs("--url 过长（上限 8192 字符）。")
        }
        let candidate = raw.contains("://") || raw.hasPrefix("about:")
            ? raw : "https://" + raw
        guard let url = URL(string: candidate),
              let scheme = url.scheme?.lowercased(),
              ["http", "https", "about"].contains(scheme) else {
            throw CommandError.invalidArgs("URL 无效或协议不支持: \(raw)")
        }
        return url
    }

    // MARK: - Dispatch (main queue)

    private static func perform(
        action: String, params: [String: Any], deadline: Date,
        done: @escaping (Result<[String: Any], CommandError>) -> Void
    ) {
        let manager = ISHBrowserManager.shared
        do {
            switch action {
            case "status", "list_tabs":
                done(.success(withText(manager.stateInfo(),
                                       "\(manager.tabs.count) 个标签页")))
            case "show":
                let ok = manager.present()
                var data = manager.stateInfo()
                data["presented"] = ok
                done(ok ? .success(withText(data, "浏览器已打开，可手动接管"))
                        : .failure(.failed("无法打开浏览器界面（无可用窗口）。")))
            case "hide":
                manager.dismiss()
                done(.success(withText(manager.stateInfo(),
                                       "浏览器已收起，标签页保留")))
            case "new_tab":
                let url = str(params, "url") != nil
                    ? try requireURL(params) : nil
                guard let tab = manager.newTab(url: url) else {
                    throw CommandError.failed(
                        "标签页已达上限（\(ISHBrowserManager.maxTabs) 个），"
                        + "先 close_tab 一个。")
                }
                if url != nil {
                    waitNavigation(tab, deadline: deadline) { result in
                        done(result.map {
                            withText(manager.tabInfo(tab),
                                     "新标签页已打开: \(tab.urlString)")
                        })
                    }
                } else {
                    done(.success(withText(manager.tabInfo(tab),
                                           "新标签页已打开")))
                }
            case "close_tab":
                let id = intParam(params, "tab_id", range: 0...1_000_000)
                guard manager.closeTab(id: id) else {
                    throw CommandError.notFound("标签页不存在。")
                }
                done(.success(withText(manager.stateInfo(), "标签页已关闭")))
            case "switch_tab":
                guard let id = intParam(params, "tab_id", range: 0...1_000_000) else {
                    throw CommandError.invalidArgs("缺少 --tab-id。")
                }
                guard manager.switchTab(id: id) else {
                    throw CommandError.notFound("标签页 \(id) 不存在。")
                }
                done(.success(withText(manager.stateInfo(),
                                       "已切换到标签页 \(id)")))
            case "navigate", "open":
                let url = try requireURL(params)
                let tab = try targetTab(manager, params)
                tab.lastError = nil
                tab.webView.load(URLRequest(url: url))
                waitNavigation(tab, deadline: deadline) { result in
                    done(result.map {
                        pageData(tab, text: "已打开 \(tab.urlString)")
                    })
                }
            case "back", "forward", "reload":
                let tab = try targetTab(manager, params)
                tab.lastError = nil
                if action == "back" {
                    guard tab.webView.canGoBack else {
                        throw CommandError.failed("没有可后退的页面。")
                    }
                    tab.webView.goBack()
                } else if action == "forward" {
                    guard tab.webView.canGoForward else {
                        throw CommandError.failed("没有可前进的页面。")
                    }
                    tab.webView.goForward()
                } else {
                    tab.webView.reload()
                }
                waitNavigation(tab, deadline: deadline) { result in
                    done(result.map {
                        pageData(tab, text: "当前页面 \(tab.urlString)")
                    })
                }
            case "screenshot":
                let tab = try targetTab(manager, params)
                screenshot(tab: tab, params: params,
                           deadline: deadline, done: done)
            case "fetch":
                let url = try requireURL(params)
                fetch(url: url, deadline: deadline, done: done)
            case "get_cookies":
                getCookies(params: params, deadline: deadline, done: done)
            case "set_cookies":
                let tab = manager.ensureTab()
                setCookies(tab: tab, params: params,
                           deadline: deadline, done: done)
            case "set_user_agent":
                let tab = try targetTab(manager, params)
                let ua = try userAgentString(str(params, "user_agent"))
                tab.webView.customUserAgent = ua
                var data = manager.tabInfo(tab)
                data["user_agent"] = ua ?? NSNull()
                done(.success(withText(
                    data, "User-Agent 已切换（仅本标签页，刷新后生效）")))
            case "set_viewport":
                if flag(params, "reset") {
                    manager.setViewportOverride(nil)
                } else {
                    guard let w = num(params, "width"),
                          let h = num(params, "height"),
                          w >= 200, h >= 200, w <= 4096, h <= 4096 else {
                        throw CommandError.invalidArgs(
                            "set_viewport 需要 --width/--height（200–4096）"
                            + "或 --reset。")
                    }
                    manager.setViewportOverride(
                        CGSize(width: w, height: h))
                }
                done(.success(withText(manager.stateInfo(),
                                       "视口已更新")))
            default:
                // Everything else is a JS-driven page action.
                let tab = try targetTab(manager, params)
                pageAction(action: action, tab: tab, params: params,
                           deadline: deadline, done: done)
            }
        } catch let error as CommandError {
            done(.failure(error))
        } catch {
            done(.failure(.failed(error.localizedDescription)))
        }
    }

    private static func targetTab(
        _ manager: ISHBrowserManager, _ params: [String: Any]
    ) throws -> ISHBrowserTab {
        if let id = intParam(params, "tab_id", range: 0...1_000_000) {
            guard let tab = manager.tab(id: id) else {
                throw CommandError.notFound("标签页 \(id) 不存在。")
            }
            return tab
        }
        return manager.ensureTab()
    }

    private static func withText(_ data: [String: Any],
                                 _ text: String) -> [String: Any] {
        var data = data
        data["text"] = text
        data["success"] = true
        return data
    }

    private static func pageData(_ tab: ISHBrowserTab,
                                 text: String) -> [String: Any] {
        withText([
            "tab_id": tab.id,
            "title": tab.title,
            "page_url": tab.urlString,
            "url": tab.urlString,
        ], text)
    }

    /// Wait for the tab's current navigation, bounded by deadline.
    /// If nothing is loading, succeed immediately.
    private static func waitNavigation(
        _ tab: ISHBrowserTab, deadline: Date,
        done: @escaping (Result<Void, CommandError>) -> Void
    ) {
        // Give WebKit a beat to register the provisional navigation.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            if !tab.webView.isLoading && !tab.isLoadingPage {
                // A load that already failed inside the grace beat
                // is a failure, not a success (lastError is cleared
                // before navigate/back/forward/reload, and a fresh
                // tab starts with none).
                if let message = tab.lastError {
                    done(.failure(.failed("页面加载失败: \(message)")))
                } else {
                    done(.success(()))
                }
                return
            }
            var finished = false
            let finish: (Result<Void, CommandError>) -> Void = { r in
                if finished { return }
                finished = true
                done(r)
            }
            tab.navigationWaiters.append { result in
                switch result {
                case .success:
                    finish(.success(()))
                case .failure(let error):
                    finish(.failure(.failed(
                        "页面加载失败: \(error.localizedDescription)")))
                }
            }
            let remain = max(1, deadline.timeIntervalSinceNow - 1)
            DispatchQueue.main.asyncAfter(
                deadline: .now() + remain) {
                // Stop waiting, not the load: page may still settle;
                // report timeout honestly with current URL.
                finish(.failure(.timeout(
                    "页面加载超时，当前 URL: \(tab.urlString)。"
                    + "可用 get_page_info / screenshot 查看现状。")))
            }
        }
    }

    private static func userAgentString(_ raw: String?) throws -> String? {
        switch raw?.lowercased() {
        case nil, "default", "reset":
            return nil
        case "mobile_safari", "mobile":
            return "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) "
                + "AppleWebKit/605.1.15 (KHTML, like Gecko) "
                + "Version/17.0 Mobile/15E148 Safari/604.1"
        case "desktop_safari", "desktop":
            return "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) "
                + "AppleWebKit/605.1.15 (KHTML, like Gecko) "
                + "Version/17.0 Safari/605.1.15"
        case .some(let custom) where custom.count > 12:
            return raw
        default:
            throw CommandError.invalidArgs(
                "--user-agent 取 mobile_safari / desktop_safari / "
                + "自定义 UA 字符串。")
        }
    }
}

// MARK: - JS-driven page actions

extension ISHBrowserCommand {

    /// Evaluate JS that returns a JSON string; parse it back.
    /// The script body must `return` a JSON-serializable value.
    private static func evalJSON(
        tab: ISHBrowserTab, body: String, deadline: Date,
        done: @escaping (Result<Any, CommandError>) -> Void
    ) {
        let wrapped = """
        (function(){ try { var r = (function(){ \(body) })(); \
        return JSON.stringify({ok:true, value:(r===undefined?null:r)}); } \
        catch(e){ return JSON.stringify({ok:false, \
        error:String(e && e.message || e)}); } })()
        """
        var finished = false
        let finish: (Result<Any, CommandError>) -> Void = { r in
            if finished { return }
            finished = true
            done(r)
        }
        tab.webView.evaluateJavaScript(wrapped) { value, error in
            if let error {
                finish(.failure(.failed(
                    "JS 执行失败: \(error.localizedDescription)")))
                return
            }
            guard let text = value as? String else {
                finish(.success(value ?? NSNull()))
                return
            }
            // Bound the result: execute_js returning a huge string
            // would otherwise be parsed, re-serialized and pushed
            // through the sandbox pipe at full size (jetsam vector).
            guard text.count <= 262_144 else {
                finish(.failure(.failed(
                    "JS 返回结果过大（\(text.count) 字符，上限 262144）；"
                    + "请在脚本里 slice 后分段取。")))
                return
            }
            guard let data = text.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data),
                  let dict = obj as? [String: Any] else {
                finish(.success(text))
                return
            }
            if (dict["ok"] as? NSNumber)?.boolValue == true {
                finish(.success(dict["value"] ?? NSNull()))
            } else {
                finish(.failure(.failed(
                    "JS 错误: \(dict["error"] as? String ?? "未知")")))
            }
        }
        let remain = max(1, deadline.timeIntervalSinceNow - 1)
        DispatchQueue.main.asyncAfter(deadline: .now() + remain) {
            finish(.failure(.timeout("JS 执行超时。")))
        }
    }

    private static func jsString(_ s: String) -> String {
        let data = try? JSONSerialization.data(
            withJSONObject: [s], options: [])
        let text = data.flatMap { String(data: $0, encoding: .utf8) }
            ?? "[\"\"]"
        return String(text.dropFirst().dropLast())
    }

    /// Selector expression honouring --ref (snapshot refs) first.
    private static func elementExpr(_ params: [String: Any]) throws
        -> String {
        if let ref = str(params, "ref") {
            // Snapshot refs are e1, e2, ...; anything else is a
            // caller bug (and interpolating it raw broke the JS).
            guard ref.count <= 8, ref.hasPrefix("e"),
                  ref.dropFirst().allSatisfy({ $0.isNumber }) else {
                throw CommandError.invalidArgs(
                    "--ref 格式应为 snapshot 给出的 eN（如 e3）。")
            }
            return "document.querySelector('[data-nexus-ref=\"\(ref)\"]')"
        }
        if let selector = str(params, "selector") {
            return "document.querySelector(\(jsString(selector)))"
        }
        throw CommandError.invalidArgs(
            "缺少 --selector 或 --ref（ref 来自 snapshot）。")
    }

    private static func pageAction(
        action: String, tab: ISHBrowserTab, params: [String: Any],
        deadline: Date,
        done: @escaping (Result<[String: Any], CommandError>) -> Void
    ) {
        let finish: (Result<Any, CommandError>, String) -> Void = {
            result, text in
            switch result {
            case .success(let value):
                var data = pageData(tab, text: text)
                data["result"] = value
                done(.success(data))
            case .failure(let error):
                done(.failure(error))
            }
        }
        do {
            switch action {
            case "get_page_info":
                evalJSON(tab: tab, body: """
                    return {title: document.title, url: location.href,
                      ready_state: document.readyState,
                      scroll_x: window.scrollX, scroll_y: window.scrollY,
                      inner_width: window.innerWidth,
                      inner_height: window.innerHeight,
                      body_text_length: document.body ?
                        document.body.innerText.length : 0};
                    """, deadline: deadline) { finish($0, "页面信息") }
            case "snapshot":
                evalJSON(tab: tab, body: snapshotJS,
                         deadline: deadline) {
                    finish($0, "页面快照（ref 可用于 click/type --ref）")
                }
            case "find_elements":
                guard let selector = str(params, "selector") else {
                    throw CommandError.invalidArgs("缺少 --selector。")
                }
                evalJSON(tab: tab, body: """
                    var els = Array.from(document.querySelectorAll(
                      \(jsString(selector)))).slice(0, 100);
                    return els.map(function(el, i){
                      el.setAttribute('data-nexus-ref', 'e' + (i + 1));
                      var r = el.getBoundingClientRect();
                      return {ref: 'e' + (i + 1),
                        tag: el.tagName.toLowerCase(),
                        text: (el.innerText || el.value || '')
                          .trim().slice(0, 200),
                        href: el.href || null,
                        x: Math.round(r.x), y: Math.round(r.y),
                        width: Math.round(r.width),
                        height: Math.round(r.height)}; });
                    """, deadline: deadline) {
                    finish($0, "找到的元素（ref 可用于 click/type）")
                }
            case "click":
                let body: String
                if let x = num(params, "coordinate_x"),
                   let y = num(params, "coordinate_y") {
                    body = """
                        var el = document.elementFromPoint(\(x), \(y));
                        if (!el) throw new Error('该坐标没有元素');
                        el.scrollIntoView({block:'center'});
                        ['mousedown','mouseup','click'].forEach(
                          function(t){ el.dispatchEvent(new MouseEvent(t,
                            {bubbles:true, clientX:\(x), clientY:\(y)})); });
                        return {clicked: el.tagName.toLowerCase(),
                          text: (el.innerText||'').trim().slice(0,100)};
                        """
                } else {
                    body = """
                        var el = \(try elementExpr(params));
                        if (!el) throw new Error('元素不存在（先 snapshot 确认）');
                        el.scrollIntoView({block:'center'});
                        el.click();
                        return {clicked: el.tagName.toLowerCase(),
                          text: (el.innerText||el.value||'')
                            .trim().slice(0,100),
                          href: el.href || null};
                        """
                }
                evalJSON(tab: tab, body: body, deadline: deadline) {
                    result in
                    // Click may navigate; give it a moment, then
                    // report the (possibly new) page.
                    DispatchQueue.main.asyncAfter(
                        deadline: .now() + 0.8) {
                        finish(result, "已点击，当前页面 \(tab.urlString)")
                    }
                }
            case "type", "fill":
                guard let text = params["text"] as? String else {
                    throw CommandError.invalidArgs("缺少 --text。")
                }
                guard text.count <= 50_000 else {
                    throw CommandError.invalidArgs(
                        "--text 过长（上限 50000 字符）。")
                }
                let submit = flag(params, "submit")
                evalJSON(tab: tab, body: """
                    var el = \(try elementExpr(params));
                    if (!el) throw new Error('元素不存在（先 snapshot 确认）');
                    el.scrollIntoView({block:'center'});
                    el.focus();
                    var proto = el.tagName === 'TEXTAREA'
                      ? HTMLTextAreaElement.prototype
                      : HTMLInputElement.prototype;
                    var setter = Object.getOwnPropertyDescriptor(
                      proto, 'value');
                    if (setter && setter.set && 'value' in el) {
                      setter.set.call(el, \(jsString(text)));
                    } else if (el.isContentEditable) {
                      el.innerText = \(jsString(text));
                    } else { el.value = \(jsString(text)); }
                    el.dispatchEvent(new Event('input', {bubbles:true}));
                    el.dispatchEvent(new Event('change', {bubbles:true}));
                    \(submit ? """
                    el.dispatchEvent(new KeyboardEvent('keydown',
                      {key:'Enter', code:'Enter', bubbles:true}));
                    if (el.form) el.form.requestSubmit
                      ? el.form.requestSubmit() : el.form.submit();
                    """ : "")
                    return {filled: el.tagName.toLowerCase(),
                      value: ('value' in el ? el.value : el.innerText)
                        .slice(0, 200)};
                    """, deadline: deadline) {
                    result in
                    DispatchQueue.main.asyncAfter(
                        deadline: .now() + 0.8) {
                        finish(result, "已填写，当前页面 \(tab.urlString)")
                    }
                }
            case "hover":
                evalJSON(tab: tab, body: """
                    var el = \(try elementExpr(params));
                    if (!el) throw new Error('元素不存在');
                    el.scrollIntoView({block:'center'});
                    ['mouseover','mouseenter','mousemove'].forEach(
                      function(t){ el.dispatchEvent(new MouseEvent(t,
                        {bubbles:true})); });
                    return {hovered: el.tagName.toLowerCase()};
                    """, deadline: deadline) { finish($0, "已悬停") }
            case "get_text", "extract":
                let wantHTML = flag(params, "html")
                let expr = str(params, "selector") != nil
                    || str(params, "ref") != nil
                    ? try elementExpr(params) : "document.body"
                evalJSON(tab: tab, body: """
                    var el = \(expr);
                    if (!el) throw new Error('元素不存在');
                    var s = \(wantHTML ? "el.outerHTML" : "el.innerText || ''");
                    return {text: s.slice(0, 50000),
                      length: s.length, truncated: s.length > 50000};
                    """, deadline: deadline) {
                    finish($0, wantHTML ? "已提取 HTML" : "已提取文本")
                }
            case "get_readable":
                evalJSON(tab: tab, body: """
                    var el = document.querySelector('article')
                      || document.querySelector('main')
                      || document.querySelector('[role=main]')
                      || document.body;
                    var clone = el.cloneNode(true);
                    clone.querySelectorAll(
                      'script,style,nav,header,footer,aside,form,' +
                      'iframe,noscript,button').forEach(
                      function(n){ n.remove(); });
                    var s = (clone.innerText || '')
                      .replace(/\\n{3,}/g, '\\n\\n').trim();
                    return {title: document.title,
                      text: s.slice(0, 50000), length: s.length,
                      truncated: s.length > 50000};
                    """, deadline: deadline) { finish($0, "已提取正文") }
            case "get_backbone":
                let depth = intParam(params, "max_depth", range: 0...12) ?? 4
                evalJSON(tab: tab, body: """
                    function walk(el, d){
                      if (d > \(depth)) return null;
                      var kids = [];
                      for (var i = 0; i < el.children.length
                           && kids.length < 30; i++) {
                        var k = walk(el.children[i], d + 1);
                        if (k) kids.push(k);
                      }
                      var own = Array.from(el.childNodes)
                        .filter(function(n){ return n.nodeType === 3; })
                        .map(function(n){ return n.textContent.trim(); })
                        .join(' ').slice(0, 80);
                      return {tag: el.tagName.toLowerCase(),
                        id: el.id || null,
                        class: (el.className || '').toString()
                          .slice(0, 60) || null,
                        text: own || null, children: kids};
                    }
                    return walk(document.body, 0);
                    """, deadline: deadline) { finish($0, "DOM 骨架") }
            case "scroll":
                let direction = str(params, "direction") ?? "down"
                guard direction == "up" || direction == "down" else {
                    throw CommandError.invalidArgs(
                        "--direction 取 up 或 down。")
                }
                let amount = min(max(abs(num(params, "amount") ?? 600),
                                     0), 100_000)
                let delta = direction == "up" ? -amount : amount
                let body: String
                if str(params, "selector") != nil
                    || str(params, "ref") != nil {
                    body = """
                        var el = \(try elementExpr(params));
                        if (!el) throw new Error('元素不存在');
                        el.scrollIntoView({block:'center'});
                        return {scroll_y: window.scrollY};
                        """
                } else {
                    body = """
                        window.scrollBy(0, \(delta));
                        return {scroll_y: window.scrollY,
                          scroll_height: document.documentElement
                            .scrollHeight};
                        """
                }
                evalJSON(tab: tab, body: body, deadline: deadline) {
                    finish($0, "已滚动")
                }
            case "execute_js":
                guard let script = str(params, "script") else {
                    throw CommandError.invalidArgs("缺少 --script。")
                }
                guard script.count <= 20000 else {
                    throw CommandError.invalidArgs(
                        "--script 过长（上限 20000 字符）；"
                        + "长脚本请写文件后分段执行。")
                }
                evalJSON(tab: tab, body: script, deadline: deadline) {
                    finish($0, "JS 已执行")
                }
            case "wait", "wait_for_dom_stable":
                let timeoutMs = min(max(
                    num(params, "timeout") ?? num(params, "wait_ms")
                        ?? 5000, 0), 60_000)
                waitStable(tab: tab, timeoutMs: timeoutMs,
                           deadline: deadline) {
                    finish($0, "DOM 已稳定")
                }
            case "scroll_and_collect":
                try scrollAndCollect(tab: tab, params: params,
                                     deadline: deadline) {
                    finish($0, "滚动收集完成")
                }
            default:
                throw CommandError.invalidArgs("未知 action '\(action)'。")
            }
        } catch let error as CommandError {
            done(.failure(error))
        } catch {
            done(.failure(.failed(error.localizedDescription)))
        }
    }

    private static let snapshotJS = """
        var sel = 'a[href], button, input, textarea, select, ' +
          '[role=button], [role=link], [onclick], summary, ' +
          '[contenteditable=true]';
        var els = Array.from(document.querySelectorAll(sel))
          .filter(function(el){
            var r = el.getBoundingClientRect();
            var st = getComputedStyle(el);
            return r.width > 0 && r.height > 0
              && st.visibility !== 'hidden' && st.display !== 'none';
          }).slice(0, 200);
        var items = els.map(function(el, i){
          var ref = 'e' + (i + 1);
          el.setAttribute('data-nexus-ref', ref);
          var r = el.getBoundingClientRect();
          return {ref: ref, tag: el.tagName.toLowerCase(),
            type: el.getAttribute('type') || null,
            text: (el.innerText || el.value || el.placeholder
              || el.getAttribute('aria-label') || '')
              .trim().replace(/\\s+/g, ' ').slice(0, 120),
            href: el.href || null,
            x: Math.round(r.x), y: Math.round(r.y),
            width: Math.round(r.width), height: Math.round(r.height)};
        });
        return {title: document.title, url: location.href,
          element_count: items.length, elements: items,
          body_text_preview: (document.body
            ? document.body.innerText : '').slice(0, 2000)};
        """

    private static func waitStable(
        tab: ISHBrowserTab, timeoutMs: Double, deadline: Date,
        done: @escaping (Result<Any, CommandError>) -> Void
    ) {
        // Poll readyState + DOM mutation quiet period from Swift side
        // (evaluateJavaScript cannot await a long-lived promise).
        let limit = min(Date().addingTimeInterval(timeoutMs / 1000),
                        deadline.addingTimeInterval(-1))
        var lastLength = -1
        var quietPolls = 0
        func poll() {
            evalJSON(tab: tab, body: """
                return {ready: document.readyState,
                  len: document.documentElement.outerHTML.length};
                """, deadline: deadline) { result in
                switch result {
                case .failure(let error):
                    done(.failure(error))
                case .success(let value):
                    let dict = value as? [String: Any] ?? [:]
                    let len = (dict["len"] as? NSNumber)?.intValue ?? -1
                    let ready = dict["ready"] as? String ?? ""
                    if len == lastLength && ready == "complete" {
                        quietPolls += 1
                    } else {
                        quietPolls = 0
                        lastLength = len
                    }
                    if quietPolls >= 2 {
                        done(.success(["stable": true,
                                       "ready_state": ready]))
                    } else if Date() > limit {
                        done(.success(["stable": false,
                                       "ready_state": ready,
                                       "note": "等待超时，DOM 仍在变化"]))
                    } else {
                        DispatchQueue.main.asyncAfter(
                            deadline: .now() + 0.4) { poll() }
                    }
                }
            }
        }
        poll()
    }

    private static func scrollAndCollect(
        tab: ISHBrowserTab, params: [String: Any], deadline: Date,
        done: @escaping (Result<Any, CommandError>) -> Void
    ) throws {
        guard let itemSelector = str(params, "item_selector") else {
            throw CommandError.invalidArgs("缺少 --item-selector。")
        }
        let count = intParam(params, "scroll_count", range: 1...30) ?? 5
        let keywords = (str(params, "keywords") ?? "")
            .split(whereSeparator: { ", \t".contains($0) })
            .map(String.init)
        var collected: [String] = []
        var seen = Set<String>()
        var step = 0
        func collect() {
            evalJSON(tab: tab, body: """
                var els = Array.from(document.querySelectorAll(
                  \(jsString(itemSelector)))).slice(0, 500);
                window.scrollBy(0, window.innerHeight);
                return els.map(function(el){
                  return (el.innerText || '').trim()
                    .replace(/\\s+/g, ' ').slice(0, 500); })
                  .filter(function(s){ return s.length > 0; });
                """, deadline: deadline) { result in
                switch result {
                case .failure(let error):
                    done(.failure(error))
                case .success(let value):
                    for item in (value as? [Any] ?? []) {
                        guard let text = item as? String,
                              !seen.contains(text) else { continue }
                        if keywords.isEmpty
                            || keywords.contains(where: {
                                text.localizedCaseInsensitiveContains($0)
                            }) {
                            seen.insert(text)
                            collected.append(text)
                        }
                    }
                    step += 1
                    if step >= count || Date() > deadline
                        .addingTimeInterval(-2) {
                        done(.success([
                            "items": Array(collected.prefix(200)),
                            "count": collected.count,
                            "scrolls": step,
                        ] as [String: Any]))
                    } else {
                        DispatchQueue.main.asyncAfter(
                            deadline: .now() + 0.7) { collect() }
                    }
                }
            }
        }
        collect()
    }
}

// MARK: - Screenshot / fetch / cookies

extension ISHBrowserCommand {

    private static func browserDir() -> URL {
        let dir = ISHOffload.workspaceHostURL
            .appendingPathComponent("browser", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func screenshot(
        tab: ISHBrowserTab, params: [String: Any], deadline: Date,
        done: @escaping (Result<[String: Any], CommandError>) -> Void
    ) {
        let fullPage = flag(params, "full_page")
        let withBase64 = flag(params, "with_base64")
        let manager = ISHBrowserManager.shared
        let wasPresented = tab.webView.superview !== nil
            && manager.presentedController != nil
        if !wasPresented {
            manager.attachOffscreen(tab)
        }
        tab.webView.layoutIfNeeded()

        func capture() {
            let config = WKSnapshotConfiguration()
            config.afterScreenUpdates = true
            var finished = false
            let finish: (Result<[String: Any], CommandError>) -> Void = {
                if finished { return }
                finished = true
                if !wasPresented {
                    // Restore viewport (full-page grow) and let a
                    // presented UI re-attach its active tab: this
                    // tab may have been pulled out of the presented
                    // hierarchy for the capture.
                    manager.attachOffscreen(tab)
                    manager.notify()
                }
                done($0)
            }
            tab.webView.takeSnapshot(with: config) { image, error in
                guard let image, let png = image.pngData() else {
                    finish(.failure(.failed(
                        "截图失败: \(error?.localizedDescription ?? "无图像")")))
                    return
                }
                let name = ISHOffload.uniqueFileName(prefix: "screenshot_", extension: "png")
                let fileURL = browserDir().appendingPathComponent(name)
                do {
                    try png.write(to: fileURL)
                } catch {
                    finish(.failure(.failed(
                        "截图写文件失败: \(error.localizedDescription)")))
                    return
                }
                var data = pageData(tab, text: "截图已保存")
                data["image_path"] = "/var/nexus/browser/\(name)"
                data["nexus_url"] = "nexus://browser/\(name)"
                data["bytes"] = png.count
                data["width"] = Int(image.size.width * image.scale)
                data["height"] = Int(image.size.height * image.scale)
                data["full_page"] = fullPage
                if withBase64 {
                    // The sandbox pipe caps stdout at 256 KB; a
                    // larger base64 payload would truncate the JSON
                    // envelope into invalidity. Omit + say so.
                    if png.count <= 180_000 {
                        data["image_base64"] = png.base64EncodedString()
                    } else {
                        data["image_base64_omitted"] =
                            "PNG \(png.count) 字节过大，base64 会超输出上限；"
                            + "请读 image_path 文件"
                    }
                }
                finish(.success(data))
            }
            let remain = max(1, deadline.timeIntervalSinceNow - 1)
            DispatchQueue.main.asyncAfter(deadline: .now() + remain) {
                finish(.failure(.timeout("截图超时。")))
            }
        }

        if fullPage && !wasPresented {
            // Grow the offscreen web view to content height (capped),
            // let it relayout, capture, then restore via attachOffscreen.
            evalJSON(tab: tab, body: """
                return Math.min(document.documentElement.scrollHeight,
                  12000);
                """, deadline: deadline) { result in
                if case .success(let value) = result,
                   let height = (value as? NSNumber)?.doubleValue,
                   height > 0 {
                    var frame = tab.webView.frame
                    frame.size.height = CGFloat(height)
                    tab.webView.frame = frame
                    tab.webView.layoutIfNeeded()
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                    capture()
                }
            }
        } else {
            capture()
        }
    }

    /// Download delegate enforcing a hard size cap mid-transfer:
    /// a plain downloadTask completion handler only learns the
    /// size after the whole (unbounded) file is on disk, and the
    /// sandbox disk monitor cannot stop a URLSession transfer by
    /// killing the guest process.
    private final class FetchDelegate: NSObject,
        URLSessionDownloadDelegate {
        static let maxBytes: Int64 = 100 * 1024 * 1024
        var dest: URL?
        var movedURL: URL?
        var tooLarge = false
        var statusCode: Int?
        var contentType: String?
        var completion: ((Result<URL, CommandError>) -> Void)?

        func urlSession(_ session: URLSession,
                        downloadTask: URLSessionDownloadTask,
                        didWriteData bytesWritten: Int64,
                        totalBytesWritten: Int64,
                        totalBytesExpectedToWrite: Int64) {
            if totalBytesWritten > Self.maxBytes
                || totalBytesExpectedToWrite > Self.maxBytes {
                tooLarge = true
                downloadTask.cancel()
            }
        }

        func urlSession(_ session: URLSession,
                        downloadTask: URLSessionDownloadTask,
                        didFinishDownloadingTo location: URL) {
            guard let dest else { return }
            // De-collide instead of overwriting an existing file.
            var candidate = dest
            let base = dest.deletingPathExtension().lastPathComponent
            let ext = dest.pathExtension
            var counter = 2
            while FileManager.default.fileExists(
                atPath: candidate.path) {
                let name = ext.isEmpty ? "\(base)-\(counter)"
                    : "\(base)-\(counter).\(ext)"
                candidate = dest.deletingLastPathComponent()
                    .appendingPathComponent(name)
                counter += 1
            }
            do {
                try FileManager.default.moveItem(at: location,
                                                 to: candidate)
                movedURL = candidate
            } catch {
                movedURL = nil
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask,
                        didCompleteWithError error: Error?) {
            if let http = task.response as? HTTPURLResponse {
                statusCode = http.statusCode
                contentType = http.value(
                    forHTTPHeaderField: "Content-Type")
            }
            let completion = self.completion
            self.completion = nil
            session.finishTasksAndInvalidate()
            if tooLarge {
                if let movedURL {
                    try? FileManager.default.removeItem(at: movedURL)
                }
                completion?(.failure(.failed(
                    "下载超过大小上限（100MB），已取消。")))
            } else if let error {
                completion?(.failure(.failed(
                    "下载失败: \(error.localizedDescription)")))
            } else if let movedURL {
                completion?(.success(movedURL))
            } else {
                completion?(.failure(.failed(
                    "下载失败: 保存文件失败")))
            }
        }
    }

    private static func fetch(
        url: URL, deadline: Date,
        done: @escaping (Result<[String: Any], CommandError>) -> Void
    ) {
        // Sanitize the file name: lastPathComponent is percent-
        // decoded, so a crafted URL could yield ".." or embedded
        // "/" and escape browser/ (the old code then removeItem'd
        // the destination before moving — a traversal there could
        // delete outside the download directory).
        var name = url.lastPathComponent
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "\\", with: "_")
        if name.isEmpty || name == "/" || name == "." || name == ".." {
            name = "download_\(Int(Date().timeIntervalSince1970))"
        }
        if name.count > 180 { name = String(name.suffix(180)) }
        let dest = browserDir().appendingPathComponent(name)

        var request = URLRequest(url: url)
        request.timeoutInterval = max(5, deadline.timeIntervalSinceNow - 2)
        let delegate = FetchDelegate()
        delegate.dest = dest
        let session = URLSession(
            configuration: .default, delegate: delegate,
            delegateQueue: nil)
        delegate.completion = { result in
            DispatchQueue.main.async {
                switch result {
                case .failure(let error):
                    done(.failure(error))
                case .success(let fileURL):
                    let bytes = (try? FileManager.default
                        .attributesOfItem(atPath: fileURL.path)[.size]
                        as? NSNumber)?.intValue ?? 0
                    let savedName = fileURL.lastPathComponent
                    var data: [String: Any] = [
                        "fetched_file": savedName,
                        "fetched_path": "/var/nexus/browser/\(savedName)",
                        "nexus_url": "nexus://browser/\(savedName)",
                        "bytes": bytes,
                        "page_url": url.absoluteString,
                    ]
                    if let status = delegate.statusCode {
                        data["status_code"] = status
                        data["content_type"] =
                            delegate.contentType ?? NSNull()
                    }
                    let note = (delegate.statusCode ?? 200) >= 400
                        ? "已下载 \(savedName)（HTTP "
                            + "\(delegate.statusCode ?? 0)，内容可能是错误页）"
                        : "已下载 \(savedName)"
                    done(.success(withText(data, note)))
                }
            }
        }
        session.downloadTask(with: request).resume()
    }

    private static func getCookies(
        params: [String: Any], deadline: Date,
        done: @escaping (Result<[String: Any], CommandError>) -> Void
    ) {
        let keywords = (str(params, "keywords") ?? "")
            .split(whereSeparator: { ", \t".contains($0) })
            .map(String.init)
        let fuzzy = flag(params, "fuzzy")
        var finished = false
        let finish: (Result<[String: Any], CommandError>) -> Void = {
            if finished { return }
            finished = true
            done($0)
        }
        DispatchQueue.main.asyncAfter(
            deadline: .now()
                + max(1, deadline.timeIntervalSinceNow - 1)) {
            finish(.failure(.timeout("读取 cookie 超时。")))
        }
        WKWebsiteDataStore.default().httpCookieStore.getAllCookies {
            cookies in
            DispatchQueue.main.async {
                let matched = cookies.filter { cookie in
                    if keywords.isEmpty { return true }
                    return keywords.contains { keyword in
                        fuzzy
                            ? cookie.domain.localizedCaseInsensitiveContains(keyword)
                                || cookie.name
                                    .localizedCaseInsensitiveContains(keyword)
                            : cookie.domain == keyword
                                || cookie.domain.hasSuffix("." + keyword)
                    }
                }
                let list: [[String: Any]] = matched.prefix(200).map {
                    [
                        "name": $0.name, "value": $0.value,
                        "domain": $0.domain, "path": $0.path,
                        "secure": $0.isSecure,
                        "http_only": $0.isHTTPOnly,
                        "expires": $0.expiresDate.map {
                            Int($0.timeIntervalSince1970)
                        } ?? NSNull(),
                    ]
                }
                finish(.success(withText(
                    ["cookies": list, "count": matched.count,
                     "returned": list.count],
                    "共 \(matched.count) 个 cookie"
                        + (matched.count > list.count
                           ? "（返回前 \(list.count) 个）" : ""))))
            }
        }
    }

    private static func setCookies(
        tab: ISHBrowserTab, params: [String: Any], deadline: Date,
        done: @escaping (Result<[String: Any], CommandError>) -> Void
    ) {
        var raw: String?
        if let file = str(params, "cookies_file") {
            // Only contained workspace/external paths: the old
            // `?? file` fallback read arbitrary host paths the
            // guest should not reach. Engine-translated bind-mount
            // paths are accepted by hostPath's containment check.
            guard let host = ISHOffload.hostPath(forGuestPath: file),
                  let size = (try? FileManager.default
                      .attributesOfItem(atPath: host)[.size]
                      as? NSNumber)?.intValue,
                  size <= 1_048_576 else {
                done(.failure(.invalidArgs(
                    "--cookies-file 读不到或过大: \(file)"
                    + "（放 /var/nexus 下，上限 1MB）")))
                return
            }
            raw = try? String(contentsOfFile: host, encoding: .utf8)
            if raw == nil {
                done(.failure(.invalidArgs(
                    "--cookies-file 读不到: \(file)（放 /var/nexus 下）")))
                return
            }
        } else {
            raw = str(params, "cookies")
        }
        if let raw, raw.count > 1_048_576 {
            done(.failure(.invalidArgs("--cookies 内容过大（上限 1MB）。")))
            return
        }
        guard let raw else {
            done(.failure(.invalidArgs(
                "set_cookies 需要 --cookies '<json数组>' 或 "
                + "--cookies-file <path>。")))
            return
        }
        guard let entries = parseCookieEntries(raw) else {
            done(.failure(.invalidArgs(
                "cookie 内容必须是 JSON 数组 [{name,value,domain?,path?,"
                + "secure?,http_only?,expires?}] 或 Netscape cookies.txt。")))
            return
        }
        let store = WKWebsiteDataStore.default().httpCookieStore
        let defaultDomain = tab.webView.url?.host ?? ""
        let cappedEntries = Array(entries.prefix(500))
        var remaining = cappedEntries.count
        var setCount = 0
        var failedCount = 0
        var finished = false
        let finish: () -> Void = {
            if finished { return }
            finished = true
            done(.success(withText(
                ["set": setCount, "failed": failedCount],
                "已设置 \(setCount) 个 cookie"
                    + (failedCount > 0
                       ? "，\(failedCount) 个失败" : ""))))
        }
        // setCookie completions have no intrinsic deadline; without
        // this a wedged cookie store hangs the action (and the
        // serialization slot) past every budget.
        DispatchQueue.main.asyncAfter(
            deadline: .now()
                + max(1, deadline.timeIntervalSinceNow - 1)) {
            if !finished {
                finished = true
                done(.failure(.timeout(
                    "设置 cookie 超时（已设置 \(setCount) 个）。")))
            }
        }
        if remaining == 0 {
            finish()
            return
        }
        for entry in cappedEntries {
            guard let name = entry["name"] as? String,
                  let value = entry["value"] as? String else {
                remaining -= 1
                failedCount += 1
                if remaining == 0 { finish() }
                continue
            }
            var props: [HTTPCookiePropertyKey: Any] = [
                .name: name,
                .value: value,
                .domain: entry["domain"] as? String ?? defaultDomain,
                .path: entry["path"] as? String ?? "/",
            ]
            if (entry["secure"] as? NSNumber)?.boolValue == true {
                props[.secure] = "TRUE"
            }
            if let expires = (entry["expires"] as? NSNumber)?.doubleValue
                ?? (entry["expirationDate"] as? NSNumber)?.doubleValue,
               expires.isFinite, expires > 0, expires < 4_102_444_800 {
                props[.expires] = Date(timeIntervalSince1970: expires)
            }
            guard let cookie = HTTPCookie(properties: props) else {
                remaining -= 1
                failedCount += 1
                if remaining == 0 { finish() }
                continue
            }
            store.setCookie(cookie) {
                DispatchQueue.main.async {
                    setCount += 1
                    remaining -= 1
                    if remaining == 0 { finish() }
                }
            }
        }
    }

    /// JSON array of cookie objects, or Netscape cookies.txt.
    private static func parseCookieEntries(
        _ raw: String
    ) -> [[String: Any]]? {
        if let data = raw.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data),
           let array = obj as? [[String: Any]] {
            return array
        }
        var entries: [[String: Any]] = []
        for line in raw.split(separator: "\n") {
            var text = String(line)
            var httpOnly = false
            if text.hasPrefix("#HttpOnly_") {
                httpOnly = true
                text = String(text.dropFirst("#HttpOnly_".count))
            } else if text.hasPrefix("#") || text.isEmpty {
                continue
            }
            let fields = text.split(separator: "\t",
                                    omittingEmptySubsequences: false)
            guard fields.count >= 7 else { continue }
            var entry: [String: Any] = [
                "domain": String(fields[0]),
                "path": String(fields[2]),
                "name": String(fields[5]),
                "value": String(fields[6]),
            ]
            if fields[3].uppercased() == "TRUE" { entry["secure"] = true }
            if httpOnly { entry["http_only"] = true }
            if let exp = Double(fields[4]), exp > 0 {
                entry["expires"] = exp
            }
            entries.append(entry)
        }
        return entries.isEmpty ? nil : entries
    }

    private static let helpText = """
    minis-browser-use - 驱动 App 内置浏览器（本地 WKWebView，多标签）

    USAGE:
      minis-browser-use <action> [options]
      minis-browser-use --json '<json>'
      minis-browser-use --help

    ACTIONS:
      navigate        --url <url>（或位置参数直接给 URL）
      back / forward / reload
      snapshot        交互元素快照，元素带 ref（e1、e2…）
      click           --selector <css> | --ref <eN> |
                      --coordinate-x <n> --coordinate-y <n>
      type / fill     --selector <css>|--ref <eN> --text <text> [--submit]
      get_text        [--selector <css>] [--html]
      extract         同 get_text（--html 取 outerHTML）
      get_readable    提取正文（去导航/页脚）
      get_page_info   标题/URL/滚动位置等
      get_backbone    [--max-depth <n>] DOM 骨架
      find_elements   --selector <css>（结果带 ref）
      hover           --selector <css>|--ref <eN>
      scroll          [--selector <css>] [--direction up|down]
                      [--amount <px>]
      scroll_and_collect --item-selector <css> [--scroll-count <n>]
                      [--keywords <a,b>]
      execute_js      --script <js>（须 return 一个可 JSON 化的值）
      wait / wait_for_dom_stable [--timeout <ms>]
      screenshot      [--full-page] [--with-base64]
                      PNG 存 /var/nexus/browser/，返回 image_path
      fetch           --url <url>（下载到 /var/nexus/browser/）
      new_tab         [--url <url>]（上限 5 个标签页）
      close_tab       [--tab-id <n>]
      switch_tab      --tab-id <n>
      list_tabs / status
      show / hide     打开/收起浏览器界面（用户手动接管/登录）
      get_cookies     [--keywords <域名列表>] [--fuzzy]
      set_cookies     --cookies '<json数组>' | --cookies-file <path>
                      （文件放 /var/nexus 下；也认 Netscape cookies.txt）
      set_user_agent  --user-agent mobile_safari|desktop_safari|<自定义>
      set_viewport    --width <n> --height <n> | --reset

    COMMON OPTIONS:
      --tab-id <n>    指定标签页（默认当前页）
      --json '<s>'    整个输入以 JSON 对象传入
      --compact       紧凑 JSON
      -q, --quiet     只输出 data
      -h, --help      本帮助

    说明:
      登录态持久保存（cookie/localStorage 跨重启保留）：show 打开界面
      手动登录一次，之后智能体直接用。navigate 可能超过 shell_exec
      默认 60 秒，长链请调大 timeoutSeconds。截图/下载在
      /var/nexus/browser/，沙盒内可直接处理。

    EXAMPLES:
      minis-browser-use navigate --url https://example.com
      minis-browser-use snapshot
      minis-browser-use click --ref e3
      minis-browser-use type --selector 'input[name=q]' --text 'hello' --submit
      minis-browser-use screenshot
      minis-browser-use show

    """
}
