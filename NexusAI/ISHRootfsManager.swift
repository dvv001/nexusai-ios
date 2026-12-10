//
//  ISHRootfsManager.swift
//  NexusAI
//
//  Owns the on-disk Alpine rootfs for the ish-arm64 sandbox: where it
//  lives, whether the installed copy is current, and how it gets
//  (re)installed from the zip bundled with the app.
//
//  Layout under Documents/:
//      alpine-rootfs/
//          data/               guest filesystem content (fakefs tree)
//          .arch               "aarch64"
//          .rootfs-version     version tag, written LAST (commit marker)
//
//  The version tag is the commit marker: it is only written after a full
//  successful extract, so a crash mid-install leaves a tree that reads as
//  "not installed" and is cleanly discarded and re-extracted next time,
//  never booted half-written.
//
//  Threading: installIfNeeded() is called from ISHSandbox's serial queue
//  only. This class does no locking of its own.
//

import Foundation
import Compression

/// Rootfs install failures. All messages are user-facing Chinese;
/// ISHSandbox wraps them into SandboxError for display.
enum RootfsError: LocalizedError {
    case bundleArchiveMissing
    case corruptArchive(String)
    case unsupportedCompressionMethod(Int, String)
    case entryTooLarge(String)
    case discardFailed(String)
    case ioFailed(String)

    var errorDescription: String? {
        switch self {
        case .bundleArchiveMissing:
            return "应用包内缺少 alpine-rootfs.zip，无法安装沙盒文件系统。"
        case .corruptArchive(let detail):
            return "沙盒文件系统压缩包损坏：\(detail)"
        case .unsupportedCompressionMethod(let method, let name):
            return "沙盒文件系统压缩包包含不支持的压缩方式（方法 \(method)，文件 \(name)）。"
        case .entryTooLarge(let name):
            return "沙盒文件系统压缩包中的文件过大，已拒绝解压：\(name)"
        case .discardFailed(let detail):
            return "无法清除旧的沙盒文件系统：\(detail)"
        case .ioFailed(let detail):
            return "沙盒文件系统写入失败：\(detail)"
        }
    }
}

final class ISHRootfsManager {

    static let shared = ISHRootfsManager()

    static let currentArch = "aarch64"

    // Bump this deliberately whenever the bundled rootfs changes. A
    // mismatch triggers a full re-extract and WIPES guest data (apk
    // installs, /root files, everything) — there is no migration yet;
    // preserving guest data across rootfs upgrades is phase 3 work.
    static let currentRootfsVersion = "alpine-3.21.0-ish-0fd17a1-v1"

    /// Documents/alpine-rootfs — handed to the kernel bridge as root path.
    let rootfsPath: URL
    /// rootfsPath/data — the fakefs guest tree.
    let dataPath: URL
    /// rootfsPath/.arch
    let archTagPath: URL
    /// rootfsPath/.rootfs-version — commit marker, written last.
    let versionTagPath: URL

    private init() {
        let documents = FileManager.default.urls(
            for: .documentDirectory, in: .userDomainMask)[0]
        rootfsPath = documents.appendingPathComponent("alpine-rootfs",
                                                      isDirectory: true)
        dataPath = rootfsPath.appendingPathComponent("data",
                                                     isDirectory: true)
        archTagPath = rootfsPath.appendingPathComponent(".arch")
        versionTagPath = rootfsPath.appendingPathComponent(".rootfs-version")
    }

    /// True only for a complete, current install: guest tree present and
    /// both tags matching exactly (whitespace-trimmed).
    var isInstalled: Bool {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: dataPath.path,
                                             isDirectory: &isDirectory),
              isDirectory.boolValue else {
            return false
        }
        return tagContents(at: archTagPath) == Self.currentArch
            && tagContents(at: versionTagPath) == Self.currentRootfsVersion
    }

    private func tagContents(at url: URL) -> String? {
        guard let contents = try? String(contentsOf: url, encoding: .utf8)
        else { return nil }
        return contents.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Make sure a current rootfs is on disk, (re)installing if needed.
    /// Throws RootfsError (or a wrapped I/O error) on failure; a failed
    /// install leaves no commit marker, so the next call starts clean.
    func installIfNeeded() throws {
        if isInstalled { return }

        // Anything already there is stale, partial, or foreign. Never
        // extract over a mixed tree.
        if FileManager.default.fileExists(atPath: rootfsPath.path) {
            try discardOldRootfs()
        }

        guard let zipURL = Bundle.main.url(forResource: "alpine-rootfs",
                                           withExtension: "zip") else {
            throw RootfsError.bundleArchiveMissing
        }

        do {
            try FileManager.default.createDirectory(
                at: rootfsPath, withIntermediateDirectories: true)
        } catch {
            throw RootfsError.ioFailed(error.localizedDescription)
        }

        try ZipExtractor.extract(zipAt: zipURL, into: rootfsPath)

        // Tags go in only after a fully successful extract, version tag
        // last: it is the commit marker isInstalled checks.
        do {
            try Self.currentArch.write(to: archTagPath, atomically: true,
                                       encoding: .utf8)
            try Self.currentRootfsVersion.write(to: versionTagPath,
                                                atomically: true,
                                                encoding: .utf8)
        } catch {
            throw RootfsError.ioFailed(error.localizedDescription)
        }
    }

    /// Remove the existing rootfs tree. Deep fakefs trees can defeat
    /// recursive deletion (PATH_MAX), so if a straight remove fails, the
    /// tree is renamed aside — a rename is O(1) regardless of depth — and
    /// deletion of the renamed trees is retried best-effort. If even the
    /// rename fails, throw: installing over a mixed tree is never OK.
    private func discardOldRootfs() throws {
        let fm = FileManager.default
        do {
            try fm.removeItem(at: rootfsPath)
        } catch {
            let timestamp = Int(Date().timeIntervalSince1970)
            let aside = rootfsPath.deletingLastPathComponent()
                .appendingPathComponent(
                    ".alpine-rootfs-broken-\(timestamp)", isDirectory: true)
            do {
                try fm.moveItem(at: rootfsPath, to: aside)
            } catch {
                throw RootfsError.discardFailed(
                    error.localizedDescription)
            }
        }

        // Best-effort cleanup of any renamed-aside trees (this one and
        // leftovers from earlier discards). Failure here is harmless —
        // they sit outside the live rootfs path — so errors are ignored.
        let parent = rootfsPath.deletingLastPathComponent()
        if let siblings = try? fm.contentsOfDirectory(
            at: parent, includingPropertiesForKeys: nil) {
            for sibling in siblings
            where sibling.lastPathComponent
                    .hasPrefix(".alpine-rootfs-broken-") {
                try? fm.removeItem(at: sibling)
            }
        }
    }
}

// MARK: - Minimal ZIP reader

/// Just enough ZIP to unpack the bundled rootfs: central-directory walk,
/// stored (0) and deflate (8) entries, nothing else. No third-party code.
///
/// Unix permissions and symlinks are deliberately NOT restored on the host
/// side: the fakefs meta.db inside the zip carries all guest metadata
/// (modes, owners, link targets), and the host files only need their
/// content. External attributes are parsed (to walk the directory
/// correctly) and then ignored.
private enum ZipExtractor {

    private static let endOfCentralDirectorySignature: UInt32 = 0x0605_4b50
    private static let centralDirectorySignature: UInt32 = 0x0201_4b50
    private static let localHeaderSignature: UInt32 = 0x0403_4b50

    /// Sanity cap per entry: a rootfs file anywhere near this size means
    /// a corrupt or hostile archive, not a real Alpine tree.
    private static let maxUncompressedEntrySize = 512 * 1024 * 1024

    /// Top-level folder inside the bundled zip, stripped on extract so
    /// the tree lands directly in rootfsPath.
    private static let stripPrefix = "alpine-rootfs/"

    static func extract(zipAt zipURL: URL, into destination: URL) throws {
        // The whole zip is ~3.8 MB; reading it fully into memory is fine
        // and keeps the parser simple (random access by offset).
        let archive: Data
        do {
            archive = try Data(contentsOf: zipURL)
        } catch {
            throw RootfsError.ioFailed(error.localizedDescription)
        }

        let entries = try centralDirectoryEntries(in: archive)
        for entry in entries {
            try extract(entry, from: archive, into: destination)
        }
    }

    // MARK: Central directory

    private struct Entry {
        let name: String
        let method: Int
        let compressedSize: Int
        let uncompressedSize: Int
        let localHeaderOffset: Int
        /// Parsed for completeness; intentionally unused (see type doc).
        let externalAttributes: UInt32
    }

    private static func centralDirectoryEntries(in archive: Data)
        throws -> [Entry]
    {
        // End Of Central Directory record: fixed 22 bytes plus an
        // optional comment of up to 64 KB, so scan that tail window for
        // its signature (last occurrence wins, per spec the record is
        // the final thing in the file).
        let tailLength = min(archive.count, 64 * 1024 + 22)
        let tailStart = archive.count - tailLength
        var eocdOffset: Int? = nil
        if tailLength >= 22 {
            for offset in stride(from: archive.count - 22,
                                 through: tailStart, by: -1) {
                if archive.u32(at: offset)
                    == endOfCentralDirectorySignature {
                    eocdOffset = offset
                    break
                }
            }
        }
        guard let eocd = eocdOffset else {
            throw RootfsError.corruptArchive("找不到中央目录结尾记录")
        }

        let entryCount = Int(archive.u16(at: eocd + 10))
        let directorySize = Int(archive.u32(at: eocd + 12))
        let directoryOffset = Int(archive.u32(at: eocd + 16))
        guard directoryOffset >= 0,
              directoryOffset + directorySize <= archive.count else {
            throw RootfsError.corruptArchive("中央目录位置超出文件范围")
        }

        var entries: [Entry] = []
        entries.reserveCapacity(entryCount)
        var cursor = directoryOffset
        for _ in 0..<entryCount {
            // Central directory header is 46 fixed bytes + name/extra/
            // comment.
            guard cursor + 46 <= archive.count,
                  archive.u32(at: cursor) == centralDirectorySignature
            else {
                throw RootfsError.corruptArchive("中央目录条目损坏")
            }
            let flags = archive.u16(at: cursor + 8)
            guard flags & 0x0001 == 0 else {
                throw RootfsError.corruptArchive("压缩包条目被加密，无法解压")
            }
            let method = Int(archive.u16(at: cursor + 10))
            let compressedSize = Int(archive.u32(at: cursor + 20))
            let uncompressedSize = Int(archive.u32(at: cursor + 24))
            let nameLength = Int(archive.u16(at: cursor + 28))
            let extraLength = Int(archive.u16(at: cursor + 30))
            let commentLength = Int(archive.u16(at: cursor + 32))
            let externalAttributes = archive.u32(at: cursor + 38)
            let localHeaderOffset = Int(archive.u32(at: cursor + 42))

            let nameStart = cursor + 46
            let nameEnd = nameStart + nameLength
            guard nameEnd <= archive.count else {
                throw RootfsError.corruptArchive("中央目录文件名超出文件范围")
            }
            let name = String(decoding: archive[nameStart..<nameEnd],
                              as: UTF8.self)

            entries.append(Entry(name: name,
                                 method: method,
                                 compressedSize: compressedSize,
                                 uncompressedSize: uncompressedSize,
                                 localHeaderOffset: localHeaderOffset,
                                 externalAttributes: externalAttributes))
            cursor = nameEnd + extraLength + commentLength
        }
        return entries
    }

    // MARK: Entry extraction

    private static func extract(_ entry: Entry, from archive: Data,
                                into destination: URL) throws {
        // Traversal guard: never write outside the rootfs, whatever the
        // archive claims. Absolute paths are rejected the same way.
        let components = entry.name.split(separator: "/",
                                          omittingEmptySubsequences: false)
        if components.contains("..") || entry.name.hasPrefix("/") {
            return
        }

        var relativePath = entry.name
        if relativePath.hasPrefix(stripPrefix) {
            relativePath = String(relativePath.dropFirst(stripPrefix.count))
        }
        if relativePath.isEmpty { return }

        let target = destination.appendingPathComponent(relativePath)
        let fm = FileManager.default

        if entry.name.hasSuffix("/") {
            do {
                try fm.createDirectory(at: target,
                                       withIntermediateDirectories: true)
            } catch {
                throw RootfsError.ioFailed(error.localizedDescription)
            }
            return
        }

        guard entry.uncompressedSize <= maxUncompressedEntrySize else {
            throw RootfsError.entryTooLarge(entry.name)
        }

        let contents = try entryData(entry, from: archive)

        do {
            try fm.createDirectory(
                at: target.deletingLastPathComponent(),
                withIntermediateDirectories: true)
            try contents.write(to: target)
        } catch {
            throw RootfsError.ioFailed(error.localizedDescription)
        }
    }

    /// The decompressed bytes of one file entry.
    private static func entryData(_ entry: Entry, from archive: Data)
        throws -> Data
    {
        // Local header: 30 fixed bytes + name + extra, then the data.
        // Its name/extra lengths may differ from the central directory's,
        // so they must be read here, not reused.
        let header = entry.localHeaderOffset
        guard header >= 0, header + 30 <= archive.count,
              archive.u32(at: header) == localHeaderSignature else {
            throw RootfsError.corruptArchive(
                "本地文件头损坏：\(entry.name)")
        }
        let nameLength = Int(archive.u16(at: header + 26))
        let extraLength = Int(archive.u16(at: header + 28))
        let dataStart = header + 30 + nameLength + extraLength
        let dataEnd = dataStart + entry.compressedSize
        guard dataStart >= 0, dataEnd <= archive.count else {
            throw RootfsError.corruptArchive(
                "文件数据超出压缩包范围：\(entry.name)")
        }
        let compressed = archive[dataStart..<dataEnd]

        switch entry.method {
        case 0:
            // Stored: bytes as-is. Sizes must agree.
            guard entry.compressedSize == entry.uncompressedSize else {
                throw RootfsError.corruptArchive(
                    "未压缩条目大小不一致：\(entry.name)")
            }
            return Data(compressed)

        case 8:
            return try inflate(compressed,
                               expectedSize: entry.uncompressedSize,
                               name: entry.name)

        default:
            // An incomplete rootfs is worse than a loud failure: refuse
            // the whole install rather than boot a partial tree.
            throw RootfsError.unsupportedCompressionMethod(entry.method,
                                                           entry.name)
        }
    }

    /// Raw DEFLATE (zip method 8) via the Compression framework.
    /// COMPRESSION_ZLIB in that framework is headerless RFC 1951
    /// deflate, which is exactly what zip stores.
    private static func inflate(_ compressed: Data.SubSequence,
                                expectedSize: Int,
                                name: String) throws -> Data {
        if expectedSize == 0 { return Data() }

        var output = Data(count: expectedSize)
        let decodedCount: Int = output.withUnsafeMutableBytes { dstRaw in
            guard let dst = dstRaw.baseAddress?
                    .assumingMemoryBound(to: UInt8.self) else { return -1 }
            return compressed.withUnsafeBytes { srcRaw in
                guard let src = srcRaw.baseAddress?
                        .assumingMemoryBound(to: UInt8.self) else {
                    return -1
                }
                return compression_decode_buffer(
                    dst, expectedSize,
                    src, compressed.count,
                    nil, COMPRESSION_ZLIB)
            }
        }
        guard decodedCount == expectedSize else {
            throw RootfsError.corruptArchive(
                "解压后大小与记录不一致：\(name)")
        }
        return output
    }
}

// MARK: - Little-endian reads

private extension Data {
    /// Manual byte assembly: no alignment or host-endianness assumptions.
    /// Callers bounds-check before reading.
    func u16(at offset: Int) -> UInt16 {
        UInt16(self[offset]) | (UInt16(self[offset + 1]) << 8)
    }

    func u32(at offset: Int) -> UInt32 {
        UInt32(self[offset])
            | (UInt32(self[offset + 1]) << 8)
            | (UInt32(self[offset + 2]) << 16)
            | (UInt32(self[offset + 3]) << 24)
    }
}
