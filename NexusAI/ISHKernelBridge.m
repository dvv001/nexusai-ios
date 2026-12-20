// ISHKernelBridge.m
// Desire — original host glue for the ish-arm64 engine (phase 1).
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
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mount.h>   // statfs (disk-quota free-space checks)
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
#include "ish/kernel/errno.h"  // _ENOTTY etc.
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
// Generated header name follows the module/product name (NexusAI, internal).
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
@property (nonatomic, readwrite) BOOL cancelled;
@property (nonatomic, readwrite) BOOL resourceLimited;
@property (nonatomic, readwrite, nullable) NSString *limitNote;
@property (nonatomic, readwrite) BOOL killConfirmed;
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
NEXUS_OFFLOAD_HANDLER(nexus_notes_handler, ISHNotesCommand)
NEXUS_OFFLOAD_HANDLER(nexus_mail_handler, ISHMailCommand)
NEXUS_OFFLOAD_HANDLER(nexus_message_handler, ISHMessageCommand)
NEXUS_OFFLOAD_HANDLER(nexus_call_handler, ISHCallCommand)
NEXUS_OFFLOAD_HANDLER(nexus_torch_handler, ISHTorchCommand)
NEXUS_OFFLOAD_HANDLER(nexus_battery_handler, ISHBatteryCommand)
NEXUS_OFFLOAD_HANDLER(nexus_brightness_handler, ISHBrightnessCommand)
NEXUS_OFFLOAD_HANDLER(nexus_wifi_handler, ISHWifiCommand)
NEXUS_OFFLOAD_HANDLER(nexus_files_handler, ISHFilesCommand)
NEXUS_OFFLOAD_HANDLER(nexus_camera_handler, ISHCameraCommand)
NEXUS_OFFLOAD_HANDLER(nexus_qr_handler, ISHQRCommand)
NEXUS_OFFLOAD_HANDLER(nexus_translate_handler, ISHTranslateCommand)
NEXUS_OFFLOAD_HANDLER(nexus_shortcuts_handler, ISHShortcutsCommand)

typedef int (*nexus_offload_handler_fn)(int, char **, int, int, int);
struct nexus_offload_entry {
    const char *name;
    nexus_offload_handler_fn handler;
};

static void nexus_register_offload_commands(void) {
    // Batch A: 17 canonical + 5 aliases = 22. Batch B adds ffmpeg,
    // apple-drive, nexus-proxy = 25. Batch C adds minis-browser-use
    // Minis aliases dropped 2026-12-18 to fit apple-notes + system
    // commands within 32 registry slots (29 used).
    // config, ...) share the rest.
    static const struct nexus_offload_entry entries[] = {
        {"apple-weather", nexus_weather_handler},
        {"apple-calendar", nexus_calendar_handler},
        {"apple-reminders", nexus_reminders_handler},
        {"apple-contacts", nexus_contacts_handler},
        {"apple-speak", nexus_speak_handler},
        {"apple-listen", nexus_listen_handler},
        {"apple-vision", nexus_vision_handler},
        {"apple-clipboard", nexus_clipboard_handler},
        {"apple-photos", nexus_photos_handler},
        {"apple-location", nexus_location_handler},
        {"apple-maps", nexus_maps_handler},
        {"apple-music", nexus_music_handler},
        {"apple-alarm", nexus_alarm_handler},
        {"apple-bluetooth", nexus_bluetooth_handler},
        {"ffmpeg", nexus_ffmpeg_handler},
        {"apple-drive", nexus_drive_handler},
        {"nexus-proxy", nexus_proxy_handler},
        {"minis-browser-use", nexus_browser_handler},
        {"apple-notes", nexus_notes_handler},
        {"apple-mail", nexus_mail_handler},
        {"apple-message", nexus_message_handler},
        {"apple-call", nexus_call_handler},
        {"apple-torch", nexus_torch_handler},
        {"apple-battery", nexus_battery_handler},
        {"apple-brightness", nexus_brightness_handler},
        {"apple-wifi", nexus_wifi_handler},
        {"apple-files", nexus_files_handler},
        {"apple-camera", nexus_camera_handler},
        {"apple-qr", nexus_qr_handler},
        {"apple-translate", nexus_translate_handler},
        {"apple-shortcuts", nexus_shortcuts_handler},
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
@property (nonatomic) uint64_t token;
/// Root task pointer captured at launch. Validates exit-hook and
/// kill targets against pid reuse (ABA): a recycled pid with a
/// different task pointer is a different process, never signalled.
@property (nonatomic) struct task *rootTask;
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
@property (nonatomic) BOOL resultCancelled;
@property (nonatomic) BOOL resultResourceLimited;
@property (nonatomic, strong, nullable) NSString *resultLimitNote;
@property (nonatomic) BOOL resultKillConfirmed;
/// Set by the execute loop when it declares a stop (timeout/cancel/
/// resource) BEFORE killing: if the exit hook finalizes during the
/// kill grace, finalize must still report the stop (-1 + timedOut
/// as declared), not the kill-induced shell exit code.
@property (nonatomic) BOOL stopOverride;
/// Set by cancelCurrentCommand; the execute loop polls it.
@property (nonatomic) BOOL cancelRequested;
/// Set by exit_hook the moment the shell dies, before the EOF drain
/// wait: the execute loop must not declare a timeout (and kill
/// grandchildren as "timed out") while a clean exit is finalizing.
@property (nonatomic) BOOL shellExited;
@property (nonatomic) int shellExitCode;
/// Reader EOF accounting (22): finalize waits for both readers to
/// reach EOF (bounded) instead of guessing a drain delay.
@property (nonatomic) int readersRemaining;
@property (nonatomic, strong) dispatch_semaphore_t readersDone;
- (void)appendData:(const void *)bytes length:(NSUInteger)length isStderr:(BOOL)isStderr;
- (void)readerReachedEOF;
@end

@implementation ISHExecContext
- (instancetype)init {
    if ((self = [super init])) {
        _stdoutBuffer = [NSMutableData data];
        _stderrBuffer = [NSMutableData data];
        _done = dispatch_semaphore_create(0);
        _readersDone = dispatch_semaphore_create(0);
        _readersRemaining = 2;
        _lock = [[NSLock alloc] init];
        _startedAt = [NSDate date];
    }
    return self;
}
- (void)readerReachedEOF {
    [_lock lock];
    BOOL last = (--_readersRemaining <= 0);
    [_lock unlock];
    if (last) {
        // Two independent waiters can wait on this semaphore (the
        // exit-hook drain block and the execute loop's stop path);
        // a single signal let one steal it and the other falsely
        // report truncated output after its full wait. Signal
        // twice: a surplus signal on a discarded context is free.
        dispatch_semaphore_signal(_readersDone);
        dispatch_semaphore_signal(_readersDone);
    }
}
- (void)appendData:(const void *)bytes length:(NSUInteger)length isStderr:(BOOL)isStderr {
    [_lock lock];
    if (_finalized) {
        // Bytes arriving after the snapshot are lost; say so via the
        // truncation flag instead of dropping them silently (22).
        if (isStderr) _stderrTruncated = YES; else _stdoutTruncated = YES;
        [_lock unlock];
        return;
    }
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

// Engine-death record. A guest thread that hits die() or a host fault
// is parked forever (returning would abort() the whole app), but it
// may park while holding engine locks (pids_lock, tty lock, fakefs
// transaction), so the state it leaves behind is corrupted in ways we
// cannot repair from the host. What we CAN do: (a) record a readable
// diagnostic before parking, exposed via +lastEngineDieMessage and
// folded into later launch-failure notes; (b) mark the engine
// degraded so kill/reap paths use bounded trylock instead of hanging
// forever on a lock the parked thread owns; (c) never call NSLog or
// take an ObjC lock on the parking path itself.
static _Atomic int nexus_engine_degraded = 0;
static char nexus_die_message[256];
static _Atomic int nexus_die_message_claimed = 0;
static _Atomic int nexus_die_message_ready = 0;

static void nexus_record_die(const char *kind, int pid, const char *msg) {
    // First record wins: it is the root cause; later parks are fallout.
    // Claim and ready are separate flags: publishing ready before the
    // snprintf (the old single-flag version) let a concurrent reader
    // copy a half-written buffer.
    int expected = 0;
    if (!atomic_compare_exchange_strong(&nexus_die_message_claimed,
                                        &expected, 1)) {
        return;
    }
    snprintf(nexus_die_message, sizeof(nexus_die_message),
             "%s pid=%d: %s", kind, pid, msg ? msg : "(null)");
    atomic_store(&nexus_engine_degraded, 1);
    atomic_store_explicit(&nexus_die_message_ready, 1,
                          memory_order_release);
}

static NSString *nexus_last_die_message(void) {
    if (!atomic_load_explicit(&nexus_die_message_ready,
                              memory_order_acquire)) return nil;
    return [NSString stringWithUTF8String:nexus_die_message];
}

// die() calls die_handler then abort()s. For a guest thread we park it
// forever instead: the command times out and finalizes, the app lives.
// For host threads (current == NULL or PID 1) returning lets abort()
// produce a real crash report — that is a host bug, not a guest fault.
static void nexus_die_handler(const char *msg) {
    struct task *cur = current;
    if (cur != NULL && cur->pid > 1) {
        nexus_record_die("die", cur->pid, msg);
        static const char note[] = "[ISH] engine die in guest thread, parked\n";
        (void)!write(STDERR_FILENO, note, sizeof(note) - 1);
        for (;;) pause();
    }
    NSLog(@"[ISH] engine die (host): %s", msg ? msg : "(null)");
}

static struct sigaction nexus_prev_sigaction[NSIG];

// Minimal crash guard. We have no JIT trampoline symbols to recover into
// (they are not in the copied headers), so recovery = park the faulting
// guest thread. Host-thread faults chain to the previous handler / default
// so genuine app crashes still crash visibly. Only async-signal-safe calls
// (write, pause, sigaction, raise) are used here; the die record uses
// atomics + snprintf into a static buffer, no locks, no allocation.
static void nexus_crash_handler(int sig, siginfo_t *info, void *ucontext) {
    struct task *cur = current;
    if (cur != NULL && cur->pid > 1) {
        char kind[32];
        snprintf(kind, sizeof(kind), "fault sig=%d", sig);
        nexus_record_die(kind, cur->pid, "guest thread fault parked");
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

// Per-thread alternate signal stack. SA_ONSTACK only helps threads
// that actually installed one; the old code installed it on the boot
// thread only, so a stack-overflow fault on any other host thread
// running engine code had nowhere to run the handler. Engine-created
// guest threads cannot be reached from here (the engine owns their
// creation) — that residual is documented in the build report.
// The buffer is freed by a pthread-key destructor at thread exit
// (after disabling the alt stack, so it never dangles).
static pthread_key_t nexus_altstack_key;
static pthread_once_t nexus_altstack_once = PTHREAD_ONCE_INIT;
static void nexus_altstack_destroy(void *ptr) {
    stack_t ss = { .ss_flags = SS_DISABLE };
    sigaltstack(&ss, NULL);
    free(ptr);
}
static void nexus_altstack_key_init(void) {
    pthread_key_create(&nexus_altstack_key, nexus_altstack_destroy);
}
static void nexus_install_altstack_for_current_thread(void) {
    pthread_once(&nexus_altstack_once, nexus_altstack_key_init);
    if (pthread_getspecific(nexus_altstack_key) != NULL) return;
    void *mem = malloc(64 * 1024);
    if (mem == NULL) return;
    stack_t ss = { .ss_sp = mem, .ss_size = 64 * 1024, .ss_flags = 0 };
    if (sigaltstack(&ss, NULL) != 0) {
        free(mem);
        return;
    }
    pthread_setspecific(nexus_altstack_key, mem);
}

static void nexus_install_crash_handlers(void) {
    nexus_install_altstack_for_current_thread();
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

#pragma mark - Resource limits: process count + disk quota

// Guest process-count cap (17). The engine's fork guard runs before
// every non-thread clone; it must not allocate or take kernel locks,
// so it only touches this atomic. The count is incremented by the
// guard (and by the bridge for init children it creates directly,
// which bypass clone) and decremented in exit_hook (once per thread
// group). Clone failures after the guard, and the engine's
// force-exit path that skips exit_hook, can drift the count; a
// periodic recount from the pid table (before each command and after
// each reap) re-grounds it, so drift can only ever cause a temporary
// early refusal, never an unbounded fork bomb.
#define NEXUS_MAX_GUEST_PROCESSES 256
static _Atomic int nexus_guest_process_count = 0;

static int nexus_fork_guard(void) {
    int count = atomic_load(&nexus_guest_process_count);
    for (;;) {
        if (count >= NEXUS_MAX_GUEST_PROCESSES) return _EAGAIN;
        if (atomic_compare_exchange_weak(&nexus_guest_process_count,
                                         &count, count + 1)) {
            return 0;
        }
    }
}

static void nexus_process_count_add(int delta) {
    // CAS loop, not fetch_add+store(0): the store could overwrite a
    // concurrent fork-guard increment that landed in between.
    int count = atomic_load(&nexus_guest_process_count);
    for (;;) {
        int next = count + delta;
        if (next < 0) next = 0;
        if (atomic_compare_exchange_weak(&nexus_guest_process_count,
                                         &count, next)) {
            return;
        }
    }
}

// Bounded pids_lock acquisition: a parked die() thread may own it
// forever; callers must degrade to "unconfirmed" instead of hanging.
static BOOL nexus_lock_pids_timed(NSTimeInterval budget) {
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:budget];
    for (;;) {
        if (trylock(&pids_lock) == 0) return YES;
        if ([NSDate.date compare:deadline] != NSOrderedAscending) return NO;
        usleep(2000);
    }
}

// Re-ground the process count from the pid table (leaders only,
// pid > 1). Best-effort: if pids_lock is wedged, keep the atomic.
static void nexus_recount_processes(void) {
    if (!nexus_lock_pids_timed(0.5)) return;
    int count = 0;
    for (int i = 2; i < MAX_PID; i++) {
        struct task *t = pid_get_task(i);
        if (t != NULL && t->group != NULL && t->group->leader == t) {
            count++;
        }
    }
    unlock(&pids_lock);
    atomic_store(&nexus_guest_process_count, count);
}

// Disk quota (17). Two layers, both cheap:
//  - pre-flight: free space on the app volume must stay above a floor,
//    and the sandbox's own footprint (rootfs + workspace, sampled at
//    most every 30 s, counting stops early past the quota) must stay
//    under the quota, else the command is refused before it runs;
//  - in-flight: the execute loop watches free-space drop from the
//    command's baseline and kills the group early if one command
//    writes more than the per-command allowance or breaches the floor.
// Enumeration is deliberately sampled/capped: walking a huge tree on
// every command would cost more than it protects.
#define NEXUS_DISK_QUOTA_BYTES (3LL * 1024 * 1024 * 1024)
#define NEXUS_DISK_FREE_FLOOR_BYTES (256LL * 1024 * 1024)
#define NEXUS_DISK_PER_COMMAND_BYTES (1LL * 1024 * 1024 * 1024)

static long long nexus_free_bytes(NSString *path) {
    struct statfs st;
    if (path == nil || statfs(path.fileSystemRepresentation, &st) != 0) {
        return -1;
    }
    return (long long)st.f_bavail * (long long)st.f_bsize;
}

static long long nexus_directory_bytes_capped(NSString *path,
                                              long long cap) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSDirectoryEnumerator<NSURL *> *en = [fm
        enumeratorAtURL:[NSURL fileURLWithPath:path]
        includingPropertiesForKeys:@[NSURLFileSizeKey,
                                     NSURLIsRegularFileKey]
        options:0 errorHandler:nil];
    long long total = 0;
    for (NSURL *url in en) {
        NSNumber *isFile = nil;
        NSNumber *size = nil;
        [url getResourceValue:&isFile forKey:NSURLIsRegularFileKey error:nil];
        if (!isFile.boolValue) continue;
        [url getResourceValue:&size forKey:NSURLFileSizeKey error:nil];
        total += size.longLongValue;
        if (total > cap) return total; // early stop: already over
    }
    return total;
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
// task is a session leader, so opening /dev/pts/N as stdio acquires it
// as the controlling terminal and job control works.
//
// Generation isolation (19): every session carries a caller-allocated
// generation. Output/exit callbacks echo it; input/resize/terminate
// must present it. A restart therefore cannot receive the old shell's
// output, exit, or queued input, and never relies on a sleep to guess
// that the old shell died — terminate completes only after the kill
// is confirmed (or its bounded budget expires, reported as NO).
//
// Lifetime: nexus_term_tty is guarded by nexus_term_lock. The tty can
// be freed by tty_release once the guest closes its slave fds; the
// driver cleanup op (called from tty_release) clears the pointer under
// the same lock, and send/resize hold the lock across the engine call,
// so no path dereferences a freed tty.
static NSLock *nexus_term_lock;
static NSLock *nexus_term_start_lock;  // serializes whole starts (64)
static struct tty *nexus_term_tty;
static int nexus_term_pid;
static struct task *nexus_term_task;   // ABA validation for exit/kill
static uint64_t nexus_term_generation;
static uint64_t nexus_term_last_generation; // highest gen ever started
static BOOL nexus_term_terminating;    // kill in flight for current gen
static void (^nexus_term_output_handler)(NSData *, uint64_t);
static void (^nexus_term_exit_handler)(int, uint64_t);
static dispatch_queue_t nexus_term_queue; // serial; handlers run here
static _Atomic long long nexus_term_pending_output_bytes = 0;
static _Atomic long long nexus_term_dropped_output_bytes = 0;
#define NEXUS_TERM_OUTPUT_BACKLOG_CAP (1024 * 1024)

static void nexus_term_state_init(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        // Recursive: sendTerminalInput holds this lock across
        // tty_input, whose echo path calls our driver write op
        // (nexus_term_write) on the SAME thread, which takes the
        // lock again. A plain NSLock deadlocks on the first echoed
        // keystroke.
        nexus_term_lock = [[NSRecursiveLock alloc] init];
        nexus_term_start_lock = [[NSLock alloc] init];
        nexus_term_queue = dispatch_queue_create(
            "com.example.nexusai.ish.terminal", DISPATCH_QUEUE_SERIAL);
    });
}

static int nexus_term_write(struct tty *tty, const void *buf, size_t len,
                            bool blocking) {
    (void)blocking;
    if (len == 0) return 0;
    nexus_term_state_init();
    // tryLock, never block: the guest write path may hold the
    // engine tty lock while calling this op, and sendTerminalInput
    // holds nexus_term_lock across tty_input (which needs that tty
    // lock) — blocking here is the ABBA half of a deadlock. The
    // echo path re-enters on the sending thread itself, where the
    // recursive lock's tryLock succeeds. A chunk dropped under
    // contention is counted and surfaced by the dropped marker.
    if (![nexus_term_lock tryLock]) {
        atomic_fetch_add(&nexus_term_dropped_output_bytes,
                         (long long)len);
        return (int)len;
    }
    BOOL current = (tty == nexus_term_tty);
    void (^handler)(NSData *, uint64_t) = nexus_term_output_handler;
    uint64_t generation = nexus_term_generation;
    [nexus_term_lock unlock];
    if (!current || handler == nil) return (int)len; // stale session: drop
    // Backpressure (2): the serial handler queue is bounded by bytes.
    // Past the cap, chunks are dropped and counted; the next accepted
    // chunk is preceded by a visible marker. The guest never blocks
    // (returning len), the app never accumulates without bound.
    long long pending = atomic_fetch_add(&nexus_term_pending_output_bytes,
                                         (long long)len) + (long long)len;
    if (pending > NEXUS_TERM_OUTPUT_BACKLOG_CAP) {
        atomic_fetch_add(&nexus_term_pending_output_bytes, -(long long)len);
        atomic_fetch_add(&nexus_term_dropped_output_bytes, (long long)len);
        return (int)len;
    }
    // Copy now, deliver async: this runs on the guest task's thread
    // (possibly under tty->lock) and must never block on the UI.
    NSData *data = [NSData dataWithBytes:buf length:len];
    dispatch_async(nexus_term_queue, ^{
        long long dropped = atomic_exchange(
            &nexus_term_dropped_output_bytes, 0);
        if (dropped > 0) {
            NSString *marker = [NSString stringWithFormat:
                @"\r\n[输出过多，已丢弃 %lld 字节]\r\n", dropped];
            NSData *markerData =
                [marker dataUsingEncoding:NSUTF8StringEncoding];
            if (markerData != nil) handler(markerData, generation);
        }
        handler(data, generation);
        atomic_fetch_add(&nexus_term_pending_output_bytes,
                         -(long long)data.length);
    });
    return (int)len;
}

static int nexus_term_noop(struct tty *tty) { (void)tty; return 0; }

static void nexus_term_cleanup(struct tty *tty) {
    nexus_term_state_init();
    [nexus_term_lock lock];
    if (nexus_term_tty == tty) nexus_term_tty = NULL;
    [nexus_term_lock unlock];
}

// Drop the host reference pty_open_fake took (tty_get refcount +1).
// Every session must release it exactly once — on shell exit (exit
// hook), on confirmed terminate when the hook never ran, or on a
// failed start — otherwise the tty and its /dev/pts/N slot leak for
// the process lifetime (4096 slots, then no terminal ever again) and
// the stale tty stays openable by guest processes. Callers must have
// already cleared nexus_term_tty under nexus_term_lock (send/resize
// hold that lock across the engine call, so clearing first is what
// makes releasing outside it safe), and must NOT hold pids_lock:
// tty_release needs ttys_lock, and the engine's own open path takes
// ttys_lock before pids_lock, so pids->ttys would be an ABBA pair.
static void nexus_term_release_host_ref(struct tty *tty) {
    if (tty == NULL) return;
    lock(&ttys_lock);
    tty_release(tty);
    unlock(&ttys_lock);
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
// Boot-time devpts mount result, surfaced in terminal diagnostics: if
// the mount failed, /dev/pts/N opens miss and create_stdio silently
// falls back to an adhoc fd (see nexus_terminal_open_slave).
static int nexus_devpts_mount_err = 0;

#pragma mark - Exit registry

// pid -> ISHExecContext for in-flight commands. exit_hook runs under the
// engine's pids_lock, so it must do almost nothing: look up, dispatch,
// return. Lock ordering: pids_lock -> registry/term lock (hook only);
// finalize takes the registry lock but never pids_lock. No inverse
// order exists. The hook fires once per thread-group exit (engine
// do_exit, group_dead), except the force-exit path that skips it —
// the process-count recount covers that drift.
static NSMutableDictionary<NSNumber *, ISHExecContext *> *nexus_registry;
static NSLock *nexus_registry_lock;
static ISHExecContext *nexus_current_exec_ctx; // guarded by registry lock
// Cancels that arrived before their command registered (the caller
// checked its own cancel flag, then this bridge spent time in
// pre-flight before registering the context): token -> arrival date,
// guarded by the registry lock, pruned by age/count on insert and
// consumed at registration. Without this the cancel was silently
// lost and the command ran to its full timeout.
static NSMutableDictionary<NSNumber *, NSDate *> *nexus_pending_cancels;
static dispatch_queue_t nexus_reap_queue;      // dedicated serial (48)
static _Atomic int nexus_reap_scheduled = 0;

static void nexus_registry_init(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        nexus_registry = [NSMutableDictionary dictionary];
        nexus_pending_cancels = [NSMutableDictionary dictionary];
        nexus_registry_lock = [[NSLock alloc] init];
        nexus_reap_queue = dispatch_queue_create(
            "com.example.nexusai.ish.reap", DISPATCH_QUEUE_SERIAL);
    });
}

static int nexus_decode_wait_status(int status) {
    int sig = status & 0x7f;
    if (sig == 0) return (status >> 8) & 0xff;      // normal exit
    if (sig == 0x7f) return 128 + ((status >> 8) & 0xff); // stopped (rare)
    return 128 + sig;                                 // killed by signal
}

// Defined below; finalize is the single completion point for exit,
// timeout, cancel, resource-kill and launch-failure paths.
static void nexus_finalize_context(ISHExecContext *ctx, int exitCode,
                                   BOOL timedOut);
static void nexus_reap_zombies(void);
static void nexus_schedule_reap(void);

// Handle one init-child exit. Called with nexus_term_lock HELD
// (acquired by the caller, released here after the terminal-tuple
// check): the exit hook runs under the engine pids_lock, and
// send/resize hold nexus_term_lock across engine calls that may
// need pids_lock, so the hook must never BLOCK on nexus_term_lock
// while holding pids_lock (ABBA). It tryLocks; on contention the
// whole handling is deferred to a global queue where blocking is
// safe. pid/leader are only ever compared as values in the
// deferred path, never dereferenced, so a freed/reused task struct
// cannot be touched — and a successor session would need the same
// pid AND the same task address to false-match.
static void nexus_handle_child_exit_locked(int pid,
                                           struct task *leader,
                                           int exitCode) {
    // Interactive terminal shell? It has no exec context; notify the UI
    // (with its generation) and reap. Pointer validation guards pid
    // reuse.
    BOOL isTerminal = (pid != 0 && pid == nexus_term_pid &&
                       leader == nexus_term_task);
    void (^exitHandler)(int, uint64_t) =
        isTerminal ? nexus_term_exit_handler : nil;
    uint64_t generation = nexus_term_generation;
    struct tty *deadTty = isTerminal ? nexus_term_tty : NULL;
    if (isTerminal) {
        // Clear the whole tuple, not just pid/task: leaving the tty
        // and handlers published let a post-exit resize signal the
        // dead session's (possibly recycled) fg pgid, and let guest
        // writes to the still-openable /dev/pts/N reach the dead
        // session's output handler. Whoever clears the tuple owns
        // releasing the host tty reference (exactly once).
        nexus_term_pid = 0;
        nexus_term_task = NULL;
        nexus_term_tty = NULL;
        nexus_term_output_handler = nil;
        nexus_term_exit_handler = nil;
        nexus_term_terminating = NO;
    }
    [nexus_term_lock unlock];
    if (isTerminal) {
        // Serial queue: output chunks dispatched before this block
        // are delivered first. The host tty reference is released
        // here, not in the hook — the hook runs under pids_lock and
        // tty_release needs ttys_lock (see nexus_term_release_host_ref).
        dispatch_async(nexus_term_queue, ^{
            if (exitHandler) exitHandler(exitCode, generation);
            nexus_term_release_host_ref(deadTty);
        });
        nexus_schedule_reap();
        return;
    }
    nexus_registry_init();
    [nexus_registry_lock lock];
    ISHExecContext *ctx = nexus_registry[@(pid)];
    if (ctx != nil && ctx.rootTask != leader) ctx = nil; // pid reused
    [nexus_registry_lock unlock];
    if (ctx == nil) {
        // Orphan reparented to init: no context, but still our zombie
        // to reap (48).
        nexus_schedule_reap();
        return;
    }
    [ctx.lock lock];
    ctx.shellExited = YES;
    ctx.shellExitCode = exitCode;
    [ctx.lock unlock];
    // Wait for reader EOF (bounded) instead of a fixed drain guess
    // (22): finalize as soon as both pipes EOF; if a grandchild keeps
    // a pipe open past the window, finalize with the tail flagged
    // truncated rather than silently short.
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        long wait = dispatch_semaphore_wait(
            ctx.readersDone,
            dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)));
        if (wait != 0) {
            [ctx.lock lock];
            if (!ctx.finalized) {
                ctx.stdoutTruncated = YES;
                ctx.stderrTruncated = YES;
            }
            [ctx.lock unlock];
        }
        nexus_finalize_context(ctx, exitCode, NO);
    });
}

static void nexus_exit_hook(struct task *task, int code) {
    if (task == NULL) return;
    // Every thread-group exit decrements the process count, whatever
    // its parentage (fork-guard accounting, 17/48).
    nexus_process_count_add(-1);
    struct task *leader = task->group ? task->group->leader : task;
    // Only init's direct children are our commands / terminal shell.
    // (Orphans reparented to init also land here, which is what makes
    // their reaping our job.) parent pointer is stable under
    // pids_lock (hook is called with it held).
    struct task *parent = leader ? leader->parent : task->parent;
    if (parent == NULL || parent->pid != 1) {
        // A grandchild whose guest parent may never wait(): we cannot
        // reap another task's children. If the parent later dies the
        // zombie reparents to init and the reap below collects it.
        return;
    }
    int pid = leader ? leader->pid : task->pid;
    int exitCode = nexus_decode_wait_status(code);
    nexus_term_state_init();
    if ([nexus_term_lock tryLock]) {
        nexus_handle_child_exit_locked(pid, leader, exitCode);
    } else {
        // Term lock contended (a send/resize is inside the engine):
        // defer instead of blocking under pids_lock. The reap is
        // still scheduled now so the zombie does not wait on it.
        nexus_schedule_reap();
        dispatch_async(
            dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                [nexus_term_lock lock];
                nexus_handle_child_exit_locked(pid, leader, exitCode);
            });
    }
}

// Single-finalize: exit, timeout, cancel, resource-kill and launch
// failure race here; exactly one wins. Unregisters, signals the
// waiter, and kicks off zombie reaping (PID 1 never wait()s on its
// own, so without this every command would leave a zombie leader
// holding its pid slot). Result fields beyond exitCode/timedOut are
// set by the caller on ctx before finalizing.
static void nexus_finalize_context(ISHExecContext *ctx, int exitCode,
                                   BOOL timedOut) {
    [ctx.lock lock];
    if (ctx.finalized) {
        [ctx.lock unlock];
        return;
    }
    ctx.finalized = YES;
    ctx.finalizedAt = [NSDate date];
    if (ctx.stopOverride) {
        // The execute loop already declared a stop and is killing
        // the group; this exit is kill-induced, not a clean finish.
        ctx.resultExitCode = -1;
        // resultTimedOut was preset by the stop declaration.
    } else {
        ctx.resultExitCode = exitCode;
        ctx.resultTimedOut = timedOut;
    }
    [ctx.lock unlock];

    nexus_registry_init();
    [nexus_registry_lock lock];
    if (nexus_registry[@(ctx.pid)] == ctx) {
        [nexus_registry removeObjectForKey:@(ctx.pid)];
    }
    if (nexus_current_exec_ctx == ctx) nexus_current_exec_ctx = nil;
    [nexus_registry_lock unlock];

    dispatch_semaphore_signal(ctx.done);
    nexus_schedule_reap();
}

// Reap zombie children of PID 1 on a dedicated serial queue (48):
// concurrent do_wait calls from arbitrary GCD threads raced each
// other and the exit hook. Coalesced: at most one reap pass queued.
// do_wait operates on `current`, so swap this thread's TLS identity
// to init for the call and clear it after (50) — GCD threads are
// reused for unrelated work and must never keep a guest identity.
static void nexus_schedule_reap(void) {
    nexus_registry_init();
    int expected = 0;
    if (!atomic_compare_exchange_strong(&nexus_reap_scheduled,
                                        &expected, 1)) {
        return;
    }
    dispatch_async(nexus_reap_queue, ^{
        atomic_store(&nexus_reap_scheduled, 0);
        nexus_install_altstack_for_current_thread();
        nexus_reap_zombies();
        nexus_recount_processes();
    });
}

static void nexus_reap_zombies(void) {
    // pid_get_task must be called with pids_lock (engine contract);
    // the old code called it bare. Bounded trylock: a wedged engine
    // (parked die thread holding pids_lock) must not hang the reap
    // queue forever — zombies wait for the next pass.
    if (!nexus_lock_pids_timed(0.5)) return;
    struct task *init = pid_get_task(1);
    unlock(&pids_lock);
    if (init == NULL) return;
    struct task *saved = current;
    current = init;
    for (;;) {
        struct siginfo_ info;
        memset(&info, 0, sizeof(info));
        int err = do_wait(0 /*P_ALL*/, -1, &info, NULL,
                          1 /*WNOHANG*/ | 4 /*WEXITED*/);
        if (err <= 0) break;
    }
    current = saved;
}

#pragma mark - Kill process group (confirm, don't guess)

// One kill target: pid + task pointer captured together under
// pids_lock. Every later signal/alive check revalidates the pointer,
// so a pid recycled in the meantime (ABA, 23) is never signalled.
struct nexus_kill_target {
    int pid;
    struct task *task;
};

static BOOL nexus_is_descendant(struct task *task, struct task *root) {
    // Deep chains included (16): the old 64-hop cap missed deeply
    // nested shells. The hop bound only guards parent cycles in
    // corrupted state.
    struct task *p = task->parent;
    for (int hops = 0; p != NULL && hops < 4096; hops++) {
        if (p == root) return YES;
        p = p->parent;
    }
    return NO;
}

// Collect targets matching root's pgid, root's session, or descending
// from root (busybox ash puts sub-shells in new process groups, so
// pgid alone misses grandchildren; setsid escapees keep neither pgid
// nor sid, but while any ancestor chain still leads to root they are
// caught as descendants — hence re-collection during the grace
// period, before the root's death reparents them to init).
// Dynamically sized (16): no 1024 cap. Caller frees; NULL on OOM.
// Caller must hold pids_lock; task pointers are stable under it.
static struct nexus_kill_target *nexus_collect_targets(
        struct task *root, int *outCount) {
    *outCount = 0;
    struct nexus_kill_target *targets = malloc(
        sizeof(struct nexus_kill_target) * MAX_PID);
    if (targets == NULL) return NULL;
    pid_t_ rootPgid = root->group ? root->group->pgid : root->pid;
    pid_t_ rootSid = root->group ? root->group->sid : root->pid;
    for (int i = 2; i < MAX_PID; i++) {
        struct task *t = pid_get_task(i);
        if (t == NULL || t->group == NULL) continue;
        // pgid/sid <= 1 would mean the root never got its own
        // session (construct_task setsids, so this is belt-and-
        // braces): matching on it would collect EVERY init child,
        // including the terminal shell. Descendant matching alone
        // is the safe fallback then.
        if (t == root ||
            (rootPgid > 1 && t->group->pgid == rootPgid) ||
            (rootSid > 1 && t->group->sid == rootSid) ||
            nexus_is_descendant(t, root)) {
            targets[*outCount] = (struct nexus_kill_target){i, t};
            (*outCount)++;
        }
    }
    return targets;
}

// Merge freshly collected targets into the tracked set (dedup by
// task pointer). Returns the (possibly reallocated) set.
static struct nexus_kill_target *nexus_merge_targets(
        struct nexus_kill_target *set, int *setCount,
        struct nexus_kill_target *fresh, int freshCount) {
    for (int i = 0; i < freshCount; i++) {
        BOOL known = NO;
        for (int j = 0; j < *setCount; j++) {
            if (set[j].task == fresh[i].task) { known = YES; break; }
        }
        if (!known && *setCount < MAX_PID) {
            set[(*setCount)++] = fresh[i];
        }
    }
    return set;
}

// Signal every still-valid target. Caller holds pids_lock.
static void nexus_signal_targets(struct nexus_kill_target *targets,
                                 int count, int sig) {
    for (int i = 0; i < count; i++) {
        if (pid_get_task(targets[i].pid) == targets[i].task) {
            send_signal(targets[i].task, sig, SIGINFO_NIL);
        }
    }
}

// How many tracked targets are still alive (same task pointer, not
// zombie — pid_get_task returns NULL for zombies). Caller holds
// pids_lock.
static int nexus_targets_alive(struct nexus_kill_target *targets,
                               int count) {
    int alive = 0;
    for (int i = 0; i < count; i++) {
        if (pid_get_task(targets[i].pid) == targets[i].task) alive++;
    }
    return alive;
}

// Kill root's whole group and CONFIRM death before returning (16/23):
// SIGTERM, grace with periodic re-collection (new forks, setsid
// escapees still chained to root), SIGKILL, then poll until every
// tracked target is gone or the budget expires. Returns YES only if
// confirmed dead. No delayed fire-and-forget SIGKILL: the old
// dispatch_after(200ms) could land on a recycled pid and never
// reported whether anything actually died. On budget expiry,
// ptr-validated follow-up sweeps keep trying in the background.
// Runs on the caller's thread; call from a background queue.
static BOOL nexus_kill_and_confirm(int rootPid, struct task *rootPtr,
                                   NSTimeInterval budget) {
    if (rootPid <= 1) return YES;
    nexus_install_altstack_for_current_thread();
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:budget];
    struct nexus_kill_target *tracked = malloc(
        sizeof(struct nexus_kill_target) * MAX_PID);
    if (tracked == NULL) return NO;
    int trackedCount = 0;

    // Phase 1: collect + SIGTERM.
    if (!nexus_lock_pids_timed(1.0)) {
        free(tracked);
        return NO; // engine wedged; report unconfirmed, don't hang
    }
    struct task *root = pid_get_task_zombie(rootPid);
    if (root == NULL || (rootPtr != NULL && root != rootPtr)) {
        unlock(&pids_lock);
        free(tracked);
        return YES; // already gone (or pid recycled: not ours to kill)
    }
    int freshCount = 0;
    struct nexus_kill_target *fresh =
        nexus_collect_targets(root, &freshCount);
    if (fresh != NULL) {
        nexus_merge_targets(tracked, &trackedCount, fresh, freshCount);
        free(fresh);
    }
    nexus_signal_targets(tracked, trackedCount, SIGTERM_);
    unlock(&pids_lock);

    // Phase 2: TERM grace (up to 800 ms of the budget), re-collecting
    // so children forked during shutdown and setsid escapees whose
    // ancestor chain still reaches root join the tracked set.
    NSDate *termDeadline = [NSDate dateWithTimeIntervalSinceNow:
        MIN(0.8, budget / 2)];
    BOOL sentKill = NO;
    int round = 0;
    for (;;) {
        usleep(20000);
        round++;
        if (!nexus_lock_pids_timed(0.5)) break;
        // Re-collect at ~100 ms cadence, not every 20 ms round:
        // collection scans the whole pid table and merges O(n^2)
        // under pids_lock, stalling every guest fork/exit behind it.
        // The alive check below still runs every round, and pgid/sid
        // matching catches reparented children between collections.
        struct task *r = (round % 5 == 1)
            ? pid_get_task_zombie(rootPid) : NULL;
        if (r != NULL && (rootPtr == NULL || r == rootPtr)) {
            fresh = nexus_collect_targets(r, &freshCount);
            if (fresh != NULL) {
                // New arrivals during TERM get TERM too (or KILL if
                // we are already in the KILL phase).
                int before = trackedCount;
                nexus_merge_targets(tracked, &trackedCount,
                                    fresh, freshCount);
                if (trackedCount > before) {
                    nexus_signal_targets(tracked + before,
                                         trackedCount - before,
                                         sentKill ? SIGKILL_ : SIGTERM_);
                }
                free(fresh);
            }
        }
        int alive = nexus_targets_alive(tracked, trackedCount);
        if (alive == 0) {
            unlock(&pids_lock);
            free(tracked);
            nexus_schedule_reap();
            return YES;
        }
        if (!sentKill &&
            [NSDate.date compare:termDeadline] != NSOrderedAscending) {
            nexus_signal_targets(tracked, trackedCount, SIGKILL_);
            sentKill = YES;
        }
        unlock(&pids_lock);
        if ([NSDate.date compare:deadline] != NSOrderedAscending) break;
    }

    // Budget expired with residuals: keep sweeping in the background,
    // always ptr-validated, and reap as they die. The caller reports
    // killConfirmed=NO honestly in the meantime.
    struct nexus_kill_target *residual = tracked;
    int residualCount = trackedCount;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                 (int64_t)(2 * NSEC_PER_SEC)),
                   dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        for (int round = 0; round < 3; round++) {
            if (nexus_lock_pids_timed(0.5)) {
                nexus_signal_targets(residual, residualCount, SIGKILL_);
                int alive = nexus_targets_alive(residual, residualCount);
                unlock(&pids_lock);
                nexus_schedule_reap();
                if (alive == 0) break;
            }
            usleep(2000000);
        }
        free(residual);
    });
    return NO;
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
    if (fd == NULL || IS_ERR(fd)) return NO;
    BOOL ok = nexus_guest_write_all(fd, data.bytes, data.length);
    fd_close(fd);
    return ok;
}

static NSData *nexus_guest_read_file(NSString *guestPath, NSUInteger cap) {
    struct fd *fd = generic_open(guestPath.fileSystemRepresentation, O_RDONLY_, 0);
    if (fd == NULL || IS_ERR(fd)) return nil;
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
// Written on the boot thread, read from arbitrary threads (UI
// diagnostics, offload path translation): guard both fields.
static NSLock *nexus_external_lock;
static void nexus_external_state_init(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        nexus_external_lock = [[NSLock alloc] init];
    });
}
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
    if (nexus_bind_directory(@"/var/external", url.path, "external")) {
        nexus_external_url = url; // retained; access held for process lifetime
        nexus_external_state_init();
        [nexus_external_lock lock];
        nexus_external_mounted = YES;
        nexus_external_path = url.path;
        [nexus_external_lock unlock];
    } else {
        // Bind failed: do not hold the security scope (or the URL)
        // for the process lifetime for a folder the guest cannot see.
        [url stopAccessingSecurityScopedResource];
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
        if (utf8 == NULL) utf8 = "";
        [data appendBytes:utf8 length:strlen(utf8) + 1];
    }
    [data appendBytes:"" length:1]; // final empty string terminator
    char *buf = malloc(data.length);
    if (buf == NULL) return NULL; // caller must check (65)
    memcpy(buf, data.bytes, data.length);
    return buf;
}

#pragma mark - Bridge

@interface ISHKernelBridge ()
@property (nonatomic, copy) NSString *rootPath;
- (BOOL)nexus_bootWithRootPath:(NSString *)rootPath error:(NSError **)error;
- (ISHShellResult *)nexus_executeCommand:(NSString *)command
                                 timeout:(NSTimeInterval)timeout
                               outputCap:(NSUInteger)outputCap
                                   token:(uint64_t)token;
@end

// booted is read from arbitrary threads (terminal, UI diagnostics)
// and written once at boot: atomic, not a plain BOOL property.
static _Atomic int nexus_booted_flag = 0;
// 0 = never attempted, 1 = boot in progress (or mounted but not
// finished), 2 = booted, 3 = failed after mount (irreversible:
// the guest may be half-mounted, retrying in-process is unsafe).
// A mount_root failure resets to 0 — nothing was mounted yet, so a
// retry after fixing the rootfs is still sound.
static _Atomic int nexus_boot_state = 0;

@implementation ISHKernelBridge

+ (NSUInteger)guestProcessCount {
    int count = atomic_load(&nexus_guest_process_count);
    return count > 0 ? (NSUInteger)count : 0;
}

+ (NSString *)lastEngineDieMessage {
    return nexus_last_die_message();
}

- (BOOL)booted {
    return atomic_load(&nexus_booted_flag) != 0;
}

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
    // Bind mounts are established at boot only. If boot has already
    // started (not just finished), this change may miss the bind
    // stage and only appear at /var/external after the next app
    // launch; say so instead of pretending it is live. (Checking
    // only `booted` raced an in-progress boot and promised a
    // same-process pickup that might never happen.)
    return atomic_load(&nexus_boot_state) != 0;
}

+ (BOOL)workspaceExternalMounted {
    nexus_external_state_init();
    [nexus_external_lock lock];
    BOOL mounted = nexus_external_mounted;
    [nexus_external_lock unlock];
    return mounted;
}

+ (NSString *)workspaceExternalPath {
    nexus_external_state_init();
    [nexus_external_lock lock];
    NSString *path = nexus_external_path;
    [nexus_external_lock unlock];
    return path;
}

- (BOOL)bootWithRootPath:(NSString *)rootPath error:(NSError **)error {
    // Serialize boot attempts: two racing first-callers must not both
    // mount/become PID 1. The loser sees booted=YES and returns.
    @synchronized (self) {
        if (self.booted) return YES;
        if (atomic_load(&nexus_boot_state) == 3) {
            if (error) {
                *error = [NSError errorWithDomain:@"ISHKernelBridge"
                    code:-3 userInfo:@{NSLocalizedDescriptionKey:
                        @"沙盒内核此前启动失败且无法在本进程内重试，"
                         "请完全退出并重新打开 Desire"}];
            }
            return NO;
        }
        if (rootPath.length == 0) {
            if (error) {
                *error = [NSError errorWithDomain:@"ISHKernelBridge"
                    code:-2 userInfo:@{NSLocalizedDescriptionKey:
                        @"沙盒 rootfs 路径为空"}];
            }
            return NO;
        }
        atomic_store(&nexus_boot_state, 1);
        BOOL ok = [self nexus_bootWithRootPath:rootPath error:error];
        if (ok) {
            atomic_store(&nexus_boot_state, 2);
        } else if (atomic_load(&nexus_boot_state) == 1) {
            // Failed before mount_root succeeded (the only failure
            // that leaves state at 1): nothing is mounted, a retry
            // is sound. Failures at/after mount set state 3 inside.
            atomic_store(&nexus_boot_state, 0);
        }
        return ok;
    }
}

- (BOOL)nexus_bootWithRootPath:(NSString *)rootPath error:(NSError **)error {
    nexus_registry_init();

    // 0. Guards first: a fault during boot must not take the app with it.
    nexus_install_crash_handlers();
    die_handler = nexus_die_handler;
    // Process-count cap for every guest clone from here on (17).
    ish_set_fork_guard(nexus_fork_guard);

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
            char *dup = strdup(prefix.fileSystemRepresentation);
            if (dup != NULL) sock_tmp_prefix = dup; // else keep default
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
    if (err >= 0) {
        // Mounted: from here boot is irreversible in this process.
        atomic_store(&nexus_boot_state, 3);
    }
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
    nexus_devpts_mount_err = err;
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

    atomic_store(&nexus_booted_flag, 1);
    NSLog(@"[ISH] kernel booted, rootfs=%@", rootPath);
    // This thread was PID 1 for the boot sequence only (50). GCD will
    // reuse it for unrelated work; a stale guest identity in TLS would
    // make host code look like a guest task to the die/crash guards
    // and to any engine call it happens to make. PID 1 the task lives
    // on in the pid table; reap/execute swap identities explicitly.
    current = NULL;
    return YES;
}

#pragma mark Execute

// Dispose of a task that was created but never started (execve or
// task_start failure). Minis leaks this task (pid slot held forever);
// we tear it down mirroring reap_if_zombie + do_exit cleanup. Only safe
// because the task has no running thread. Unverified path — it runs only
// when /bin/sh cannot exec, which should never happen with a sane rootfs.
// Also rolls back the process-count increment taken at creation.
static void nexus_teardown_unstarted_task(struct task *task) {
    if (!nexus_lock_pids_timed(2.0)) {
        // Engine wedged: leaking one unstarted task beats hanging.
        NSLog(@"[ISH] teardown skipped: pids_lock wedged");
        nexus_process_count_add(-1);
        return;
    }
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
    nexus_process_count_add(-1);
}

// Reader: drain one pipe into the context buffer until EOF. Polls so it
// can stop after finalize + grace even if a grandchild keeps the write
// end open forever. Owns the read fd and closes it on exit — finalize
// never closes fds under readers (fd-reuse race). Signals EOF exactly
// once on every exit path so finalize's drain wait cannot hang (22).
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
        // POLLNVAL (fd invalidated): poll returns instantly forever,
        // so without this the loop busy-spins until the leak guard.
        if (ready > 0 && (pfd.revents & POLLNVAL)) break;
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
    [ctx readerReachedEOF];
}

// Writer: feed the command script to the guest shell's stdin, then
// close. The fd is O_NONBLOCK and every wait is a bounded poll that
// re-checks finalized/cancelRequested (21): a guest that stops reading
// stdin (dead, stopped, or exec'd something that ignores it) can no
// longer wedge this thread in a blocking write. SIGPIPE is ignored
// process-wide by become_first_process, so writes to a closed pipe
// return EPIPE instead of killing the app.
static void nexus_writer_loop(ISHExecContext *ctx, int writeFd,
                              NSData *script, NSDate *deadline) {
    const char *p = script.bytes;
    NSUInteger remaining = script.length;
    while (remaining > 0) {
        [ctx.lock lock];
        BOOL stop = ctx.finalized || ctx.cancelRequested;
        [ctx.lock unlock];
        if (stop) break;
        if ([NSDate.date compare:deadline] != NSOrderedAscending) break;
        struct pollfd pfd = { .fd = writeFd, .events = POLLOUT };
        int ready = poll(&pfd, 1, 100);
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
        if (ready > 0 && (pfd.revents & (POLLERR | POLLHUP | POLLNVAL)))
            break;
        if (ready < 0 && errno != EINTR) break;
    }
    close(writeFd);
}

- (ISHShellResult *)launchFailureResult:(NSString *)note
                              startedAt:(NSDate *)startedAt
                        resourceLimited:(BOOL)resourceLimited {
    ISHShellResult *result = [[ISHShellResult alloc] init];
    result.exitCode = -1;
    result.timedOut = NO;
    result.launchFailed = YES;
    result.resourceLimited = resourceLimited;
    result.limitNote = resourceLimited ? note : nil;
    result.killConfirmed = YES; // nothing was launched
    result.stdoutData = [NSData data];
    NSString *die = nexus_last_die_message();
    NSString *full = die
        ? [note stringByAppendingFormat:@"[引擎此前异常：%@]\n", die]
        : note;
    result.stderrData = [full dataUsingEncoding:NSUTF8StringEncoding];
    result.durationMs =
        (long long)([NSDate.date timeIntervalSinceDate:startedAt] * 1000);
    return result;
}

- (void)cancelCurrentCommand {
    [self cancelCommandWithToken:0];
}

- (void)cancelCommandWithToken:(uint64_t)token {
    nexus_registry_init();
    [nexus_registry_lock lock];
    ISHExecContext *ctx = nexus_current_exec_ctx;
    if (token != 0 && (ctx == nil || ctx.token != token)) ctx = nil;
    if (ctx == nil && token != 0) {
        // Not registered yet (or already finished): remember it so
        // registration can honour it. Bounded: entries older than
        // 60 s and overflow past 64 are dropped — tokens are random
        // 64-bit values, so a stale entry can never match a later
        // command in practice.
        NSDate *now = [NSDate date];
        for (NSNumber *key in nexus_pending_cancels.allKeys) {
            if ([now timeIntervalSinceDate:
                    nexus_pending_cancels[key]] > 60) {
                [nexus_pending_cancels removeObjectForKey:key];
            }
        }
        while (nexus_pending_cancels.count >= 64) {
            [nexus_pending_cancels
                removeObjectForKey:nexus_pending_cancels.allKeys.firstObject];
        }
        nexus_pending_cancels[@(token)] = now;
    }
    [nexus_registry_lock unlock];
    if (ctx == nil) return;
    [ctx.lock lock];
    ctx.cancelRequested = YES;
    [ctx.lock unlock];
}

- (ISHShellResult *)executeCommand:(NSString *)command
                           timeout:(NSTimeInterval)timeout
                         outputCap:(NSUInteger)outputCap {
    return [self executeCommand:command timeout:timeout
                    outputCap:outputCap token:0];
}

- (ISHShellResult *)executeCommand:(NSString *)command
                           timeout:(NSTimeInterval)timeout
                         outputCap:(NSUInteger)outputCap
                             token:(uint64_t)token {
    // Serialize inside the bridge, not just by caller contract:
    // nexus_current_exec_ctx, the quota-sample statics and the
    // cancel semantics all assume one command at a time, and a
    // second concurrent caller (terminal shell vs agent, a future
    // call site) must block rather than corrupt that state.
    // Cancel paths never take this lock, so cancelling the running
    // command still works while another caller waits here.
    static NSLock *execLock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ execLock = [[NSLock alloc] init]; });
    [execLock lock];
    ISHShellResult *result = [self nexus_executeCommand:command
                                                timeout:timeout
                                              outputCap:outputCap
                                                  token:token];
    if (token != 0) {
        // A cancel that landed while this command was in pre-flight
        // (before registration) or just after it finished left a
        // pending-cancel entry. Consume it here so it cannot linger
        // (bounded prune aside), and if the command never launched,
        // report the cancellation honestly instead of a bare
        // launch failure.
        nexus_registry_init();
        [nexus_registry_lock lock];
        BOOL hadPending =
            nexus_pending_cancels[@(token)] != nil;
        if (hadPending) {
            [nexus_pending_cancels removeObjectForKey:@(token)];
        }
        [nexus_registry_lock unlock];
        if (hadPending && result.launchFailed) {
            result.cancelled = YES;
        }
    }
    [execLock unlock];
    return result;
}

- (ISHShellResult *)nexus_executeCommand:(NSString *)command
                                 timeout:(NSTimeInterval)timeout
                               outputCap:(NSUInteger)outputCap
                                   token:(uint64_t)token {
    // Clamp caller inputs: a NaN timeout made the deadline
    // comparison meaningless (potential unbounded wait), an
    // unbounded outputCap is a jetsam vector.
    if (!isfinite(timeout)) timeout = 60;
    timeout = MIN(MAX(timeout, 0.1), 3600);
    outputCap = MIN(outputCap, (NSUInteger)16 * 1024 * 1024);
    NSDate *startedAt = [NSDate date];
    nexus_install_altstack_for_current_thread();
    if (current != NULL) {
        // Host thread carrying a stale guest identity (50): clear it
        // rather than letting engine calls below run as that task.
        NSLog(@"[ISH] execute on thread with stale current pid=%d; clearing",
              current->pid);
        current = NULL;
    }
    if (!self.booted) {
        return [self launchFailureResult:@"沙盒内核尚未启动\n"
                               startedAt:startedAt resourceLimited:NO];
    }
    if (command == nil ||
        [command rangeOfString:@"\0"].location != NSNotFound) {
        // A NUL byte in the script would silently truncate the
        // command at the shell; refuse instead of running a prefix.
        return [self launchFailureResult:@"沙盒命令为空或包含非法字符\n"
                               startedAt:startedAt resourceLimited:NO];
    }
    nexus_registry_init();

    // Resource pre-flight (17): process cap + disk quota/floor.
    nexus_recount_processes();
    if (atomic_load(&nexus_guest_process_count) >=
        NEXUS_MAX_GUEST_PROCESSES) {
        return [self launchFailureResult:
            [NSString stringWithFormat:
                @"沙盒进程数已达上限（%d），拒绝启动新命令\n",
                NEXUS_MAX_GUEST_PROCESSES]
            startedAt:startedAt resourceLimited:YES];
    }
    NSString *documents = NSSearchPathForDirectoriesInDomains(
        NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    long long freeBaseline = nexus_free_bytes(documents);
    if (freeBaseline >= 0 && freeBaseline < NEXUS_DISK_FREE_FLOOR_BYTES) {
        return [self launchFailureResult:
            @"设备剩余空间不足（<256MB），拒绝启动沙盒命令\n"
            startedAt:startedAt resourceLimited:YES];
    }
    {
        // Sampled footprint check (execute is serial, statics safe).
        static NSDate *lastQuotaCheck = nil;
        static long long lastFootprint = 0;
        if (lastQuotaCheck == nil ||
            [NSDate.date timeIntervalSinceDate:lastQuotaCheck] > 30) {
            lastQuotaCheck = [NSDate date];
            long long total = 0;
            if (self.rootPath != nil) {
                total += nexus_directory_bytes_capped(
                    self.rootPath, NEXUS_DISK_QUOTA_BYTES);
            }
            if (total <= NEXUS_DISK_QUOTA_BYTES && documents != nil) {
                total += nexus_directory_bytes_capped(
                    [documents stringByAppendingPathComponent:@"workspace"],
                    NEXUS_DISK_QUOTA_BYTES - total);
            }
            lastFootprint = total;
        }
        if (lastFootprint > NEXUS_DISK_QUOTA_BYTES) {
            return [self launchFailureResult:
                [NSString stringWithFormat:
                    @"沙盒磁盘占用已超配额（%lldMB / %lldMB），"
                     "请清理 /var/nexus 或卸载多余软件包\n",
                    lastFootprint / (1024 * 1024),
                    NEXUS_DISK_QUOTA_BYTES / (1024 * 1024)]
                startedAt:startedAt resourceLimited:YES];
        }
    }

    int stdinPipe[2] = {-1, -1}, stdoutPipe[2] = {-1, -1},
        stderrPipe[2] = {-1, -1};
    if (pipe(stdinPipe) < 0 || pipe(stdoutPipe) < 0 ||
        pipe(stderrPipe) < 0) {
        int fds[] = {stdinPipe[0], stdinPipe[1], stdoutPipe[0],
                     stdoutPipe[1], stderrPipe[0], stderrPipe[1]};
        for (size_t i = 0; i < sizeof(fds) / sizeof(fds[0]); i++) {
            if (fds[i] >= 0) close(fds[i]);
        }
        return [self launchFailureResult:@"沙盒管道创建失败\n"
                               startedAt:startedAt resourceLimited:NO];
    }
    int allFds[] = {stdinPipe[0], stdinPipe[1], stdoutPipe[0],
                    stdoutPipe[1], stderrPipe[0], stderrPipe[1]};
    for (size_t i = 0; i < sizeof(allFds) / sizeof(allFds[0]); i++) {
        fcntl(allFds[i], F_SETFD, FD_CLOEXEC);
    }
    fcntl(stdoutPipe[0], F_SETFL, O_NONBLOCK);
    fcntl(stderrPipe[0], F_SETFL, O_NONBLOCK);
    fcntl(stdinPipe[1], F_SETFL, O_NONBLOCK); // writer never blocks (21)

    // Command wrapper: new guest processes start with cwd=/ and inherit
    // the script pipe as stdin. cd to /root, point the command's stdin at
    // /dev/null (so nothing downstream blocks reading the exhausted
    // script), run the command in a subshell whose exit code is the
    // command's. Fed via stdin rather than `sh -c` to avoid argv limits.
    NSString *scriptText = [NSString stringWithFormat:
        @"cd /root\n({ exec 0</dev/null; } 2>/dev/null || true; %@\n)\n",
        command];
    NSData *script = [scriptText dataUsingEncoding:NSUTF8StringEncoding];

    int err = become_new_init_child();
    if (err < 0) {
        current = NULL;
        for (size_t i = 0; i < sizeof(allFds) / sizeof(allFds[0]); i++) {
            close(allFds[i]);
        }
        return [self launchFailureResult:
            [NSString stringWithFormat:@"沙盒进程创建失败（错误 %d）\n", err]
            startedAt:startedAt resourceLimited:NO];
    }
    struct task *task = current;
    nexus_process_count_add(1); // bypasses fork guard; exit_hook pairs it
    // Per-command rlimits (17): single-file size and open-file caps.
    if (task->group != NULL) {
        task->group->limits[RLIMIT_FSIZE_].cur = 512LL * 1024 * 1024;
        task->group->limits[RLIMIT_FSIZE_].max = 512LL * 1024 * 1024;
        task->group->limits[RLIMIT_NOFILE_].cur = 1024;
        task->group->limits[RLIMIT_NPROC_].cur =
            NEXUS_MAX_GUEST_PROCESSES;
        task->group->limits[RLIMIT_NPROC_].max =
            NEXUS_MAX_GUEST_PROCESSES;
    }

    // stdio: host pipe ends dup'd into adhoc guest fds backed by realfs.
    // Guest writes to stdout/stderr land directly in our pipes; no PTY,
    // no line discipline, streams stay separate. Every allocation is
    // checked and rolled back on failure (65): the old code assigned
    // dup() results blindly, so a failed dup installed real_fd=-1.
    struct fd *stdinFd = adhoc_fd_create(&realfs_fdops);
    struct fd *stdoutFd = adhoc_fd_create(&realfs_fdops);
    struct fd *stderrFd = adhoc_fd_create(&realfs_fdops);
    int dupIn = -1, dupOut = -1, dupErr = -1;
    if (stdinFd != NULL && stdoutFd != NULL && stderrFd != NULL) {
        dupIn = dup(stdinPipe[0]);
        dupOut = dup(stdoutPipe[1]);
        dupErr = dup(stderrPipe[1]);
    }
    if (stdinFd == NULL || stdoutFd == NULL || stderrFd == NULL ||
        dupIn < 0 || dupOut < 0 || dupErr < 0) {
        if (dupIn >= 0) close(dupIn);
        if (dupOut >= 0) close(dupOut);
        if (dupErr >= 0) close(dupErr);
        if (stdinFd != NULL) fd_close(stdinFd);
        if (stdoutFd != NULL) fd_close(stdoutFd);
        if (stderrFd != NULL) fd_close(stderrFd);
        current = NULL;
        nexus_teardown_unstarted_task(task);
        for (size_t i = 0; i < sizeof(allFds) / sizeof(allFds[0]); i++) {
            close(allFds[i]);
        }
        return [self launchFailureResult:@"沙盒标准流创建失败\n"
                               startedAt:startedAt resourceLimited:NO];
    }
    stdinFd->real_fd = dupIn;
    stdoutFd->real_fd = dupOut;
    stderrFd->real_fd = dupErr;
    task->files->files[0] = stdinFd;
    task->files->files[1] = stdoutFd;
    task->files->files[2] = stderrFd;
    close(stdinPipe[0]);
    close(stdoutPipe[1]);
    close(stderrPipe[1]);

    char *argvBuf = nexus_flatten_strings(@[@"/bin/sh"]);
    char *envBuf = nexus_flatten_strings(nexus_default_environment());
    if (argvBuf == NULL || envBuf == NULL) {
        free(argvBuf);
        free(envBuf);
        current = NULL;
        nexus_teardown_unstarted_task(task);
        close(stdinPipe[1]);
        close(stdoutPipe[0]);
        close(stderrPipe[0]);
        return [self launchFailureResult:@"沙盒内存不足，启动失败\n"
                               startedAt:startedAt resourceLimited:YES];
    }
    err = do_execve("/bin/sh", 1, argvBuf, envBuf);
    free(argvBuf);
    free(envBuf);
    if (err < 0) {
        current = NULL;
        nexus_teardown_unstarted_task(task);
        close(stdinPipe[1]);
        close(stdoutPipe[0]);
        close(stderrPipe[0]);
        return [self launchFailureResult:
            [NSString stringWithFormat:@"沙盒 shell 启动失败（错误 %d）\n", err]
            startedAt:startedAt resourceLimited:NO];
    }

    ISHExecContext *ctx = [[ISHExecContext alloc] init];
    ctx.pid = task->pid;
    ctx.token = token;
    ctx.rootTask = task;
    ctx.outputCap = outputCap;
    ctx.startedAt = startedAt;

    // Register BEFORE task_start: a command that exits instantly must not
    // beat its own registration (exit_hook would find no context).
    [nexus_registry_lock lock];
    nexus_registry[@(ctx.pid)] = ctx;
    nexus_current_exec_ctx = ctx;
    if (token != 0 && nexus_pending_cancels[@(token)] != nil) {
        [nexus_pending_cancels removeObjectForKey:@(token)];
        [ctx.lock lock];
        ctx.cancelRequested = YES;
        [ctx.lock unlock];
    }
    [nexus_registry_lock unlock];

    dispatch_queue_t ioQueue =
        dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0);
    int outRead = stdoutPipe[0], errRead = stderrPipe[0],
        inWrite = stdinPipe[1];
    NSDate *writerDeadline =
        [NSDate dateWithTimeIntervalSinceNow:timeout + 5];
    dispatch_async(ioQueue, ^{ nexus_reader_loop(ctx, outRead, NO); });
    dispatch_async(ioQueue, ^{ nexus_reader_loop(ctx, errRead, YES); });
    dispatch_async(ioQueue, ^{
        nexus_writer_loop(ctx, inWrite, script, writerDeadline);
    });

    err = task_start(task);
    current = NULL;
    if (err < 0) {
        // Check the return (Minis ignores it): no thread was started, so
        // no exit_hook will ever fire. Finalize (stops the writer),
        // tear down (closes guest fds -> readers see EOF), report.
        nexus_finalize_context(ctx, -1, NO);
        nexus_teardown_unstarted_task(task);
        return [self launchFailureResult:
            [NSString stringWithFormat:@"沙盒进程线程启动失败（错误 %d）\n", err]
            startedAt:startedAt resourceLimited:NO];
    }

    // Wait in slices so cancel requests and the disk monitor are
    // honoured promptly instead of only at the full timeout (17/20).
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:timeout];
    NSDate *lastDiskCheck = [NSDate date];
    BOOL stopRequested = NO;
    BOOL stopTimedOut = NO;
    while (!stopRequested) {
        // Checks run BEFORE the wait slice: a cancel that landed
        // before registration (pending-cancel) or during start must
        // win over the shell exiting on its own (the writer closes
        // stdin when it sees cancelRequested, so the shell can exit
        // 0 within the first slice and mask the cancellation).
        [ctx.lock lock];
        BOOL cancelled = ctx.cancelRequested;
        BOOL shellExited = ctx.shellExited;
        [ctx.lock unlock];
        if (cancelled) {
            [ctx.lock lock];
            ctx.resultCancelled = YES;
            ctx.resultLimitNote = @"命令已被取消";
            ctx.stopOverride = YES;
            ctx.resultTimedOut = NO;
            [ctx.lock unlock];
            stopRequested = YES;
            break;
        }
        if ([NSDate.date timeIntervalSinceDate:lastDiskCheck] >= 1.0) {
            lastDiskCheck = [NSDate date];
            long long freeNow = nexus_free_bytes(documents);
            if (freeNow >= 0 &&
                (freeNow < NEXUS_DISK_FREE_FLOOR_BYTES ||
                 (freeBaseline >= 0 &&
                  freeBaseline - freeNow >
                      NEXUS_DISK_PER_COMMAND_BYTES))) {
                [ctx.lock lock];
                ctx.resultResourceLimited = YES;
                ctx.resultLimitNote =
                    @"命令写入超过磁盘配额，已提前终止";
                ctx.stopOverride = YES;
                ctx.resultTimedOut = NO;
                [ctx.lock unlock];
                stopRequested = YES;
                break;
            }
        }
        if (!shellExited &&
            [NSDate.date compare:deadline] != NSOrderedAscending) {
            [ctx.lock lock];
            ctx.stopOverride = YES;
            ctx.resultTimedOut = YES;
            [ctx.lock unlock];
            stopRequested = YES;
            stopTimedOut = YES;
            break;
        }
        // Shell exited but EOF drain still running: keep waiting; the
        // exit path finalizes within its 2 s window. A hard cap
        // prevents waiting forever if that dispatch was lost.
        if (shellExited &&
            [NSDate.date timeIntervalSinceDate:deadline] > 5) {
            // Exit dispatch lost: finalize with the recorded code
            // rather than snapshotting defaults.
            [ctx.lock lock];
            int code = ctx.shellExitCode;
            ctx.stdoutTruncated = YES;
            ctx.stderrTruncated = YES;
            [ctx.lock unlock];
            nexus_finalize_context(ctx, code, NO);
            dispatch_semaphore_wait(ctx.done, DISPATCH_TIME_FOREVER);
            break;
        }
        long wait = dispatch_semaphore_wait(
            ctx.done,
            dispatch_time(DISPATCH_TIME_NOW,
                          (int64_t)(250 * NSEC_PER_MSEC)));
        if (wait == 0) break; // finalized by exit hook
    }

    if (stopRequested) {
        // Kill and CONFIRM before returning (16): the next command
        // must not start while this group may still be writing files
        // or holding the guest. Budget-bounded; unconfirmed residuals
        // are reported and swept in the background (ptr-validated).
        BOOL confirmed = nexus_kill_and_confirm(ctx.pid, ctx.rootTask, 3.0);
        long eofWait = dispatch_semaphore_wait(
            ctx.readersDone,
            dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1 * NSEC_PER_SEC)));
        [ctx.lock lock];
        if (ctx.finalized) {
            // Exit hook won the finalize race during the kill: the
            // recorded exit is kill-induced, so the stop verdict
            // (exitCode -1, timedOut as declared) still stands.
            ctx.resultExitCode = -1;
            ctx.resultTimedOut = stopTimedOut;
        }
        ctx.resultKillConfirmed = confirmed;
        if (eofWait != 0) {
            ctx.stdoutTruncated = YES;
            ctx.stderrTruncated = YES;
        }
        if (!confirmed && ctx.resultLimitNote == nil) {
            ctx.resultLimitNote =
                @"未能确认进程组完全终止，可能仍有残留进程";
        }
        [ctx.lock unlock];
        nexus_finalize_context(ctx, -1, stopTimedOut);
        dispatch_semaphore_wait(ctx.done, DISPATCH_TIME_FOREVER);
    }

    ISHShellResult *result = [[ISHShellResult alloc] init];
    [ctx.lock lock];
    result.exitCode = ctx.resultExitCode;
    result.timedOut = ctx.resultTimedOut;
    result.cancelled = ctx.resultCancelled;
    result.resourceLimited = ctx.resultResourceLimited;
    result.limitNote = ctx.resultLimitNote;
    result.killConfirmed =
        (ctx.resultTimedOut || ctx.resultCancelled ||
         ctx.resultResourceLimited)
            ? ctx.resultKillConfirmed
            : YES;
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

// Open the PTY slave BY PATH and verify it is really our tty.
//
// Why not create_stdio(): build 25 on-device showed an interactive
// prompt with echo (line discipline working) yet `tty` printed
// "not a tty". That is musl ttyname() failing, not isatty(): ttyname
// readlinks /proc/self/fd/0 and stats the result. create_stdio falls
// back to an adhoc fd when generic_open("/dev/pts/N") fails or opens a
// regular file; an adhoc fd's getpath is "anon_inode:[unknown]", so
// ttyname fails even though TCGETS/ioctl on the fd works. The shell
// then looks interactive but every ttyname-based check (tty, vim's
// terminal detection, job-control helpers) sees no terminal.
//
// Timing (verified against engine source): become_new_init_child
// first (construct_task calls task_setsid, so the new task is a
// session leader), then pty_open_fake (registers the slave in the
// pty_slave table and creates its devpts inode), then open
// /dev/pts/N as that session leader — tty_open acquires it as the
// controlling terminal only when tty->session==0 and the opener is a
// session leader. Any other order loses the ctty or the inode.
//
// So: open by path ourselves, require (a) char device, (b) fd->tty is
// exactly the allocated slave, (c) getpath round-trips to /dev/pts/N
// (what ttyname will readlink). If the first open misses (devpts mount
// failed at boot, so /dev/pts is a plain fakefs directory), repair by
// creating the char device node in fakefs and reopening — that fd's
// getpath/fstat then agree with the path. If it still misses, fail
// loudly with diagnostics; never silently substitute an adhoc/pipe fd.
static struct fd *nexus_terminal_open_slave(struct tty *tty,
                                            const char *ptsPath,
                                            int *outErr,
                                            NSMutableString *diag) {
    for (int attempt = 0; attempt < 2; attempt++) {
        struct fd *fd = generic_open(ptsPath, O_RDWR_, 0);
        if (fd == NULL || IS_ERR(fd)) {
            int err = fd ? (int)PTR_ERR(fd) : _ENOTTY;
            [diag appendFormat:@" open#%d=%d", attempt, err];
            *outErr = err;
        } else if (!S_ISCHR(fd->type) || fd->tty != tty) {
            [diag appendFormat:@" open#%d=type%o/tty%p rdev=%llu:%llu",
             attempt, (unsigned)fd->type, (void *)fd->tty,
             (unsigned long long)dev_major(fd->open_stat.rdev),
             (unsigned long long)dev_minor(fd->open_stat.rdev)];
            *outErr = _ENOTTY;
            fd_close(fd);
        } else {
            char pathBuf[64] = {0};
            int pathErr = generic_getpath(fd, pathBuf);
            if (pathErr < 0 || strcmp(pathBuf, ptsPath) != 0) {
                [diag appendFormat:@" getpath=%d:%s", pathErr, pathBuf];
                *outErr = _ENOTTY;
                fd_close(fd);
            } else {
                return fd;
            }
        }
        if (attempt == 0) {
            int mkErr = generic_mknodat(AT_PWD, ptsPath, S_IFCHR | 0620,
                                        dev_make(TTY_PSEUDO_SLAVE_MAJOR,
                                                 tty->num));
            [diag appendFormat:@" mknod=%d", mkErr];
        }
    }
    return NULL;
}

- (BOOL)terminalRunning {
    nexus_term_state_init();
    [nexus_term_lock lock];
    BOOL running = nexus_term_pid != 0;
    [nexus_term_lock unlock];
    return running;
}

- (uint64_t)terminalGeneration {
    nexus_term_state_init();
    [nexus_term_lock lock];
    uint64_t generation = nexus_term_generation;
    [nexus_term_lock unlock];
    return generation;
}

- (BOOL)startTerminalSessionWithColumns:(int)columns
                                   rows:(int)rows
                             generation:(uint64_t)generation
                       extraEnvironment:(NSArray<NSString *> *)extraEnvironment
                          outputHandler:(void (^)(NSData *, uint64_t))outputHandler
                            exitHandler:(void (^)(int, uint64_t))exitHandler
                                  error:(NSError **)error {
    nexus_term_state_init();
    nexus_install_altstack_for_current_thread();
    if (!self.booted) {
        if (error) {
            *error = [NSError errorWithDomain:@"ISHKernelBridge" code:-1 userInfo:@{
                NSLocalizedDescriptionKey: @"沙盒内核尚未启动"}];
        }
        return NO;
    }
    if (generation == 0) {
        if (error) {
            *error = [NSError errorWithDomain:@"ISHKernelBridge" code:-4
                userInfo:@{NSLocalizedDescriptionKey:
                    @"终端会话 generation 不能为 0"}];
        }
        return NO;
    }
    // Atomic start (64): the whole launch is serialized. A second
    // start either replaces handlers on the same live generation,
    // fails explicitly (different generation still alive/terminating),
    // or launches — never two shells, never an orphan.
    [nexus_term_start_lock lock];
    [nexus_term_lock lock];
    BOOL alive = nexus_term_pid != 0;
    BOOL terminating = nexus_term_terminating;
    uint64_t liveGeneration = nexus_term_generation;
    if (!(alive && !terminating && generation == liveGeneration) &&
        (generation < nexus_term_last_generation ||
         (generation == nexus_term_last_generation && !alive))) {
        // Stale/replayed generation: resurrecting it would make its
        // queued input and output callbacks valid again, defeating
        // generation isolation. (A generation whose start FAILED
        // before task_start never entered last_generation, so
        // retrying that same generation remains legal.)
        [nexus_term_lock unlock];
        [nexus_term_start_lock unlock];
        if (error) {
            *error = [NSError errorWithDomain:@"ISHKernelBridge" code:-5
                userInfo:@{NSLocalizedDescriptionKey:
                    @"终端会话 generation 已过期，请用新的 generation 重启"}];
        }
        return NO;
    }
    if (alive && !terminating && generation == liveGeneration) {
        nexus_term_output_handler = [outputHandler copy];
        nexus_term_exit_handler = [exitHandler copy];
        [nexus_term_lock unlock];
        [nexus_term_start_lock unlock];
        [self setTerminalColumns:columns rows:rows generation:generation];
        return YES;
    }
    [nexus_term_lock unlock];
    if (alive || terminating) {
        [nexus_term_start_lock unlock];
        if (error) {
            *error = [NSError errorWithDomain:@"ISHKernelBridge" code:-2 userInfo:@{
                NSLocalizedDescriptionKey: terminating
                    ? @"旧终端会话仍在终止，请稍后再试"
                    : @"已有终端会话在运行，请先终止旧会话"}];
        }
        return NO;
    }
    if (current != NULL) {
        NSLog(@"[ISH] terminal start on thread with stale current pid=%d; clearing",
              current->pid);
        current = NULL;
    }

    int err = become_new_init_child();
    if (err < 0) {
        current = NULL;
        [nexus_term_start_lock unlock];
        if (error) {
            *error = [NSError errorWithDomain:@"ISHKernelBridge" code:err userInfo:@{
                NSLocalizedDescriptionKey:
                    [NSString stringWithFormat:@"终端进程创建失败（错误 %d）", err]}];
        }
        return NO;
    }
    struct task *task = current;
    nexus_process_count_add(1);

    // Allocate the PTY slave with our driver. current == the new task,
    // so the slave inode gets the shell's uid/gid (root).
    struct tty *tty = pty_open_fake(&nexus_term_driver);
    if (tty == NULL || IS_ERR(tty)) {
        current = NULL;
        nexus_teardown_unstarted_task(task);
        [nexus_term_start_lock unlock];
        if (error) {
            *error = [NSError errorWithDomain:@"ISHKernelBridge"
                                         code:tty ? (NSInteger)PTR_ERR(tty)
                                                  : _ENOMEM userInfo:@{
                NSLocalizedDescriptionKey: @"终端 PTY 分配失败"}];
        }
        return NO;
    }
    struct winsize_ winsize = {
        .row = (word_t)MIN(MAX(rows, 1), 1000),
        .col = (word_t)MIN(MAX(columns, 1), 1000),
        .xpixel = 0, .ypixel = 0,
    };
    tty_set_winsize(tty, winsize);

    char ptsPath[32];
    snprintf(ptsPath, sizeof(ptsPath), "/dev/pts/%d", tty->num);
    NSMutableString *diag = [NSMutableString stringWithFormat:
        @"pts=%s devptsMount=%d", ptsPath, nexus_devpts_mount_err];
    int slaveErr = 0;
    struct fd *slave = nexus_terminal_open_slave(tty, ptsPath,
                                                 &slaveErr, diag);
    if (slave == NULL) {
        err = slaveErr != 0 ? slaveErr : _ENOTTY;
        NSLog(@"[ISH] terminal slave open failed:%@", diag);
    } else {
        // stdio = the verified slave fd (refcount 1 from generic_open,
        // +2 retains for fds 1/2). Opening it as session leader already
        // made it the controlling terminal (tty_open); verify, because
        // job control silently degrades without it.
        task->files->files[0] = slave;
        task->files->files[1] = fd_retain(slave);
        task->files->files[2] = fd_retain(slave);
        if (task->group->tty != tty || tty->session != task->pid) {
            [diag appendFormat:@" ctty=%p session=%d pid=%d",
             (void *)task->group->tty, tty->session, task->pid];
            NSLog(@"[ISH] terminal controlling-tty check failed:%@", diag);
            err = _ENOTTY;
        } else {
            err = 0;
        }
    }
    if (err >= 0) {
        // Initial cwd /var/nexus (shared workspace). fs_chdir takes
        // ownership of the fd (same as sys_chdir) — do not close it.
        // Fall back to /root if the workspace bind is missing, so
        // the shell never silently starts in /.
        struct fd *dir = generic_open("/var/nexus", O_RDONLY_, 0);
        if (dir == NULL || IS_ERR(dir)) {
            dir = generic_open("/root", O_RDONLY_, 0);
        }
        if (dir != NULL && !IS_ERR(dir)) {
            fs_chdir(task->fs, dir);
        }
        NSMutableArray<NSString *> *env =
            [nexus_default_environment() mutableCopy];
        [env removeObject:@"NO_COLOR=1"];
        [env removeObject:@"ENV=/etc/profile"];
        for (NSString *entry in extraEnvironment) {
            // Validate KEY=value shape and layer OVER the defaults:
            // execve env duplicates resolve first-match in musl
            // getenv, so merely appending PATH=/HOME= entries left
            // the defaults winning and the user's values dead.
            NSRange eq = [entry rangeOfString:@"="];
            if (eq.location == NSNotFound || eq.location == 0) continue;
            if ([entry rangeOfString:@"\0"].location != NSNotFound)
                continue;
            NSString *key = [entry substringToIndex:eq.location];
            NSCharacterSet *bad = [NSCharacterSet
                characterSetWithCharactersInString:
                    @"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_"];
            if ([key rangeOfCharacterFromSet:bad.invertedSet].location
                    != NSNotFound ||
                [NSCharacterSet.decimalDigitCharacterSet
                    characterIsMember:[key characterAtIndex:0]]) {
                continue;
            }
            NSString *prefix = [key stringByAppendingString:@"="];
            for (NSInteger i = (NSInteger)env.count - 1; i >= 0; i--) {
                if ([env[i] hasPrefix:prefix]) {
                    [env removeObjectAtIndex:(NSUInteger)i];
                }
            }
            [env addObject:entry];
        }
        // ENV is forced below (prompt/aliases); drop any extra ENV=
        // so the forced value is the only one getenv can find.
        for (NSInteger i = (NSInteger)env.count - 1; i >= 0; i--) {
            if ([env[i] hasPrefix:@"ENV="]) {
                [env removeObjectAtIndex:(NSUInteger)i];
            }
        }
        NSString *envFile = @"export PS1='\\[\x1b[1;32m\\]\\u@nexus\\[\x1b[0m\\]:\\[\x1b[1;34m\\]\\w\\[\x1b[0m\\]\\$ '\n"
                            @"alias ll='ls -la'\n"
                            @"alias grep='grep --color=auto'\n";
        if (nexus_guest_write_file(@"/root/.nexus_terminal_env",
                                   [envFile dataUsingEncoding:NSUTF8StringEncoding],
                                   0644)) {
            [env addObject:@"ENV=/root/.nexus_terminal_env"];
        } else {
            [env addObject:@"ENV=/etc/profile"];
        }
        char *argvBuf = nexus_flatten_strings(@[@"/bin/sh", @"-l", @"-i"]);
        char *envBuf = nexus_flatten_strings(env);
        if (argvBuf == NULL || envBuf == NULL) {
            err = _ENOMEM;
        } else {
            err = do_execve("/bin/sh", 3, argvBuf, envBuf);
        }
        free(argvBuf);
        free(envBuf);
    }
    if (err < 0) {
        current = NULL;
        // Teardown closes the slave fd and releases the controlling-
        // tty reference (task_leave_session); the host reference from
        // pty_open_fake is ours in every failure shape, slave opened
        // or not — releasing it only when slave==NULL leaked the tty
        // and its pts slot on the ctty/execve failure paths.
        nexus_teardown_unstarted_task(task);
        nexus_term_release_host_ref(tty);
        [nexus_term_start_lock unlock];
        if (error) {
            NSString *die = nexus_last_die_message();
            *error = [NSError errorWithDomain:@"ISHKernelBridge" code:err userInfo:@{
                NSLocalizedDescriptionKey:
                    [NSString stringWithFormat:
                        @"终端 PTY 启动失败（错误 %d，%@%@）", err, diag,
                        die ? [NSString stringWithFormat:
                               @"，引擎此前异常：%@", die] : @""]}];
        }
        return NO;
    }

    // Publish atomically just before task_start: output cannot exist
    // before the shell runs, and input/resize/exit all validate
    // against this (tty, pid, task, generation) tuple.
    [nexus_term_lock lock];
    nexus_term_tty = tty;
    nexus_term_pid = task->pid;
    nexus_term_task = task;
    nexus_term_generation = generation;
    nexus_term_terminating = NO;
    nexus_term_output_handler = [outputHandler copy];
    nexus_term_exit_handler = [exitHandler copy];
    [nexus_term_lock unlock];
    // Dropped-byte accounting is per-session; pending bytes are NOT
    // reset — dispatched blocks from the previous session still
    // subtract their length when they run, and zeroing the counter
    // here would drive it negative and silently raise the cap.
    atomic_store(&nexus_term_dropped_output_bytes, 0);

    err = task_start(task);
    current = NULL;
    if (err >= 0) {
        [nexus_term_lock lock];
        if (generation > nexus_term_last_generation) {
            nexus_term_last_generation = generation;
        }
        [nexus_term_lock unlock];
    }
    if (err < 0) {
        [nexus_term_lock lock];
        if (nexus_term_generation == generation) {
            nexus_term_tty = NULL;
            nexus_term_pid = 0;
            nexus_term_task = NULL;
            nexus_term_output_handler = nil;
            nexus_term_exit_handler = nil;
        }
        [nexus_term_lock unlock];
        nexus_teardown_unstarted_task(task);
        nexus_term_release_host_ref(tty);
        [nexus_term_start_lock unlock];
        if (error) {
            *error = [NSError errorWithDomain:@"ISHKernelBridge" code:err userInfo:@{
                NSLocalizedDescriptionKey:
                    [NSString stringWithFormat:@"终端进程线程启动失败（错误 %d）", err]}];
        }
        return NO;
    }
    [nexus_term_start_lock unlock];
    NSLog(@"[ISH] terminal session started pid=%d pts/%d %dx%d gen=%llu",
          task->pid, tty->num, columns, rows,
          (unsigned long long)generation);
    return YES;
}

- (NSUInteger)sendTerminalInput:(NSData *)data
                     generation:(uint64_t)generation {
    if (data.length == 0) return 0;
    nexus_term_state_init();
    // Bounded (63): tty_input is non-blocking (canonical buffer 4 KB),
    // so a large paste partially fills it. Retry for at most ~250 ms
    // total — the old 2 s retry wedged the input queue behind one
    // paste and delayed Ctrl-C — then report the dropped tail.
    // Generation is re-validated every round: input for a dead
    // incarnation is dropped, never delivered to its successor.
    const char *bytes = data.bytes;
    NSUInteger remaining = data.length;
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:0.25];
    while (remaining > 0) {
        [nexus_term_lock lock];
        struct tty *tty = nexus_term_tty;
        BOOL valid = tty != NULL && nexus_term_pid != 0 &&
            (generation == 0 || generation == nexus_term_generation);
        ssize_t n = valid ? tty_input(tty, bytes, remaining, false) : -1;
        [nexus_term_lock unlock];
        if (!valid) return remaining;
        if (n > 0) {
            bytes += n;
            remaining -= (NSUInteger)n;
            continue;
        }
        if ([NSDate.date compare:deadline] != NSOrderedAscending) {
            return remaining;
        }
        usleep(5000);
    }
    return 0;
}

- (void)setTerminalColumns:(int)columns rows:(int)rows
                generation:(uint64_t)generation {
    if (columns < 1 || rows < 1) return;
    columns = MIN(columns, 1000);
    rows = MIN(rows, 1000);
    nexus_term_state_init();
    [nexus_term_lock lock];
    if (nexus_term_tty != NULL &&
        (generation == 0 || generation == nexus_term_generation)) {
        struct winsize_ winsize = {
            .row = (word_t)rows, .col = (word_t)columns,
            .xpixel = 0, .ypixel = 0,
        };
        // Sends SIGWINCH to the foreground group when it changed.
        tty_set_winsize(nexus_term_tty, winsize);
    }
    [nexus_term_lock unlock];
}

- (void)terminateTerminalSessionWithGeneration:(uint64_t)generation
                                    completion:(void (^)(BOOL))completion {
    nexus_term_state_init();
    [nexus_term_lock lock];
    BOOL matches = nexus_term_pid != 0 &&
        (generation == 0 || generation == nexus_term_generation);
    int pid = matches ? nexus_term_pid : 0;
    struct task *task = matches ? nexus_term_task : NULL;
    // Capture the incarnation actually matched. Generation 0 means
    // "whatever is current NOW"; everything below must act on this
    // captured session only, never on a successor that starts
    // while the kill is in flight (the exit hook clears
    // terminating, so a restart can legitimately begin before this
    // kill confirms).
    uint64_t matchedGeneration = matches ? nexus_term_generation : 0;
    if (matches) nexus_term_terminating = YES;
    [nexus_term_lock unlock];
    if (!matches) {
        // Already dead or superseded: nothing of that generation is
        // running under our management.
        if (completion) {
            dispatch_async(dispatch_get_global_queue(
                QOS_CLASS_UTILITY, 0), ^{ completion(YES); });
        }
        return;
    }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        BOOL confirmed = nexus_kill_and_confirm(pid, task, 3.0);
        struct tty *deadTty = NULL;
        [nexus_term_lock lock];
        if (nexus_term_generation == matchedGeneration &&
            (nexus_term_pid == 0 ||
             (nexus_term_pid == pid && nexus_term_task == task))) {
            // Clear only our own incarnation's state. If the exit
            // hook already cleared it (pid==0), its dispatch owns
            // releasing the host tty reference; if the shell is
            // somehow still registered after an unconfirmed kill,
            // keep pid/task so a later terminate can retry, but allow
            // start to fail explicitly rather than orphan silently.
            // Confirmed with pid still set means the hook never ran
            // (engine force-exit path skips it): clear the whole
            // tuple and release the host reference here instead, or
            // the tty/pts slot leaks and resize keeps signalling the
            // dead session's fg pgid.
            if (confirmed && nexus_term_pid != 0) {
                deadTty = nexus_term_tty;
                nexus_term_pid = 0;
                nexus_term_task = NULL;
                nexus_term_tty = NULL;
                nexus_term_output_handler = nil;
                nexus_term_exit_handler = nil;
            }
            nexus_term_terminating = NO;
        }
        [nexus_term_lock unlock];
        nexus_term_release_host_ref(deadTty);
        if (completion) {
            // Header contract: completion on a utility queue (the
            // no-match path already did this; the kill path used to
            // call it inline on the user-initiated kill queue).
            dispatch_async(dispatch_get_global_queue(
                QOS_CLASS_UTILITY, 0), ^{ completion(confirmed); });
        }
    });
}

// Legacy generation-less wrappers.
- (BOOL)startTerminalSessionWithColumns:(int)columns
                                   rows:(int)rows
                       extraEnvironment:(NSArray<NSString *> *)extraEnvironment
                          outputHandler:(void (^)(NSData *))outputHandler
                            exitHandler:(void (^)(int))exitHandler
                                  error:(NSError **)error {
    uint64_t generation = self.terminalGeneration;
    [nexus_term_lock lock];
    BOOL alive = nexus_term_pid != 0;
    [nexus_term_lock unlock];
    if (!alive) generation += 1;
    return [self startTerminalSessionWithColumns:columns rows:rows
                                      generation:generation
                                extraEnvironment:extraEnvironment
                                   outputHandler:^(NSData *data, uint64_t gen) {
                                       (void)gen;
                                       if (outputHandler) outputHandler(data);
                                   }
                                     exitHandler:^(int code, uint64_t gen) {
                                         (void)gen;
                                         if (exitHandler) exitHandler(code);
                                     }
                                           error:error];
}

- (void)sendTerminalInput:(NSData *)data {
    [self sendTerminalInput:data generation:0];
}

- (void)setTerminalColumns:(int)columns rows:(int)rows {
    [self setTerminalColumns:columns rows:rows generation:0];
}

- (void)terminateTerminalSession {
    [self terminateTerminalSessionWithGeneration:0 completion:nil];
}

@end
