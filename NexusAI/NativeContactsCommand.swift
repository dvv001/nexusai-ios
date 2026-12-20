// NativeContactsCommand.swift
// Desire — `apple-contacts` native tool (Batch A). Read-only.
//
// CLI/JSON conventions follow the other apple-* commands (subcommands,
// --limit/--id/--compact/-q, JSON envelope on stdout, help on stderr,
// exit codes 0/1/2/3/4). Original implementation on the Contacts
// framework; no Minis source is reproduced.
//
// Threading: run(arguments:stdoutFd:stderrFd:) blocks the tool thread and cannot be killed by cancellation, so the permission wait
// is bounded and contact enumeration checks a 15 s total deadline (a
// huge address book returns partial results with truncated:true rather
// than hanging). Permission is requested lazily on first use.

import Contacts
import Foundation

@objc public final class NativeContactsCommand: NSObject {

    private static let tool = "apple-contacts"
    private typealias CommandError = NativeToolSupport.CommandError

    @objc public static func run(arguments: [String],
                                 stdoutFd: Int32,
                                 stderrFd: Int32) -> Int32 {
        let deadline = Date().addingTimeInterval(15)
        let args = NativeToolSupport.parse(
            arguments,
            valueOptions: ["--limit", "--id", "--query"])
        let subcommands: Set<String> = ["search", "list", "get"]
        var action = "list"
        var rest = args.positionals
        if let first = rest.first, subcommands.contains(first) {
            action = first
            rest.removeFirst()
        } else if !rest.isEmpty, !args.help {
            // Bare query with no subcommand reads naturally as a search.
            action = "search"
        }
        if let stop = NativeToolSupport.preamble(
            tool: tool, action: action, args: args, stdoutFd: stdoutFd,
            stderrFd: stderrFd, helpText: helpText) {
            return stop
        }
        do {
            let data: [String: Any]
            switch action {
            case "search":
                let query = args.value("--query")
                    ?? rest.joined(separator: " ")
                data = try search(query: query, args: args,
                                  deadline: deadline)
            case "get":
                data = try get(args: args, deadline: deadline)
            default:
                data = try list(args: args, deadline: deadline)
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

    // MARK: - Authorization

    private static func authorizedStore(deadline: Date) throws -> CNContactStore {
        let store = CNContactStore()
        let status = CNContactStore.authorizationStatus(for: .contacts)
        if status == .authorized { return store }
        if #available(iOS 18, *), status == .limited {
            // Limited access (iOS 18+): only the contacts the user picked
            // are visible; results honestly reflect that subset.
            return store
        }
        if status == .notDetermined {
            let granted = NativeToolSupport.awaitValue(
                deadline: min(deadline, Date().addingTimeInterval(12))
            ) { (done: @escaping (Bool) -> Void) in
                store.requestAccess(for: .contacts) { ok, _ in done(ok) }
            }
            guard let granted else {
                throw CommandError.timeout(
                    "等待通讯录授权确认超时。请在手机上确认授权弹窗后重试。")
            }
            if granted { return store }
        }
        throw CommandError.permissionDenied(
            "通讯录权限未开启。请在 设置 > 隐私与安全性 > 通讯录 中允许 Desire 访问。")
    }

    private static var keysToFetch: [CNKeyDescriptor] {
        [
            CNContactIdentifierKey as CNKeyDescriptor,
            CNContactGivenNameKey as CNKeyDescriptor,
            CNContactFamilyNameKey as CNKeyDescriptor,
            CNContactMiddleNameKey as CNKeyDescriptor,
            CNContactNicknameKey as CNKeyDescriptor,
            CNContactOrganizationNameKey as CNKeyDescriptor,
            CNContactPhoneNumbersKey as CNKeyDescriptor,
            CNContactEmailAddressesKey as CNKeyDescriptor,
            CNContactFormatter.descriptorForRequiredKeys(for: .fullName),
        ]
    }

    // MARK: - Subcommands

    private static func search(query: String, args: NativeToolSupport.Args,
                               deadline: Date) throws -> [String: Any] {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else {
            throw CommandError.invalidArgs(
                "search 需要查询词，如 apple-contacts search 张三。")
        }
        let limit = min(max(args.intValue("--limit", default: 20), 1), 100)
        let store = try authorizedStore(deadline: deadline)
        // CNContactStore's name predicate cannot match phone/email, so
        // enumerate and match locally: name/organization/nickname by
        // substring, phone by digit substring, email by substring.
        let queryDigits = trimmed.filter(\.isNumber)
        var matches: [[String: Any]] = []
        var scanned = 0
        var truncated = false
        let request = CNContactFetchRequest(keysToFetch: keysToFetch)
        request.sortOrder = .userDefault
        do {
            try store.enumerateContacts(with: request) { contact, stop in
                scanned += 1
                if scanned % 200 == 0, Date() > deadline {
                    truncated = true
                    stop.pointee = true
                    return
                }
                if matches.count >= limit {
                    truncated = true
                    stop.pointee = true
                    return
                }
                if contactMatches(contact, query: trimmed,
                                  queryDigits: queryDigits) {
                    matches.append(contactDict(contact))
                }
            }
        } catch {
            throw CommandError.failed("读取通讯录失败：\(error.localizedDescription)")
        }
        let names = matches.prefix(5)
            .compactMap { $0["name"] as? String }
            .joined(separator: "、")
        return [
            "contacts": matches,
            "count": matches.count,
            "query": trimmed,
            "truncated": truncated,
            "summary_zh": matches.isEmpty
                ? "通讯录里没有找到与「\(trimmed)」匹配的联系人。"
                : "找到 \(matches.count) 位与「\(trimmed)」匹配的联系人：\(names)\(matches.count > 5 ? " 等" : "")。",
        ]
    }

    private static func list(args: NativeToolSupport.Args,
                             deadline: Date) throws -> [String: Any] {
        let limit = min(max(args.intValue("--limit", default: 50), 1), 200)
        let store = try authorizedStore(deadline: deadline)
        var contacts: [[String: Any]] = []
        var truncated = false
        let request = CNContactFetchRequest(keysToFetch: keysToFetch)
        request.sortOrder = .userDefault
        do {
            try store.enumerateContacts(with: request) { contact, stop in
                if contacts.count >= limit || Date() > deadline {
                    truncated = true
                    stop.pointee = true
                    return
                }
                contacts.append(contactDict(contact))
            }
        } catch {
            throw CommandError.failed("读取通讯录失败：\(error.localizedDescription)")
        }
        return [
            "contacts": contacts,
            "count": contacts.count,
            "truncated": truncated,
            "summary_zh": "列出 \(contacts.count) 位联系人" +
                (truncated ? "（还有更多，用 search 或 --limit 缩小范围）" : "") + "。",
        ]
    }

    private static func get(args: NativeToolSupport.Args,
                            deadline: Date) throws -> [String: Any] {
        guard let id = args.value("--id"), !id.isEmpty else {
            throw CommandError.invalidArgs("get 需要 --id <联系人 id>（先用 search 查）。")
        }
        let store = try authorizedStore(deadline: deadline)
        let contact: CNContact
        do {
            contact = try store.unifiedContact(withIdentifier: id,
                                               keysToFetch: keysToFetch)
        } catch {
            throw CommandError.notFound("找不到 id 为 '\(id)' 的联系人。")
        }
        var data = contactDict(contact)
        let phones = (data["phones"] as? [String]) ?? []
        data["summary_zh"] = "联系人「\(data["name"] as? String ?? "")」" +
            (phones.isEmpty ? "，无电话号码。" : "，电话 \(phones.joined(separator: "、"))。")
        return data
    }

    // MARK: - Matching / shaping

    private static func contactMatches(_ contact: CNContact, query: String,
                                       queryDigits: String) -> Bool {
        let name = displayName(contact)
        if name.localizedCaseInsensitiveContains(query) { return true }
        if contact.organizationName
            .localizedCaseInsensitiveContains(query) { return true }
        if contact.nickname.localizedCaseInsensitiveContains(query) {
            return true
        }
        for email in contact.emailAddresses
        where (email.value as String).localizedCaseInsensitiveContains(query) {
            return true
        }
        if queryDigits.count >= 3 {
            for phone in contact.phoneNumbers {
                let digits = phone.value.stringValue.filter(\.isNumber)
                if digits.contains(queryDigits) { return true }
            }
        }
        return false
    }

    private static func displayName(_ contact: CNContact) -> String {
        if let formatted = CNContactFormatter.string(from: contact,
                                                     style: .fullName),
           !formatted.isEmpty {
            return formatted
        }
        let joined = [contact.familyName, contact.givenName]
            .filter { !$0.isEmpty }.joined()
        if !joined.isEmpty { return joined }
        if !contact.nickname.isEmpty { return contact.nickname }
        return contact.organizationName
    }

    private static func contactDict(_ contact: CNContact) -> [String: Any] {
        [
            "id": contact.identifier,
            "name": displayName(contact),
            "phones": contact.phoneNumbers.map(\.value.stringValue),
            "emails": contact.emailAddresses.map { $0.value as String },
            "organization": contact.organizationName.isEmpty
                ? NSNull() : contact.organizationName,
        ]
    }

    private static let helpText = """
    apple-contacts - Search the address book (read-only)

    USAGE:
      apple-contacts [command] [options]

    COMMANDS:
      search <query>   Match name / phone digits / email / organization
      list             List contacts (default)
      get --id <ID>    One contact by id from search/list output

    OPTIONS:
      --help, -h          Show this help message
      --compact           Minimize JSON output
      -q, --quiet         Output only data field
      --limit <N>         Max contacts returned (search 20, list 50)
      --id <ID>           get: contact id
      --query <Q>         search: query (or bare positional)

    NOTES:
      Read-only: this command never creates, edits or deletes contacts.
      Fields: id, name, phones[], emails[], organization. A bare query
      with no subcommand is treated as search. First use asks for
      contacts permission; on iOS 18+ limited access only exposes the
      contacts the user picked.

    EXAMPLES:
      apple-contacts search 张三
      apple-contacts search 1380013 --compact -q
      apple-contacts list --limit 10
      apple-contacts get --id <id>

    """
}
