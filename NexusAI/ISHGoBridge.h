// ISHGoBridge.h
// NexusAI — C declarations for the Go archive (Rclone.xcframework:
// rclone + tsnet + nethub in one c-archive, static-linked by CI).
//
// Declared by hand instead of importing the generated librclone.h so the
// Swift bridging header stays small and the surface we depend on is
// explicit. Signatures verified against the export files in the pinned
// source (librclone.go / rcloneroute_export.go / nethub_export.go /
// tsnet_export.go) — notably MinisNetTestUpstream takes THREE arguments
// (upstream JSON, "host:port" target, timeout ms).
//
// Ownership: every returned char* is malloc'd by Go and must be released
// exactly once with the matching free function noted per group below.
// All of these calls BLOCK the calling thread; there is no cancellation.
//
// Envelope: the MinisTs*/MinisNet*/MinisRcloneSetSocks group returns a
// JSON string {"ok":true[,"result":<raw JSON value>]} on success or
// {"ok":false,"error":"..."} on failure. "result" is an embedded JSON
// value (object), NOT a stringified JSON document.

#ifndef ISH_GO_BRIDGE_H
#define ISH_GO_BRIDGE_H

#ifdef __cplusplus
extern "C" {
#endif

// MARK: - rclone RPC (free results with MinisRcloneFreeString)

// One-time process-wide init/finalize of the rclone library. Initialize
// must run before the first MinisRcloneRPC; Finalize is not expected to
// be called during normal app life (the archive stays loaded).
void MinisRcloneInitialize(void);
void MinisRcloneFinalize(void);

// Runs one rclone RC method, e.g. method "operations/list" with input
// JSON {"fs":"remote:","remote":"dir"}. *status receives an HTTP-style
// code (200 = OK). Returns a malloc'd JSON string; free it with
// MinisRcloneFreeString. Blocking and uninterruptible.
char *MinisRcloneRPC(const char *method, const char *input, int *status);
void MinisRcloneFreeString(char *s);

// MARK: - rclone routing (envelope result, free with MinisTsFreeString)

// Sets the SOCKS5 proxy ("user:pass@host:port", or "" to clear) applied
// to SFTP and FTP remotes created from now on; other backends follow
// rclone's HTTPProxy option instead. A change clears rclone's fs cache,
// so already-created remotes pick it up on next use. Returns the
// envelope {"ok":true,"result":{"changed":bool}}; free with
// MinisTsFreeString.
char *MinisRcloneSetSocks(const char *socks);

// MARK: - nethub local entry (envelope result, free MinisTsFreeString)

// Applies the routing config JSON:
//   {"defaultRoute":"direct|tailscale|proxy:<id>",
//    "tags":{"shell":"<route>","backup":"<route>"},
//    "upstreams":[{"id","name","type":"socks5|http|https","host","port",
//                  "username","password","bypass":[...]}],
//    "tailscale":bool}
// and starts the local entry if not listening. Result object:
// {"addr","port","password","httpPort"} — port is the SOCKS5 front,
// httpPort the HTTP-proxy front (0 if it could not listen). The entry
// password is stable for the life of the process. Clients authenticate
// with their policy tag as the username ("shell" / "backup").
char *MinisNetConfigure(const char *configJSON);

// Stops the local entry (both fronts); clients must fall back to direct.
char *MinisNetStop(void);

// Result object: {"listening","addr","httpAddr","connections",
// "failures", ...}. addr/httpAddr are "" when not listening.
char *MinisNetStatus(void);

// Connects through one upstream (a single upstream object as JSON, same
// shape as an element of "upstreams" above, password included) to
// target ("host:port") within timeoutMs. Result object: {"ms":...}.
char *MinisNetTestUpstream(const char *upstreamJSON, const char *target,
                           int timeoutMs);

// MARK: - tsnet node (envelope result, free with MinisTsFreeString)

// Starts the embedded Tailscale node. authKey may be "" for interactive
// login (the AuthURL then appears in MinisTsStatus). stateDir must be a
// writable directory that persists across launches.
char *MinisTsStart(const char *authKey, const char *hostname,
                   const char *stateDir);

// Stops the node; the login state in stateDir is kept.
char *MinisTsStop(void);

// Result object describing node state (running, IPs, AuthURL when a
// login is pending, peer info — shape owned by the Go side).
char *MinisTsStatus(void);

// Frees any string returned by the MinisTs*/MinisNet*/SetSocks group.
void MinisTsFreeString(char *s);

#ifdef __cplusplus
}
#endif

#endif /* ISH_GO_BRIDGE_H */
