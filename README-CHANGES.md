# Desire 4.0 — current architecture

Desire is a native Swift personal agent for iPhone (user's v2
source architecture: SwiftUI UI, AppStore, AgentRuntime,
LLMTransport, ToolEngine, SQLiteStore, AttachmentPipeline).
Version 4.0 (45).

## 4.0 change (2026-12-20, user order)

The embedded Linux sandbox was removed entirely: no iSH/Alpine
engine, no rootfs, no terminal, no `/shell`, no shell tool.
Native apple-* tools are retained and now run **directly
in-process** via `NativeToolDispatcher`
(`NexusAI/NativeToolSupport.swift`): each tool keeps its proven
synchronous `run(arguments:stdoutFd:stderrFd:)` shape, the
dispatcher captures stdout/stderr through pipes with timeout
and cancellation, and `humanText` renders results as readable
text (never raw JSON in chat — location shows its summary).

Removed with the sandbox: ffmpeg, apple-drive/rclone,
nexus-proxy/Tailscale, RunShell App Intent, `nexusai://shell`
deep link, shell-kind scheduled tasks (legacy ones notify
"removed, not executed"), floating/full-screen terminal,
sandbox file browser. Home title "Desire" is a colorful
gradient (orange → pink → purple).

## Tools (shared registry, cloud + NexFunc-1B)

`ToolEngine.registry` — 8 tools, every call carries
`tool_title`:

- `native_execute(tool, arguments[])` — direct native tools:
  apple-weather, apple-calendar, apple-reminders,
  apple-contacts, apple-speak, apple-clipboard,
  apple-location, apple-photos, apple-notes, apple-mail,
  apple-message, apple-call, apple-torch, apple-battery,
  apple-brightness, apple-wifi, apple-files, apple-camera,
  apple-qr, apple-translate, apple-shortcuts, apple-music,
  apple-vision, apple-maps, apple-alarm, apple-bluetooth,
  apple-listen, apple-health, apple-home, apple-nfc
  (health/home/nfc degrade honestly without paid-account
  entitlements on free sideload).
- `file_read` / `file_write` — app documents directory,
  relative paths (`inbox/…`, `browser/…`, `photos/…`).
- `browser_use` — built-in multi-tab WKWebView browser,
  driven directly; screenshots/downloads land in `browser/`.
- `memory_write` / `memory_get`, `schedule_task` (prompt
  tasks; iOS background wake is system-decided, catch-up on
  open), `ask_user`.

NexFunc-1B (local llama.cpp GGUF) uses the same registry and
dispatcher through `NexFuncExecutor` — no separate executor
per function. Gemini Live voice is retained (compact voice
bar above the composer, echo cancellation/noise reduction
unchanged); voice tool calls use `native_execute`.

## Data compatibility

Bundle ID, database, Keychain, app group and stored sessions
are unchanged, so overwrite install keeps user data. App
files live in the same physical directory as before
(Documents/workspace) so existing attachments/photos keep
resolving; user-visible paths are now relative. Legacy stored
absolute paths and the legacy `guestPath` JSON key are still
decoded/translated for old records only — never advertised.

## Build

`project.yml` (XcodeGen) + `ci/build.yml`: stage pinned
llama.cpp b13489 xcframework (checksum-verified), xcodegen,
unsigned Release build, package IPA with payload evidence
(app executable, llama framework, share extension). Deleted
or renamed pre-4.0 files are listed in project.yml `excludes`
because push-files cannot delete repo files. Workflow files
require the repo owner's own GitHub login to update.
