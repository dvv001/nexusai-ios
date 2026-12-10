// ISHFFmpegBridge.m
// NexusAI — in-process FFmpeg for the guest `ffmpeg` offload command.
//
// Why in-process: the guest is an Alpine rootfs on an emulated kernel;
// shipping a guest ffmpeg binary would mean software encoding on the
// emulated CPU. Instead CI builds FFmpeg 6.1.2 as LGPL dynamic
// frameworks (from the pinned OpenMinis build scripts) and the umbrella
// FFmpeg.framework exports ffmpeg_main() — the fftools CLI entry point —
// so a transcode runs natively on the host, VideoToolbox included.
//
// The three hard problems this file exists to solve:
//
// 1. fftools is a process, not a library. It keeps state in globals,
//    installs signal handlers, reads fd 0, and assumes it runs once and
//    exits. We therefore serialize runs with a mutex, reset the known
//    globals before each run (see the pinned-to-6.1.2 warning below),
//    save/restore the process signal handlers and fd 0 around the call,
//    and run it on a fresh pthread with an 8 MB stack (the guest task
//    thread's stack is not ours to spend).
//
// 2. Stdio. fftools was compiled with its stdout/stderr redirected
//    through thread-local fds (noff_stdout_fd / noff_stderr_fd) plus an
//    av_log redirect, all living in the umbrella dylib. The worker sets
//    those thread-locals to dup()s of the guest pipe fds before calling
//    ffmpeg_main, so ffmpeg's banner/progress/errors land in the guest
//    pipes and nowhere else. We never dup2 over fds 1/2: those are
//    process-wide and other threads are using them.
//
// 3. There is no safe kill. ffmpeg_main cannot be cancelled from
//    another thread (pthread_cancel into codec code is a crash with
//    extra steps). On guest abort or the 290 s hard deadline we abandon
//    the worker thread: detach it, leak the run mutex on purpose, and
//    poison ffmpeg for the rest of the process lifetime. The abandoned
//    worker still owns the fftools globals, so letting a later run reset
//    them underneath it would corrupt both; fail-fast until app restart
//    is the honest behaviour. The refcounted context keeps the deep-
//    copied argv and dup()ed fds alive until the worker eventually
//    exits on its own, so nothing dangles.
//
// LGPL encoder set: the build has no libx264/libx265 (GPL). Argv is
// rewritten before the run so common agent command lines keep working:
// libx264 -> h264_videotoolbox, libx265 -> hevc_videotoolbox, -crf is
// approximated as a -b:v bitrate, and x264/x265-only options
// (-preset/-tune/-profile:v/-q:v/-qscale:v/-pass/-passlogfile) are
// stripped with their values instead of failing the whole command.
//
// Original code; mechanism mirrors Open Minis, no Minis source copied.

#import "ISHFFmpegBridge.h"

#import <Foundation/Foundation.h>

#include <FFmpeg/FFmpeg.h> // ffmpeg_main, ffmpeg_reset_statics

#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <pthread.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#include "ish/kernel/native_offload.h" // native_offload_set_abort_handler

// ---------------------------------------------------------------------------
// Symbols exported by the umbrella FFmpeg dylib but NOT declared in
// <FFmpeg/FFmpeg.h>. The noff_* trio is the compile-time stdio redirect
// baked into fftools by the pinned build scripts: fftools' printf-family
// output goes to noff_stdout_fd / noff_stderr_fd (thread-local, so set
// them on the worker thread), and the av_log redirect routes libavutil
// logging to the same place between start/stop.
// ---------------------------------------------------------------------------
extern _Thread_local int noff_stdout_fd;
extern _Thread_local int noff_stderr_fd;
void noff_av_log_redirect_start(void);
void noff_av_log_redirect_stop(void);

// ---------------------------------------------------------------------------
// fftools globals reset before every run.
//
// WARNING — pinned to FFmpeg 6.1.2 fftools internals, UNVERIFIED until
// the CI build links and a device run exercises a second invocation.
// ffmpeg_reset_statics() (exported by the umbrella) is expected to clear
// the file-static state we cannot reach; the externs below are the
// exported globals a fresh process would have at their initial values.
// Types are declared minimally (int counters, void* / void** pointers)
// because the real struct types live in fftools-private headers; only
// the symbol and its size matter for zeroing. If the 6.1.2 build turns
// out not to export one of these, the link fails loudly and that line
// must be dropped after checking the framework's symbol table — do not
// "fix" it by guessing a different name.
//
// Pointers are nulled without freeing: ffmpeg_main's own cleanup frees
// the arrays but does not reliably clear the globals, so what remains
// is either dangling (must not touch) or a small bounded leak per run
// (must not double-free). Nulling is the safe side of that trade.
// ---------------------------------------------------------------------------
extern int nb_input_files;
extern void **input_files;
extern int nb_output_files;
extern void **output_files;
extern int nb_filtergraphs;
extern void **filtergraphs;
extern int nb_input_streams;
extern void **input_streams;
extern int nb_output_streams;
extern void **output_streams;
extern void *vstats_file;   // FILE* in fftools
extern void *progress_avio; // AVIOContext* in fftools
extern volatile int received_sigterm;

// Option globals restored to fresh-process defaults (except
// stdin_interaction, deliberately forced off: there is no interactive
// terminal, and an overwrite prompt would otherwise block on stdin
// until the deadline; with it off, ffmpeg exits with an error instead,
// which is why the help text tells callers to pass -y).
extern int stdin_interaction;
extern int hide_banner;
extern int print_stats;
extern int vstats_version;
extern int64_t stats_period;

static void nexus_ffmpeg_reset_globals(void) {
    // Statics first, so our explicit values below win if the umbrella's
    // reset also touches any of them (e.g. stdin_interaction back to 1).
    ffmpeg_reset_statics();

    nb_input_files = 0;
    input_files = NULL;
    nb_output_files = 0;
    output_files = NULL;
    nb_filtergraphs = 0;
    filtergraphs = NULL;
    nb_input_streams = 0;
    input_streams = NULL;
    nb_output_streams = 0;
    output_streams = NULL;
    vstats_file = NULL;
    progress_avio = NULL;
    received_sigterm = 0;

    stdin_interaction = 0; // forced off, see above (fresh default is 1)
    hide_banner = 0;
    print_stats = -1;      // -1 = auto (on when stderr is a terminal)
    vstats_version = 2;
    stats_period = 500000; // microseconds
}

// ---------------------------------------------------------------------------
// Process-wide run state.
// ---------------------------------------------------------------------------

// Serializes ffmpeg_main calls. Intentionally never unlocked after an
// abandon (see file header, problem 3); the poison flag below makes
// later runs fail fast instead of queueing on it forever.
static pthread_mutex_t nexus_ffmpeg_mutex = PTHREAD_MUTEX_INITIALIZER;

// Set once a worker has been abandoned. Later runs fail fast with exit
// 1 until the app restarts; there is no recovery path by design.
static atomic_bool nexus_ffmpeg_poisoned;

// Set by the abort callback (signalling thread). Async-safe atomic
// store only — no locks, no allocation, no logging in the callback.
static atomic_bool nexus_ffmpeg_abort_requested;

// True while a worker is (or may still be) inside ffmpeg_main. The
// abort callback only honours signals while this is set, so a stale
// signal between runs cannot poison the next invocation. Left set after
// an abandon, because the abandoned worker really is still running.
static atomic_bool nexus_ffmpeg_run_active;

// Hard deadline for one invocation. The guest shell tool timeout is
// longer than this; ffmpeg must give up first so the guest sees a clean
// exit code and message instead of a killed shell.
static const double nexus_ffmpeg_deadline_seconds = 290.0;
static const long nexus_ffmpeg_poll_ms = 20;
static const size_t nexus_ffmpeg_stack_bytes = 8 * 1024 * 1024;

static void nexus_ffmpeg_write_fd(int fd, const char *text) {
    if (fd < 0 || text == NULL) {
        return;
    }
    size_t remaining = strlen(text);
    const char *cursor = text;
    while (remaining > 0) {
        ssize_t written = write(fd, cursor, remaining);
        if (written < 0) {
            if (errno == EINTR) {
                continue;
            }
            break;
        }
        cursor += (size_t)written;
        remaining -= (size_t)written;
    }
}

static void nexus_ffmpeg_sleep_ms(long ms) {
    struct timespec ts;
    ts.tv_sec = ms / 1000;
    ts.tv_nsec = (ms % 1000) * 1000000L;
    while (nanosleep(&ts, &ts) != 0 && errno == EINTR) {
        // keep sleeping the remainder
    }
}

static double nexus_ffmpeg_monotonic_seconds(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec + (double)ts.tv_nsec / 1000000000.0;
}

// ---------------------------------------------------------------------------
// Abort callback registered with the engine.
// ---------------------------------------------------------------------------

// Runs on the signalling thread, possibly while the guest task thread
// is blocked in our wait loop. Atomic store only. Returning true tells
// the engine the abort was accepted and the handler will unwind itself
// (the wait loop abandons the worker and returns 1); returning false
// when no run is active leaves the signal to the engine's default
// handling. NOTE: verify this return-value reading against
// native_offload.h when wiring registration — it is the one contract
// this file cannot check from here.
static bool nexus_ffmpeg_abort_callback(int sig) {
    (void)sig;
    if (!atomic_load_explicit(&nexus_ffmpeg_run_active,
                              memory_order_acquire)) {
        return false;
    }
    atomic_store_explicit(&nexus_ffmpeg_abort_requested, true,
                          memory_order_release);
    return true;
}

void nexus_ffmpeg_register_abort(void) {
    int err = native_offload_set_abort_handler(
        "ffmpeg", nexus_ffmpeg_abort_callback);
    if (err != 0) {
        NSLog(@"[ISH] ffmpeg abort handler registration failed (err=%d); "
              @"guest signals will not interrupt a transcode", err);
    }
}

// ---------------------------------------------------------------------------
// Argv rewrite for the LGPL encoder set. Deep-copies; caller owns the
// result. Only well-formed option/value pairs are rewritten — a trailing
// option with no value, or a non-numeric -crf value, is passed through
// untouched so ffmpeg itself reports the error instead of us silently
// "fixing" a malformed command into a different one.
// ---------------------------------------------------------------------------

static bool nexus_ffmpeg_is_video_codec_option(const char *arg) {
    return strcmp(arg, "-c:v") == 0 || strcmp(arg, "-vcodec") == 0 ||
           strcmp(arg, "-codec:v") == 0;
}

// x264/x265-only options the VideoToolbox encoders do not accept.
// Stripped together with their value. Deliberately exact-match only:
// "-profile" (no stream specifier) and friends are left alone for
// ffmpeg to accept or reject on its own terms.
static bool nexus_ffmpeg_is_stripped_option(const char *arg) {
    static const char *const stripped[] = {
        "-preset", "-tune", "-profile:v", "-q:v",
        "-qscale:v", "-pass", "-passlogfile",
    };
    for (size_t i = 0; i < sizeof(stripped) / sizeof(stripped[0]); i++) {
        if (strcmp(arg, stripped[i]) == 0) {
            return true;
        }
    }
    return false;
}

// -crf N -> -b:v <kbps>k, kbps = 8000 * 2^((18-N)/6), clamped to
// 100k..20M. CRF 18 (visually lossless-ish for x264) anchors at
// 8 Mbit/s; every +6 CRF halves the bitrate, mirroring the usual
// rule of thumb. This is an approximation for a hardware encoder with
// no CRF mode, not a quality guarantee. If the caller also gave an
// explicit -b:v, both end up in argv and ffmpeg's last-one-wins rule
// decides by position.
static bool nexus_ffmpeg_crf_to_bitrate(const char *value, char *buf,
                                        size_t buf_size) {
    char *end = NULL;
    double crf = strtod(value, &end);
    if (end == value || *end != '\0' || !isfinite(crf)) {
        return false;
    }
    double kbps = 8000.0 * pow(2.0, (18.0 - crf) / 6.0);
    if (!(kbps >= 100.0)) { // also catches NaN
        kbps = 100.0;
    }
    if (kbps > 20000.0) { // also catches +inf from a very negative CRF
        kbps = 20000.0;
    }
    snprintf(buf, buf_size, "%dk", (int)(kbps + 0.5));
    return true;
}

static void nexus_ffmpeg_free_argv(char **argv, int argc) {
    if (argv == NULL) {
        return;
    }
    for (int i = 0; i < argc; i++) {
        free(argv[i]);
    }
    free(argv);
}

// Returns a NULL-terminated deep copy with rewrites applied, or NULL on
// allocation failure. The rewrite never expands argv (-crf pair becomes
// a -b:v pair, strips shrink it), so argc + 1 slots always suffice.
static char **nexus_ffmpeg_rewrite_argv(int argc, char **argv,
                                        int *out_argc) {
    char **out = calloc((size_t)argc + 1, sizeof(char *));
    if (out == NULL) {
        return NULL;
    }
    int n = 0;
    for (int i = 0; i < argc; i++) {
        const char *arg = argv[i] != NULL ? argv[i] : "";
        const char *next = (i + 1 < argc && argv[i + 1] != NULL)
                               ? argv[i + 1]
                               : NULL;

        if (i > 0 && next != NULL &&
            nexus_ffmpeg_is_video_codec_option(arg)) {
            const char *mapped = NULL;
            if (strcmp(next, "libx264") == 0) {
                mapped = "h264_videotoolbox";
            } else if (strcmp(next, "libx265") == 0) {
                mapped = "hevc_videotoolbox";
            }
            if (mapped != NULL) {
                out[n] = strdup(arg);
                out[n + 1] = strdup(mapped);
                if (out[n] == NULL || out[n + 1] == NULL) {
                    nexus_ffmpeg_free_argv(out, n + 2);
                    return NULL;
                }
                n += 2;
                i++; // consumed the value
                continue;
            }
        }

        if (i > 0 && next != NULL && strcmp(arg, "-crf") == 0) {
            char bitrate[32];
            if (nexus_ffmpeg_crf_to_bitrate(next, bitrate,
                                            sizeof(bitrate))) {
                out[n] = strdup("-b:v");
                out[n + 1] = strdup(bitrate);
                if (out[n] == NULL || out[n + 1] == NULL) {
                    nexus_ffmpeg_free_argv(out, n + 2);
                    return NULL;
                }
                n += 2;
                i++; // consumed the value
                continue;
            }
            // Non-numeric -crf: fall through and pass both tokens
            // through so ffmpeg reports its own error.
        }

        if (i > 0 && next != NULL &&
            nexus_ffmpeg_is_stripped_option(arg)) {
            i++; // drop the option and its value
            continue;
        }

        out[n] = strdup(arg);
        if (out[n] == NULL) {
            nexus_ffmpeg_free_argv(out, n);
            return NULL;
        }
        n++;
    }
    out[n] = NULL;
    *out_argc = n;
    return out;
}

// ---------------------------------------------------------------------------
// Run context. Refcounted heap object shared by the waiter (guest task
// thread) and the worker pthread. On the abandon path the waiter drops
// its reference and returns while the worker keeps the context — argv
// copy and dup()ed fds included — alive until ffmpeg_main eventually
// returns, whenever that is.
// ---------------------------------------------------------------------------

typedef struct {
    atomic_int refcount;
    atomic_bool done; // release-stored by worker after result is set
    int result;       // ffmpeg_main return; valid once done is observed
    int argc;
    char **argv;      // owned deep copy (rewritten)
    int stdin_fd;     // owned dup, or -1 for /dev/null
    int stdout_fd;    // owned dup
    int stderr_fd;    // owned dup
} nexus_ffmpeg_ctx;

static void nexus_ffmpeg_ctx_release(nexus_ffmpeg_ctx *ctx) {
    if (atomic_fetch_sub_explicit(&ctx->refcount, 1,
                                  memory_order_acq_rel) != 1) {
        return;
    }
    nexus_ffmpeg_free_argv(ctx->argv, ctx->argc);
    if (ctx->stdin_fd >= 0) {
        close(ctx->stdin_fd);
    }
    if (ctx->stdout_fd >= 0) {
        close(ctx->stdout_fd);
    }
    if (ctx->stderr_fd >= 0) {
        close(ctx->stderr_fd);
    }
    free(ctx);
}

// dup() with close-on-exec so the copies cannot leak into any host
// child process. Returns -1 on failure.
static int nexus_ffmpeg_dup_fd(int fd) {
    int copy = dup(fd);
    if (copy >= 0) {
        int flags = fcntl(copy, F_GETFD);
        if (flags >= 0) {
            fcntl(copy, F_SETFD, flags | FD_CLOEXEC);
        }
    }
    return copy;
}

// ---------------------------------------------------------------------------
// Worker: everything that must happen on the thread that calls
// ffmpeg_main (thread-local stdio fds) plus the process-wide state
// that must be restored afterwards (signal handlers, fd 0).
// ---------------------------------------------------------------------------

static void *nexus_ffmpeg_worker(void *opaque) {
    nexus_ffmpeg_ctx *ctx = (nexus_ffmpeg_ctx *)opaque;

    // Point fftools' redirected stdio at the guest pipes. Thread-local:
    // only this thread's ffmpeg output is affected.
    noff_stdout_fd = ctx->stdout_fd;
    noff_stderr_fd = ctx->stderr_fd;
    noff_av_log_redirect_start();

    // Save the process signal handlers ffmpeg is about to replace
    // (it installs its own SIGINT/SIGTERM handlers; a fresh-process
    // ffmpeg also ignores SIGPIPE, which we set explicitly so a broken
    // guest pipe surfaces as EPIPE instead of killing the app).
    // Handlers are process-wide, so this briefly changes them for every
    // thread — unavoidable with fftools, and the reason runs serialize.
    // On the abandon path the restore below happens whenever the worker
    // eventually finishes; until then ffmpeg's handlers stay installed.
    static const int kSignals[] = {SIGINT, SIGTERM, SIGPIPE};
    const size_t kSignalCount = sizeof(kSignals) / sizeof(kSignals[0]);
    struct sigaction saved[3];
    bool saved_ok[3] = {false, false, false};
    for (size_t i = 0; i < kSignalCount; i++) {
        saved_ok[i] = sigaction(kSignals[i], NULL, &saved[i]) == 0;
    }
    struct sigaction ignore_pipe;
    memset(&ignore_pipe, 0, sizeof(ignore_pipe));
    ignore_pipe.sa_handler = SIG_IGN;
    sigemptyset(&ignore_pipe.sa_mask);
    sigaction(SIGPIPE, &ignore_pipe, NULL);

    // Redirect fd 0: to the guest stdin dup when we have one, else to
    // /dev/null so a stray "-i -" or overwrite prompt gets EOF instead
    // of reading the app's stdin or hanging. fd 0 is process-wide; the
    // waiter deliberately does NOT restore it on the abandon path (the
    // worker may still be reading), the restore here runs whenever the
    // worker finishes. Until then, app code reading fd 0 would see the
    // guest stdin — accepted, documented, and bounded by the poison
    // rule that no further ffmpeg run starts meanwhile.
    int stdin_source = ctx->stdin_fd;
    int devnull_fd = -1;
    if (stdin_source < 0) {
        devnull_fd = open("/dev/null", O_RDONLY);
        stdin_source = devnull_fd;
    }
    int saved_stdin = -1;
    int stdin_restore = 0; // 0 = untouched, 1 = dup2 saved back, 2 = close
    if (stdin_source >= 0) {
        saved_stdin = dup(STDIN_FILENO);
        if (dup2(stdin_source, STDIN_FILENO) >= 0) {
            stdin_restore = saved_stdin >= 0 ? 1 : 2;
        } else if (saved_stdin >= 0) {
            close(saved_stdin);
            saved_stdin = -1;
        }
    }

    int result = ffmpeg_main(ctx->argc, ctx->argv);

    if (stdin_restore == 1) {
        dup2(saved_stdin, STDIN_FILENO);
    } else if (stdin_restore == 2) {
        close(STDIN_FILENO);
    }
    if (saved_stdin >= 0) {
        close(saved_stdin);
    }
    if (devnull_fd >= 0) {
        close(devnull_fd);
    }

    for (size_t i = kSignalCount; i-- > 0;) {
        if (saved_ok[i]) {
            sigaction(kSignals[i], &saved[i], NULL);
        }
    }

    noff_av_log_redirect_stop();
    noff_stdout_fd = -1;
    noff_stderr_fd = -1;

    ctx->result = result;
    atomic_store_explicit(&ctx->done, true, memory_order_release);
    nexus_ffmpeg_ctx_release(ctx); // drop the worker's reference
    return NULL;
}

// ---------------------------------------------------------------------------
// Entry point.
// ---------------------------------------------------------------------------

static const char *const nexus_ffmpeg_poisoned_message =
    "ffmpeg: 之前的 ffmpeg 运行已被中止并放弃，ffmpeg 在本次应用运行"
    "期间不可再用，请重启应用后重试。(ffmpeg was abandoned after an "
    "earlier abort/timeout and is unavailable until the app restarts.)\n";

int nexus_ffmpeg_run(int argc, char **argv,
                     int stdin_fd, int stdout_fd, int stderr_fd) {
    if (argc < 1 || argv == NULL) {
        nexus_ffmpeg_write_fd(stderr_fd,
                              "ffmpeg: 内部错误（空参数）。"
                              "(internal error: empty argv)\n");
        return 1;
    }

    // Fail fast after an abandon, before touching the mutex: the
    // abandoned run never unlocked it, so queueing here would hang the
    // guest instead of returning the promised exit 1.
    if (atomic_load_explicit(&nexus_ffmpeg_poisoned,
                             memory_order_acquire)) {
        nexus_ffmpeg_write_fd(stderr_fd, nexus_ffmpeg_poisoned_message);
        return 1;
    }

    // Deep-copy + rewrite before locking; pure work, keeps the
    // serialized section short. The copy is what the worker uses, so
    // the caller's argv (freed by the engine/Swift after we return)
    // can never dangle under an abandoned worker.
    int run_argc = 0;
    char **run_argv = nexus_ffmpeg_rewrite_argv(argc, argv, &run_argc);
    if (run_argv == NULL) {
        nexus_ffmpeg_write_fd(stderr_fd,
                              "ffmpeg: 内存不足。(out of memory)\n");
        return 1;
    }

    // Serialize. trylock-poll instead of a blocking lock so a run
    // queued behind one that gets abandoned (poison set, mutex never
    // released) fails fast instead of waiting forever. Queueing behind
    // a healthy run is unbounded by design — that run is itself capped
    // at the 290 s deadline, and guest commands are serial in practice.
    for (;;) {
        if (atomic_load_explicit(&nexus_ffmpeg_poisoned,
                                 memory_order_acquire)) {
            nexus_ffmpeg_free_argv(run_argv, run_argc);
            nexus_ffmpeg_write_fd(stderr_fd,
                                  nexus_ffmpeg_poisoned_message);
            return 1;
        }
        int lock_err = pthread_mutex_trylock(&nexus_ffmpeg_mutex);
        if (lock_err == 0) {
            break;
        }
        if (lock_err != EBUSY) {
            nexus_ffmpeg_free_argv(run_argv, run_argc);
            nexus_ffmpeg_write_fd(stderr_fd,
                                  "ffmpeg: 内部错误（加锁失败）。"
                                  "(internal error: lock failed)\n");
            return 1;
        }
        nexus_ffmpeg_sleep_ms(nexus_ffmpeg_poll_ms);
    }

    // From here the mutex is held. Every exit path below either unlocks
    // it (normal completion, setup failure) or deliberately leaks it
    // (abandon). No other path may return.

    nexus_ffmpeg_ctx *ctx = calloc(1, sizeof(nexus_ffmpeg_ctx));
    // A missing stdout/stderr fd (engine should always pass both) goes
    // to /dev/null rather than failing the run; stdin -1 is the normal
    // "no guest stdin" case and stays -1 for the worker to handle.
    int stdout_dup = stdout_fd >= 0 ? nexus_ffmpeg_dup_fd(stdout_fd)
                                    : open("/dev/null", O_WRONLY);
    int stderr_dup = stderr_fd >= 0 ? nexus_ffmpeg_dup_fd(stderr_fd)
                                    : open("/dev/null", O_WRONLY);
    int stdin_dup = stdin_fd >= 0 ? nexus_ffmpeg_dup_fd(stdin_fd) : -1;
    bool setup_ok = ctx != NULL && stdout_dup >= 0 && stderr_dup >= 0 &&
                    (stdin_fd < 0 || stdin_dup >= 0);
    if (!setup_ok) {
        if (stdout_dup >= 0) {
            close(stdout_dup);
        }
        if (stderr_dup >= 0) {
            close(stderr_dup);
        }
        if (stdin_dup >= 0) {
            close(stdin_dup);
        }
        free(ctx);
        nexus_ffmpeg_free_argv(run_argv, run_argc);
        pthread_mutex_unlock(&nexus_ffmpeg_mutex);
        nexus_ffmpeg_write_fd(stderr_fd,
                              "ffmpeg: 无法准备输入输出管道。"
                              "(failed to prepare stdio pipes)\n");
        return 1;
    }

    ctx->argc = run_argc;
    ctx->argv = run_argv;
    ctx->stdin_fd = stdin_dup;
    ctx->stdout_fd = stdout_dup;
    ctx->stderr_fd = stderr_dup;
    ctx->result = 1;
    atomic_init(&ctx->refcount, 2); // waiter + worker
    atomic_init(&ctx->done, false);

    // Fresh fftools state, then arm the abort flag. Clearing abort
    // before marking the run active means a signal racing setup is
    // ignored rather than killing a run that has not started; the
    // deadline still bounds it.
    nexus_ffmpeg_reset_globals();
    atomic_store_explicit(&nexus_ffmpeg_abort_requested, false,
                          memory_order_release);
    atomic_store_explicit(&nexus_ffmpeg_run_active, true,
                          memory_order_release);

    pthread_t worker_thread = NULL; // pthread_t is a pointer on Darwin
    bool spawned = false;
    pthread_attr_t attr;
    if (pthread_attr_init(&attr) == 0) {
        pthread_attr_setstacksize(&attr, nexus_ffmpeg_stack_bytes);
        spawned = pthread_create(&worker_thread, &attr,
                                 nexus_ffmpeg_worker, ctx) == 0;
        pthread_attr_destroy(&attr);
    }
    if (!spawned) {
        // Inline fallback: same worker body on the guest task thread.
        // The thread-local stdio fds are set and cleared on this thread,
        // so output still lands in the guest pipes, but there is no
        // wait loop — abort and the deadline cannot preempt this run,
        // and it spends the guest thread's stack instead of 8 MB.
        // pthread_create failure here means the process is already in
        // trouble; finishing the command beats failing it outright.
        NSLog(@"[ISH] ffmpeg worker thread creation failed; "
              @"running inline (abort/deadline unavailable)");
        nexus_ffmpeg_worker(ctx);
    }

    // Wait loop. Completion wins over a simultaneous abort/deadline:
    // if ffmpeg finished on its own, its real exit code is the answer.
    double started = nexus_ffmpeg_monotonic_seconds();
    const char *abandon_message = NULL;
    if (spawned) {
        for (;;) {
            if (atomic_load_explicit(&ctx->done, memory_order_acquire)) {
                break;
            }
            if (atomic_load_explicit(&nexus_ffmpeg_abort_requested,
                                     memory_order_acquire)) {
                abandon_message =
                    "ffmpeg: 已按请求中止，后台转码线程已被放弃；ffmpeg "
                    "在本次应用运行期间不可再用，请重启应用。"
                    "(ffmpeg aborted on request; the worker thread was "
                    "abandoned and ffmpeg is unavailable until the app "
                    "restarts.)\n";
                break;
            }
            if (nexus_ffmpeg_monotonic_seconds() - started >=
                nexus_ffmpeg_deadline_seconds) {
                abandon_message =
                    "ffmpeg: 运行超过 290 秒上限，后台转码线程已被放弃；"
                    "ffmpeg 在本次应用运行期间不可再用，请重启应用。"
                    "(ffmpeg exceeded the 290 s limit; the worker "
                    "thread was abandoned and ffmpeg is unavailable "
                    "until the app restarts.)\n";
                break;
            }
            nexus_ffmpeg_sleep_ms(nexus_ffmpeg_poll_ms);
        }
    }

    if (abandon_message != NULL) {
        // Abandon: poison first so queued/later runs fail fast, detach
        // the worker (it keeps the context, argv copy, dup()ed fds and
        // the fftools globals until ffmpeg_main returns on its own),
        // and deliberately do NOT unlock the mutex — unlocking would
        // let a later run reset fftools globals under the abandoned
        // worker. run_active and the abort flag stay set for the same
        // reason. The message goes to the caller's stderr fd; the
        // worker may still write progress to its dup of the same pipe,
        // so interleaving after this line is possible and harmless.
        atomic_store_explicit(&nexus_ffmpeg_poisoned, true,
                              memory_order_release);
        pthread_detach(worker_thread);
        nexus_ffmpeg_write_fd(stderr_fd, abandon_message);
        nexus_ffmpeg_ctx_release(ctx); // drop the waiter's reference
        return 1;
    }

    // Normal completion (or the inline fallback, where done is already
    // set). Join before touching shared state so the worker's cleanup —
    // signal-handler and fd 0 restore — cannot race the next run's
    // setup. The worker has already dropped its context reference.
    if (spawned) {
        pthread_join(worker_thread, NULL);
    }
    int result = ctx->result;
    atomic_store_explicit(&nexus_ffmpeg_run_active, false,
                          memory_order_release);
    atomic_store_explicit(&nexus_ffmpeg_abort_requested, false,
                          memory_order_release);
    nexus_ffmpeg_ctx_release(ctx); // drop the waiter's reference
    pthread_mutex_unlock(&nexus_ffmpeg_mutex);
    return result;
}
