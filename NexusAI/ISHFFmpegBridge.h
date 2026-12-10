// ISHFFmpegBridge.h
// NexusAI — C interface between the Swift `ffmpeg` offload command
// (ISHFFmpegCommand.swift) and the FFmpeg umbrella framework.
//
// The coordinator registers guest command "ffmpeg" in ISHKernelBridge.m
// through the usual NEXUS_OFFLOAD_HANDLER macro (Swift class
// ISHFFmpegCommand, selector runWithArguments:stdoutFd:stderrFd:), then
// calls nexus_ffmpeg_register_abort() once so guest signals can abandon a
// running transcode. There is deliberately no guest stub file: "ffmpeg"
// is a generic name and PATH probing in the guest reaches the handler.
//
// Threading / ownership contract:
//   - nexus_ffmpeg_run() blocks the calling (guest task) thread for the
//     whole transcode, bounded by a hard 290 s deadline. Runs are
//     serialized process-wide: fftools keeps its state in globals, so two
//     concurrent ffmpeg_main() calls would corrupt each other.
//   - argv is borrowed; the bridge deep-copies (and rewrites, see the .m)
//     before use, so the caller may free its copy as soon as we return —
//     and must, because on the abandon path the worker thread keeps using
//     our private copy after we have already returned.
//   - stdin_fd / stdout_fd / stderr_fd are borrowed host fds. The bridge
//     dup()s them for the worker, so the engine closing its pipe ends
//     after an abandon cannot make the worker write into a recycled fd.
//     stdin_fd < 0 means "no guest stdin": the worker's fd 0 is pointed
//     at /dev/null instead of the app's stdin.
//   - Return value is ffmpeg_main()'s result, passed through unchanged
//     as the guest exit code. Bridge-level failures (poisoned after an
//     earlier abandon, out of memory, fd dup failure) return 1 with a
//     bilingual message on stderr_fd.
//
// Original code. The mechanism (in-process ffmpeg_main from an LGPL
// dynamic framework, thread-local stdio redirection, serialized runs,
// abandon-and-poison on abort) mirrors Open Minis' design; no Minis
// source is reproduced.

#ifndef ISHFFMPEG_BRIDGE_H
#define ISHFFMPEG_BRIDGE_H

#ifdef __cplusplus
extern "C" {
#endif

/// Run one ffmpeg invocation. argv[0] is the program name ("ffmpeg");
/// argv must be NULL-terminated with argc entries before the NULL.
/// Absolute paths in argv arrive already translated to host paths by the
/// offload engine, and the process CWD is the host equivalent of the
/// guest CWD, so relative paths work as the guest expects.
int nexus_ffmpeg_run(int argc, char **argv,
                     int stdin_fd, int stdout_fd, int stderr_fd);

/// Install the guest-signal abort callback for command "ffmpeg" with the
/// engine. Call once, after the "ffmpeg" handler itself is registered.
/// The callback only sets an atomic flag; the wait loop in
/// nexus_ffmpeg_run() notices it, abandons the worker thread, and
/// poisons ffmpeg for the rest of the process lifetime (see the .m for
/// why there is no safe way to kill ffmpeg_main mid-flight).
void nexus_ffmpeg_register_abort(void);

#ifdef __cplusplus
}
#endif

#endif /* ISHFFMPEG_BRIDGE_H */
