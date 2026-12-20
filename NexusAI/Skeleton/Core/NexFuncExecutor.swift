// NexFuncExecutor — the hands for NexFunc-1B.
//
// Loop: user text -> training-format prompt (Available
// functions + Task) -> local model JSON -> execute -> result
// formatted for the chat. Weather goes to Open-Meteo (free,
// no API key). Native apple-* tools run directly in-process
// (NativeToolDispatcher); file/memory/schedule/browser share
// the ToolEngine path cloud models use. Direct in-process tools.

import Foundation

enum NexFuncLoop {

    /// Compact local extras: name(args) only. Build 41 put
    /// long descriptions for all 45 functions in every prompt;
    /// the prompt outgrew the 512-token decode batch and every
    /// turn failed llama_decode=-1 on device. Keep lines short
    /// and only advertise relevant tools (below).
    static let localFunctionList = """
    - greeting(text)
    - chat(reply)
    - math_add(a,b)
    - math_calc(expression)
    - time_now()
    - weather_get(city)
    - weather_forecast(city,days)
    - web_search(query)
    - web_fetch(url)
    """

    /// Canonical apple-* native tools (direct dispatcher).
    static let appleCommands: [String] = [
        "apple-weather", "apple-calendar", "apple-reminders",
        "apple-contacts", "apple-speak", "apple-clipboard",
        "apple-location", "apple-photos", "apple-notes",
        "apple-mail", "apple-message", "apple-call",
        "apple-torch", "apple-battery", "apple-brightness",
        "apple-wifi", "apple-files", "apple-camera", "apple-qr",
        "apple-translate", "apple-shortcuts", "apple-music",
        "apple-vision", "apple-maps", "apple-alarm",
        "apple-bluetooth", "apple-listen", "apple-health",
        "apple-home", "apple-nfc",
    ]

    /// Function name for an apple-* command (underscores,
    /// matching the model's training format).
    static func appleFunctionName(_ command: String) -> String {
        command.replacingOccurrences(of: "-", with: "_")
    }

    /// Keyword hints (Chinese + English) per shared/apple
    /// function. Only matching tools join the prompt; the
    /// executor still knows every shared tool, so a model
    /// naming one unadvertised still executes.
    static let toolKeywords: [String: [String]] = [
        "file_read": ["读文件", "打开文件", "查看文件", "read file"],
        "file_write": ["写文件", "保存文件", "写入", "write file"],
        "browser_use": ["浏览器", "打开网页", "browser"],
        "memory_write": ["记住", "记下", "memory"],
        "memory_get": ["记得", "回忆", "memory"],
        "schedule_task": ["定时", "计划任务", "schedule"],
        "apple_weather": ["天气", "气温", "下雨", "weather"],
        "apple_calendar": ["日历", "日程", "行程", "calendar", "会议"],
        "apple_reminders": ["提醒", "待办", "reminder"],
        "apple_contacts": ["联系人", "通讯录", "电话号码", "contact"],
        "apple_speak": ["朗读", "读出来", "speak"],
        "apple_clipboard": ["剪贴板", "粘贴", "clipboard"],
        "apple_location": ["位置", "在哪", "哪里", "定位", "location", "where"],
        "apple_photos": ["照片", "相册", "图片", "photo"],
        "apple_notes": ["备忘", "笔记", "note"],
        "apple_mail": ["邮件", "邮箱", "mail", "email"],
        "apple_message": ["短信", "发消息", "message"],
        "apple_call": ["打电话", "拨打", "call"],
        "apple_torch": ["电筒", "手电", "torch", "flashlight"],
        "apple_battery": ["电池", "电量", "battery"],
        "apple_brightness": ["亮度", "brightness"],
        "apple_wifi": ["wifi", "无线网", "网络状态"],
        "apple_files": ["文件列表", "files"],
        "apple_camera": ["相机", "拍照", "camera"],
        "apple_qr": ["二维码", "扫码", "qr"],
        "apple_translate": ["翻译", "translate"],
        "apple_shortcuts": ["快捷指令", "shortcut"],
        "apple_music": ["音乐", "播放", "music", "歌曲"],
        "apple_vision": ["识别图片", "vision", "ocr"],
        "apple_maps": ["地图", "导航", "路线", "map"],
        "apple_alarm": ["闹钟", "alarm"],
        "apple_bluetooth": ["蓝牙", "bluetooth"],
        "apple_listen": ["听写", "语音转文字", "listen"],
    ]

    /// Compact advertised list for one task: local core
    /// always, shared/apple tools only when keywords match.
    /// name(args) only, no descriptions.
    static func functionList(for userText: String) -> String {
        let lower = userText.lowercased()
        func has(_ words: [String]) -> Bool {
            words.contains { lower.contains($0) }
        }
        func relevant(_ name: String) -> Bool {
            (toolKeywords[name] ?? []).contains {
                lower.contains($0.lowercased())
            }
        }
        // At most 5 tools per prompt (1B tuning): pick the
        // relevant core tools first, then matched shared/native.
        var lines: [String] = []
        func add(_ line: String) {
            if lines.count < 5, !lines.contains(line) {
                lines.append(line)
            }
        }
        if has(["天气", "气温", "下雨", "weather", "预报"]) {
            add("- weather_get(city)")
            add("- weather_forecast(city,days)")
        }
        if has(["+", "-", "*", "/", "×", "÷", "等于", "算"]) {
            add("- math_calc(expression)")
            add("- math_add(a,b)")
        }
        if has(["几点", "时间", "日期", "time", "date"]) {
            add("- time_now()")
        }
        if has(["查", "搜", "search", "新闻", "哪年",
                "什么时候", "是什么", "为什么"]) {
            add("- web_search(query)")
        }
        if has(["http", "网页", "打开链接"]) {
            add("- web_fetch(url)")
        }
        for tool in ToolEngine.registry where relevant(tool.name) {
            let props = ((tool.parametersSchema["properties"]
                as? [String: Any] ?? [:]).keys
                .filter { $0 != "tool_title" }.sorted())
            add("- \(tool.name)(\(props.joined(separator: ",")))")
        }
        for command in appleCommands {
            let name = appleFunctionName(command)
            if relevant(name) { add("- \(name)(args?)") }
        }
        if lines.isEmpty {
            add("- chat(reply)")
            add("- greeting(text)")
            add("- web_search(query)")
        } else {
            add("- chat(reply)")
        }
        return (["Available functions:"] + lines)
            .joined(separator: "\n")
    }

    struct Call {
        var function: String
        var arguments: [String: Any]
    }

    /// Full turn. Returns the assistant text for the chat.
    /// Default city when the task names none (user lives in
    /// Shenzhen; build 38 invented "London" without this).
    static let defaultCity = "深圳"

    static var knownFunctions: Set<String> {
        var names: Set<String> = [
            "greeting", "chat", "math_add", "math_calc",
            "time_now", "weather_get", "weather_forecast",
            "web_search", "web_fetch",
        ]
        names.formUnion(ToolEngine.registry.map(\.name))
        names.formUnion(appleCommands.map(appleFunctionName))
        return names
    }

    /// Map names the model invents to real tools.
    static func normalize(_ name: String) -> String {
        switch name.lowercased() {
        case "addition", "add", "sum", "plus":
            return "math_add"
        case "calculate", "calculator", "math", "compute":
            return "math_calc"
        case "hello", "hi", "greet":
            return "greeting"
        case "current_time", "date_now", "now", "time":
            return "time_now"
        case "search", "search_web", "websearch":
            return "web_search"
        case "fetch_url", "fetch", "open_url":
            return "web_fetch"
        case "location_get", "get_location", "where_am_i",
             "location", "gps":
            return "apple_location"
        case "calendar", "calendar_list", "events":
            return "apple_calendar"
        case "reminders", "reminder_list":
            return "apple_reminders"
        case "contacts", "contact_list":
            return "apple_contacts"
        case "battery", "battery_level":
            return "apple_battery"
        case "notes", "note_create":
            return "apple_notes"
        default:
            // apple-location -> apple_location etc.
            return name.lowercased()
                .replacingOccurrences(of: "-", with: "_")
        }
    }

    /// Direct conversational reply. Writing/joke requests must
    /// produce the actual content, never echo or just agree.
    static func chatReply(userText: String,
                          history: [String] = []) async -> String {
        let recent = history.suffix(4).joined(separator: "\n")
        let base = "Reply in the same language as the user. "
            + "Do not output JSON. Actually produce what was asked: "
            + "if asked to write (作文/话术/文章/文案), write the full "
            + "piece now; if asked for a joke, tell one complete joke "
            + "with the punchline. Never repeat the request, never "
            + "only say 好的/没问题, no preamble.\n\n"
            + (recent.isEmpty ? "" : "Recent:\n" + recent + "\n\n")
            + "User: " + userText
        for attempt in 0..<2 {
            let prompt = attempt == 0 ? base
                : base + "\n\nWrite the actual content now, complete."
            if let raw = try? await NexFuncEngine.shared.generate(
                userText: prompt, maxTokens: 256) {
                let text = raw.trimmingCharacters(
                    in: .whitespacesAndNewlines)
                let acks = ["好的", "没问题", "沒問題", "好啊", "是"]
                if !text.isEmpty, !text.hasPrefix("{"),
                   text != userText,
                   !acks.contains(where: { text == $0 || text == $0 + "。" }),
                   text.count >= 12 {
                    return text
                }
            }
        }
        if userText.contains("笑话") || userText.contains("笑話") {
            return "为什么程序员分不清万圣节和圣诞节？"
                + "因为 Oct 31 等于 Dec 25。"
        }
        return "你好！我可以查天气、算数、看时间、"
            + "上网查资料，你想试哪样？"
    }

    /// Writing, jokes and follow-ups answer directly, never
    /// web-search or tool-select.
    static func isChattyFollowUp(_ text: String) -> Bool {
        let t = text.lowercased()
        let chatty = ["笑话", "讲个", "说给我听", "讲给我听",
                      "你说", "继续说", "然后呢", "joke", "笑話", "講個", "說給我聽",
                      "tell me", "go on",
                      "作文", "话术", "話術", "写一篇", "寫一篇",
                      "写一段", "寫一段", "写啊", "寫啊", "写吧",
                      "繼續寫", "继续写", "文案", "文章", "写个",
                      "寫個", "帮我写", "幫我寫"]
        let searching = ["查", "搜", "search", "哪年", "什么时候",
                         "新闻", "天气"]
        return chatty.contains { t.contains($0) }
            && !searching.contains { t.contains($0) }
    }

    static func run(userText: String,
                    history: [String] = []) async -> String {
        if isChattyFollowUp(userText) {
            return await chatReply(userText: userText, history: history)
        }
        let recent = history.suffix(4).joined(separator: "\n")
        let prompt = functionList(for: userText)
            + "\nExample: {\"function\":\"weather_get\",\"arguments\":{\"city\":\"深圳\"}}"
            + (recent.isEmpty ? "" : "\n\nRecent:\n" + recent)
            + "\n\nDefault city: Shenzhen (深圳). "
            + "If the task does not name a city, use Shenzhen."
            + "\n\nTask: " + userText
        let raw: String
        do {
            raw = try await NexFuncEngine.shared.generate(
                userText: prompt, maxTokens: 160, jsonGrammar: true)
        } catch {
            return (error as? LocalizedError)?.errorDescription
                ?? "NexFunc-1B 出错：\(error.localizedDescription)"
        }
        guard let calls = parseCalls(raw), !calls.isEmpty else {
            // Chat outlet: plain prose from the model is a
            // conversational reply, not an error.
            let prose = raw.trimmingCharacters(
                in: .whitespacesAndNewlines)
            if !prose.isEmpty, !prose.hasPrefix("{") {
                return prose
            }
            return await chatReply(userText: userText, history: history)
        }
        // No second inference pass: template-format the result
        // directly. One pass instead of two halves the wait and
        // the answer can only contain executor facts.
        var lines: [String] = []
        for var call in calls {
            call.function = normalize(call.function)
            if call.function.hasPrefix("weather_"),
               !taskNamesCity(userText) {
                call.arguments["city"] = defaultCity
            }
            if !knownFunctions.contains(call.function) {
                // Unknown/invented function: answer as chat
                // instead of showing an error to the user.
                lines.append(await chatReply(userText: userText, history: history))
                continue
            }
            lines.append(formatResult(await execute(call),
                                      call: call))
        }
        return lines.joined(separator: "\n\n")
    }

    // MARK: - Human formatting (no raw JSON to the user)

    /// True when the task itself names a city we recognise, so
    /// the default-city override must not replace it.
    static func taskNamesCity(_ text: String) -> Bool {
        let known = ["深圳", "广州", "香港", "北京", "上海",
                     "伦敦", "纽约", "东京", "巴黎", "Shenzhen",
                     "Guangzhou", "Hong Kong", "Beijing",
                     "Shanghai", "London", "New York", "Tokyo",
                     "Paris"]
        return known.contains {
            text.localizedCaseInsensitiveContains($0)
        }
    }

    static func formatResult(_ outcome: [String: Any],
                             call: Call) -> String {
        let payload = outcome["result"] as? [String: Any] ?? [:]
        let ok = outcome["ok"] as? Bool ?? false
        if !ok {
            if let reason = payload["reason"] as? String {
                return reason
            }
            if let output = payload["output"] as? String,
               !output.isEmpty {
                return output
            }
            return payload["error"] as? String
                ?? "执行失败（\(call.function)）。"
        }
        switch call.function {
        case "greeting", "chat", "time_now":
            return payload["text"] as? String ?? "你好！"
        case "math_add", "math_calc":
            return payload["text"] as? String ?? "算不出来。"
        case "web_search":
            let rows = payload["results"] as? [[String: Any]]
                ?? []
            if rows.isEmpty { return "没有搜到结果。" }
            // Answer first: lead with the best snippet as the
            // result summary, sources after (no link dump).
            let snippets = rows.compactMap {
                $0["snippet"] as? String
            }.filter { !$0.isEmpty }
            var lines: [String] = []
            if let best = snippets.first {
                lines.append(best)
            } else if let title = rows.first?["title"] as? String {
                lines.append(title)
            }
            lines.append("来源：")
            for (index, row) in rows.prefix(3).enumerated() {
                let domain = URL(string: row["url"] as? String ?? "")?
                    .host ?? ""
                lines.append(
                    "\(index + 1). "
                    + "\(row["title"] as? String ?? "")"
                    + (domain.isEmpty ? "" : "（\(domain)）"))
            }
            return lines.joined(separator: "\n\n")
        case "web_fetch":
            let title = payload["title"] as? String ?? ""
            let text = payload["text"] as? String ?? ""
            return title.isEmpty ? text : "\(title)\n\n\(text)"
        case "weather_get":
            let city = payload["city"] as? String ?? defaultCity
            let weather = payload["weather"] as? String ?? ""
            let temp = num(payload["temperature_c"])
            let feels = num(payload["apparent_temperature_c"])
            let humidity = num(payload["humidity_percent"])
            let wind = num(payload["wind_speed_kmh"])
            return "\(city)现在\(weather)，\(temp)°C"
                + "（体感 \(feels)°C），湿度 \(humidity)%"
                + "，风速 \(wind) km/h。"
        case "weather_forecast":
            let city = payload["city"] as? String ?? defaultCity
            let rows = payload["forecast"] as? [[String: Any]]
                ?? []
            var lines = ["\(city)天气预报："]
            for row in rows {
                lines.append(
                    "\(row["date"] as? String ?? "") "
                    + "\(row["weather"] as? String ?? "")，"
                    + "\(num(row["low_c"]))–\(num(row["high_c"]))°C"
                    + "，降雨概率 "
                    + "\(num(row["rain_probability_percent"]))%")
            }
            return lines.joined(separator: "\n")
        case "file_read":
            return payload["output"] as? String ?? "（文件为空）"
        case "file_write":
            return "已写入文件。"
        default:
            // Native tool envelope -> human text, never raw JSON
            // (location used to dump the whole envelope).
            let output = (payload["output"] as? String ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if output.isEmpty {
                return "已执行 \(call.function)。"
            }
            return NativeToolDispatcher.humanText(
                NativeToolDispatcher.Result(
                    stdout: output, stderr: "", exitCode: 0))
        }
    }

    private static func num(_ value: Any?) -> String {
        if let d = value as? Double {
            return d == d.rounded()
                ? String(Int(d)) : String(format: "%.1f", d)
        }
        if let i = value as? Int { return String(i) }
        if let s = value as? String { return s }
        return "?"
    }

    // MARK: - Parsing

    static func parseCalls(_ raw: String) -> [Call]? {
        // Tolerate code fences / leading prose: take the first
        // balanced {...} span.
        guard let start = raw.firstIndex(of: "{"),
              let end = raw.lastIndex(of: "}"), start <= end else {
            return nil
        }
        let slice = String(raw[start...end])
        guard let data = slice.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(
                with: data) as? [String: Any] else {
            return nil
        }
        if let list = object["calls"] as? [[String: Any]] {
            return list.compactMap(call(from:))
        }
        if let single = call(from: object) { return [single] }
        return nil
    }

    private static func call(from object: [String: Any]) -> Call? {
        guard let name = object["function"] as? String,
              !name.isEmpty else { return nil }
        let args = object["arguments"] as? [String: Any] ?? [:]
        return Call(function: name, arguments: args)
    }

    // MARK: - Execution

    static func execute(_ call: Call) async -> [String: Any] {
        switch call.function {
        case "greeting":
            return result(call, ok: true, payload: [
                "text": greetingText(
                    stringArg(call, "text"))])
        case "chat":
            let reply = stringArg(call, "reply")
            return result(call, ok: true, payload: [
                "text": reply.isEmpty
                    ? "你好！有什么可以帮你？" : reply])
        case "math_add":
            guard let a = doubleArg(call, "a"),
                  let b = doubleArg(call, "b") else {
                return result(call, ok: false, payload: [
                    "error": "缺少要相加的数字。"])
            }
            return result(call, ok: true, payload: [
                "text": "\(trimNum(a)) + \(trimNum(b)) = "
                    + trimNum(a + b)])
        case "math_calc":
            let expression = stringArg(call, "expression")
            guard let value = evaluate(expression) else {
                return result(call, ok: false, payload: [
                    "error": "这个算式我算不出来："
                        + expression])
            }
            return result(call, ok: true, payload: [
                "text": "\(expression) = \(trimNum(value))"])
        case "time_now":
            return result(call, ok: true, payload: [
                "text": timeNowText()])
        case "web_search":
            return await webSearch(
                query: stringArg(call, "query"), call: call)
        case "web_fetch":
            return await webFetch(
                urlText: stringArg(call, "url"), call: call)
        case "weather_get":
            let city = stringArg(call, "city")
            return await weather(city: city, forecastDays: nil,
                                 call: call)
        case "weather_forecast":
            let city = stringArg(call, "city")
            let days = intArg(call, "days") ?? 3
            return await weather(city: city,
                                 forecastDays: min(max(days, 1), 7),
                                 call: call)
        case "native_execute":
            let tool = stringArg(call, "tool")
            guard NativeToolDispatcher.handlers[tool] != nil else {
                return result(call, ok: false, payload: [
                    "error": "未知原生工具：\(tool)。"])
            }
            let list = (call.arguments["arguments"] as? [Any])?
                .compactMap { $0 as? String } ?? []
            let nativeResult = await NativeToolDispatcher.run(
                tool: tool, arguments: list, timeout: 120)
            return result(call, ok: !nativeResult.isError, payload: [
                "output": NativeToolDispatcher.humanText(nativeResult)])
        case "file_read", "file_write", "browser_use",
             "memory_write", "memory_get", "schedule_task",
             "ask_user":
            // Shared registry tools, same ToolEngine path
            // cloud models use. No reimplementation.
            return await sharedTool(call)
        default:
            if appleCommands.contains(where: {
                appleFunctionName($0) == call.function
            }) {
                let command = call.function
                    .replacingOccurrences(of: "_", with: "-")
                let nativeResult = await NativeToolDispatcher.run(
                    tool: command,
                    arguments: nativeArguments(call),
                    timeout: 120)
                let text = NativeToolDispatcher.humanText(nativeResult)
                return result(call, ok: !nativeResult.isError, payload: [
                    "output": text])
            }
            return result(call, ok: false, payload: [
                "error": "这个功能我暂时不会，"
                    + "可以试试查天气、算数或上网查资料。"])
        }
    }

    /// Map model arguments to a native tool's argument list.
    private static func nativeArguments(_ call: Call) -> [String] {
        let argsText = stringArg(call, "args")
        if !argsText.isEmpty {
            return ToolEngine.splitArguments(argsText)
        }
        switch call.function {
        case "apple_notes":
            var out = ["create"]
            let title = stringArg(call, "title")
            let body = stringArg(call, "body")
            if !title.isEmpty { out += ["--title", title] }
            if !body.isEmpty { out += ["--body", body] }
            return out
        case "apple_translate":
            var out: [String] = []
            let to = stringArg(call, "to")
            if !to.isEmpty { out += ["--to", to] }
            let text = stringArg(call, "text")
            if !text.isEmpty { out.append(text) }
            return out
        case "apple_shortcuts":
            let name = stringArg(call, "name")
            return name.isEmpty ? [] : ["run", "--name", name]
        case "apple_speak", "apple_clipboard":
            let text = stringArg(call, "text")
            return text.isEmpty ? [] : [text]
        case "apple_call":
            let number = stringArg(call, "number")
            return number.isEmpty ? [] : [number]
        case "apple_calendar", "apple_reminders",
             "apple_photos", "apple_music", "apple_maps",
             "apple_alarm", "apple_vision", "apple_files",
             "apple_qr", "apple_torch", "apple_brightness":
            let action = stringArg(call, "action")
            return action.isEmpty ? [] : [action]
        default:
            return []
        }
    }

    private static func sharedTool(_ call: Call) async
        -> [String: Any] {
        // ToolEngine requires tool_title on every real tool.
        var args = call.arguments
        if args["tool_title"] == nil {
            args["tool_title"] = "NexFunc \(call.function)"
        }
        let outcome = await ToolEngine.shared.executeRealTool(
            name: call.function, argumentsJSON: jsonString(args))
        return result(call, ok: !outcome.isError, payload: [
            "output": outcome.askQuestion ?? outcome.text])
    }

    private static func result(_ call: Call, ok: Bool,
                               payload: [String: Any])
        -> [String: Any] {
        ["ok": ok, "function": call.function,
         "arguments": call.arguments, "result": payload]
    }

    // MARK: - Open-Meteo weather (free, no key)

    private static func weather(city: String,
                                forecastDays: Int?,
                                call: Call) async -> [String: Any] {
        guard !city.isEmpty else {
            return result(call, ok: false,
                          payload: ["error": "缺少 city 参数"])
        }
        // Primary: Open-Meteo (short timeout, one retry so a
        // dead route fails fast instead of hanging the turn).
        // Fallback: wttr.in (free, no key, format=j2) — a
        // different domain, for networks that cannot reach
        // Open-Meteo (seen on device 2026-12-20: connection
        // interrupted on 4G while other apps worked).
        var failures: [String] = []
        for attempt in 0..<2 {
            do {
                let place = try await geocode(city: city)
                var payload = try await forecast(
                    latitude: place.latitude,
                    longitude: place.longitude,
                    days: forecastDays)
                payload["city"] = place.name
                payload["region"] = place.region
                payload["country"] = place.country
                payload["source"] = "Open-Meteo"
                return result(call, ok: true, payload: payload)
            } catch {
                failures.append(
                    "Open-Meteo 第\(attempt + 1)次："
                    + error.localizedDescription)
            }
        }
        do {
            var payload = try await wttrWeather(
                city: city, days: forecastDays)
            payload["city"] = city
            payload["source"] = "wttr.in"
            return result(call, ok: true, payload: payload)
        } catch {
            failures.append(
                "wttr.in：" + error.localizedDescription)
        }
        return result(call, ok: false, payload: [
            "error": "天气查询失败（"
                + failures.joined(separator: "；") + "）"])
    }

    private struct Place {
        var name: String
        var region: String
        var country: String
        var latitude: Double
        var longitude: Double
    }

    private static func geocode(city: String) async throws -> Place {
        for language in ["zh", "en"] {
            var components = URLComponents(
                string: "https://geocoding-api.open-meteo.com/v1/search")!
            components.queryItems = [
                URLQueryItem(name: "name", value: city),
                URLQueryItem(name: "count", value: "1"),
                URLQueryItem(name: "language", value: language),
                URLQueryItem(name: "format", value: "json"),
            ]
            let json = try await getJSON(components.url!)
            if let first = (json["results"] as? [[String: Any]])?.first,
               let lat = first["latitude"] as? Double,
               let lon = first["longitude"] as? Double {
                return Place(
                    name: first["name"] as? String ?? city,
                    region: first["admin1"] as? String ?? "",
                    country: first["country"] as? String ?? "",
                    latitude: lat, longitude: lon)
            }
        }
        throw NSError(domain: "NexFunc", code: 404, userInfo: [
            NSLocalizedDescriptionKey: "找不到城市：\(city)"])
    }

    private static func forecast(latitude: Double,
                                 longitude: Double,
                                 days: Int?) async throws
        -> [String: Any] {
        var components = URLComponents(
            string: "https://api.open-meteo.com/v1/forecast")!
        var items = [
            URLQueryItem(name: "latitude", value: "\(latitude)"),
            URLQueryItem(name: "longitude", value: "\(longitude)"),
            URLQueryItem(name: "timezone", value: "auto"),
        ]
        if let days {
            items.append(URLQueryItem(
                name: "daily",
                value: "weather_code,temperature_2m_max,"
                    + "temperature_2m_min,"
                    + "precipitation_probability_max"))
            items.append(URLQueryItem(
                name: "forecast_days", value: "\(days)"))
        } else {
            items.append(URLQueryItem(
                name: "current",
                value: "temperature_2m,relative_humidity_2m,"
                    + "apparent_temperature,weather_code,"
                    + "wind_speed_10m,wind_direction_10m"))
        }
        components.queryItems = items
        let json = try await getJSON(components.url!)
        if days != nil {
            guard let daily = json["daily"] as? [String: Any] else {
                throw NSError(domain: "NexFunc", code: 502,
                              userInfo: [NSLocalizedDescriptionKey:
                                            "预报数据为空"])
            }
            var rows: [[String: Any]] = []
            let dates = daily["time"] as? [String] ?? []
            let codes = daily["weather_code"] as? [Int] ?? []
            let highs = daily["temperature_2m_max"] as? [Double] ?? []
            let lows = daily["temperature_2m_min"] as? [Double] ?? []
            let rain = daily["precipitation_probability_max"]
                as? [Int] ?? []
            for index in dates.indices {
                rows.append([
                    "date": dates[index],
                    "weather": weatherText(
                        codes.indices.contains(index)
                            ? codes[index] : -1),
                    "high_c": highs.indices.contains(index)
                        ? highs[index] : 0,
                    "low_c": lows.indices.contains(index)
                        ? lows[index] : 0,
                    "rain_probability_percent":
                        rain.indices.contains(index) ? rain[index] : 0,
                ])
            }
            return ["forecast": rows]
        }
        guard let current = json["current"] as? [String: Any] else {
            throw NSError(domain: "NexFunc", code: 502, userInfo: [
                NSLocalizedDescriptionKey: "当前天气数据为空"])
        }
        return [
            "time": current["time"] as? String ?? "",
            "temperature_c": current["temperature_2m"] as? Double ?? 0,
            "apparent_temperature_c":
                current["apparent_temperature"] as? Double ?? 0,
            "humidity_percent":
                current["relative_humidity_2m"] as? Int ?? 0,
            "weather": weatherText(
                current["weather_code"] as? Int ?? -1),
            "wind_speed_kmh":
                current["wind_speed_10m"] as? Double ?? 0,
            "wind_direction_deg":
                current["wind_direction_10m"] as? Int ?? 0,
        ]
    }

    /// wttr.in fallback. format=j2: current_condition +
    /// weather[] daily rows, all values are strings.
    /// Docs: https://wttr.in/:help (free, no API key).
    private static func wttrWeather(city: String, days: Int?)
        async throws -> [String: Any] {
        let encoded = city.addingPercentEncoding(
            withAllowedCharacters: .urlPathAllowed) ?? city
        let url = URL(string:
            "https://wttr.in/\(encoded)?format=j2")!
        let json = try await getJSON(url, timeout: 8)
        if let days {
            let rows = (json["weather"] as? [[String: Any]] ?? [])
                .prefix(days).map { day -> [String: Any] in
                    ["date": day["date"] as? String ?? "",
                     "weather": "见温度",
                     "high_c": Double(
                        day["maxtempC"] as? String ?? "") ?? 0,
                     "low_c": Double(
                        day["mintempC"] as? String ?? "") ?? 0,
                     "rain_probability_percent": 0]
                }
            guard !rows.isEmpty else {
                throw NSError(domain: "NexFunc", code: 502,
                              userInfo: [NSLocalizedDescriptionKey:
                                            "wttr.in 预报为空"])
            }
            return ["forecast": Array(rows)]
        }
        guard let current = (json["current_condition"]
            as? [[String: Any]])?.first else {
            throw NSError(domain: "NexFunc", code: 502,
                          userInfo: [NSLocalizedDescriptionKey:
                                        "wttr.in 当前天气为空"])
        }
        return [
            "temperature_c": Double(
                current["temp_C"] as? String ?? "") ?? 0,
            "apparent_temperature_c": Double(
                current["FeelsLikeC"] as? String ?? "") ?? 0,
            "humidity_percent": Int(
                current["humidity"] as? String ?? "") ?? 0,
            "weather": wwoText(
                Int(current["weatherCode"] as? String ?? "")
                    ?? -1),
            "wind_speed_kmh": Double(
                current["windspeedKmph"] as? String ?? "") ?? 0,
        ]
    }

    /// WorldWeatherOnline codes (wttr.in backend) -> Chinese.
    static func wwoText(_ code: Int) -> String {
        switch code {
        case 113: return "晴天"
        case 116: return "局部多云"
        case 119: return "多云"
        case 122: return "阴天"
        case 143, 248, 260: return "雾"
        case 176, 263, 266, 293, 296: return "小雨"
        case 299, 302, 353: return "中雨"
        case 305, 308, 356, 359: return "大雨"
        case 200, 386, 389: return "雷暴"
        case 179, 227, 230, 323, 326, 368: return "小雪"
        case 329, 332, 335, 338, 371: return "大雪"
        default: return "未知（代码 \(code)）"
        }
    }

    private static func getJSON(_ url: URL,
                                timeout: TimeInterval = 6)
        async throws -> [String: Any] {
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        request.setValue("NexFunc-Executor/0.1",
                         forHTTPHeaderField: "User-Agent")
        let (data, _) = try await URLSession.shared.data(
            for: request)
        guard let object = try JSONSerialization.jsonObject(
            with: data) as? [String: Any] else {
            throw NSError(domain: "NexFunc", code: 502, userInfo: [
                NSLocalizedDescriptionKey: "响应不是 JSON 对象"])
        }
        return object
    }

    /// WMO weather codes -> Chinese (same table as prototype).
    static func weatherText(_ code: Int) -> String {
        switch code {
        case 0: return "晴天"
        case 1: return "大致晴朗"
        case 2: return "局部多云"
        case 3: return "阴天"
        case 45, 48: return "雾"
        case 51: return "小毛毛雨"
        case 53: return "毛毛雨"
        case 55: return "大毛毛雨"
        case 56, 57: return "冻毛毛雨"
        case 61: return "小雨"
        case 63: return "中雨"
        case 65: return "大雨"
        case 66, 67: return "冻雨"
        case 71: return "小雪"
        case 73: return "中雪"
        case 75: return "大雪"
        case 77: return "雪粒"
        case 80: return "小阵雨"
        case 81: return "阵雨"
        case 82: return "暴雨阵雨"
        case 85, 86: return "阵雪"
        case 95: return "雷暴"
        case 96, 99: return "雷暴伴冰雹"
        default: return "未知（代码 \(code)）"
        }
    }

    // MARK: - Greeting / time / math

    static func greetingText(_ text: String) -> String {
        let hour = Calendar.current.component(
            .hour, from: Date())
        let chinese = text.isEmpty || text.unicodeScalars
            .contains { (0x4E00...0x9FFF).contains($0.value) }
        if chinese {
            switch hour {
            case 5..<12: return "早上好！有什么可以帮你？"
            case 12..<18: return "下午好！有什么可以帮你？"
            case 18..<23: return "晚上好！有什么可以帮你？"
            default: return "夜深了，还没睡呀？有什么可以帮你？"
            }
        }
        switch hour {
        case 5..<12: return "Good morning! How can I help?"
        case 12..<18: return "Good afternoon! How can I help?"
        case 18..<23: return "Good evening! How can I help?"
        default: return "Hi! Still up? How can I help?"
        }
    }

    static func timeNowText() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "yyyy年M月d日 EEEE HH:mm"
        return "现在是" + formatter.string(from: Date()) + "。"
    }

    static func trimNum(_ value: Double) -> String {
        if value == value.rounded(),
           abs(value) < 1e15 {
            return String(Int(value))
        }
        return String(format: "%.6g", value)
    }

    /// Safe arithmetic: + - * / % parentheses decimals.
    /// No eval, recursive descent only.
    static func evaluate(_ expression: String) -> Double? {
        var parser = MathParser(
            text: expression
                .replacingOccurrences(of: "×", with: "*")
                .replacingOccurrences(of: "÷", with: "/")
                .replacingOccurrences(of: "＋", with: "+")
                .replacingOccurrences(of: "－", with: "-")
                .replacingOccurrences(of: "=", with: "")
                .replacingOccurrences(of: "？", with: "")
                .replacingOccurrences(of: "?", with: ""))
        guard let value = parser.parseExpression(),
              parser.atEnd, value.isFinite else { return nil }
        return value
    }

    private struct MathParser {
        let chars: [Character]
        var index = 0
        init(text: String) { chars = Array(text) }
        var atEnd: Bool {
            mutating get {
                skipSpaces()
                return index >= chars.count
            }
        }
        mutating func skipSpaces() {
            while index < chars.count, chars[index] == " " {
                index += 1
            }
        }
        mutating func peek() -> Character? {
            skipSpaces()
            return index < chars.count ? chars[index] : nil
        }
        mutating func parseExpression() -> Double? {
            guard var value = parseTerm() else { return nil }
            while let op = peek(), op == "+" || op == "-" {
                index += 1
                guard let rhs = parseTerm() else { return nil }
                value = op == "+" ? value + rhs : value - rhs
            }
            return value
        }
        mutating func parseTerm() -> Double? {
            guard var value = parseFactor() else { return nil }
            while let op = peek(),
                  op == "*" || op == "/" || op == "%" {
                index += 1
                guard let rhs = parseFactor(), rhs != 0
                else { return nil }
                switch op {
                case "*": value *= rhs
                case "/": value /= rhs
                default: value.formTruncatingRemainder(
                    dividingBy: rhs)
                }
            }
            return value
        }
        mutating func parseFactor() -> Double? {
            if peek() == "-" {
                index += 1
                return parseFactor().map { -$0 }
            }
            if peek() == "(" {
                index += 1
                guard let value = parseExpression(),
                      peek() == ")" else { return nil }
                index += 1
                return value
            }
            skipSpaces()
            var number = ""
            while index < chars.count,
                  chars[index].isNumber || chars[index] == "." {
                number.append(chars[index])
                index += 1
            }
            return Double(number)
        }
    }

    // MARK: - Web search / fetch (free, no key)
    //
    // Primary: Bing China (cn.bing.com, reachable from
    // mainland networks), then Bing global, then
    // DuckDuckGo HTML. Short timeouts, failures listed.

    private static func webSearch(query: String,
                                  call: Call) async
        -> [String: Any] {
        guard !query.isEmpty else {
            return result(call, ok: false, payload: [
                "error": "缺少搜索关键词。"])
        }
        let encoded = query.addingPercentEncoding(
            withAllowedCharacters: .urlQueryAllowed) ?? query
        let sources: [(String, String)] = [
            ("Bing 中国",
             "https://cn.bing.com/search?q=\(encoded)"
                + "&mkt=zh-CN&cc=cn"),
            ("Bing",
             "https://www.bing.com/search?q=\(encoded)"
                + "&mkt=zh-CN"),
            ("DuckDuckGo",
             "https://html.duckduckgo.com/html/?q=\(encoded)"),
        ]
        var failures: [String] = []
        for (name, urlText) in sources {
            do {
                let html = try await getHTML(urlText)
                let rows = parseSearchResults(html)
                if !rows.isEmpty {
                    return result(call, ok: true, payload: [
                        "results": Array(rows.prefix(5)),
                        "source": name])
                }
                failures.append("\(name)：没有结果")
            } catch {
                failures.append(
                    "\(name)：\(error.localizedDescription)")
            }
        }
        return result(call, ok: false, payload: [
            "error": "上网搜索失败（"
                + failures.joined(separator: "；") + "）"])
    }

    private static func webFetch(urlText: String,
                                 call: Call) async
        -> [String: Any] {
        var text = urlText.trimmingCharacters(
            in: .whitespacesAndNewlines)
        if !text.hasPrefix("http") { text = "https://" + text }
        guard URL(string: text) != nil else {
            return result(call, ok: false, payload: [
                "error": "网址不对：\(urlText)"])
        }
        do {
            let html = try await getHTML(text, timeout: 10)
            let title = firstMatch(
                "<title[^>]*>(.*?)</title>", in: html)
                .map(stripTags) ?? ""
            var body = stripTags(html)
            if body.count > 1500 {
                body = String(body.prefix(1500)) + "…"
            }
            guard !body.isEmpty else {
                return result(call, ok: false, payload: [
                    "error": "这个网页没有可读文字。"])
            }
            return result(call, ok: true, payload: [
                "title": title, "text": body])
        } catch {
            return result(call, ok: false, payload: [
                "error": "打开网页失败："
                    + error.localizedDescription])
        }
    }

    private static func getHTML(_ urlText: String,
                                timeout: TimeInterval = 8)
        async throws -> String {
        var request = URLRequest(url: URL(string: urlText)!)
        request.timeoutInterval = timeout
        request.setValue(
            "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 "
                + "like Mac OS X) AppleWebKit/605.1.15",
            forHTTPHeaderField: "User-Agent")
        request.setValue("zh-CN,zh;q=0.9,en;q=0.8",
                         forHTTPHeaderField: "Accept-Language")
        let (data, _) = try await URLSession.shared.data(
            for: request)
        return String(data: data, encoding: .utf8)
            ?? String(decoding: data, as: UTF8.self)
    }

    private static func parseSearchResults(_ html: String)
        -> [[String: Any]] {
        var rows: [[String: Any]] = []
        // Bing: <li class="b_algo"> ... <h2><a href>title
        // DuckDuckGo: <a class="result__a" href>title
        let patterns = [
            "<h2[^>]*>\\s*<a[^>]+href=\"([^\"]+)\"[^>]*>(.*?)</a>",
            "class=\"result__a\"[^>]+href=\"([^\"]+)\"[^>]*>(.*?)</a>",
            "<a[^>]+href=\"([^\"]+)\"[^>]*class=\"result__a\"[^>]*>(.*?)</a>",
        ]
        for pattern in patterns where rows.isEmpty {
            for match in allMatches(pattern, in: html) {
                guard match.count >= 3 else { continue }
                var url = decodeEntities(match[1])
                if url.contains("uddg="),
                   let range = url.range(of: "uddg=") {
                    let tail = String(url[range.upperBound...])
                        .components(separatedBy: "&").first ?? ""
                    url = tail.removingPercentEncoding ?? tail
                }
                let title = stripTags(match[2])
                guard title.count > 2,
                      url.hasPrefix("http") else { continue }
                rows.append(["title": title, "url": url,
                             "snippet": ""])
                if rows.count >= 5 { break }
            }
        }
        if !rows.isEmpty {
            let snippetPatterns = [
                #"class="b_caption"[\s\S]*?<p[^>]*>(.*?)</p>"#,
                #"class="result__snippet"[^>]*>(.*?)</a>"#,
            ]
            var snippets: [String] = []
            for pattern in snippetPatterns where snippets.isEmpty {
                snippets = allMatches(pattern, in: html)
                    .compactMap { $0.count >= 2
                        ? stripTags($0[1]) : nil }
                    .filter { $0.count > 10 }
            }
            for index in rows.indices
            where snippets.indices.contains(index) {
                rows[index]["snippet"] = snippets[index]
            }
        }
        return rows
    }

    private static func allMatches(_ pattern: String,
                                   in text: String)
        -> [[String]] {
        guard let regex = try? NSRegularExpression(
            pattern: pattern,
            options: [.caseInsensitive, .dotMatchesLineSeparators])
        else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        return regex.matches(in: text, range: range).map {
            match in
            (0..<match.numberOfRanges).map { index in
                guard let r = Range(match.range(at: index),
                                    in: text) else { return "" }
                return String(text[r])
            }
        }
    }

    private static func firstMatch(_ pattern: String,
                                   in text: String) -> String? {
        allMatches(pattern, in: text).first?.dropFirst().first
    }

    static func stripTags(_ html: String) -> String {
        var text = html
        for pattern in [
            "<script[\\s\\S]*?</script>",
            "<style[\\s\\S]*?</style>",
            "<noscript[\\s\\S]*?</noscript>",
        ] {
            text = text.replacingOccurrences(
                of: pattern, with: " ",
                options: [.regularExpression, .caseInsensitive])
        }
        text = text.replacingOccurrences(
            of: "<[^>]+>", with: " ",
            options: .regularExpression)
        text = decodeEntities(text)
        return text
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    static func decodeEntities(_ text: String) -> String {
        var result = text
        for (entity, replacement) in [
            ("&amp;", "&"), ("&lt;", "<"), ("&gt;", ">"),
            ("&quot;", "\""), ("&#39;", "'"),
            ("&apos;", "'"), ("&nbsp;", " "),
        ] {
            result = result.replacingOccurrences(
                of: entity, with: replacement)
        }
        return result
    }

    // MARK: - Helpers

    private static func stringArg(_ call: Call, _ key: String)
        -> String {
        (call.arguments[key] as? String) ?? ""
    }

    private static func doubleArg(_ call: Call,
                                  _ key: String) -> Double? {
        if let value = call.arguments[key] as? Double {
            return value
        }
        if let value = call.arguments[key] as? Int {
            return Double(value)
        }
        if let value = call.arguments[key] as? String {
            return Double(value)
        }
        return nil
    }

    private static func intArg(_ call: Call, _ key: String) -> Int? {
        if let value = call.arguments[key] as? Int { return value }
        if let value = call.arguments[key] as? Double {
            return Int(value)
        }
        if let value = call.arguments[key] as? String {
            return Int(value)
        }
        return nil
    }

    static func jsonString(_ object: Any) -> String {
        guard let data = try? JSONSerialization.data(
            withJSONObject: object,
            options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return text
    }
}
