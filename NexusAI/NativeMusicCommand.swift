// NativeMusicCommand.swift
// Desire — `apple-music` native tool (Batch A; covers Minis'
// apple-player / apple-media surface for local-library playback).
//
// CLI/JSON conventions mirror Open Minis' apple-media (now-playing/play/
// pause/toggle/next/previous/search, title/artist/album/duration fields,
// JSON envelope, --help on stderr, exit codes 0/1/2/3/4); original code,
// no Minis source reproduced.
//
// Scope honesty: this controls the SYSTEM music player
// (MPMusicPlayerController.systemMusicPlayer) and searches the on-device
// media library (MPMediaQuery). Apple Music catalog search/streaming via
// MusicKit needs a MusicKit entitlement + an Apple Music subscription,
// which a free-profile sideload cannot carry — catalog features report
// unavailable instead of pretending. Songs already in the library
// (including downloaded Apple Music tracks) play fine.
//
// Threading/deadline: run(...) blocks the tool thread; player calls
// are dispatched to the main queue (MPMusicPlayerController expects it),
// authorization is awaited with a bounded deadline (10 s total). After a
// transport command the player gets a short settle window so the returned
// now-playing state reflects the command, not the previous track.
//
// Permission: media library (NSAppleMusicUsageDescription) for
// search/play-by-id; now/transport are attempted without it and report
// honestly if the system returns nothing.

import Foundation
import MediaPlayer

@objc public final class NativeMusicCommand: NSObject {

    private static let tool = "apple-music"

    @objc public static func run(arguments: [String],
                                 stdoutFd: Int32,
                                 stderrFd: Int32) -> Int32 {
        let args = NativeToolSupport.parse(arguments,
                                    valueOptions: ["--limit", "--id"])
        let subcommands = ["now", "now-playing", "status", "play", "pause",
                           "toggle", "next", "previous", "prev", "search",
                           "catalog"]
        let raw = subcommands.contains(args.positionals.first ?? "")
            ? args.positionals[0] : "now"
        let action: String
        switch raw {
        case "now-playing", "status": action = "now"
        case "prev": action = "previous"
        default: action = raw
        }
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
        let deadline = Date().addingTimeInterval(10)
        var rest = args.positionals
        if subcommands.contains(rest.first ?? "") { rest.removeFirst() }

        if action == "catalog" {
            return fail(.unavailable(
                "Apple Music 在线曲库（MusicKit catalog）需要 MusicKit entitlement 与 Apple Music 订阅，免费签名侧载无法携带。本命令只支持本机媒体库：用 search 搜已下载/已同步的歌曲，再 play --id 播放。"))
        }

        switch action {
        case "search":
            let query = rest.joined(separator: " ")
                .trimmingCharacters(in: .whitespaces)
            guard !query.isEmpty else {
                return fail(.invalidArgs(
                    "用法：apple-music search <关键词> [--limit N]（搜本机媒体库的歌名/歌手）"),
                    help: true)
            }
            if let error = requireLibraryAccess(deadline: deadline) {
                return fail(error)
            }
            let limit = min(max(args.intValue("--limit", default: 20), 1),
                            100)
            let items = searchLibrary(query: query, limit: limit)
            let results: [[String: Any]] = items.map(describe)
            return NativeToolSupport.succeed(
                tool: tool, action: action, stdoutFd: stdoutFd,
                data: ["results": results, "count": results.count,
                       "query": query, "source": "media_library",
                       "summary_zh": results.isEmpty
                           ? "本机媒体库里没搜到「\(query)」（在线曲库不可用，见 catalog 说明）。"
                           : "在本机媒体库搜到 \(results.count) 首与「\(query)」相关的歌曲。"],
                args: args)

        case "play":
            if let idString = args.value("--id") {
                guard let persistentID = UInt64(idString) else {
                    return fail(.invalidArgs(
                        "--id 必须是 search 结果里的数字 id。"))
                }
                if let error = requireLibraryAccess(deadline: deadline) {
                    return fail(error)
                }
                let query = MPMediaQuery.songs()
                query.addFilterPredicate(MPMediaPropertyPredicate(
                    value: NSNumber(value: persistentID),
                    forProperty: MPMediaItemPropertyPersistentID))
                guard let item = query.items?.first else {
                    return fail(.notFound(
                        "媒体库里找不到 id=\(idString) 的歌曲。先用 apple-music search 确认。"))
                }
                onMain {
                    let player = MPMusicPlayerController.systemMusicPlayer
                    player.setQueue(with: MPMediaItemCollection(
                        items: [item]))
                    player.play()
                }
                return succeedNow(action: action, args: args,
                                  stdoutFd: stdoutFd, settle: true)
            }
            guard rest.isEmpty else {
                return fail(.invalidArgs(
                    "play 不带参数是继续播放；播指定歌曲用 play --id <id>（先 search）。"),
                    help: true)
            }
            onMain { MPMusicPlayerController.systemMusicPlayer.play() }
            return succeedNow(action: action, args: args,
                              stdoutFd: stdoutFd, settle: true)

        case "pause":
            onMain { MPMusicPlayerController.systemMusicPlayer.pause() }
            return succeedNow(action: action, args: args,
                              stdoutFd: stdoutFd, settle: true)

        case "toggle":
            onMain {
                let player = MPMusicPlayerController.systemMusicPlayer
                if player.playbackState == .playing {
                    player.pause()
                } else {
                    player.play()
                }
            }
            return succeedNow(action: action, args: args,
                              stdoutFd: stdoutFd, settle: true)

        case "next":
            onMain {
                MPMusicPlayerController.systemMusicPlayer.skipToNextItem()
            }
            return succeedNow(action: action, args: args,
                              stdoutFd: stdoutFd, settle: true)

        case "previous":
            onMain {
                MPMusicPlayerController.systemMusicPlayer
                    .skipToPreviousItem()
            }
            return succeedNow(action: action, args: args,
                              stdoutFd: stdoutFd, settle: true)

        default: // now
            return succeedNow(action: action, args: args,
                              stdoutFd: stdoutFd, settle: false)
        }
    }

    // MARK: - Now playing

    private static func succeedNow(action: String, args: NativeToolSupport.Args,
                                   stdoutFd: Int32,
                                   settle: Bool) -> Int32 {
        if settle { Thread.sleep(forTimeInterval: 0.35) }
        let info: [String: Any] = onMain {
            let player = MPMusicPlayerController.systemMusicPlayer
            let state = stateName(player.playbackState)
            var data: [String: Any] = [
                "state": state,
                "playing": player.playbackState == .playing,
                "source": "media_library",
            ]
            if let item = player.nowPlayingItem {
                for (key, value) in describe(item) { data[key] = value }
                data["position_s"] = player.currentPlaybackTime
                let title = item.title ?? "未知歌曲"
                let artist = item.artist.map { " — \($0)" } ?? ""
                data["summary_zh"] = player.playbackState == .playing
                    ? "正在播放：\(title)\(artist)。"
                    : "当前歌曲：\(title)\(artist)（状态：\(state)）。"
            } else {
                data["summary_zh"] = "系统播放器当前没有歌曲（可能未在「音乐」App 里播放过，或媒体库权限未开）。"
            }
            return data
        }
        return NativeToolSupport.succeed(tool: tool, action: action,
                                  stdoutFd: stdoutFd, data: info, args: args)
    }

    private static func describe(_ item: MPMediaItem) -> [String: Any] {
        var entry: [String: Any] = [
            // persistentID can exceed JSON's safe integer range in some
            // consumers; ship it as a string, play --id parses it back.
            "id": String(item.persistentID),
            "duration_s": item.playbackDuration,
        ]
        if let title = item.title { entry["title"] = title }
        if let artist = item.artist { entry["artist"] = artist }
        if let album = item.albumTitle { entry["album"] = album }
        return entry
    }

    private static func stateName(
        _ state: MPMusicPlaybackState) -> String {
        switch state {
        case .playing: return "playing"
        case .paused: return "paused"
        case .stopped: return "stopped"
        case .interrupted: return "interrupted"
        case .seekingForward: return "seeking_forward"
        case .seekingBackward: return "seeking_backward"
        default: return "unknown"
        }
    }

    // MARK: - Library

    private static func requireLibraryAccess(deadline: Date)
        -> NativeToolSupport.CommandError? {
        var status = MPMediaLibrary.authorizationStatus()
        if status == .notDetermined {
            let granted = NativeToolSupport.awaitValue(deadline: deadline) { done in
                MPMediaLibrary.requestAuthorization { done($0) }
            }
            guard let granted else {
                return .timeout("等待媒体库授权超时。确认授权弹窗后重试。")
            }
            status = granted
        }
        guard status == .authorized else {
            return .permissionDenied(
                "媒体库权限未开启。请在 设置 > 隐私与安全性 > 媒体与 Apple Music 中允许 Desire，然后重试。")
        }
        return nil
    }

    /// Title match OR artist match (two queries merged; a single query's
    /// predicates would AND together). Deduped by persistentID.
    private static func searchLibrary(query: String,
                                      limit: Int) -> [MPMediaItem] {
        var seen = Set<MPMediaEntityPersistentID>()
        var merged: [MPMediaItem] = []
        for property in [MPMediaItemPropertyTitle,
                         MPMediaItemPropertyArtist] {
            let mediaQuery = MPMediaQuery.songs()
            mediaQuery.addFilterPredicate(MPMediaPropertyPredicate(
                value: query, forProperty: property,
                comparisonType: .contains))
            for item in mediaQuery.items ?? [] {
                if seen.insert(item.persistentID).inserted {
                    merged.append(item)
                    if merged.count >= limit { return merged }
                }
            }
        }
        return merged
    }

    /// MPMusicPlayerController expects the main queue. The tool thread
    /// is never the main thread, so sync dispatch cannot deadlock here.
    private static func onMain<T>(_ work: () -> T) -> T {
        if Thread.isMainThread { return work() }
        return DispatchQueue.main.sync(execute: work)
    }

    private static let helpText = """
    apple-music - System music player + local media library

    USAGE:
      apple-music [now]
      apple-music <play|pause|toggle|next|previous>
      apple-music search <query> [--limit N]
      apple-music play --id <id-from-search>

    COMMANDS:
      now         Now-playing info (default; playing:false when idle)
      play        Resume, or play a library song with --id
      pause       Pause playback
      toggle      Play/pause toggle
      next        Skip to next track
      previous    Skip to previous track (alias: prev)
      search      Search the on-device library by title/artist
      catalog     Apple Music online catalog (unavailable, explains why)

    OPTIONS:
      --help, -h        Show this help message
      --compact         Minimize JSON output
      -q, --quiet       Output only data field
      --limit <N>       search result cap (default: 20, max: 100)
      --id <id>         Song id from search output (string of digits)

    NOTES:
      Controls the system player (same queue as the Music app) and the
      local media library only. Apple Music catalog streaming needs a
      MusicKit entitlement + subscription, unavailable to this sideload;
      downloaded/synced songs in the library work normally.

    EXAMPLES:
      apple-music
      apple-music search 周杰伦 --limit 5 -q
      apple-music play --id 123456789
      apple-music toggle

    """
}
