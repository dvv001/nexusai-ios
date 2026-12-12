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

// MARK: - Workspace bind mounts (Batch A group 3)
//
// At boot, host Documents/workspace is bind-mounted into the guest at
// /var/nexus and /root/workspace, and a user-picked external folder
// (security-scoped bookmark in UserDefaults key
// "nexus.externalFolderBookmark") at /var/external. Bind mounts are
// established during boot only: changing the external folder while the
// kernel is already booted takes effect at the NEXT boot (next app
// launch), which setExternalFolderBookmarkData: reports honestly.

/// Store (or clear, with nil) the security-scoped bookmark for the
/// external folder. Returns YES if the change only takes effect at the
/// next boot because the kernel is already booted; NO if the kernel has
/// not booted yet and the next boot in this process will pick it up.
+ (BOOL)setExternalFolderBookmarkData:(NSData * _Nullable)data;

/// YES if /var/external was successfully bind-mounted at boot.
+ (BOOL)workspaceExternalMounted;

/// Host path of the mounted external folder, or nil if not mounted.
+ (NSString * _Nullable)workspaceExternalPath;

// MARK: - Interactive PTY terminal session
//
// One login shell (/bin/sh -l) attached to a real guest PTY slave
// (engine fs/pty.c via pty_open_fake + a host tty_driver whose write op
// forwards guest output to outputHandler). The shell is a session
// leader (construct_task calls task_setsid), so opening /dev/pts/N as
// stdio acquires it as the controlling terminal: job control, ISIG
// (Ctrl-C/Z), termios raw mode and TIOCGWINSZ all work, so vim/top/less
// run as in any terminal. This is the same mechanism Minis uses; the
// batch executeCommand: path above stays pipe-based on purpose (agent
// commands must not see a tty).
//
// Threading: startTerminalSession... launches synchronously (execve +
// task_start) and returns once the shell thread is running; call it
// from a background queue, never main. outputHandler is called on a
// private serial queue with raw output bytes (escape sequences intact).
// exitHandler is called on that same queue when the shell exits.
// sendTerminalInput: / setTerminalColumns:rows: /
// terminateTerminalSession are safe from any thread.

/// YES while a terminal shell session is alive.
@property (nonatomic, readonly) BOOL terminalRunning;

/// Start the terminal shell if none is running (no-op success if one
/// already is; handlers are replaced). extraEnvironment entries are
/// "KEY=value" strings layered over the default guest environment
/// (NO_COLOR is dropped for the terminal so colors work). Initial cwd
/// is /var/nexus. Returns NO with error if the kernel is not booted or
/// the shell could not launch.
- (BOOL)startTerminalSessionWithColumns:(int)columns
                                   rows:(int)rows
                       extraEnvironment:(NSArray<NSString *> *)extraEnvironment
                          outputHandler:(void (^)(NSData *data))outputHandler
                            exitHandler:(void (^)(int exitCode))exitHandler
                                  error:(NSError **)error;

/// Feed raw input bytes (keystrokes, control codes, paste) to the PTY.
/// Line discipline handles echo/ISIG/canonical editing per termios.
- (void)sendTerminalInput:(NSData *)data;

/// Resize the PTY (TIOCSWINSZ semantics; foreground group gets SIGWINCH).
- (void)setTerminalColumns:(int)columns rows:(int)rows;

/// Kill the terminal shell's whole process group (SIGTERM, then SIGKILL).
/// exitHandler still fires. No-op when no session is running.
- (void)terminateTerminalSession;

@end

NS_ASSUME_NONNULL_END
