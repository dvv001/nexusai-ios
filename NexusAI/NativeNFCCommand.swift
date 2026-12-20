// NativeNFCCommand.swift
// Desire — `apple-nfc` native tool (Batch A, group 3).
//
// ENTITLEMENT VERDICT (free-profile sideload): CoreNFC reader sessions
// require the com.apple.developer.nfc.readersession.formats entitlement
// (value "NDEF"), which only a paid Apple Developer Program account can
// provision. This file compiles with NO entitlement in project.yml.
// NFCNDEFReaderSession.readingAvailable only reports hardware support, so
// on a free-profile build readingAvailable may be true yet begin() leads
// straight to didInvalidateWithError (missing-entitlement). That path is
// mapped to exit 3 with an explicit Chinese explanation, distinct from a
// user cancel (exit 1) and from a read timeout (exit 4). Requires
// NFCReaderUsageDescription in Info.plist (coordinator owns
// plist/project.yml); without it the system may terminate the app when a
// session begins.
//
// Threading: the session delegate + session are retained statically; the
// tool thread blocks in NativeToolSupport.awaitValue for --seconds + 10 s. The
// session is invalidated on EVERY exit path (success, error, timeout).

import Foundation
import CoreNFC

@objc public final class NativeNFCCommand: NSObject {

    private static let tool = "apple-nfc"

    private static let entitlementNote =
        "NFC 读取需要能力授权（com.apple.developer.nfc.readersession.formats），"
        + "免费开发者账号的侧载签名无法携带该 entitlement，"
        + "需付费 Apple Developer Program 账号重新签名后才能读标签。"

    /// Retained across the bounded wait (and past a timeout, so a late
    /// delegate callback can never land on a deallocated object).
    private static var retainedWaiter: NFCWaiter?

    @objc public static func run(arguments: [String],
                                 stdoutFd: Int32,
                                 stderrFd: Int32) -> Int32 {
        let args = NativeToolSupport.parse(arguments, valueOptions: ["--seconds"])
        let action = args.positionals.first ?? "read"
        if let stop = NativeToolSupport.preamble(
            tool: tool, action: action, args: args,
            stdoutFd: stdoutFd, stderrFd: stderrFd, helpText: helpText) {
            return stop
        }
        guard action == "read", args.positionals.count <= 1 else {
            return fail(action, stdoutFd, stderrFd, args,
                        .invalidArgs("未知子命令 '\(action)'。有效子命令：read。用 --help 查看详情。"),
                        help: true)
        }
        if let raw = args.values["--seconds"], Int(raw) == nil {
            return fail(action, stdoutFd, stderrFd, args,
                        .invalidArgs("--seconds 需要整数，收到 '\(raw)'。"))
        }
        let seconds = min(max(args.intValue("--seconds", default: 20), 5), 60)

        guard NFCNDEFReaderSession.readingAvailable else {
            return fail(action, stdoutFd, stderrFd, args,
                        .unavailable("本机不支持 NFC 标签读取（readingAvailable=false：无 NFC 硬件或系统禁用）。"
                                     + entitlementNote))
        }

        let waiter = NFCWaiter()
        retainedWaiter = waiter
        let deadline = Date().addingTimeInterval(Double(seconds) + 10)
        let outcome: Result<[[String: Any]], NativeToolSupport.CommandError>? =
            NativeToolSupport.awaitValue(deadline: deadline) { done in
                waiter.start(seconds: seconds, completion: done)
            }
        // Invalidate on every path: success already invalidates via
        // invalidateAfterFirstRead, error paths already invalidated by the
        // system, timeout must tear the sheet down ourselves. Calling
        // invalidate() on a dead session is a harmless no-op.
        waiter.invalidate()

        guard let outcome else {
            return fail(action, stdoutFd, stderrFd, args,
                        .timeout("NFC 读取超时（\(seconds) 秒内未贴到标签）。把标签贴近手机顶部后重试。"))
        }
        switch outcome {
        case .failure(let error):
            return fail(action, stdoutFd, stderrFd, args, error)
        case .success(let records):
            let data: [String: Any] = [
                "records": records,
                "count": records.count,
                "summary_zh": records.isEmpty
                    ? "读到 NFC 标签，但没有 NDEF 记录。"
                    : "读到 NFC 标签，共 \(records.count) 条 NDEF 记录。",
            ]
            return NativeToolSupport.succeed(tool: tool, action: action,
                                      stdoutFd: stdoutFd, data: data, args: args)
        }
    }

    // MARK: - Session waiter

    private final class NFCWaiter: NSObject, NFCNDEFReaderSessionDelegate {
        private var session: NFCNDEFReaderSession?
        private var completion:
            ((Result<[[String: Any]], NativeToolSupport.CommandError>) -> Void)?
        private var finished = false
        private let lock = NSLock()

        func start(seconds: Int,
                   completion: @escaping
                       (Result<[[String: Any]], NativeToolSupport.CommandError>) -> Void) {
            self.completion = completion
            // Session creation/begin on the main queue (system sheet UI).
            DispatchQueue.main.async { [self] in
                let session = NFCNDEFReaderSession(
                    delegate: self, queue: nil, invalidateAfterFirstRead: true)
                self.session = session
                session.alertMessage =
                    "请把 NFC 标签贴近手机顶部（\(seconds) 秒内）"
                session.begin()
            }
        }

        func invalidate() {
            session?.invalidate()
        }

        func readerSession(_ session: NFCNDEFReaderSession,
                           didDetectNDEFs messages: [NFCNDEFMessage]) {
            let records = messages.flatMap(\.records)
                .map(NativeNFCCommand.shapeRecord)
            finish(.success(records))
        }

        func readerSession(_ session: NFCNDEFReaderSession,
                           didInvalidateWithError error: Error) {
            // A successful first read also invalidates (with the
            // "first NDEF tag read" code); finish() dedupes, and the
            // success callback is delivered first.
            if let nfcError = error as? NFCReaderError {
                switch nfcError.code {
                case .readerSessionInvalidationErrorFirstNDEFTagRead:
                    // Success path; didDetectNDEFs already finished. If it
                    // somehow did not, report an honest empty read.
                    finish(.success([]))
                    return
                case .readerSessionInvalidationErrorUserCanceled:
                    finish(.failure(.failed("用户取消了 NFC 读取。")))
                    return
                default:
                    break
                }
            }
            finish(.failure(.unavailable(
                "NFC 读取会话被系统终止：\(error.localizedDescription)。"
                + NativeNFCCommand.entitlementNote)))
        }

        private func finish(
            _ result: Result<[[String: Any]], NativeToolSupport.CommandError>
        ) {
            lock.lock()
            guard !finished else { lock.unlock(); return }
            finished = true
            let completion = self.completion
            self.completion = nil
            lock.unlock()
            completion?(result)
        }
    }

    // MARK: - Record shaping

    private static func shapeRecord(_ record: NFCNDEFPayload) -> [String: Any] {
        let typeString = String(data: record.type, encoding: .utf8)
        var out: [String: Any] = [
            "type_name_format": formatName(record.typeNameFormat),
            "type": typeString ?? hex(record.type, cap: 64),
            "identifier_hex": hex(record.identifier, cap: 64),
            "payload_bytes": record.payload.count,
            "payload_hex": hex(record.payload, cap: 512),
        ]
        if record.payload.count * 2 > 512 {
            out["payload_hex_truncated"] = true
        }
        if let text = decodedText(record) {
            out["text"] = String(text.prefix(2000))
            if text.count > 2000 { out["text_truncated"] = true }
        }
        return out
    }

    /// RTD Text ("T") and RTD URI ("U") decoding; otherwise a printable
    /// UTF-8 payload is surfaced as text. Binary payloads stay hex-only.
    private static func decodedText(_ record: NFCNDEFPayload) -> String? {
        let payload = record.payload
        let type = String(data: record.type, encoding: .utf8)
        if record.typeNameFormat == .nfcWellKnown, type == "T",
           let status = payload.first {
            let languageLength = Int(status & 0x3F)
            let isUTF16 = (status & 0x80) != 0
            guard payload.count > 1 + languageLength else { return nil }
            let body = payload.dropFirst(1 + languageLength)
            return String(data: Data(body),
                          encoding: isUTF16 ? .utf16BigEndian : .utf8)
        }
        if record.typeNameFormat == .nfcWellKnown, type == "U",
           let prefixCode = payload.first {
            let prefixes = ["", "http://www.", "https://www.", "http://",
                            "https://", "tel:", "mailto:", "ftp://anonymous:anonymous@",
                            "ftp://ftp.", "ftps://", "sftp://", "smb://", "nfs://",
                            "ftp://", "dav://", "news:", "telnet://", "imap:",
                            "rtsp://", "urn:", "pop:", "sip:", "sips:", "tftp:",
                            "btspp://", "btl2cap://", "btgoep://", "tcpobex://",
                            "irdaobex://", "file://", "urn:epc:id:", "urn:epc:tag:",
                            "urn:epc:pat:", "urn:epc:raw:", "urn:epc:", "urn:nfc:"]
            let prefix = Int(prefixCode) < prefixes.count
                ? prefixes[Int(prefixCode)] : ""
            let rest = String(data: Data(payload.dropFirst()), encoding: .utf8) ?? ""
            return prefix + rest
        }
        if let text = String(data: payload, encoding: .utf8),
           !text.isEmpty,
           text.unicodeScalars.allSatisfy({
               !CharacterSet.controlCharacters.contains($0)
                   || $0 == "\n" || $0 == "\t"
           }) {
            return text
        }
        return nil
    }

    private static func formatName(_ format: NFCTypeNameFormat) -> String {
        switch format {
        case .empty: return "empty"
        case .nfcWellKnown: return "nfc_well_known"
        case .media: return "media"
        case .absoluteURI: return "absolute_uri"
        case .nfcExternal: return "nfc_external"
        case .unknown: return "unknown"
        case .unchanged: return "unchanged"
        @unknown default: return "other_\(format.rawValue)"
        }
    }

    private static func hex(_ data: Data, cap: Int) -> String {
        let full = data.map { String(format: "%02x", $0) }.joined()
        return full.count > cap ? String(full.prefix(cap)) : full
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
    apple-nfc - Read an NFC NDEF tag

    USAGE:
      apple-nfc [read] [options]

    COMMANDS:
      read    Present the system NFC sheet and read one tag (default)

    OPTIONS:
      --help, -h      Show this help message
      --compact       Minimize JSON output
      -q, --quiet     Output only data field
      --seconds <N>   How long to wait for a tag (default 20, clamp 5-60)

    NOTES:
      Records carry type, decoded text (RTD Text/URI or printable UTF-8)
      and payload_hex (capped). NFC needs a paid-account capability
      entitlement; on a free-profile sideload the session is terminated by
      the system and this command exits 3 with an explanation. User cancel
      exits 1, no-tag timeout exits 4. summary_zh is a ready-to-relay
      Chinese one-liner.

    EXAMPLES:
      apple-nfc
      apple-nfc read --seconds 30 --compact -q

    """
}
