# Phase 1 staging tree — what this is

Complete files (not diffs) mirroring repo paths in `dvv001/nexusai-ios`,
ready to push. Nothing here has been pushed or compiled; CI + on-device
run are the judges. Goal: agent runs shell commands in an embedded
Alpine sandbox; acceptance = `python3 -c` and `curl` evidence blocks
on the user's iPhone 12 (iOS 27.2.1).

Glue code is original, written from the engine headers
(`deps/ish/kernel/*.h`, `fs/*.h`) and the mechanism documented in
`../phase1-openminis-glue-study.md`. No Minis app source reproduced.
Engine linking is GPLv3, user-accepted for personal sideload.

## Files

| Path | Lines | New/changed | What |
|---|---|---|---|
| `NexusAI/ISHKernelBridge.h` | 70 | new | Only interface Swift sees: `ISHShellResult`, `ISHKernelBridge` (boot + blocking execute). |
| `NexusAI/ISHKernelBridge.m` | 964 | new | Kernel boot sequence, executor (pipes + adhoc fds), exit registry, timeout/kill, zombie reaping, DNS bind, RootfsPatch overlay, crash/die guards, anon memory cap. Phase-2 offload registration point left empty at end of boot. |
| `NexusAI/ISHSandbox.swift` | 211 | new | Singleton facade: lazy boot on first exec, serial FIFO queue, timeout clamp 1–300 s (default 60 at bridge), 256 KB/stream byte cap, model-visible char truncation (stdout 6000 / stderr 2000, head+tail), sticky boot failure. |
| `NexusAI/ISHRootfsManager.swift` | 447 | new | Documents/alpine-rootfs install: `.arch` + `.rootfs-version` tags (version written last = commit marker), discard with move-aside fallback, original minimal ZIP reader (stored/deflate via Compression framework). |
| `NexusAI/NexusAI-Bridging-Header.h` | 8 | new | Imports only `ISHKernelBridge.h`; engine headers never reach Swift. |
| `NexusAI/NativeBridge.swift` | 349 | changed | `("shell","exec")` dispatch + `shellExec` handler; header contract updated. Non-zero exit = `ok:true` data; only install/boot failures `replyFail`. Timeout clamped 1–300 natively. |
| `NexusAI/WebApp/js/native.js` | 146 | changed | One `shell_exec` TOOLS entry. Description 116 chars (≤120 truncation limit) carrying calling convention + example; status line mentions 沙盒 shell. No engine.js/transport.js changes. |
| `project.yml` | 78 | changed | vendor/ish link settings (`-lish_emu -lish -lfakefs -force_load libish_aot.a -lsqlite3 -lresolv -framework SystemConfiguration`), header paths ×2, `ISH_INTERNAL=1 GUEST_ARM64=1`, bridging header, resources (alpine-rootfs.zip + RootfsPatch.bundle folder; libvdso excluded — incbin), version 1.2 (12). |
| `.github/workflows/build.yml` | 174 | changed | Option A: macos-26, pinned OpenMinis checkout, cache block byte-identical to build-ish-deps.yml (shared cache), deps build on miss, stage `vendor/ish/`, verify payloads in IPA via grep, existing xcodegen/unsigned-IPA steps and `NexusAI-ipa` artifact kept. |

## Design decisions

- **Serial, short, capped.** One command at a time, default 60 s timeout
  (max 300), 256 KB/stream hard byte cap with drain-and-discard, then
  char truncation for the model. Minis runs concurrent commands with
  300/900 s timeouts and unbounded buffers; on a 4 GB iPhone 12 sharing
  one jetsam budget with WKWebView, that is how the app dies.
- **Lazy boot, sticky failure.** Install+boot on first `shell_exec`, on
  the serial queue (never main thread — Minis blocks main; we don't).
  Boot is irreversible; any install/boot failure is remembered for the
  process and every later call fails fast with a restart-the-app message.
- **Command shape.** `/bin/sh` fed a stdin script:
  `cd /root` + stdin→/dev/null subshell + command. Avoids argv limits,
  fixes cwd (guest processes start at `/`), prevents downstream readers
  hanging on the script pipe. No PTY: stdout/stderr stay separate,
  no echo/line discipline. Consequence: guest stdio is a pipe, so
  programs full-buffer — `python3 -c` output arrives at exit; use
  `python3 -u` for streaming.
- **Timeout discipline.** Finalize first (partial output returns
  promptly), kill process group async (SIGTERM → 200 ms → SIGKILL,
  pgid + descendant double match). Single-finalize guard across
  exit/timeout/launch-failure races. Context registered BEFORE
  `task_start`, and `task_start`'s return is checked — both fix known
  Minis flaws. Launch-failure task teardown mirrors reap cleanup
  instead of leaking the pid slot.
- **Zombie reaping.** PID 1 never wait()s by itself, so every command
  would leave a zombie leader. After each finalize we reap as PID 1
  (TLS current-swap + `do_wait(WNOHANG|WEXITED)` loop, hand-declared —
  it has no header). Orphaned grandchildren reparented to init get
  reaped too.
- **Guards.** `die_handler` parks guest threads instead of aborting the
  app (host-thread die still aborts visibly). Crash handler parks
  faulting guest threads; we have no JIT trampoline symbols in the
  copied headers, so park-and-timeout is the recovery. Anon memory cap
  = 80% of `os_proc_available_memory()` divided by HOST page size
  (engine counts host pages; guest-page math authorizes 4× — see
  `kernel/mm.h`).
- **DNS from system resolver** at every boot, bind-mounted over
  `/etc/resolv.conf`; public-resolver fallback only if system reports
  none. Rootfs seed DNS (Google) is unreliable from mainland networks.
  Mid-session network-change refresh is phase 2.
- **Rootfs versioning.** `.rootfs-version` = `alpine-3.21.0-ish-0fd17a1-v1`.
  Mismatch ⇒ full re-extract and guest data WIPE (apk installs, /root).
  Deliberate phase-1 simplicity; data-preserving upgrade is phase 3.
  Bump the tag whenever the bundled rootfs changes.
- **Overlay marker honesty.** RootfsPatch version marker written only
  if every file landed (Minis writes it unconditionally); partial
  failure retries next boot.
- **No offloads, no governor, no fork guard in phase 1.** Registration
  point is marked at end of boot. Background = guest frozen with app
  (short-command design). Fork-bomb/jetsam protection beyond anon cap
  is phase 2/3.

## Known risks / unverified

1. **Nothing compiled.** No Xcode on this machine. Swift/ObjC reviewed
   by eye against verified header signatures; first CI build is the
   compile test. Likely friction points: `res_getservers` /
   `union res_sockaddr_union` availability in iOS resolv.h;
   XcodeGen `type: folder` + `buildPhase: resources` combination for
   RootfsPatch.bundle; OTHER_LDFLAGS list syntax.
2. **iOS 27.2.1 forward-compat** of the engine is unproven (upstream
   material is iOS 26-era). First on-device `shell_exec` is the test.
3. **RootfsPatch.bundle copy** into .app must be evidence-checked in
   first IPA (build.yml greps the IPA listing; boot logs if missing).
4. **Launch-failure teardown** (`nexus_teardown_unstarted_task`) is
   original and unexercised — it runs only if /bin/sh exec or thread
   start fails. If it is wrong, it crashes on a path that should never
   happen; the alternative (Minis) leaks the task.
5. **Reap-by-current-swap** assumes do_wait is safe from a non-PID-1
   host thread with TLS swapped. Reasoned from source (pids_lock
   discipline, hook-before-zombie ordering), not run-verified.
6. **Crash-handler parking** can leak a guest thread holding engine
   locks; command still times out and finalizes, but later commands
   could wedge. Better than app death; revisit if it ever fires.
7. **Guest stdio fstat/isatty**: adhoc fds carry zeroed stat (engine
   default). Programs checking isatty see non-tty (expected); fstat
   mode 0 might confuse rare tools.
8. **Rootfs branding**: prepare script bakes Minis motd/PS1 into the
   guest. Cosmetic; fix by patching the prepare step or overlay in a
   later phase (changing rootfs ⇒ bump `.rootfs-version` ⇒ guest wipe,
   so batch it with a real rootfs change).
9. **Web-core limits**: `MCP_RUN_CALL_LIMIT = 5`/run across all servers
   and `MCP_RESULT_CAP = 8000` chars will throttle shell-heavy
   workflows (e.g. apk add + python + curl in one run). Raising is a
   web-core decision after acceptance testing.
10. **apk first-run**: rootfs is bare Alpine — `python3`/`curl` need a
    one-time `apk add` on device (persisted in Documents rootfs).
    Alpine CDN reachability/speed from Shenzhen untested; mirror
    fallback (e.g. TUNA) if slow. Acceptance sequence should do the
    apk add as its own evidence block first.
11. **Simulator builds will fail to link** (device-arm64 libs only).
    CI builds iphoneos only; local Xcode simulator runs are not a
    supported path.

## Push / apply order

Workflow file goes through the repo owner's GitHub login (browser);
everything else is ordinary push-files/Contents API. Order matters
only in that build.yml triggers on every push — push code first,
workflow last, so intermediate IPA builds don't fail on missing
vendor/ish (old build.yml + new project.yml would fail: project.yml
references vendor/ish that old workflow never stages; new build.yml +
old code builds fine but wastes a deps build).

1. `NexusAI/ISHKernelBridge.h`, `NexusAI/ISHKernelBridge.m`,
   `NexusAI/ISHSandbox.swift`, `NexusAI/ISHRootfsManager.swift`,
   `NexusAI/NexusAI-Bridging-Header.h` (new files)
2. `NexusAI/NativeBridge.swift`, `NexusAI/WebApp/js/native.js`,
   `project.yml` (changed files)
3. `.github/workflows/build.yml` (owner-login browser route) — this
   push triggers the first full build. Watch: deps cache hit/miss,
   compile errors in glue, IPA payload grep evidence.
4. Download `NexusAI-ipa` artifact, AltStore install (build 12),
   acceptance on device: `shell_exec` `uname -a` → `apk add --no-cache
   python3 curl` → `python3 -c "print(1+1)"` → `curl -I https://example.com`,
   evidence blocks each step.

---

# Phase 2, item 1: apple-weather (build 13)

Status: code in staging, NOT pushed. Phase 1 verified on device
(build 12: uname/apk/curl evidence, 2026-12-11).

## Entitlement verification result (apple-weather)

WeatherKit requires paid Apple Developer Program membership with the
WeatherKit capability enabled on the App ID, and the entitlement in the
provisioning profile. The user sideloads with a free profile, which
cannot carry it — WeatherKit is therefore unavailable, full stop (not a
code problem). Equivalent route implemented instead: CoreLocation
(when-in-use, no entitlement) + Open-Meteo forecast/geocoding APIs
(keyless). User-visible capability is the same (no place name needed,
current/hourly/daily/report, JSON fields); data source differs, and
the differences are stated in-band (see below), never silently faked.

## Files changed

| File | Change |
|---|---|
| `NexusAI/ISHWeatherCommand.swift` | NEW (~900 lines). Whole command: arg parsing, location, geocoding, Open-Meteo fetch, Minis-shaped JSON, help text. `@objc` entry called from the bridge. |
| `NexusAI/ISHKernelBridge.m` | Offload registration at boot step 7 (reserved point): `nexus_register_offload_commands()` registers `apple-weather` + writes guest stub `/usr/local/bin/apple-weather` through the VFS. Handler shim copies argv to NSStrings, calls Swift. Includes `ish/kernel/native_offload.h` + generated `NexusAI-Swift.h`. |
| `project.yml` | `NSLocationWhenInUseUsageDescription` (Chinese), version 1.3 / build 13, explicit `-framework CoreLocation`. No entitlements added. |
| `NexusAI/WebApp/js/native.js` | shell_exec description now hints `apple-weather` (113 chars, limit 120; convention + example kept, example is now the weather call itself). |

## CLI / output contract (mirrors Minis)

- Subcommands `current` (default), `hourly`, `minute`, `daily`,
  `alerts`, `report`; flags `--help/-h` (help → stderr, exit 0),
  `--compact`, `-q/--quiet` (data/error only), `--lat/--lng`,
  `--hours` (24), `--days` (7), `--minutes` (60).
- Extension beyond Minis: place name, positional (`apple-weather 深圳`,
  `apple-weather daily 深圳`) or `--place <name>`, resolved via
  Open-Meteo geocoding (language=zh). Precedence: --lat/--lng > place >
  device location.
- Envelope `{ok,tool,action,data,timestamp}` / error
  `{ok:false,tool,action,error:{code,message},timestamp}` on stdout.
  Exit codes 0/1/2/3/4 = success/error/invalid_args/auth_denied/
  not_available; error code strings match Minis conventions.
- Field names follow Minis' WeatherOffloadBridge (temperature_c,
  apparent_temperature_c, humidity 0-1, wind_speed_kmh, wind_direction
  compass string, pressure_hpa, uv_index, visibility_km, dew_point_c,
  cloud_cover 0-1, is_daylight, hourly temp_c/precip_chance/
  precip_amount_mm, daily high_c/low_c/...). Extras: condition_code
  (WMO), location_name/region when known, timezone, observed_at,
  source:"open-meteo", current.summary_zh (ready-to-relay Chinese
  one-liner), wind_gust_kmh, sunrise/sunset on daily.
- Honest source differences: `alerts` returns available:false + reason
  (Open-Meteo has no government alerts; empty list must not read as
  "no alerts"); `minute` uses minutely_15 data with
  interval_minutes:15 stated per entry (no fabricated per-minute rows).

## Threading / timeout design

Handler runs synchronously on the guest task thread (engine contract);
guest signals cannot kill it, so all waits are bounded: 25 s total
deadline; location ≤15 s (leaving ≥6 s for fetch), geocode/forecast
URLSession timeouts derived from remaining budget, reverse-geocode
≤3 s best-effort. CLLocationManager is created on the main queue,
guest thread semaphore-waits; authorization changes resume the flow
via didChangeAuthorization (better than Minis' fixed 2 s delay).
Denied/restricted → exit 3 with Chinese guidance. The last waiter is
retained statically so a late delegate callback after timeout cannot
land on a deallocated object. Main thread is never blocked.

## Risks / unverified

1. **First-use permission prompt timing**: first `apple-weather` with
   no place/coords pops the iOS location prompt while the agent waits
   (≤15 s). If the user is slow to tap Allow, the command returns
   not_available/timeout and must be re-run (second run is fast).
   Acceptance should do one bare `apple-weather` with phone in hand.
2. **CLLocationManager from guest-thread pattern** is the same shape
   Minis ships, but our authorization-resume variant is unrun code.
3. **`NexusAI-Swift.h` generated-header name** assumes module name =
   product name NexusAI (standard; CI will confirm). ObjC selector
   `runWithArguments:stdoutFd:stderrFd:` derived from Swift signature.
4. **Open-Meteo reachability from Shenzhen** untested (api.open-meteo.com
   + geocoding-api.open-meteo.com). Alpine CDN worked on device;
   Open-Meteo is a different host — acceptance covers it. No key, no
   quota issue at personal scale.
5. **minutely_15 precipitation_probability** field existence assumed;
   code tolerates its absence (entries just omit precip_chance).
6. **Reverse geocode** (CLGeocoder) may return English or nil in some
   regions; non-fatal either way, location_name simply absent.
7. Swift not compiled locally (no Xcode here); YAML + JS validated.
   CI + device are the judges.

## Push / acceptance (build 13)

Push the 4 changed/new files in one commit (workflow unchanged; the
push triggers Build IPA). Then AltStore-install build 13 and accept on
device, evidence blocks each step:
1. `apple-weather --help` (help on stderr, exit 0)
2. `apple-weather` bare — tap Allow on the location prompt; expect
   ok:true, Shenzhen-area coords, summary_zh. This is the headline
   no-place-name check.
3. `apple-weather 深圳` and `apple-weather daily --days 3 --compact -q`
4. `apple-weather report` sanity (current+hourly+daily present)

---

# Batch A — native offload commands + workspace (full wave, 2026-12-11)

User decision: implement ALL batches first, then one unified push+build.
Version stays 1.3/13 in staging; main agent bumps once at packaging.
apple-weather (build 13, device-verified) is the pattern; shared plumbing
in new `ISHOffloadSupport.swift` (envelope/parse/preamble/fail/awaitValue/
guest-path translation). Registration: macro-generated handlers + table in
`ISHKernelBridge.m` — 17 canonical commands + 5 Minis aliases = 22 of 32
registry slots.

## Commands (all: --help stderr exit 0, --compact/-q, exits 0/1/2/3/4,
## hard deadlines, summary_zh, honest errors)

| Command | CLI summary |
|---|---|
| apple-calendar | today / list --days/--from/--to / create --title --start [--end --location --notes --all-day --calendar] / delete --id / calendars |
| apple-reminders | list [--all --list --limit] / create --title [--due --notes --list --priority] / complete --id / delete --id / lists |
| apple-contacts | search <query> / list / get --id, --limit; read-only |
| apple-speak | <text...> [--lang --rate --wait]; stop / status |
| apple-listen (=apple-speech) | [--seconds 1-30] [--lang]; mic STT, on-device when supported |
| apple-vision | ocr / classify / barcode <guest-path> [--limit] |
| apple-clipboard | get / set <text> / clear |
| apple-photos | list [--limit] / export --id [--name] / latest → /var/nexus |
| apple-location | [current] [--accuracy]; best fix + reverse geocode |
| apple-maps | search <q> [--near] / geocode / reverse --lat --lng / directions --from --to [--mode] |
| apple-music (=apple-player/=apple-media) | now / play / pause / toggle / next / previous / search <q> / play --id; catalog = honest unavailable |
| apple-alarm | set --at/--in-minutes/--in-seconds/--time [--title] / list / cancel --id / cancel-all; notification-based, labelled (no AlarmKit) |
| apple-bluetooth | state / scan [--seconds]; read-only |
| apple-health (=apple-healthkit) | summary / steps --days / sleep --days / heart-rate --limit |
| apple-home (=apple-homekit) | list / get --id / set --id --on\|--off |
| apple-nfc | read [--seconds]; NDEF records |

## Workspace

Boot step 5b bind-mounts host `Documents/workspace` → guest `/var/nexus`
and `/root/workspace`; external folder (security-scoped bookmark,
UserDefaults `nexus.externalFolderBookmark`) → `/var/external`, picked via
new bridge actions `workspace/pickFolder` + `workspace/folderStatus` and
native.js tools `workspace_pick_folder` / `workspace_status`. Bind takes
effect next boot if kernel already running (reported in reply).
shell_exec description updated (110 chars) to hint apple-* + --help.

## Entitlement verdicts (free-profile sideload; NO entitlements added —
## adding them would break free signing)

- HealthKit (`com.apple.developer.healthkit`), HomeKit
  (`com.apple.developer.homekit`), NFC
  (`com.apple.developer.nfc.readersession.formats`): all need paid
  developer account. Code compiles, checks availability, exits 3 with
  Chinese explanation; never fakes data (health no-data is explicit
  has_data:false). Data paths work only under paid signing.
- Everything else (EventKit, Contacts, Speech, Vision, Photos,
  CoreLocation/MapKit, MediaPlayer library, CoreBluetooth, clipboard,
  notifications, document picker/bookmarks): no entitlement needed,
  works on free profile with usage strings (all added in project.yml).
- MusicKit catalog: entitlement+subscription; library playback only.

## Risks / unverified (no Xcode locally; CI + device are judges)

1. Directory bind mount + same host dir bound twice: engine-proven only
   for single file (resolv.conf). Device check: write guest /var/nexus,
   verify Documents/workspace + /root/workspace, and reverse.
2. Swift uncompiled: highest-risk spots — awaitValue generic inference,
   EKAuthorizationStatus .writeOnly reference (fix if error:
   rawValue == 4), Photos info-dict keys, DispatchQueue.main.sync
   generic, bookmark resolution options, HealthKit auth error shape
   without entitlement, HomeKit first-callback empty-homes race.
3. Permission prompts fire while agent waits (bounded); first use of
   each command may time out if user taps slowly — rerun is fast.
4. apple-listen: prompt time compresses record window; apple-vision
   perform() uninterruptible (4096px cap is the real bound);
   apple-clipboard cross-app read may show paste-confirmation;
   apple-alarm silent under mute/DND (labelled, not a clock alarm).
5. Document picker presentation from WebView host (top-VC walk) —
   verify no modal conflict on device.

## Acceptance commands (one evidence command per item)

apple-calendar today · apple-reminders list · apple-contacts list --limit 3
· apple-speak 你好，这是测试 · apple-listen --seconds 3 (speak) ·
apple-photos latest then apple-vision ocr /var/nexus/<exported> ·
apple-clipboard set 测试123 && apple-clipboard get · apple-location ·
apple-maps search 咖啡 --limit 3 · apple-music now ·
apple-alarm set --in-minutes 2 --title 测试 then apple-alarm list ·
apple-bluetooth state · apple-health summary (expect honest exit 3 on
free signing) · apple-home list (same) · apple-nfc read --seconds 5
(same) · echo hi > /var/nexus/probe.txt && cat /root/workspace/probe.txt

---

# Batch B — ffmpeg + network drives + upstream proxy (full wave, 2026-12-11)

Version stays 1.3/13; staging only. Registry now 25/32
(+ffmpeg, apple-drive, nexus-proxy).

## Build-chain evidence (pinned OpenMinis checkout, read-only study)

- FFmpeg: `deps/build_lame.sh` (LAME 3.100 static, vendored source) then
  `deps/build_ffmpeg.sh` (FFmpeg 6.1.2, LGPL config — no --enable-gpl/
  nonfree, hence no libx264/x265; VideoToolbox hwaccels, libmp3lame,
  protocol whitelist file/pipe/http/https/hls/tcp/tls). Outputs 7 dynamic
  frameworks/xcframeworks (umbrella FFmpeg + libavcodec/avformat/avutil/
  avfilter/swresample/swscale), ad-hoc signed by script, embedded +
  CodeSignOnCopy in app (LGPL relinking shape). fftools compiled into
  umbrella: `ffmpeg_main` + `ffmpeg_reset_statics` (patch 0001) + thread-
  local stdio/av_log redirect (noff_* symbols). No ffprobe anywhere
  upstream (policy name only) — not registered here either; guest
  `apk add ffmpeg` ffprobe still works. Downloads (ffmpeg.org tarball)
  have no checksum upstream. Metal Toolchain absent => yadif_videotoolbox
  silently dropped (accepted, CI warns); LAME absent => MP3 silently
  dropped (CI asserts mp3lame symbol via nm, loud failure).
- rclone: `deps/build_rclone_ios.sh`, Go 1.25.5 c-archive (NOT gomobile),
  ONE archive carrying rclone v1.75.0 + tsnet (Tailscale) + nethub +
  netfs (two Go runtimes cannot link). Backends linked: local/ftp/s3/
  sftp/smb/webdav only. Static XCFramework, no signing/entitlement issue;
  tsnet needs no NetworkExtension/VPN entitlement (free-profile safe).
  ~18MB raw Go-runtime floor; IPA increment to measure on first build.
- CI draft: `ci/build.yml` (full replacement build.yml; main agent applies
  via browser route at packaging). Adds media-deps cache (frameworks +
  lame-build, exact key on scripts/go.mod/go.sum/patch), setup-go 1.25.5
  with module cache, lame->ffmpeg->rclone build on miss, nm symbol
  assertions, stage vendor/ffmpeg + vendor/rclone, IPA grep for embedded
  FFmpeg frameworks. Cold build is the long pole (docs budget 30-60min
  for ALL deps on a dev Mac; GH runner TBD, timeout already 120min).

## ffmpeg command

Passthrough CLI (no JSON envelope, Minis parity); `--help` first-arg =
NexusAI help on stderr exit 0. Handler (ISHFFmpegBridge.m): mutex-
serialized, 8MB-stack pthread, argv deep-copy + LGPL rewrite
(libx264->h264_videotoolbox, libx265->hevc_videotoolbox, -crf->-b:v,
strip preset/tune/profile/q/pass), globals reset before each run
(ffmpeg_reset_statics + extern counters/options, pinned to 6.1.2),
noff thread-local stdio + av_log redirect, stdin /dev/null, signal
save/restore, abort callback (guest kill) + 290s deadline ->
abandon+poison (later runs fail fast until app restart; mutex never
unlocked). No guest stub (generic name; stub would shadow apk ffmpeg).
Paths: whole-arg absolute guest paths engine-translated; use /var/nexus
for media exchange. Stub-harness tested on host (rewrite/abort/poison).

## apple-drive (network drives)

librclone JSON-RPC via ISHGoBridge.h hand declarations (signatures
verified against clone Go exports). Remotes: non-secret JSON in
UserDefaults `nexus.drive.remotes`, secrets Keychain
`com.example.nexusai.drive` (WhenUnlockedThisDeviceOnly); rclone config
ephemeral in tmp, rebuilt in memory (obscure passwords, s3 secret raw,
SMB user:"" explicit, no share). Subcommands: remotes/add/remove/test/
ls/stat/get/put/mkdir/delete/pull/push. pull/push mirror-sync with
/var/nexus/drives/<name> (deletes extras on target — stated in help).
NOT a FUSE/kernel mount: Minis netfs Go layer exists upstream but the
iSH kernel netfs filesystem + host-callback table are NOT in the pinned
clone (deps/ish/fs has no netfs), so true guest mount = separate kernel
project; sync-folder + get/put is the honest equivalent shipped here.
Protocols: webdav/sftp/smb/ftp/s3 (s3 covers COS/OSS/R2/MinIO...).
InsecureSkipVerify is rclone-global, not per-remote (stated in help).
Passwords via argv land in agent transcript (warned in summary/help).

## nexus-proxy (upstream proxy + Tailscale)

nethub local entry (127.0.0.1 SOCKS5 + HTTP front, per-process random
password, username = policy tag) via MinisNetConfigure; settings
UserDefaults `network.settings.v1`, passwords Keychain
`com.example.nexusai.network.proxy`. Subcommands: status/set/remove/
route/test/off + tailscale start/status/stop (tsnet, state
Documents/tsnet). Guest env injection in ISHKernelBridge
nexus_default_environment: ALL_PROXY socks5h + HTTP(S)_PROXY + NO_PROXY
only when shell route != direct and entry listening; unconfigured =
zero behaviour change. rclone backup route: HTTPProxy (webdav/s3) +
MinisRcloneSetSocks (sftp/ftp); SMB always direct. Limits stated in
help: env vars only cover proxy-aware programs (apk/curl/python/git),
no transparent TCP forwarding (kernel xnet hook not in pin), no UDP.

## Risks / unverified (CI + device are judges)

1. fftools extern globals list unverified vs umbrella symbol table —
   link fails loudly if a symbol is absent; drop lines per nm output.
2. XcodeGen `dependencies: framework/embed/codeSign` syntax for
   xcframeworks unproven in this project; first xcodegen run judges.
3. AltStore re-signing 7 nested FFmpeg frameworks: expected fine
   (no app-ID slots consumed), unproven until install.
4. rclone RPC param/item shapes (config/create parameters, obscure
   return key, list item keys, options HTTPProxy/InsecureSkipVerify)
   per upstream conventions, not device-verified.
5. Go c-archive + iSH + FFmpeg in one process: memory/jetsam on 4GB
   iPhone 12; serial executor + caps are the mitigation,压测 on device.
6. Cold CI time for FFmpeg+rclone unknown; cache key exactness means
   any script/pin change pays it again.

## Acceptance commands

ffmpeg -version · ffmpeg -y -f lavfi -i sine=frequency=440:duration=2
/var/nexus/tone.mp3 (MP3 encoder evidence) · ffmpeg --help ·
apple-drive add --name nas --type webdav --url http://<host>:<port>/dav
--user <u> --pass <p> then apple-drive test --name nas ·
apple-drive ls --name nas · apple-drive pull --name nas &&
ls /var/nexus/drives/nas · nexus-proxy status ·
nexus-proxy set --id p1 --type socks5 --host <h> --port <n> &&
nexus-proxy test --id p1 · nexus-proxy route --shell proxy:p1 then
curl -I https://example.com (via proxy) · nexus-proxy off

---

# Batch C — local browser automation (full wave, 2026-12-11)

Version stays 1.3/13; staging only. Registry now 26/32
(+minis-browser-use). Complements Kitesurf/Cloudflare remote
browsing; this is the on-device WKWebView browser.

## What shipped

- `ISHBrowserManager.swift`: main-queue tab pool, cap 5 tabs
  (jetsam guard vs sandbox co-running on 4 GB), persistent
  `WKWebsiteDataStore.default()` — cookies/localStorage survive
  restarts, manual logins stay logged in for the agent (Minis
  behaviour). Web views park in an offscreen alpha-0 container on
  the key window when UI is hidden, so JS/layout/takeSnapshot work
  headlessly. target=_blank routes to a new tab (cap permitting);
  JS alert/confirm/prompt auto-dismissed so pages never wedge.
- `ISHBrowserView.swift`: full-screen takeover UI — address bar
  (URL or Bing search), back/forward/reload-stop, progress bar,
  tab sheet (switch/new/close, cap message), 完成 hands control
  back; web views return offscreen, nothing torn down. Agent
  actions reflect live (same WKWebView instances).
- `ISHBrowserCommand.swift`: `minis-browser-use` offload, Minis CLI
  surface (`<action> --flag value` or `--json '<obj>'`, envelope,
  --compact/-q, help on stderr, exit 0/1/2/3/4). Actions:
  navigate/open, back/forward/reload, snapshot (interactive
  elements with e1.. refs), click (selector/ref/coords), type/fill
  (native value setter + input/change events, --submit), hover,
  get_text/extract (--html), get_readable, get_page_info,
  get_backbone, find_elements (refs), scroll, scroll_and_collect,
  execute_js (return-value, 20k cap), wait/wait_for_dom_stable
  (poll readyState+DOM length), screenshot (PNG to
  /var/nexus/browser/, --full-page grows offscreen view capped
  12000pt, --with-base64 opt-in), fetch (download to same dir),
  new_tab/close_tab/switch_tab/list_tabs/status, get_cookies
  (keywords/fuzzy), set_cookies (JSON array or Netscape
  cookies.txt, --cookies-file under /var/nexus), set_user_agent
  (mobile_safari/desktop_safari/custom, per-tab), set_viewport
  (--width/--height/--reset). NexusAI additions: show/hide
  (present/dismiss takeover UI), snapshot refs.
- Bridge: NativeBridge api `browser` show/hide/status; native.js
  tool `browser_show`; shell_exec description updated (119 chars,
  counted) to name minis-browser-use. project.yml links WebKit
  explicitly; no entitlement/usage string needed.
- Deadlines: navigate/fetch/scroll_and_collect 75 s, screenshot
  50 s, others 35 s (handler blocks guest thread; shell_exec
  default 60 s — chains need bigger timeoutSeconds, stated in
  help). Navigation timeout reports current URL, load not killed.

## Risks / unverified (CI + device are judges)

1. Offscreen-container rendering: takeSnapshot/layout while alpha-0
   in key window is the standard trick but unproven in this app;
   if screenshots come back blank, fallback is presenting the UI
   or snapshot after brief show. Full-page only when UI hidden.
2. Snapshot refs are DOM attributes: page navigation/re-render
   invalidates them; click/type error honestly ("先 snapshot").
3. execute_js is intentionally powerful (agent automation); it
   runs in page context with the user's logged-in session — same
   trust model as Minis, stated here so it is a decision, not an
   accident.
4. Memory: 5 WebContent processes + iSH + FFmpeg/rclone in one
   process tree on iPhone 12 — cap is the mitigation,压测 needed.
5. Cookie values returned by get_cookies land in agent transcript
   (Minis parity); keywords filter is the scoping tool.

## Acceptance commands

minis-browser-use --help · minis-browser-use navigate --url
https://example.com · minis-browser-use get_page_info ·
minis-browser-use snapshot · minis-browser-use screenshot &&
ls -l /var/nexus/browser · minis-browser-use show (手动接管,
点完成收起) · minis-browser-use new_tab --url https://example.org
&& minis-browser-use list_tabs · minis-browser-use type
--selector 'input[name=q]' --text test (on a search page) ·
minis-browser-use get_cookies --keywords example.com

---

# Batch D — system integration (full wave, 2026-12-11)

Version stays 1.3/13; staging only. Checklist section F. Minis study
(read-only clone) findings that shaped this batch: Minis share flow =
app group + shared record + `minis://share` wake; Minis has NO PiP
terminal (Live Activity instead) and scheduled tasks are in-memory
only (die with app, insurance notification is the whole survival
story); Minis intents are prompt-only (no shell intent). NexusAI
matches the share/intent shapes and deliberately exceeds on PiP +
persisted scheduler + shell intent. Original code throughout.

## What shipped

- `Shared/ShareHandoff.swift` (341): payload model compiled into app
  + extension. App-group container `group.com.example.nexusai`,
  `inbox/payload-<uuid>.json` + `inbox/attachments/`, atomic writes.
  No container (extension removed / group not provisioned) ->
  pasteboard fallback for text/URL/image; non-image file fails
  honestly in Chinese, never fake success.
- `NexusAI/ISHInbox.swift` (530): external-prompt queue persisted to
  Documents/inbox-queue.json (survives kill, cap 100), JS injection
  via registered evaluator calling `window.__nexusInjectTask`,
  `nexusai://` routing (prompt/shell/share/open), share consumption
  (attachment copied to workspace `inbox/`, guest `/var/nexus/inbox/…`).
- `NexusAI/ISHAppIntents.swift` (313): RunPromptIntent (opens app),
  RunShellIntent (headless, returns stdout tail + exit dialog,
  timeout clamp 1...120), AskWithFileIntent (IntentFile -> workspace
  inbox), AppShortcutsProvider with Chinese phrases. No entitlement.
- `ShareExtension/ShareViewController.swift` (449): programmatic UI,
  text/URL/image/file extraction, 50 MB attachment cap, opens app via
  extensionContext.open then responder-chain openURL (App Store
  rejection risk, personal sideload only; payload already on disk if
  open fails, consumed on next foreground).
- `NexusAI/ISHPiPTerminal.swift` (714): real PiP via
  AVSampleBufferDisplayLayer, 480x270 rendered terminal frames
  (command, elapsed, output tails), in-app 240x135 preview anchor.
  Executor is batch: NO live stdout exists; UI says so on screen.
- `NexusAI/ISHScheduler.swift` (474): persisted schedules.json,
  HH:MM + weekday set, foreground 60 s tick, catch-up once on
  launch/foreground (labelled 补跑), BGAppRefreshTask
  `com.example.nexusai.refresh`, completion notifications. Prompt
  tasks background = queue + notify, run on open (honest iOS limit).
- Integration: `NexusAIApp.swift` (AppDelegate for BGTask register +
  notification presentation, onOpenURL, scenePhase foreground hooks),
  `WebView.swift` (evaluator registration on didFinish),
  `ISHSandbox.swift` (SandboxEvent started/finished + observers),
  `NativeBridge.swift` (schedule create/list/delete/setEnabled, pip
  toggle/status), `native.js` (schedule_create/list/delete +
  pip_toggle tools, descriptions counted ≤120; `__nexusInjectTask`
  with serialized inject queue + pending-task drain).
- `project.yml`: NexusAIShare app-extension target (embedded),
  ONE app-group entitlement on both targets, `nexusai` URL scheme,
  UIBackgroundModes audio+fetch, BGTaskSchedulerPermittedIdentifiers,
  AVKit/BackgroundTasks/AppIntents linked. Activation counts
  text/1 URL/1 image/1 file (handler takes first attachment; Minis
  allows 10/5 — widen only with multi-attachment handling).
- `ci/build.yml`: Package IPA grep evidence for
  `PlugIns/NexusAIShare.appex/NexusAIShare`. NOTE: ci/build.yml is
  the current full-wave workflow; `.github/workflows/build.yml` in
  staging is a stale pre-Batch-B copy — packaging must push
  ci/build.yml content via the browser route, not the stale copy.

## Signing verdicts (evidence)

- App group + share extension under free Apple ID: SUPPORTED via
  AltStore/SideStore — they auto-provision one app group and preserve
  extension entitlements at re-sign; user must choose KEEP extension
  at install. Extension costs one App ID (free limit). >3 app groups
  break AltStore signing — we use exactly one.
- App Intents, URL scheme, BGAppRefreshTask, PiP (audio background
  mode): no entitlement, free profile carries all.
- If extension is removed at install: share sheet loses NexusAI;
  URL scheme + pasteboard paths still work manually. Nothing else
  in the app depends on the extension.

## Risks / unverified (CI + device are judges)

1. First compile of 6 new Swift files + extension target; likely
   error spots: AppIntents Summary/dialog interpolation, IntentFile
   API, share extension NSSecureCoding casts, CMSampleBuffer setup.
2. PiP anchor alpha=0 while PiP active may freeze/black on some iOS
   versions; fix is alpha 0.01 at one site (noted in file).
3. `nexusai://shell?command=` is unauthenticated sandbox execution
   for any app/page that can open the scheme (SECURITY NOTE in
   ISHInbox). Sandbox blast radius only; token gate is future work.
4. Background shell intent/schedule: ~30 s system budget incl.
   sandbox cold boot; long commands die with the process, result
   may never record (lastRunAt already persisted, no double-fire).
5. Responder-chain openURL from share extension: sideload-only
   technique, future iOS may block; payload survives regardless.
6. PiP audio session (.playback/.mixWithOthers) interaction with
   TTS/recording needs device check.
7. Batch E UI redesign must keep `__nexusInjectTask` contract
   (missionTextarea/runMissionBtn ids or update native.js).

## Acceptance steps (device)

Shortcuts app: run 让 NexusAI 执行任务 (opens app, task runs) ·
run 在 NexusAI 沙盒运行命令 `apple-weather --compact -q` headless,
check returned text · share a Safari page + a photo + a file to
NexusAI (keep extension at AltStore install), task auto-runs with
/var/nexus/inbox path · open nexusai://prompt?text=查天气 in Safari ·
agent: schedule_create 1 min ahead (prompt), wait, notification +
run; kill app, reopen after due time, catch-up 补跑 fires ·
agent: pip_toggle, run long shell command, swipe home, PiP shows
command + elapsed, output tail after finish.

---

# Batch E — UI redesign, chat-first (full wave, 2026-12-11)

Version stays 1.3/13; staging only. User spec: one chat mouth as home
(Minis/mainstream), everything else tucked away, chat can access/open
things, VM visible working in chat, history visible + resume anytime.
Squads retained. NOTE: staging WebApp previously held only native.js;
the rest of WebApp was copied in from the ~/workspace/nexusai-ios
snapshot (build-11 era) as the rework base. If repo WebApp diverged
from that snapshot after build 11 (only native.js changed in phases
1-2 / batches A-D), reconcile before the unified push: pushing the
copied files unchanged is a no-op diff, edited ones are listed below.

## IA map (old -> new), feature-loss audit

- Bottom dock (5 tabs) -> REMOVED. Top bar: drawer button, current
  squad name (tap = switch sheet), status/tokens, new-chat button.
- Drawer: API status pill (wsStatusPill, moved), session list
  (search + titled rows + delete), squad chips (wsSquadChips, moved),
  nav: 聊天 / 全息拓扑 / 编队管理 / 扩展库 / 模型与API设置.
- 工作台 tab -> chat home: conversation stream + composer
  (plus button, missionTextarea, 停止/发送). Pipeline cards, run
  stats, bus log, report export kept verbatim inside a collapsed
  运行详情 details block. All old element ids preserved except
  bottomNavBar (topology immersion now hides topBar; null-safe).
- 拓扑 / 编队 / 设置 / 扩展库 sections: unchanged markup and logic,
  reached via drawer. Agent inspector modal + direct chat, report
  modal, squad modal, new-agent modal: unchanged.
- Plus menu: attachment (text file, 20k cap, appended to task),
  skill pick (inserts [[SKILL:name]]), model switch (provider preset,
  key untouched), terminal PiP toggle (native pip_toggle), browser
  preview (shell_exec minis-browser-use show), report export.
- Audit method: id diff old vs new index.html (only bottomNavBar
  removed, 17 added) + every $()/getElementById reference in js/
  resolves to an existing id (script-checked).

## Sessions (new; none existed before)

- js/chat.js (397): Nexus.chat. Storage key nexusai_sessions_v1
  ONLY — squads/skills/MCP/instructions/API keys untouched, restore
  pack unaffected. Cap 50 sessions / 60 turns / 20k chars per agent
  output; quota failure drops oldest half, never breaks a run.
- Title = first user message (28 chars). Launch reopens most recent
  session. Tap in drawer resumes: full stream re-rendered, squad
  switched back to the session's squad.
- Resume context: engine is stateless, so a user-typed send in a
  session with turns prepends last-3-turns context (task + agent
  output tails) to the task text. Injected/scheduled tasks set the
  composer value programmatically (no input event) and are detected
  via dataset.userTyped — they NEVER inherit context and their turn
  is recorded in the open session. __nexusInjectTask contract intact
  (missionTextarea + runMissionBtn ids unchanged, native.js untouched).
- Run that never starts (no key/blocked) drops the live bubble,
  persists nothing.

## Tool / VM cards

- Evidence blocks in agent output (MCP 结果 / Kitesurf 抓取 / 技能
  markers, built via LB/RB char codes) render as compact cards:
  terminal (shell_exec: $ command, exit code, duration, stdout tail),
  browser, calendar, voice, generic tool. Raw evidence verbatim in
  the expandable body — display layer only, evidence discipline kept.
- Failed-call markers render as an explicit failure line.
- Running state: typing dots, then streaming tail, full card render
  on status change. Token cost per turn in stream footer; cumulative
  tokens in top bar + drawer pill (unchanged counters).
- Preserved untouched: auto-speak, force-load skills, MCP call
  limits, evidence store, report builders, daily-assistant flow.
- Broadcaster fabrication: the 播报员 prompt is NOT in WebApp defaults
  (daily-assistant is a user-customized squad in localStorage), so per
  instructions it was not modified. Fix belongs in that squad's prompt
  on-device: only mention schedule/news when tool evidence exists.

## Files

- NEW js/chat.js (397). MODIFIED index.html (406->434), css/app.css
  (1228->1374, appended Batch E block; light theme as existing),
  js/ui.js (1226->1391: drawer/sheet/plus/session wiring, chat hooks
  in run handler, home = workspace), js/topology.js (1 line:
  immersion hides topBar). COPIED-IN unchanged from snapshot:
  js/store.js, engine.js, transport.js, audio.js, manifest, icon.
- Validated: node --check all js; chat.js load/init smoke with stubs;
  id-reference audit. No browser/device run yet — CI + device judge.

## Risks / acceptance

1. Chat stream height math (100dvh minus chrome) + sticky composer on
   iOS WKWebView keyboard open: verify composer stays visible.
2. Resume-context prefix inflates task text (token cost) and the
   report title shows the raw task only in stream; combined report
   uses composer text as before.
3. Attachment is text-only inline (no guest-fs upload from WebApp);
   binary/image attach would need a native bridge addition.
4. Acceptance: launch lands on chat with last session visible ->
   send task, user bubble + agent blocks + terminal card for
   shell_exec (expand shows evidence) -> drawer: search/open older
   session, send follow-up, context carried -> new chat button ->
   plus menu each item -> drawer to 拓扑/编队/扩展库/设置 all work ->
   Shortcuts/share injected task runs without context prefix.

## Build 17 (new): Minis-style single agent
User ordered dropping multi-agent squads entirely. WebApp rewritten:
single agent loop with native function calling (8 tools, tool_title
required), layered system prompt, tool results truncated to 4000 chars
with offload to /var/nexus/offloads/, Minis-style UI (centered title +
model, tool pills, in-app floating terminal instead of PiP, context
usage line, drawer = sessions only, settings = model/sandbox/schedules/
about). Deleted engine/topology/chat/ui/audio JS. Native Swift layer
unchanged (PiP code remains but unreachable from UI). API config key
nexusai_ios_real_cfg and sessions key nexusai_sessions_v1 preserved;
old squad data ignored, old sessions surfaced as plain text.

- build 37: provider swipe-delete, photos in chat, legacy store cleanup, VACUUM on clear.
