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
/// the command timed out, was cancelled/resource-killed, or never launched.
@property (nonatomic, readonly) int exitCode;
/// YES if the timeout fired and the process group was killed.
@property (nonatomic, readonly) BOOL timedOut;
/// YES if the guest process could not be created/exec'd at all.
@property (nonatomic, readonly) BOOL launchFailed;
/// Raw captured bytes (not necessarily valid UTF-8; caller decodes lossily).
@property (nonatomic, readonly) NSData *stdoutData;
@property (nonatomic, readonly) NSData *stderrData;
/// YES if the per-stream byte cap was hit and the tail was discarded
/// (the pipe keeps draining so the guest never blocks on a full pipe),
/// OR the stream never reached EOF within the post-exit drain window
/// (a grandchild kept the pipe open) and the tail may be missing.
@property (nonatomic, readonly) BOOL stdoutTruncated;
@property (nonatomic, readonly) BOOL stderrTruncated;
@property (nonatomic, readonly) long long durationMs;
/// YES if cancelCurrentCommand stopped this command.
@property (nonatomic, readonly) BOOL cancelled;
/// YES if a resource limit (guest process-count cap or disk quota)
/// refused or terminated this command; see limitNote.
@property (nonatomic, readonly) BOOL resourceLimited;
/// Human-readable (Chinese) limit/kill diagnostic, or nil.
@property (nonatomic, readonly, nullable) NSString *limitNote;
/// For timed-out / cancelled / resource-killed commands: YES only if
/// the whole process group was confirmed dead before this result was
/// returned. NO means residual guest processes may still exist
/// (ptr-validated follow-up sweeps keep trying in the background).
@property (nonatomic, readonly) BOOL killConfirmed;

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
/// bytes per stream (clamped to 16 MB; timeout is clamped to
/// 0.1...3600 s, non-finite timeout means 60 s). On timeout the whole
/// guest process group is killed (SIGTERM, then SIGKILL) and partial
/// output is returned with timedOut=YES and exitCode=-1. Call from a
/// background queue only, never main; the bridge serializes concurrent
/// executeCommand: calls internally (single kernel, jetsam budget on a
/// 4 GB phone), so a second caller blocks until the first returns.
- (ISHShellResult *)executeCommand:(NSString *)command
                           timeout:(NSTimeInterval)timeout
                         outputCap:(NSUInteger)outputCap;

/// executeCommand: with a caller-chosen non-zero token identifying
/// this command for cancelCommandWithToken:. token 0 means "no token"
/// (only cancelCurrentCommand can stop it). A cancel that arrives
/// before the command has registered is remembered and honoured at
/// registration, so cancelling during caller-side boot/pre-flight
/// is not lost.
- (ISHShellResult *)executeCommand:(NSString *)command
                           timeout:(NSTimeInterval)timeout
                         outputCap:(NSUInteger)outputCap
                             token:(uint64_t)token;

/// Ask the currently running executeCommand: to stop: its process
/// group is killed (with confirmation) and it returns promptly with
/// cancelled=YES and partial output. Safe from any thread; no-op when
/// no command is running. Serial execution means "current" is
/// unambiguous.
- (void)cancelCurrentCommand;

/// Token-checked cancel: only stops the running command if its token
/// matches, so a late cancel cannot kill the next command.
- (void)cancelCommandWithToken:(uint64_t)token;

/// Live guest process count (leaders only) as tracked for the
/// process-count cap. Diagnostics; safe from any thread.
+ (NSUInteger)guestProcessCount;

/// Last engine die()/fault diagnostic ("pid …: message"), or nil if
/// the engine never died in this process. A guest thread that hits
/// die() is parked (it may hold engine locks), so this is the readable
/// record of that corrupted state. Safe from any thread.
+ (NSString * _Nullable)lastEngineDieMessage;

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
// private serial queue with raw output bytes (escape sequences intact)
// and the session generation. exitHandler is called on that same
// queue when the shell exits. Input/resize/terminate are safe from
// any thread.

/// YES while a terminal shell session is alive.
@property (nonatomic, readonly) BOOL terminalRunning;
/// Generation of the live (or most recent) terminal session; 0 if none
/// ever started. Generations are caller-allocated, strictly increasing
/// across restarts, and echoed on every callback.
@property (nonatomic, readonly) uint64_t terminalGeneration;

/// Start the terminal shell for `generation` (must be non-zero and
/// strictly greater than every generation that has ever run in this
/// process; generation 0 is reserved for the legacy wrappers'
/// "whatever is current", and a stale/replayed generation is refused
/// so its queued input/output can never become valid again). Atomic:
/// concurrent
/// starts are serialized, and starting a different generation while a
/// session is alive (or still terminating) fails with an explicit
/// error instead of orphaning the old shell — terminate the old
/// generation and wait for its completion first. Re-starting the SAME
/// live generation just replaces the handlers. extraEnvironment
/// entries are "KEY=value" strings layered over the default guest
/// environment (NO_COLOR is dropped for the terminal so colors work).
/// Initial cwd is /var/nexus. The PTY slave is opened by path and
/// verified (char device, exact tty, getpath round-trip, controlling
/// terminal); on any mismatch this fails loudly with diagnostics —
/// it never silently substitutes a pipe/adhoc fd (the build-25
/// "not a tty" failure). Call from a background queue, never main.
- (BOOL)startTerminalSessionWithColumns:(int)columns
                                   rows:(int)rows
                             generation:(uint64_t)generation
                       extraEnvironment:(NSArray<NSString *> *)extraEnvironment
                          outputHandler:(void (^)(NSData *data, uint64_t generation))outputHandler
                            exitHandler:(void (^)(int exitCode, uint64_t generation))exitHandler
                                  error:(NSError **)error;

/// Feed raw input bytes to the PTY of `generation`. Bounded: never
/// blocks the caller for more than ~250 ms; returns the number of
/// bytes dropped (buffer full, stale generation, or no session) so
/// the UI can say so instead of silently losing keystrokes/paste.
- (NSUInteger)sendTerminalInput:(NSData *)data generation:(uint64_t)generation;

/// Resize the PTY of `generation` (stale generations are ignored).
- (void)setTerminalColumns:(int)columns rows:(int)rows
                generation:(uint64_t)generation;

/// Kill the process group of `generation` (SIGTERM, grace, SIGKILL,
/// dynamic re-collection of descendants/orphans) and call completion
/// on a utility queue once the group is confirmed dead — or with NO
/// when the bounded kill budget expires with residuals. Restart flows
/// must wait for this completion instead of sleeping a guessed delay.
/// Terminating an already-dead/superseded generation completes YES.
/// Generation 0 terminates whatever session is current at call time;
/// the captured incarnation is what gets killed/cleared, never a
/// successor that started while the kill was in flight.
- (void)terminateTerminalSessionWithGeneration:(uint64_t)generation
                                    completion:(void (^)(BOOL confirmed))completion;

// Legacy generation-less wrappers (generation 0 = whatever is current).
// Prefer the generation API above; these remain for callers that do
// not manage restarts.
- (BOOL)startTerminalSessionWithColumns:(int)columns
                                   rows:(int)rows
                       extraEnvironment:(NSArray<NSString *> *)extraEnvironment
                          outputHandler:(void (^)(NSData *data))outputHandler
                            exitHandler:(void (^)(int exitCode))exitHandler
                                  error:(NSError **)error;
- (void)sendTerminalInput:(NSData *)data;
- (void)setTerminalColumns:(int)columns rows:(int)rows;
- (void)terminateTerminalSession;

@end

NS_ASSUME_NONNULL_END
