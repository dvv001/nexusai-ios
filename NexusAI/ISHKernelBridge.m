// ISHKernelBridge.m
// NexusAI — original host glue for the ish-arm64 engine (phase 1).
//
// Written from the engine's public-to-host headers (deps/ish/kernel/*.h,
// fs/*.h as copied to deps/include/ish/ by build_ish.sh) and the mechanism
// documented in phase1-openminis-glue-study.md. No Minis app source is
// reproduced; where Minis has known flaws (ignored task_start return,
// leaked task on launch failure, register-after-start race, unbounded
// output buffers, main-thread boot) this implementation deliberately
// differs. The engine itself is GPLv3, linked as static libraries —
// accepted by the user for personal sideload use.
//
// Shape of the thing:
//   boot:      guards (die/crash handlers, anon memory cap) -> mount_root
//              on <rootfs>/data -> become_first_process (calling thread
//              becomes guest PID 1) -> /dev nodes -> RootfsPatch overlay ->
//              proc/devpts -> DNS bind mount -> exit_hook -> console TTY
//              -> create_stdio -> native offload registration (phase 2:
//              apple-* commands; see nexus_register_offload_commands)
//   execute:   become_new_init_child -> adhoc pipe fds in files[0..2] ->
//              do_execve("/bin/sh") with the command as a stdin script ->
//              register context -> reader/writer threads -> task_start ->
//              wait on semaphore; exit_hook finalizes after a 200 ms drain;
//              timeout kills the process group and finalizes with partial
//              output. Zombies are reaped as PID 1 after every command.

#import "ISHKernelBridge.h"

#include <arpa/inet.h>
#include <fcntl.h>
#include <limits.h>
#include <netdb.h>
#include <netinet/in.h>
#include <os/proc.h>
#include <poll.h>
#include <pthread.h>
#include <resolv.h>
#include <signal.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#ifndef ISH_INTERNAL
#define ISH_INTERNAL 1
#endif
#ifndef GUEST_ARM64
#define GUEST_ARM64 1
#endif

#include "ish/misc.h"          // IS_ERR / PTR_ERR
#include "ish/debug.h"         // die_handler
#include "ish/kernel/init.h"   // mount_root, become_first_process, ...
#include "ish/kernel/task.h"   // struct task, current, task_start, exit_hook
#include "ish/kernel/calls.h"  // do_execve
#include "ish/kernel/fs.h"     // generic_*, do_mount, adhoc_fd_create, fs ops
#include "ish/kernel/mm.h"     // ish_set_anon_page_limit
#include "ish/kernel/signal.h" // send_signal, SIGTERM_ / SIGKILL_
#include "ish/kernel/resource.h" // struct rusage_ (for do_wait below)
#include "ish/fs/fd.h"         // struct fd, fdtable, fd_close
#include "ish/fs/fake.h"       // fakefs_bind_mount, fakefs_set_rootfs_data_path
#include "ish/fs/real.h"       // realfs_fdops
#include "ish/fs/tty.h"        // struct tty_driver, tty_drivers
#include "ish/fs/dev.h"        // dev_make
#include "ish/fs/devices.h"    // MEM_MAJOR, TTY_CONSOLE_MAJOR, minors
#include "ish/fs/path.h"       // AT_PWD
#include "ish/kernel/native_offload.h" // native_offload_add_handler (phase 2)

// Swift side of the phase-2 offload commands (ISHWeatherCommand.swift).
// Generated header name follows the module/product name (NexusAI).
#import "NexusAI-Swift.h"
#import "ISHFFmpegBridge.h" // Batch B: nexus_ffmpeg_register_abort

// Engine symbols with no header declaration (verified in source):
// fs/sock.c — prefix for guest AF_UNIX socket host paths.
extern const char *sock_tmp_prefix;
// kernel/exit.c — wait/reap as the parent task (current must be PID 1).
// idtype 0 = P_ALL; options WNOHANG=1, WEXITED=4 (values from exit.c).
int do_wait(int idtype, pid_t_ id, struct siginfo_ *info,
            struct rusage_ *rusage, int options);

#pragma mark - Result

@interface ISHShellResult ()
@property (nonatomic, readwrite) int exitCode;
@property (nonatomic, readwrite) BOOL timedOut;
@property (nonatomic, readwrite) BOOL launchFailed;
@property (nonatomic, readwrite) NSData *stdoutData;
@property (nonatomic, readwrite) NSData *stderrData;
@property (nonatomic, readwrite) BOOL stdoutTruncated;
@property (nonatomic, readwrite) BOOL stderrTruncated;
@property (nonatomic, readwrite) long long durationMs;
@end

@implementation ISHShellResult
@end

#pragma mark - Native offload commands (phase 2)

// Handler contract (kernel/native_offload.h): runs synchronously on the
// guest task's own thread, argv absolute paths already translated to host
// paths, stdout/stderr are host pipe write-ends (text only — the engine's
// forwarding threads rewrite lone \r to \n), stdin_fd may be -1, return
// value becomes the guest exit code. A handler cannot be killed by guest
// signals, so every wait inside the Swift implementation is bounded
// (25 s total deadline in ISHWeatherCommand).
//
// Registration is one-shot and the registry does not deduplicate (max 32,
// first match wins), so this must run exactly once, at boot step 7 after
// mounts (the guest stub is written through the VFS) and before any guest
// command executes. Boot itself is once-per-process, which guarantees it.

// Create the empty executable stub so shell PATH lookup finds the command.
// Content is never executed: execve is intercepted before the file opens.
static void nexus_ensure_guest_stub(const char *guest_path) {
    char parent[256];
    strncpy(parent, guest_path, sizeof(parent) - 1);
    parent[sizeof(parent) - 1] = '\0';
    for (char *p = parent + 1; *p; p++) {
        if (*p == '/') {
            *p = '\0';
            generic_mkdirat(AT_PWD, parent, 0755); // EEXIST is fine
            *p = '/';
        }
    }
    struct fd *fd = generic_open(guest_path, O_CREAT_ | O_WRONLY_, 0755);
    if (fd && !IS_ERR(fd)) {
        fd_close(fd);
    } else {
        NSLog(@"[ISH] guest stub %s failed: %ld", guest_path,
              fd ? (long)PTR_ERR(fd) : -1L);
    }
}

// Every command class exposes the same Swift entry point:
//   @objc public static func run(arguments:stdoutFd:stderrFd:) -> Int32
// (selector runWithArguments:stdoutFd:stderrFd:). One macro-generated C
// handler per command; aliases get their own handler+stub pointing at the
// same class (envelope "tool" stays the canonical name).
#define NEXUS_OFFLOAD_HANDLER(handler_name, command_class)                  \
    static int handler_name(int argc, char **argv, int stdin_fd,            \
                            int stdout_fd, int stderr_fd) {                 \
        (void)stdin_fd; /* commands read files/workspace, not stdin */       \
        @autoreleasepool {                                                  \
            NSMutableArray<NSString *> *arguments =                         \
                [NSMutableArray arrayWithCapacity:argc > 0 ? argc - 1 : 0]; \
            for (int i = 1; i < argc; i++) {                                \
                NSString *arg = argv[i]                                     \
                    ? [NSString stringWithUTF8String:argv[i]] : nil;        \
                [arguments addObject:arg ?: @""];                           \
            }                                                               \
            return [command_class runWithArguments:arguments                \
                                          stdoutFd:stdout_fd                \
                                          stderrFd:stderr_fd];              \
        }                                                                   \
    }

NEXUS_OFFLOAD_HANDLER(nexus_weather_handler, ISHWeatherCommand)
NEXUS_OFFLOAD_HANDLER(nexus_calendar_handler, ISHCalendarCommand)
NEXUS_OFFLOAD_HANDLER(nexus_reminders_handler, ISHRemindersCommand)
NEXUS_OFFLOAD_HANDLER(nexus_contacts_handler, ISHContactsCommand)
NEXUS_OFFLOAD_HANDLER(nexus_speak_handler, ISHSpeakCommand)
NEXUS_OFFLOAD_HANDLER(nexus_listen_handler, ISHListenCommand)
NEXUS_OFFLOAD_HANDLER(nexus_vision_handler, ISHVisionCommand)
NEXUS_OFFLOAD_HANDLER(nexus_clipboard_handler, ISHClipboardCommand)
NEXUS_OFFLOAD_HANDLER(nexus_photos_handler, ISHPhotosCommand)
NEXUS_OFFLOAD_HANDLER(nexus_location_handler, ISHLocationCommand)
NEXUS_OFFLOAD_HANDLER(nexus_maps_handler, ISHMapsCommand)
NEXUS_OFFLOAD_HANDLER(nexus_music_handler, ISHMusicCommand)
NEXUS_OFFLOAD_HANDLER(nexus_alarm_handler, ISHAlarmCommand)
NEXUS_OFFLOAD_HANDLER(nexus_bluetooth_handler, ISHBluetoothCommand)
NEXUS_OFFLOAD_HANDLER(nexus_health_handler, ISHHealthCommand)
NEXUS_OFFLOAD_HANDLER(nexus_home_handler, ISHHomeCommand)
NEXUS_OFFLOAD_HANDLER(nexus_nfc_handler, ISHNFCCommand)
NEXUS_OFFLOAD_HANDLER(nexus_ffmpeg_handler, ISHFFmpegCommand)
NEXUS_OFFLOAD_HANDLER(nexus_drive_handler, ISHDriveCommand)
NEXUS_OFFLOAD_HANDLER(nexus_proxy_handler, ISHProxyCommand)
NEXUS_OFFLOAD_HANDLER(nexus_browser_handler, ISHBrowserCommand)

typedef int (*nexus_offload_handler_fn)(int, char **, int, int, int);
struct nexus_offload_entry {
    const char *name;
    nexus_offload_handler_fn handler;
};

static void nexus_register_offload_commands(void) {
    // Batch A: 17 canonical + 5 aliases = 22. Batch B adds ffmpeg,
    // apple-drive, nexus-proxy = 25. Batch C adds minis-browser-use
    // = 26 of 32 registry slots. Later batches (scheduled, sessions,
    // config, ...) share the rest.
    static const struct nexus_offload_entry entries[] = {
        {"apple-weather", nexus_weather_handler},
        {"apple-calendar", nexus_calendar_handler},
        {"apple-reminders", nexus_reminders_handler},
        {"apple-contacts", nexus_contacts_handler},
        {"apple-speak", nexus_speak_handler},
        {"apple-listen", nexus_listen_handler},
        {"apple-speech", nexus_listen_handler},     // Minis alias
        {"apple-vision", nexus_vision_handler},
        {"apple-clipboard", nexus_clipboard_handler},
        {"apple-photos", nexus_photos_handler},
        {"apple-location", nexus_location_handler},
        {"apple-maps", nexus_maps_handler},
        {"apple-music", nexus_music_handler},
        {"apple-player", nexus_music_handler},      // Minis alias
        {"apple-media", nexus_music_handler},       // Minis alias
        {"apple-alarm", nexus_alarm_handler},
        {"apple-bluetooth", nexus_bluetooth_handler},
        {"apple-health", nexus_health_handler},
        {"apple-healthkit", nexus_health_handler},  // Minis alias
        {"apple-home", nexus_home_handler},
        {"apple-homekit", nexus_home_handler},      // Minis alias
        {"apple-nfc", nexus_nfc_handler},
        {"ffmpeg", nexus_ffmpeg_handler},
        {"apple-drive", nexus_drive_handler},
        {"nexus-proxy", nexus_proxy_handler},
        {"minis-browser-use", nexus_browser_handler},
    };
    for (size_t i = 0; i < sizeof(entries) / sizeof(entries[0]); i++) {
        int err = native_offload_add_handler(entries[i].name,
                                             entries[i].handler);
        if (err == 0) {
            {
                char stub[128];
                snprintf(stub, sizeof(stub), "/usr/local/bin/%s",
                         entries[i].name);
                nexus_ensure_guest_stub(stub);
            }
            if (strcmp(entries[i].name, "ffmpeg") == 0) {
                // Stub required: without the file, BusyBox PATH probing
                // never execs it and the kernel intercept never fires
                // (verified on-device build 15: ffmpeg: not found).
                nexus_ffmpeg_register_abort();
            }
            NSLog(@"[ISH] %s offload handler registered", entries[i].name);
        } else {
            NSLog(@"[ISH] %s registration failed (err=%d)",
                  entries[i].name, err);
        }
    }
}

#pragma mark - Execution context

// One in-flight command. Readers append under lock; finalize snapshots.
// The context is retained by the registry, the reader/writer blocks, and
// the exit-hook dispatch, so it outlives any single path.
@interface ISHExecContext : NSObject
@property (nonatomic) int pid;
@property (nonatomic) NSUInteger outputCap;
@property (nonatomic, strong) NSMutableData *stdoutBuffer;
@property (nonatomic, strong) NSMutableData *stderrBuffer;
@property (nonatomic) BOOL stdoutTruncated;
@property (nonatomic) BOOL stderrTruncated;
@property (nonatomic) BOOL finalized;
@property (nonatomic) NSDate *finalizedAt;
@property (nonatomic, strong) dispatch_semaphore_t done;
@property (nonatomic, strong) NSLock *lock;
@property (nonatomic, strong) NSDate *startedAt;
@property (nonatomic) int resultExitCode;   // written by finalize, read after semaphore
@property (nonatomic) BOOL resultTimedOut;
- (void)appendData:(const void *)bytes length:(NSUInteger)length isStderr:(BOOL)isStderr;
@end

@implementation ISHExecContext
- (instancetype)init {
    if ((self = [super init])) {
        _stdoutBuffer = [NSMutableData data];
        _stderrBuffer = [NSMutableData data];
        _done = dispatch_semaphore_create(0);
        _lock = [[NSLock alloc] init];
        _startedAt = [NSDate date];
    }
    return self;
}
- (void)appendData:(const void *)bytes length:(NSUInteger)length isStderr:(BOOL)isStderr {
    [_lock lock];
    NSMutableData *buffer = isStderr ? _stderrBuffer : _stdoutBuffer;
    NSUInteger room = _outputCap > buffer.length ? _outputCap - buffer.length : 0;
    if (length > room) {
        // Hard cap: keep draining the pipe (caller keeps reading) but drop
        // the tail. An unbounded buffer here is a jetsam vector (`yes`).
        if (isStderr) _stderrTruncated = YES; else _stdoutTruncated = YES;
        length = room;
    }
    if (length > 0) [buffer appendBytes:bytes length:length];
    [_lock unlock];
}
@end

#pragma mark - Guards: die handler + crash handler

// die() calls die_handler then abort()s. For a guest thread we park it
// forever instead: the command times out and finalizes, the app lives.
// For host threads (current == NULL or PID 1) returning lets abort()
// produce a real crash report — that is a host bug, not a guest fault.
static void nexus_die_handler(const char *msg) {
    NSLog(@"[ISH] engine die: %s", msg ? msg : "(null)");
    struct task *cur = current;
    if (cur != NULL && cur->pid > 1) {
        for (;;) pause();
    }
}

static struct sigaction nexus_prev_sigaction[NSIG];

// Minimal crash guard. We have no JIT trampoline symbols to recover into
// (they are not in the copied headers), so recovery = park the faulting
// guest thread. Host-thread faults chain to the previous handler / default
// so genuine app crashes still crash visibly. Only async-signal-safe calls
// (write, pause, sigaction, raise) are used here.
static void nexus_crash_handler(int sig, siginfo_t *info, void *ucontext) {
    struct task *cur = current;
    if (cur != NULL && cur->pid > 1) {
        static const char msg[] = "[ISH] guest thread fault parked\n";
        (void)!write(STDERR_FILENO, msg, sizeof(msg) - 1);
        for (;;) pause();
    }
    struct sigaction *prev = &nexus_prev_sigaction[sig];
    if (prev->sa_flags & SA_SIGINFO) {
        if (prev->sa_sigaction != NULL) {
            prev->sa_sigaction(sig, info, ucontext);
            return;
        }
    } else if (prev->sa_handler != SIG_DFL && prev->sa_handler != SIG_IGN &&
               prev->sa_handler != NULL) {
        prev->sa_handler(sig);
        return;
    }
    signal(sig, SIG_DFL);
    raise(sig);
}

static void nexus_install_crash_handlers(void) {
    // Alt stack for the boot thread; guest threads created by the engine
    // run the handler on their own stack (SA_ONSTACK falls back cleanly).
    static char altstack_mem[64 * 1024];
    stack_t ss = { .ss_sp = altstack_mem, .ss_size = sizeof(altstack_mem), .ss_flags = 0 };
    sigaltstack(&ss, NULL);

    int sigs[] = { SIGSEGV, SIGBUS, SIGILL, SIGTRAP };
    for (size_t i = 0; i < sizeof(sigs) / sizeof(sigs[0]); i++) {
        struct sigaction sa;
        memset(&sa, 0, sizeof(sa));
        sa.sa_sigaction = nexus_crash_handler;
        sa.sa_flags = SA_SIGINFO | SA_ONSTACK;
        sigemptyset(&sa.sa_mask);
        sigaction(sigs[i], &sa, &nexus_prev_sigaction[sigs[i]]);
    }
}

#pragma mark - Console TTY (no terminal UI in phase 1; output is discarded)

static int nexus_console_write(struct tty *tty, const void *buf, size_t len, bool blocking) {
    (void)tty; (void)buf; (void)blocking;
    return (int)len; // swallow: PID 1 / console chatter has nowhere to go yet
}
static int nexus_console_noop(struct tty *tty) { (void)tty; return 0; }

static const struct tty_driver_ops nexus_console_ops = {
    .init = nexus_console_noop,
    .open = nexus_console_noop,
    .close = nexus_console_noop,
    .write = nexus_console_write,
};
static struct tty *nexus_console_ttys[8];
static struct tty_driver nexus_console_driver = {
    .ops = &nexus_console_ops,
    .major = TTY_CONSOLE_MAJOR,
    .ttys = nexus_console_ttys,
    .limit = 8,
};

#pragma mark - Interactive PTY terminal session

// One login shell on a guest PTY slave. pty_open_fake() allocates the
// slave tty in the pty_slave table but with OUR driver, so guest writes
// to stdout/stderr land in nexus_term_write (forwarded to the UI) and
// host keystrokes go in through tty_input (line discipline: echo, ISIG,
// canonical editing, raw mode for vim — all engine-side). The shell
// task is a session leader, so create_stdio("/dev/pts/N") acquires the
// slave as its controlling terminal and job control works.
//
// Lifetime: nexus_term_tty is guarded by nexus_term_lock. The tty can be
// freed by tty_release once the guest closes its slave fds; the driver
// cleanup op (called from tty_release) clears the pointer under the
// same lock, and send/resize hold the lock across the engine call, so
// no path dereferences a freed tty. Output from a stale session (tty
// pointer no longer current after a restart) is dropped.
static NSLock *nexus_term_lock;
static struct tty *nexus_term_tty;
static int nexus_term_pid;
static void (^nexus_term_output_handler)(NSData *);
static void (^nexus_term_exit_handler)(int);
static dispatch_queue_t nexus_term_queue; // serial; handlers run here

static void nexus_term_state_init(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        nexus_term_lock = [[NSLock alloc] init];
        nexus_term_queue = dispatch_queue_create(
            "com.example.nexusai.ish.terminal", DISPATCH_QUEUE_SERIAL);
    });
}

static int nexus_term_write(struct tty *tty, const void *buf, size_t len,
                            bool blocking) {
    (void)blocking;
    if (len == 0) return 0;
    nexus_term_state_init();
    [nexus_term_lock lock];
    BOOL current = (tty == nexus_term_tty);
    void (^handler)(NSData *) = nexus_term_output_handler;
    [nexus_term_lock unlock];
    if (!current || handler == nil) return (int)len; // stale session: drop
    // Copy now, deliver async: this runs on the guest task's thread
    // (possibly under tty->lock) and must never block on the UI.
    NSData *data = [NSData dataWithBytes:buf length:len];
    dispatch_async(nexus_term_queue, ^{ handler(data); });
    return (int)len;
}

static int nexus_term_noop(struct tty *tty) { (void)tty; return 0; }

static void nexus_term_cleanup(struct tty *tty) {
    nexus_term_state_init();
    [nexus_term_lock lock];
    if (nexus_term_tty == tty) nexus_term_tty = NULL;
    [nexus_term_lock unlock];
}

static const struct tty_driver_ops nexus_term_ops = {
    .init = nexus_term_noop,
    .open = nexus_term_noop,
    .close = nexus_term_noop,
    .write = nexus_term_write,
    .cleanup = nexus_term_cleanup,
};
// Declared WITHOUT DEFINE_TTY_DRIVER: pty_open_fake overwrites ttys,
// limit and major on every call (see fs/tty.h).
static struct tty_driver nexus_term_driver = { .ops = &nexus_term_ops };

#pragma mark - Exit registry

// pid -> ISHExecContext for in-flight commands. exit_hook runs under the
// engine's pids_lock, so it must do almost nothing: look up, dispatch,
// return. Lock ordering: pids_lock -> registry lock (hook only); finalize
// takes the registry lock but never pids_lock. No inverse order exists.
static NSMutableDictionary<NSNumber *, ISHExecContext *> *nexus_registry;
static NSLock *nexus_registry_lock;

static void nexus_registry_init(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        nexus_registry = [NSMutableDictionary dictionary];
        nexus_registry_lock = [[NSLock alloc] init];
    });
}

static int nexus_decode_wait_status(int status) {
    int sig = status & 0x7f;
    if (sig == 0) return (status >> 8) & 0xff;      // normal exit
    if (sig == 0x7f) return 128 + ((status >> 8) & 0xff); // stopped (rare)
    return 128 + sig;                                 // killed by signal
}

// Defined below; finalize is the single completion point for exit,
// timeout, and launch-failure paths.
static void nexus_finalize_context(ISHExecContext *ctx, int exitCode, BOOL timedOut);
static void nexus_reap_zombies(void);

static void nexus_exit_hook(struct task *task, int code) {
    if (task == NULL) return;
    // Only init's direct children are our commands. Checking parent here
    // also avoids registry churn for every guest fork/exit. parent pointer
    // is stable under pids_lock (hook is called with it held).
    if (task->parent == NULL || task->parent->pid != 1) return;
    int pid = task->pid;
    int exitCode = nexus_decode_wait_status(code);
    // Interactive terminal shell? It has no exec context; notify the UI
    // and reap. Runs under pids_lock: only look up + dispatch here.
    nexus_term_state_init();
    [nexus_term_lock lock];
    BOOL isTerminal = (pid != 0 && pid == nexus_term_pid);
    void (^exitHandler)(int) = isTerminal ? nexus_term_exit_handler : nil;
    if (isTerminal) nexus_term_pid = 0;
    [nexus_term_lock unlock];
    if (isTerminal) {
        dispatch_async(nexus_term_queue, ^{
            if (exitHandler) exitHandler(exitCode);
        });
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            nexus_reap_zombies();
        });
        return;
    }
    nexus_registry_init();
    [nexus_registry_lock lock];
    ISHExecContext *ctx = nexus_registry[@(pid)];
    [nexus_registry_lock unlock];
    if (ctx == nil) return;
    // 200 ms drain: readers may still hold pipe data the guest wrote just
    // before exiting. Finalize after the grace period, off this thread.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(200 * NSEC_PER_MSEC)),
                   dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        nexus_finalize_context(ctx, exitCode, NO);
    });
}

// Single-finalize: exit, timeout, and launch failure race here; exactly
// one wins. Snapshots output, unregisters, signals the waiter, and kicks
// off zombie reaping (PID 1 never wait()s on its own, so without this
// every command would leave a zombie leader holding its pid slot).
static void nexus_finalize_context(ISHExecContext *ctx, int exitCode, BOOL timedOut) {
    [ctx.lock lock];
    if (ctx.finalized) {
        [ctx.lock unlock];
        return;
    }
    ctx.finalized = YES;
    ctx.finalizedAt = [NSDate date];
    [ctx.lock unlock];

    nexus_registry_init();
    [nexus_registry_lock lock];
    if (nexus_registry[@(ctx.pid)] == ctx) {
        [nexus_registry removeObjectForKey:@(ctx.pid)];
    }
    [nexus_registry_lock unlock];

    [ctx.lock lock];
    ctx.resultExitCode = exitCode;
    ctx.resultTimedOut = timedOut;
    [ctx.lock unlock];
    dispatch_semaphore_signal(ctx.done);

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        nexus_reap_zombies();
    });
}

// Reap zombie children of PID 1. do_wait operates on `current`, so swap
// this thread's TLS identity to init for the call and restore after.
// Serialized by the command queue in practice; WNOHANG so it never blocks.
// Safe against racing exit_hook: the hook fires (under pids_lock) before
// the zombie becomes visible to do_wait (also under pids_lock), and the
// exit code was already captured by the hook argument.
static void nexus_reap_zombies(void) {
    struct task *init = pid_get_task(1);
    if (init == NULL) return;
    struct task *saved = current;
    current = init;
    for (;;) {
        struct siginfo_ info;
        memset(&info, 0, sizeof(info));
        int err = do_wait(0 /*P_ALL*/, -1, &info, NULL, 1 /*WNOHANG*/ | 4 /*WEXITED*/);
        if (err <= 0) break;
    }
    current = saved;
}

#pragma mark - Kill process group

static BOOL nexus_is_descendant(struct task *task, struct task *root) {
    struct task *p = task->parent;
    for (int hops = 0; p != NULL && hops < 64; hops++) {
        if (p == root) return YES;
        p = p->parent;
    }
    return NO;
}

// Collect pids matching root's pgid OR descending from root (busybox ash
// puts sub-shells in new process groups, so pgid alone misses sleep-like
// grandchildren). Caller must hold pids_lock; task pointers are stable
// under it (destruction also takes pids_lock).
static void nexus_collect_targets(struct task *root, int *outPids, int maxOut, int *outCount) {
    *outCount = 0;
    pid_t_ rootPgid = root->group ? root->group->pgid : root->pid;
    for (int i = 2; i < MAX_PID && *outCount < maxOut; i++) {
        struct task *t = pid_get_task(i);
        if (t == NULL || t->group == NULL) continue;
        if (t->group->pgid == rootPgid || nexus_is_descendant(t, root)) {
            outPids[(*outCount)++] = i;
        }
    }
}

static void nexus_signal_group(int rootPid, struct task *rootPtr, int sig) {
    lock(&pids_lock);
    struct task *root = pid_get_task(rootPid);
    // Pointer revalidation guards against pid reuse between TERM and KILL.
    if (root == NULL || (rootPtr != NULL && root != rootPtr)) {
        unlock(&pids_lock);
        return;
    }
    static int pids[1024];
    int count = 0;
    nexus_collect_targets(root, pids, 1024, &count);
    for (int i = 0; i < count; i++) {
        struct task *t = pid_get_task(pids[i]);
        if (t != NULL) send_signal(t, sig, SIGINFO_NIL);
    }
    unlock(&pids_lock);
}

static void nexus_kill_process_group(int rootPid) {
    if (rootPid <= 1) return;
    lock(&pids_lock);
    struct task *root = pid_get_task(rootPid);
    unlock(&pids_lock);
    if (root == NULL) return;
    nexus_signal_group(rootPid, root, SIGTERM_);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(200 * NSEC_PER_MSEC)),
                   dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        nexus_signal_group(rootPid, root, SIGKILL_);
    });
}

#pragma mark - Boot helpers (all run with current == PID 1)

static void nexus_create_device_nodes(void) {
    generic_mkdirat(AT_PWD, "/dev", 0755);
    generic_mkdirat(AT_PWD, "/dev/pts", 0755);
    // Errors ignored throughout: nodes persist in meta.db across boots,
    // so EEXIST is the normal case from the second launch on.
    for (int i = 1; i <= 7; i++) {
        char path[32];
        snprintf(path, sizeof(path), "/dev/tty%d", i);
        generic_mknodat(AT_PWD, path, S_IFCHR | 0666, dev_make(TTY_CONSOLE_MAJOR, i));
    }
    generic_mknodat(AT_PWD, "/dev/tty", S_IFCHR | 0666, dev_make(TTY_ALTERNATE_MAJOR, DEV_TTY_MINOR));
    generic_mknodat(AT_PWD, "/dev/console", S_IFCHR | 0666, dev_make(TTY_ALTERNATE_MAJOR, DEV_CONSOLE_MINOR));
    generic_mknodat(AT_PWD, "/dev/ptmx", S_IFCHR | 0666, dev_make(TTY_ALTERNATE_MAJOR, DEV_PTMX_MINOR));
    generic_mknodat(AT_PWD, "/dev/null", S_IFCHR | 0666, dev_make(MEM_MAJOR, DEV_NULL_MINOR));
    generic_mknodat(AT_PWD, "/dev/zero", S_IFCHR | 0666, dev_make(MEM_MAJOR, DEV_ZERO_MINOR));
    generic_mknodat(AT_PWD, "/dev/full", S_IFCHR | 0666, dev_make(MEM_MAJOR, DEV_FULL_MINOR));
    generic_mknodat(AT_PWD, "/dev/random", S_IFCHR | 0666, dev_make(MEM_MAJOR, DEV_RANDOM_MINOR));
    generic_mknodat(AT_PWD, "/dev/urandom", S_IFCHR | 0666, dev_make(MEM_MAJOR, DEV_URANDOM_MINOR));
}

// Write all bytes to a guest fd via its ops. Returns YES on full write.
static BOOL nexus_guest_write_all(struct fd *fd, const void *buf, size_t len) {
    const char *p = (const char *)buf;
    while (len > 0) {
        ssize_t n = fd->ops->write(fd, p, len);
        if (n <= 0) return NO;
        p += n;
        len -= (size_t)n;
    }
    return YES;
}

static BOOL nexus_guest_write_file(NSString *guestPath, NSData *data, int mode) {
    struct fd *fd = generic_open(guestPath.fileSystemRepresentation,
                                  O_WRONLY_ | O_CREAT_ | O_TRUNC_, mode);
    if (IS_ERR(fd)) return NO;
    BOOL ok = nexus_guest_write_all(fd, data.bytes, data.length);
    fd_close(fd);
    return ok;
}

static NSData *nexus_guest_read_file(NSString *guestPath, NSUInteger cap) {
    struct fd *fd = generic_open(guestPath.fileSystemRepresentation, O_RDONLY_, 0);
    if (IS_ERR(fd)) return nil;
    NSMutableData *data = [NSMutableData data];
    char buf[4096];
    for (;;) {
        ssize_t n = fd->ops->read(fd, buf, sizeof(buf));
        if (n < 0) { fd_close(fd); return nil; }
        if (n == 0) break;
        [data appendBytes:buf length:(NSUInteger)n];
        if (data.length > cap) break;
    }
    fd_close(fd);
    return data;
}

// RootfsPatch.bundle: versioned file overlay shipped with the engine.
// manifest.plist = {version: N, files: [{src, dst}]}. Applied through the
// guest VFS so fakefs metadata stays consistent. Unlike Minis, the
// version marker is written only if every file landed, so a partial
// failure retries next boot instead of being silently skipped forever.
static void nexus_apply_rootfs_patch(void) {
    NSURL *bundleURL = [NSBundle.mainBundle URLForResource:@"RootfsPatch" withExtension:@"bundle"];
    if (bundleURL == nil) {
        NSLog(@"[ISH] RootfsPatch.bundle not in app bundle; skipping overlay");
        return;
    }
    NSDictionary *manifest = [NSDictionary dictionaryWithContentsOfURL:
        [bundleURL URLByAppendingPathComponent:@"manifest.plist"]];
    if (![manifest isKindOfClass:[NSDictionary class]]) return;
    NSInteger patchVersion = [manifest[@"version"] integerValue];
    NSArray *files = manifest[@"files"];
    if (patchVersion <= 0 || ![files isKindOfClass:[NSArray class]]) return;

    NSData *marker = nexus_guest_read_file(@"/ish/overlay-version", 64);
    NSInteger installed = marker
        ? [[[NSString alloc] initWithData:marker encoding:NSUTF8StringEncoding] integerValue]
        : 0;
    if (installed >= patchVersion) return;

    generic_mkdirat(AT_PWD, "/ish", 0755);
    BOOL allOK = YES;
    for (NSDictionary *entry in files) {
        if (![entry isKindOfClass:[NSDictionary class]]) { allOK = NO; continue; }
        NSString *src = entry[@"src"];
        NSString *dst = entry[@"dst"];
        if (![src isKindOfClass:[NSString class]] || ![dst isKindOfClass:[NSString class]]) {
            allOK = NO;
            continue;
        }
        NSData *data = [NSData dataWithContentsOfURL:[bundleURL URLByAppendingPathComponent:src]];
        if (data == nil) { allOK = NO; continue; }
        // Parent dir, one level (manifest dst paths are shallow by design).
        NSString *parent = [dst stringByDeletingLastPathComponent];
        if (parent.length > 1) {
            generic_mkdirat(AT_PWD, parent.fileSystemRepresentation, 0755);
        }
        if (!nexus_guest_write_file(dst, data, 0644)) allOK = NO;
    }
    if (allOK) {
        NSString *versionText = [NSString stringWithFormat:@"%ld\n", (long)patchVersion];
        nexus_guest_write_file(@"/ish/overlay-version",
                               [versionText dataUsingEncoding:NSUTF8StringEncoding], 0644);
        NSLog(@"[ISH] RootfsPatch overlay v%ld applied", (long)patchVersion);
    } else {
        NSLog(@"[ISH] RootfsPatch overlay v%ld partially failed; will retry next boot",
              (long)patchVersion);
    }
}

// DNS: guest /etc/resolv.conf bind-mounted to a host file we rewrite from
// the system resolver at every boot (network changes mid-session are a
// phase-2 refresh concern). System DNS first — the rootfs seed points at
// Google DNS, which is unreliable from mainland networks; fallback keeps
// a public resolver if the system reports none.
static void nexus_setup_dns(NSString *rootPath) {
    NSMutableArray<NSString *> *servers = [NSMutableArray array];
    res_state res = calloc(1, sizeof(struct __res_state));
    if (res != NULL) {
        if (res_ninit(res) == 0) {
            union res_sockaddr_union addrs[NI_MAXSERV];
            int n = res_getservers(res, addrs, NI_MAXSERV);
            for (int i = 0; i < n; i++) {
                char buf[INET6_ADDRSTRLEN] = {0};
                const void *addr = NULL;
                int family = addrs[i].sin.sin_family;
                if (family == AF_INET) addr = &addrs[i].sin.sin_addr;
                else if (family == AF_INET6) addr = &addrs[i].sin6.sin6_addr;
                if (addr && inet_ntop(family, addr, buf, sizeof(buf))) {
                    [servers addObject:[NSString stringWithUTF8String:buf]];
                }
            }
        }
        res_ndestroy(res);
        free(res);
    }
    if (servers.count == 0) {
        [servers addObjectsFromArray:@[@"8.8.8.8", @"1.1.1.1"]];
    }
    NSMutableString *content = [NSMutableString string];
    for (NSString *server in servers) {
        [content appendFormat:@"nameserver %@\n", server];
    }
    NSData *data = [content dataUsingEncoding:NSUTF8StringEncoding];

    NSString *dnsDir = [rootPath stringByAppendingPathComponent:@"dns"];
    [NSFileManager.defaultManager createDirectoryAtPath:dnsDir
                            withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *hostPath = [dnsDir stringByAppendingPathComponent:@"resolv.conf"];
    [data writeToFile:hostPath atomically:YES];

    int err = fakefs_bind_mount("/etc/resolv.conf", hostPath.fileSystemRepresentation, false);
    if (err < 0) {
        NSLog(@"[ISH] resolv.conf bind mount failed (%d); writing via VFS", err);
        nexus_guest_write_file(@"/etc/resolv.conf", data, 0644);
    }
}

// MARK: - Workspace bind mounts (Batch A group 3)
//
// Host Documents/workspace <-> guest /var/nexus and /root/workspace (the
// same host directory bound twice, so agent skills using either Minis
// path see the same files; ISHOffloadSupport.workspaceHostURL is the
// Swift-side twin of this path). A user-picked external folder, stored
// as a security-scoped bookmark under UserDefaults key
// "nexus.externalFolderBookmark", is bound at /var/external.
// All failures are logged and non-fatal: a missing workspace must never
// take the whole sandbox down. NOTE (unverified): fakefs_bind_mount is
// proven for a single FILE (/etc/resolv.conf, build 13); binding a
// DIRECTORY relies on the engine's realfs path translation and is the
// main thing to verify on device (ls /var/nexus, write a file there,
// check it appears in Documents/workspace and vice versa).

static BOOL nexus_external_mounted = NO;
static NSString *nexus_external_path = nil;
// Kept for the process lifetime: stopAccessingSecurityScopedResource is
// deliberately never called, the guest may touch /var/external anytime.
static NSURL *nexus_external_url = nil;

static BOOL nexus_bind_directory(NSString *guestPath, NSString *hostPath,
                                 const char *label) {
    // Guest mountpoint must exist in fakefs before binding (EEXIST fine).
    // Create parents one level at a time for shallow known paths.
    NSString *parent = [guestPath stringByDeletingLastPathComponent];
    if (parent.length > 1) {
        generic_mkdirat(AT_PWD, parent.fileSystemRepresentation, 0755);
    }
    generic_mkdirat(AT_PWD, guestPath.fileSystemRepresentation, 0755);
    int err = fakefs_bind_mount(guestPath.fileSystemRepresentation,
                                hostPath.fileSystemRepresentation, false);
    if (err < 0) {
        NSLog(@"[ISH] %s bind mount %s -> %s failed (%d); guest path stays a plain fakefs directory",
              label, guestPath.fileSystemRepresentation,
              hostPath.fileSystemRepresentation, err);
        return NO;
    } else {
        NSLog(@"[ISH] %s bound: %s -> %s", label,
              guestPath.fileSystemRepresentation,
              hostPath.fileSystemRepresentation);
        return YES;
    }
}

static void nexus_setup_workspace_binds(void) {
    NSString *documents = NSSearchPathForDirectoriesInDomains(
        NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    if (documents == nil) {
        NSLog(@"[ISH] no Documents directory; workspace binds skipped");
        return;
    }
    NSString *workspace = [documents stringByAppendingPathComponent:@"workspace"];
    NSError *mkdirError = nil;
    [NSFileManager.defaultManager createDirectoryAtPath:workspace
                            withIntermediateDirectories:YES
                                             attributes:nil
                                                  error:&mkdirError];
    if (mkdirError != nil) {
        NSLog(@"[ISH] creating host workspace failed: %@", mkdirError);
    }
    nexus_bind_directory(@"/var/nexus", workspace, "workspace");
    nexus_bind_directory(@"/root/workspace", workspace, "workspace");

    NSData *bookmark = [NSUserDefaults.standardUserDefaults
        dataForKey:@"nexus.externalFolderBookmark"];
    if (bookmark == nil) return;
    BOOL stale = NO;
    NSError *resolveError = nil;
    NSURL *url = [NSURL URLByResolvingBookmarkData:bookmark
                                           options:0
                                     relativeToURL:nil
                               bookmarkDataIsStale:&stale
                                             error:&resolveError];
    if (url == nil) {
        NSLog(@"[ISH] external folder bookmark resolve failed: %@; /var/external not mounted",
              resolveError);
        return;
    }
    if (stale) {
        NSLog(@"[ISH] external folder bookmark is stale; mounting anyway, re-pick the folder to refresh it");
    }
    if (![url startAccessingSecurityScopedResource]) {
        NSLog(@"[ISH] external folder security-scope access denied for %@; /var/external not mounted",
              url.path);
        return;
    }
    nexus_external_url = url; // retained; access held for process lifetime
    if (nexus_bind_directory(@"/var/external", url.path, "external")) {
        nexus_external_mounted = YES;
        nexus_external_path = url.path;
    }
}

#pragma mark - Guest environment

// Default environment for agent commands. Values are the hard-won set for
// running real Linux binaries under emulation (OpenSSL armcap off, Go
// preemption off, Python malloc/bytecode settings); BROWSER points at
// /bin/false in phase 1 (no native open offload yet).
static NSArray<NSString *> *nexus_default_environment(void) {
    NSInteger offsetSeconds = NSTimeZone.localTimeZone.secondsFromGMT;
    // POSIX TZ sign is inverted: UTC+8 is written "LCL-8".
    char sign = offsetSeconds >= 0 ? '-' : '+';
    NSInteger absMinutes = labs(offsetSeconds) / 60;
    NSString *tz = (absMinutes % 60 == 0)
        ? [NSString stringWithFormat:@"TZ=LCL%c%ld", sign, (long)(absMinutes / 60)]
        : [NSString stringWithFormat:@"TZ=LCL%c%ld:%02ld", sign,
           (long)(absMinutes / 60), (long)(absMinutes % 60)];
    NSMutableArray<NSString *> *env = [NSMutableArray arrayWithArray:@[
        @"TERM=xterm-256color",
        @"HOME=/root",
        @"PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/opt/bin",
        @"LANG=C.UTF-8",
        @"CHARSET=UTF-8",
        @"ENV=/etc/profile",
        @"OPENSSL_armcap=0",
        @"BROWSER=/bin/false",
        tz,
        @"GODEBUG=asyncpreemptoff=1",
        @"GOMAXPROCS=2",
        @"NO_COLOR=1",
        @"PYTHONMALLOC=malloc",
        @"PYTHONDONTWRITEBYTECODE=1",
    ]];
    // Batch B upstream proxy: when the user configured a non-direct
    // shell route and the nethub local entry is listening, inject
    // ALL_PROXY/HTTP(S)_PROXY pointing at it (tag "shell"). Direct or
    // unconfigured => no variables, behaviour unchanged. See
    // ISHProxySupport.swift / nexus-proxy command.
    [env addObjectsFromArray:[ISHProxySupport guestEnvironment]];
    return env;
}

// Flatten strings into the NUL-separated, double-NUL-terminated buffer
// do_execve expects. Caller frees.
static char *nexus_flatten_strings(NSArray<NSString *> *strings) {
    NSMutableData *data = [NSMutableData data];
    for (NSString *s in strings) {
        const char *utf8 = s.UTF8String;
        [data appendBytes:utf8 length:strlen(utf8) + 1];
    }
    [data appendBytes:"" length:1]; // final empty string terminator
    char *buf = malloc(data.length);
    memcpy(buf, data.bytes, data.length);
    return buf;
}

#pragma mark - Bridge

@interface ISHKernelBridge ()
@property (nonatomic, readwrite) BOOL booted;
@property (nonatomic, copy) NSString *rootPath;
@end

@implementation ISHKernelBridge

+ (instancetype)shared {
    static ISHKernelBridge *instance;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ instance = [[ISHKernelBridge alloc] init]; });
    return instance;
}

// MARK: - Workspace bind mounts (Batch A group 3)

+ (BOOL)setExternalFolderBookmarkData:(NSData *)data {
    if (data != nil) {
        [NSUserDefaults.standardUserDefaults setObject:data
                                                forKey:@"nexus.externalFolderBookmark"];
    } else {
        [NSUserDefaults.standardUserDefaults
            removeObjectForKey:@"nexus.externalFolderBookmark"];
    }
    // Bind mounts are established at boot only. If the kernel is already
    // booted the new folder appears at /var/external after the next app
    // launch; say so instead of pretending it is live.
    return ISHKernelBridge.shared.booted;
}

+ (BOOL)workspaceExternalMounted {
    return nexus_external_mounted;
}

+ (NSString *)workspaceExternalPath {
    return nexus_external_path;
}

- (BOOL)bootWithRootPath:(NSString *)rootPath error:(NSError **)error {
    if (self.booted) return YES;
    nexus_registry_init();

    // 0. Guards first: a fault during boot must not take the app with it.
    nexus_install_crash_handlers();
    die_handler = nexus_die_handler;

    // Guest anonymous-memory cap: 80% of what jetsam currently allows this
    // process. The engine counts in HOST pages, so divide by the host page
    // size (16 KB on arm64 iOS) — dividing by the 4 KB guest page size
    // authorizes 4x the intended memory and jetsam kills the app first
    // (see kernel/mm.h page-units note).
    size_t available = os_proc_available_memory();
    long hostPageSize = sysconf(_SC_PAGESIZE);
    if (available > 0 && hostPageSize > 0) {
        long pages = (long)((double)available * 0.8 / (double)hostPageSize);
        if (pages > 0) ish_set_anon_page_limit(pages);
    }

    // Host-process settings the engine reads via getenv / globals. Must be
    // in place before the first guest process runs.
    setenv("ISH_NETLINK_STUB", "1", 0);
    {
        // Guest AF_UNIX sockets land in host files under this prefix; the
        // engine default (/tmp/ishsock) is outside the app sandbox.
        // sun_path is 104 bytes, so keep the prefix short and strip the
        // /private symlink prefix iOS adds to temporaryDirectory.
        NSString *tmp = NSTemporaryDirectory();
        if ([tmp hasPrefix:@"/private/"]) tmp = [tmp substringFromIndex:@"/private".length];
        NSString *prefix = [tmp stringByAppendingPathComponent:@"ishsock"];
        if (prefix.length < 80) {
            sock_tmp_prefix = strdup(prefix.fileSystemRepresentation);
        } else {
            NSLog(@"[ISH] tmp path too long for AF_UNIX prefix (%lu chars); guest unix sockets may fail",
                  (unsigned long)prefix.length);
        }
    }

    self.rootPath = rootPath;
    NSString *dataPath = [rootPath stringByAppendingPathComponent:@"data"];

    // 1. Mount fakefs root. NOTE: data/ subdirectory, not the rootfs dir
    // itself — meta.db sits next to data/ and fakefs finds it by convention.
    int err = mount_root(&fakefs, dataPath.fileSystemRepresentation);
    if (err < 0) {
        if (error) {
            *error = [NSError errorWithDomain:@"ISHKernelBridge" code:err userInfo:@{
                NSLocalizedDescriptionKey:
                    [NSString stringWithFormat:@"沙盒文件系统挂载失败（错误 %d）", err]}];
        }
        return NO;
    }
    char canonical[PATH_MAX];
    if (realpath(dataPath.fileSystemRepresentation, canonical) != NULL) {
        fakefs_set_rootfs_data_path(canonical);
    }

    // 2. Calling thread becomes guest PID 1 (TLS current). Irreversible.
    err = become_first_process();
    if (err < 0) {
        if (error) {
            *error = [NSError errorWithDomain:@"ISHKernelBridge" code:err userInfo:@{
                NSLocalizedDescriptionKey:
                    [NSString stringWithFormat:@"沙盒内核启动失败（错误 %d）", err]}];
        }
        return NO;
    }
    current->thread = pthread_self();

    // 3-5. Devices, overlay, proc/devpts, DNS. Failures here degrade the
    // guest but do not abort boot (matching engine-app practice).
    nexus_create_device_nodes();
    nexus_apply_rootfs_patch();
    err = do_mount(&procfs, "proc", "/proc", "", 0);
    if (err < 0) NSLog(@"[ISH] mount /proc failed: %d", err);
    err = do_mount(&devptsfs, "devpts", "/dev/pts", "", 0);
    if (err < 0) NSLog(@"[ISH] mount /dev/pts failed: %d", err);
    nexus_setup_dns(rootPath);
    // 5b. Workspace binds (Batch A group 3): /var/nexus + /root/workspace
    // and optional /var/external. After DNS, before offload registration;
    // failures degrade, never abort boot.
    nexus_setup_workspace_binds();

    // 6. Exit notification + console. exit_hook must be set before the
    // first command child exists.
    exit_hook = nexus_exit_hook;
    tty_drivers[TTY_CONSOLE_MAJOR] = &nexus_console_driver;
    set_console_device(TTY_CONSOLE_MAJOR, 1);
    err = create_stdio("/dev/console", TTY_CONSOLE_MAJOR, 1);
    if (err < 0) NSLog(@"[ISH] create_stdio failed (non-fatal): %d", err);

    // 7. Native offload handlers (phase 2): register once, after mounts
    // (guest stubs are written through the VFS) and before booted=YES.
    // Registry is one-shot/no-dedup (max 32); boot runs once per process.
    nexus_register_offload_commands();

    self.booted = YES;
    NSLog(@"[ISH] kernel booted, rootfs=%@", rootPath);
    return YES;
}

#pragma mark Execute

// Dispose of a task that was created but never started (execve or
// task_start failure). Minis leaks this task (pid slot held forever);
// we tear it down mirroring reap_if_zombie + do_exit cleanup. Only safe
// because the task has no running thread. Unverified path — it runs only
// when /bin/sh cannot exec, which should never happen with a sane rootfs.
static void nexus_teardown_unstarted_task(struct task *task) {
    lock(&pids_lock);
    if (task->files) {
        fdtable_release(task->files);
        task->files = NULL;
    }
    if (task->fs) {
        fs_info_release(task->fs);
        task->fs = NULL;
    }
    if (task->sighand) {
        sighand_release(task->sighand);
        task->sighand = NULL;
    }
    if (task->mm) {
        mm_release(task->mm);
        task->mm = NULL;
        task->mem = NULL;
    }
    if (task->group) {
        cond_destroy(&task->group->child_exit);
        task_leave_session(task);
        list_remove(&task->group->pgroup);
        free(task->group);
        task->group = NULL;
    }
    task_destroy(task); // removes sibling link, clears pid slot; needs pids_lock
    unlock(&pids_lock);
}

// Reader: drain one pipe into the context buffer until EOF. Polls so it
// can stop after finalize + grace even if a grandchild keeps the write
// end open forever. Owns the read fd and closes it on exit — finalize
// never closes fds under readers (fd-reuse race).
static void nexus_reader_loop(ISHExecContext *ctx, int readFd, BOOL isStderr) {
    char buf[8192];
    for (;;) {
        struct pollfd pfd = { .fd = readFd, .events = POLLIN };
        int ready = poll(&pfd, 1, 500);
        if (ready > 0 && (pfd.revents & (POLLIN | POLLHUP | POLLERR))) {
            ssize_t n = read(readFd, buf, sizeof(buf));
            if (n > 0) {
                [ctx appendData:buf length:(NSUInteger)n isStderr:isStderr];
                continue;
            }
            if (n == 0) break;                 // EOF
            if (errno == EINTR || errno == EAGAIN) continue;
            break;
        }
        if (ready < 0 && errno != EINTR) break;
        // Timeout tick: stop if finalized a while ago (grandchild holding
        // the pipe) or absurdly old (leak guard).
        [ctx.lock lock];
        BOOL finalized = ctx.finalized;
        NSDate *finalizedAt = ctx.finalizedAt;
        [ctx.lock unlock];
        if (finalized && finalizedAt &&
            [NSDate.date timeIntervalSinceDate:finalizedAt] > 2.0) break;
        if ([NSDate.date timeIntervalSinceDate:ctx.startedAt] > 3600) break;
    }
    close(readFd);
}

// Writer: feed the command script to the guest shell's stdin, then close.
// Polls for writability so a finalized/dead guest cannot wedge it; SIGPIPE
// is ignored process-wide by become_first_process, so writes to a closed
// pipe return EPIPE instead of killing the app.
static void nexus_writer_loop(ISHExecContext *ctx, int writeFd, NSData *script) {
    const char *p = script.bytes;
    NSUInteger remaining = script.length;
    while (remaining > 0) {
        struct pollfd pfd = { .fd = writeFd, .events = POLLOUT };
        int ready = poll(&pfd, 1, 500);
        if (ready > 0 && (pfd.revents & POLLOUT)) {
            ssize_t n = write(writeFd, p, remaining);
            if (n > 0) {
                p += n;
                remaining -= (NSUInteger)n;
                continue;
            }
            if (n < 0 && (errno == EINTR || errno == EAGAIN)) continue;
            break;
        }
        if (ready > 0 && (pfd.revents & (POLLERR | POLLHUP))) break;
        if (ready < 0 && errno != EINTR) break;
        [ctx.lock lock];
        BOOL finalized = ctx.finalized;
        [ctx.lock unlock];
        if (finalized) break;
    }
    close(writeFd);
}

- (ISHShellResult *)launchFailureResult:(NSString *)note
                              startedAt:(NSDate *)startedAt {
    ISHShellResult *result = [[ISHShellResult alloc] init];
    result.exitCode = -1;
    result.timedOut = NO;
    result.launchFailed = YES;
    result.stdoutData = [NSData data];
    result.stderrData = [note dataUsingEncoding:NSUTF8StringEncoding];
    result.durationMs = (long long)([NSDate.date timeIntervalSinceDate:startedAt] * 1000);
    return result;
}

- (ISHShellResult *)executeCommand:(NSString *)command
                           timeout:(NSTimeInterval)timeout
                         outputCap:(NSUInteger)outputCap {
    NSDate *startedAt = [NSDate date];
    if (!self.booted) {
        return [self launchFailureResult:@"沙盒内核尚未启动\n" startedAt:startedAt];
    }
    nexus_registry_init();

    int stdinPipe[2] = {-1, -1}, stdoutPipe[2] = {-1, -1}, stderrPipe[2] = {-1, -1};
    if (pipe(stdinPipe) < 0 || pipe(stdoutPipe) < 0 || pipe(stderrPipe) < 0) {
        int fds[] = {stdinPipe[0], stdinPipe[1], stdoutPipe[0], stdoutPipe[1],
                     stderrPipe[0], stderrPipe[1]};
        for (size_t i = 0; i < sizeof(fds) / sizeof(fds[0]); i++) {
            if (fds[i] >= 0) close(fds[i]);
        }
        return [self launchFailureResult:@"沙盒管道创建失败\n" startedAt:startedAt];
    }
    int allFds[] = {stdinPipe[0], stdinPipe[1], stdoutPipe[0], stdoutPipe[1],
                    stderrPipe[0], stderrPipe[1]};
    for (size_t i = 0; i < sizeof(allFds) / sizeof(allFds[0]); i++) {
        fcntl(allFds[i], F_SETFD, FD_CLOEXEC);
    }
    fcntl(stdoutPipe[0], F_SETFL, O_NONBLOCK);
    fcntl(stderrPipe[0], F_SETFL, O_NONBLOCK);

    // Command wrapper: new guest processes start with cwd=/ and inherit
    // the script pipe as stdin. cd to /root, point the command's stdin at
    // /dev/null (so nothing downstream blocks reading the exhausted
    // script), run the command in a subshell whose exit code is the
    // command's. Fed via stdin rather than `sh -c` to avoid argv limits.
    NSString *scriptText = [NSString stringWithFormat:
        @"cd /root\n({ exec 0</dev/null; } 2>/dev/null || true; %@\n)\n", command];
    NSData *script = [scriptText dataUsingEncoding:NSUTF8StringEncoding];

    struct task *savedCurrent = current;
    int err = become_new_init_child();
    if (err < 0) {
        current = savedCurrent;
        for (size_t i = 0; i < sizeof(allFds) / sizeof(allFds[0]); i++) close(allFds[i]);
        return [self launchFailureResult:
            [NSString stringWithFormat:@"沙盒进程创建失败（错误 %d）\n", err]
                               startedAt:startedAt];
    }
    struct task *task = current;

    // stdio: host pipe ends dup'd into adhoc guest fds backed by realfs.
    // Guest writes to stdout/stderr land directly in our pipes; no PTY,
    // no line discipline, streams stay separate.
    struct fd *stdinFd = adhoc_fd_create(&realfs_fdops);
    struct fd *stdoutFd = adhoc_fd_create(&realfs_fdops);
    struct fd *stderrFd = adhoc_fd_create(&realfs_fdops);
    if (stdinFd == NULL || stdoutFd == NULL || stderrFd == NULL) {
        current = savedCurrent;
        nexus_teardown_unstarted_task(task);
        for (size_t i = 0; i < sizeof(allFds) / sizeof(allFds[0]); i++) close(allFds[i]);
        return [self launchFailureResult:@"沙盒标准流创建失败\n" startedAt:startedAt];
    }
    stdinFd->real_fd = dup(stdinPipe[0]);
    stdoutFd->real_fd = dup(stdoutPipe[1]);
    stderrFd->real_fd = dup(stderrPipe[1]);
    task->files->files[0] = stdinFd;
    task->files->files[1] = stdoutFd;
    task->files->files[2] = stderrFd;
    close(stdinPipe[0]);
    close(stdoutPipe[1]);
    close(stderrPipe[1]);

    char *argvBuf = nexus_flatten_strings(@[@"/bin/sh"]);
    char *envBuf = nexus_flatten_strings(nexus_default_environment());
    err = do_execve("/bin/sh", 1, argvBuf, envBuf);
    free(argvBuf);
    free(envBuf);
    if (err < 0) {
        current = savedCurrent;
        nexus_teardown_unstarted_task(task);
        close(stdinPipe[1]);
        close(stdoutPipe[0]);
        close(stderrPipe[0]);
        return [self launchFailureResult:
            [NSString stringWithFormat:@"沙盒 shell 启动失败（错误 %d）\n", err]
                               startedAt:startedAt];
    }

    ISHExecContext *ctx = [[ISHExecContext alloc] init];
    ctx.pid = task->pid;
    ctx.outputCap = outputCap;
    ctx.startedAt = startedAt;

    // Register BEFORE task_start: a command that exits instantly must not
    // beat its own registration (exit_hook would find no context).
    [nexus_registry_lock lock];
    nexus_registry[@(ctx.pid)] = ctx;
    [nexus_registry_lock unlock];

    dispatch_queue_t ioQueue =
        dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0);
    int outRead = stdoutPipe[0], errRead = stderrPipe[0], inWrite = stdinPipe[1];
    dispatch_async(ioQueue, ^{ nexus_reader_loop(ctx, outRead, NO); });
    dispatch_async(ioQueue, ^{ nexus_reader_loop(ctx, errRead, YES); });
    dispatch_async(ioQueue, ^{ nexus_writer_loop(ctx, inWrite, script); });

    err = task_start(task);
    current = savedCurrent;
    if (err < 0) {
        // Check the return (Minis ignores it): no thread was started, so
        // no exit_hook will ever fire. Unregister, tear down, report.
        // Teardown closes guest fds -> readers/writer see EOF/EPIPE.
        [nexus_registry_lock lock];
        [nexus_registry removeObjectForKey:@(ctx.pid)];
        [nexus_registry_lock unlock];
        nexus_teardown_unstarted_task(task);
        return [self launchFailureResult:
            [NSString stringWithFormat:@"沙盒进程线程启动失败（错误 %d）\n", err]
                               startedAt:startedAt];
    }

    long waitResult = dispatch_semaphore_wait(
        ctx.done, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(timeout * NSEC_PER_SEC)));
    if (waitResult != 0) {
        // Timeout: finalize FIRST (result returns promptly with partial
        // output), kill the group async — the kill scan holds pids_lock
        // and must not delay the timeout itself. finalizeTimedOut
        // discipline: whoever times out must finalize, because a reaped
        // zombie's exit notification may never arrive.
        int pid = ctx.pid;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            nexus_kill_process_group(pid);
        });
        nexus_finalize_context(ctx, -1, YES);
        dispatch_semaphore_wait(ctx.done, DISPATCH_TIME_FOREVER);
    }

    ISHShellResult *result = [[ISHShellResult alloc] init];
    [ctx.lock lock];
    result.exitCode = ctx.resultExitCode;
    result.timedOut = ctx.resultTimedOut;
    result.launchFailed = NO;
    result.stdoutData = [ctx.stdoutBuffer copy];
    result.stderrData = [ctx.stderrBuffer copy];
    result.stdoutTruncated = ctx.stdoutTruncated;
    result.stderrTruncated = ctx.stderrTruncated;
    [ctx.lock unlock];
    result.durationMs =
        (long long)([NSDate.date timeIntervalSinceDate:startedAt] * 1000);
    return result;
}

#pragma mark Terminal session

- (BOOL)terminalRunning {
    nexus_term_state_init();
    [nexus_term_lock lock];
    BOOL running = nexus_term_pid != 0;
    [nexus_term_lock unlock];
    return running;
}

- (BOOL)startTerminalSessionWithColumns:(int)columns
                                   rows:(int)rows
                       extraEnvironment:(NSArray<NSString *> *)extraEnvironment
                          outputHandler:(void (^)(NSData *))outputHandler
                            exitHandler:(void (^)(int))exitHandler
                                  error:(NSError **)error {
    nexus_term_state_init();
    if (!self.booted) {
        if (error) {
            *error = [NSError errorWithDomain:@"ISHKernelBridge" code:-1 userInfo:@{
                NSLocalizedDescriptionKey: @"沙盒内核尚未启动"}];
        }
        return NO;
    }
    [nexus_term_lock lock];
    nexus_term_output_handler = [outputHandler copy];
    nexus_term_exit_handler = [exitHandler copy];
    BOOL alreadyRunning = nexus_term_pid != 0;
    [nexus_term_lock unlock];
    if (alreadyRunning) {
        [self setTerminalColumns:columns rows:rows];
        return YES;
    }

    struct task *savedCurrent = current;
    int err = become_new_init_child();
    if (err < 0) {
        current = savedCurrent;
        if (error) {
            *error = [NSError errorWithDomain:@"ISHKernelBridge" code:err userInfo:@{
                NSLocalizedDescriptionKey:
                    [NSString stringWithFormat:@"终端进程创建失败（错误 %d）", err]}];
        }
        return NO;
    }
    struct task *task = current;

    // Allocate the PTY slave with our driver. current == the new task,
    // so the slave inode gets the shell's uid/gid (root).
    struct tty *tty = pty_open_fake(&nexus_term_driver);
    if (IS_ERR(tty)) {
        current = savedCurrent;
        nexus_teardown_unstarted_task(task);
        if (error) {
            *error = [NSError errorWithDomain:@"ISHKernelBridge"
                                         code:(NSInteger)PTR_ERR(tty) userInfo:@{
                NSLocalizedDescriptionKey: @"终端 PTY 分配失败"}];
        }
        return NO;
    }
    struct winsize_ winsize = {
        .row = (word_t)MAX(rows, 1), .col = (word_t)MAX(columns, 1),
        .xpixel = 0, .ypixel = 0,
    };
    tty_set_winsize(tty, winsize);

    // Publish before create_stdio/task_start so the shell's first output
    // (profile banner, prompt) is not dropped as "stale session".
    [nexus_term_lock lock];
    nexus_term_tty = tty;
    nexus_term_pid = task->pid;
    [nexus_term_lock unlock];

    char ptsPath[32];
    snprintf(ptsPath, sizeof(ptsPath), "/dev/pts/%d", tty->num);
    err = create_stdio(ptsPath, TTY_PSEUDO_SLAVE_MAJOR, tty->num);
    if (err >= 0) {
        // Initial cwd /var/nexus (shared workspace). fs_chdir takes
        // ownership of the fd (same as sys_chdir) — do not close it.
        struct fd *dir = generic_open("/var/nexus", O_RDONLY_, 0);
        if (!IS_ERR(dir)) {
            fs_chdir(task->fs, dir);
        }
        // Login shell: /etc/profile sets PATH/prompt; ENV is honored by
        // interactive ash too. NO_COLOR is for batch/agent output only —
        // a real terminal gets colors.
        NSMutableArray<NSString *> *env =
            [nexus_default_environment() mutableCopy];
        [env removeObject:@"NO_COLOR=1"];
        for (NSString *entry in extraEnvironment) {
            if ([entry containsString:@"="]) [env addObject:entry];
        }
        char *argvBuf = nexus_flatten_strings(@[@"/bin/sh", @"-l"]);
        char *envBuf = nexus_flatten_strings(env);
        err = do_execve("/bin/sh", 2, argvBuf, envBuf);
        free(argvBuf);
        free(envBuf);
    }
    if (err < 0) {
        [nexus_term_lock lock];
        if (nexus_term_tty == tty) nexus_term_tty = NULL;
        if (nexus_term_pid == task->pid) nexus_term_pid = 0;
        [nexus_term_lock unlock];
        current = savedCurrent;
        nexus_teardown_unstarted_task(task);
        if (error) {
            *error = [NSError errorWithDomain:@"ISHKernelBridge" code:err userInfo:@{
                NSLocalizedDescriptionKey:
                    [NSString stringWithFormat:@"终端 shell 启动失败（错误 %d）", err]}];
        }
        return NO;
    }

    err = task_start(task);
    current = savedCurrent;
    if (err < 0) {
        [nexus_term_lock lock];
        if (nexus_term_tty == tty) nexus_term_tty = NULL;
        if (nexus_term_pid == task->pid) nexus_term_pid = 0;
        [nexus_term_lock unlock];
        nexus_teardown_unstarted_task(task);
        if (error) {
            *error = [NSError errorWithDomain:@"ISHKernelBridge" code:err userInfo:@{
                NSLocalizedDescriptionKey:
                    [NSString stringWithFormat:@"终端进程线程启动失败（错误 %d）", err]}];
        }
        return NO;
    }
    NSLog(@"[ISH] terminal session started pid=%d pts/%d %dx%d",
          task->pid, tty->num, columns, rows);
    return YES;
}

- (void)sendTerminalInput:(NSData *)data {
    if (data.length == 0) return;
    nexus_term_state_init();
    // tty_input is non-blocking here: canonical buffer is 4 KB, so a
    // large paste can partially fill it. Retry briefly (the guest drains
    // as it reads); drop the tail rather than wedge the caller. The lock
    // is held across each call so cleanup cannot free the tty under us,
    // and released between retries so output/exit paths are not starved.
    const char *bytes = data.bytes;
    NSUInteger remaining = data.length;
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:2.0];
    while (remaining > 0) {
        [nexus_term_lock lock];
        struct tty *tty = nexus_term_tty;
        ssize_t n = tty ? tty_input(tty, bytes, remaining, false) : -1;
        [nexus_term_lock unlock];
        if (tty == NULL) return;             // no session
        if (n > 0) {
            bytes += n;
            remaining -= (NSUInteger)n;
            continue;
        }
        if ([NSDate.date compare:deadline] != NSOrderedAscending) return;
        usleep(5000);
    }
}

- (void)setTerminalColumns:(int)columns rows:(int)rows {
    if (columns < 1 || rows < 1) return;
    nexus_term_state_init();
    [nexus_term_lock lock];
    if (nexus_term_tty != NULL) {
        struct winsize_ winsize = {
            .row = (word_t)rows, .col = (word_t)columns,
            .xpixel = 0, .ypixel = 0,
        };
        // Sends SIGWINCH to the foreground group when it changed.
        tty_set_winsize(nexus_term_tty, winsize);
    }
    [nexus_term_lock unlock];
}

- (void)terminateTerminalSession {
    nexus_term_state_init();
    [nexus_term_lock lock];
    int pid = nexus_term_pid;
    [nexus_term_lock unlock];
    if (pid > 1) nexus_kill_process_group(pid);
}

@end
