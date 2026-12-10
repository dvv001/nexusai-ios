// ISHFFmpegCommand.swift
// NexusAI — `ffmpeg` native offload command.
//
// Thin Swift wrapper over ISHFFmpegBridge.m: intercept a first argument
// of exactly "--help" with NexusAI's own help (the passthrough rules
// below are things ffmpeg's native help cannot know about), otherwise
// hand the arguments to nexus_ffmpeg_run() untouched. argv[0] is
// "ffmpeg"; arguments exclude it, per the offload handler convention.
// Absolute paths in the arguments arrive already translated to host
// paths by the engine, and the CWD is the host equivalent of the guest
// CWD, so relative paths resolve where the guest expects.
//
// No JSON envelope here, unlike the apple-* commands: ffmpeg's native
// stdout/stderr text and exit code ARE the interface (Minis parity),
// and wrapping them would break every existing ffmpeg command line and
// skill. The one piece of NexusAI surface is the --help text, written
// to stderr with exit 0 like the other commands' help.
//
// Threading: run(arguments:stdoutFd:stderrFd:) is called synchronously
// on the guest task thread and blocks it for the whole transcode,
// bounded by the bridge's 290 s hard deadline. Registration (handler
// "ffmpeg" via the NEXUS_OFFLOAD_HANDLER macro, then
// nexus_ffmpeg_register_abort()) lives in ISHKernelBridge.m; there is
// no guest stub file because "ffmpeg" is a generic name PATH probing
// reaches on its own.
//
// Bridging: nexus_ffmpeg_run is declared in ISHFFmpegBridge.h, which
// the coordinator imports from NexusAI-Bridging-Header.h, making it
// visible to Swift as a plain C function.
//
// Original code; mechanism mirrors Open Minis, no Minis source copied.

import Foundation

@objc public final class ISHFFmpegCommand: NSObject {

    /// arguments excludes argv[0]. Returns the guest exit code.
    @objc public static func run(arguments: [String],
                                 stdoutFd: Int32,
                                 stderrFd: Int32) -> Int32 {
        // Only a first-argument "--help" is ours. "--help" anywhere
        // else, and "-h" anywhere, pass through to ffmpeg itself.
        if arguments.first == "--help" {
            ISHOffload.writeAll(stderrFd, helpText)
            return 0
        }

        // Build a NULL-terminated C argv. The bridge deep-copies (and
        // rewrites) it before use, so these buffers only need to live
        // for the duration of the call — including on the bridge's
        // abandon path, where the worker keeps using the bridge's own
        // copy after this function has returned.
        let words = ["ffmpeg"] + arguments
        var buffers: [(pointer: UnsafeMutablePointer<CChar>, count: Int)] = []
        buffers.reserveCapacity(words.count)
        defer {
            for buffer in buffers {
                buffer.pointer.deinitialize(count: buffer.count)
                buffer.pointer.deallocate()
            }
        }
        var cArgv: [UnsafeMutablePointer<CChar>?] = []
        cArgv.reserveCapacity(words.count + 1)
        for word in words {
            let bytes = Array(word.utf8CString) // includes the NUL
            let pointer = UnsafeMutablePointer<CChar>.allocate(
                capacity: bytes.count)
            pointer.initialize(from: bytes, count: bytes.count)
            buffers.append((pointer: pointer, count: bytes.count))
            cArgv.append(pointer)
        }
        cArgv.append(nil)

        // stdin -1: no guest stdin is forwarded to ffmpeg (pipe input
        // like "-i -" is unsupported; the bridge points fd 0 at
        // /dev/null). stdout/stderr are the guest pipe fds; the bridge
        // dup()s them for its worker thread.
        return cArgv.withUnsafeMutableBufferPointer { buffer in
            nexus_ffmpeg_run(Int32(words.count), buffer.baseAddress,
                             -1, stdoutFd, stderrFd)
        }
    }

    private static let helpText = """
    ffmpeg - Native FFmpeg 6.1.2 (LGPL build, VideoToolbox encoders)

    USAGE:
      ffmpeg [ffmpeg options] -i <input> [output options] <output>
      ffmpeg --help        This NexusAI help (first argument only)
      ffmpeg -h            FFmpeg's own help, passed through

    PASSTHROUGH:
      Arguments go to ffmpeg unchanged except the encoder rewrites
      below. Banner, progress and errors are ffmpeg's native stderr
      text; the exit code is ffmpeg's own. There is no JSON envelope.
      Always pass -y: there is no interactive overwrite prompt, and
      without -y an existing output file makes ffmpeg exit with an
      error instead of asking.

    PATHS:
      Absolute guest paths are translated to host paths by the
      sandbox engine when they resolve through a bind mount. Put
      media under /var/nexus (the shared workspace, also
      /root/workspace) or use paths relative to the guest working
      directory. Files that live only inside the guest rootfs are not
      directly visible to the native ffmpeg. Do not write media to
      stdout / pipe:1 — guest pipes carry text (line endings are
      rewritten), so binary output would be corrupted; always write
      to a file. Stdin pipe input ("-i -") is not supported.

    ENCODERS (LGPL build — no libx264/libx265):
      -c:v libx264   is rewritten to  -c:v h264_videotoolbox
      -c:v libx265   is rewritten to  -c:v hevc_videotoolbox
        (same for -vcodec / -codec:v)
      -crf N         is approximated as -b:v bitrate
                     (8000k at CRF 18, halving every +6, clamped
                     100k..20M); VideoToolbox has no CRF mode.
      -preset, -tune, -profile:v, -q:v, -qscale:v, -pass and
      -passlogfile (with their values) are stripped, since the
      hardware encoders reject them. For explicit quality control
      prefer giving -b:v yourself instead of -crf.

    LIMITS:
      One run at a time (concurrent invocations queue), hard limit
      290 seconds per run. If a run is aborted (guest signal) or hits
      the limit, its worker thread is abandoned and ffmpeg stays
      unavailable until the app restarts — later runs fail fast with
      an explanation. There is no ffprobe; use `ffmpeg -i <file>` to
      inspect media.

    EXAMPLES:
      ffmpeg -y -i /var/nexus/in.mov -c:v libx264 -crf 23 -c:a aac /var/nexus/out.mp4
      ffmpeg -y -i /var/nexus/in.mp4 -vn -c:a aac /var/nexus/out.m4a
      ffmpeg -y -i /var/nexus/in.mp4 -vf scale=640:-2 -frames:v 1 /var/nexus/thumb.jpg
      ffmpeg -i /var/nexus/in.mp4

    """
}
