// ISHKernelBridge.h
// NexusAI — host glue for the embedded ish-arm64 Linux sandbox (phase 1).
//
// This is the ONLY interface Swift sees. All engine internals (kernel/task.h,
// fakefs, adhoc fds, exit_hook) stay inside ISHKernelBridge.m so the Swift
// side never imports ish headers.
//
// Threading contract:
//   - bootWithRootPath: and executeCommand: are BLOCKING. Call them from a
//     serial background queue only (ISHSandbox owns that queue). Never call
//     from the main thread: first boot extracts nothing itself (rootfs
//     install is ISHRootfsManager's job) but mounting + overlay + DNS setup
//     still take real time, and executeCommand: blocks for the whole command.
//   - The kernel boots exactly once per process and cannot be un-booted or
//     reset; a second boot call is a no-op success. If boot fails, the
//     engine may be half-mounted — treat the sandbox as dead until the app
//     restarts (ISHSandbox enforces this with a sticky failure state).

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Result of one shell command. Non-zero guest exit codes are data, not
/// errors: the caller (and ultimately the model) must see stdout/stderr.
@interface ISHShellResult : NSObject

/// Guest exit code (0-255), 128+signal if killed by a signal, or -1 when
/// the command timed out or never launched.
@property (nonatomic, readonly) int exitCode;
/// YES if the timeout fired and the process group was killed.
@property (nonatomic, readonly) BOOL timedOut;
/// YES if the guest process could not be created/exec'd at all.
@property (nonatomic, readonly) BOOL launchFailed;
/// Raw captured bytes (not necessarily valid UTF-8; caller decodes lossily).
@property (nonatomic, readonly) NSData *stdoutData;
@property (nonatomic, readonly) NSData *stderrData;
/// YES if the per-stream byte cap was hit and the tail was discarded
/// (the pipe keeps draining so the guest never blocks on a full pipe).
@property (nonatomic, readonly) BOOL stdoutTruncated;
@property (nonatomic, readonly) BOOL stderrTruncated;
@property (nonatomic, readonly) long long durationMs;

@end

@interface ISHKernelBridge : NSObject

+ (instancetype)shared;

/// YES after a successful boot. Safe to read from any thread.
@property (nonatomic, readonly) BOOL booted;

/// Boot the kernel against an installed fakefs rootfs directory — the
/// directory that contains data/ and meta.db (e.g. Documents/alpine-rootfs).
/// Blocking; serial background queue only. Idempotent after success.
- (BOOL)bootWithRootPath:(NSString *)rootPath error:(NSError **)error;

/// Run one shell command via /bin/sh in the guest and block until it exits
/// or the timeout fires. The command runs with cwd /root and stdin from
/// /dev/null. Output is captured through host pipes, capped at outputCap
/// bytes per stream. On timeout the whole guest process group is killed
/// (SIGTERM, then SIGKILL) and partial output is returned with
/// timedOut=YES and exitCode=-1. Serial background queue only; the caller
/// serializes commands (single kernel, jetsam budget on a 4 GB phone).
- (ISHShellResult *)executeCommand:(NSString *)command
                           timeout:(NSTimeInterval)timeout
                         outputCap:(NSUInteger)outputCap;

@end

NS_ASSUME_NONNULL_END
