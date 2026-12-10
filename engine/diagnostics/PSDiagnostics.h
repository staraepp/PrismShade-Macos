#pragma once

#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

// The runtime keeps two logs (ADR 0059). The session log is one file for this Roblox session,
// ~/Library/Logs/PrismShade/Sessions/<UTC start>-<process>-<pid>.log, holding every line from every
// channel; the global log is ~/Library/Logs/PrismShade/global.log, one file across sessions that
// the launcher adds to as well. Nothing is written to a file under /tmp unless PS_DIAG_CHANNEL_FILES=1,
// which a developer's run sets, or the process has no session log to write to. Every line has what
// identifies a person removed before it is written (PSLogScrub.h).

// Writes a line to the session log under the channel `path` names: its file name without
// "prismshade_" and the extension, so "/tmp/prismshade_scene.txt" is the channel "scene". The line
// is stamped with the seconds since the session began. Without a session log the line goes to
// that file, as it does when PS_DIAG_CHANNEL_FILES=1 as well.
void ps_diag_write(const char *path, const char *line);
void ps_diag_flush(void);

// Opens the session log for this process under ~/Library/Logs/PrismShade/Sessions (or
// PS_LOG_DIRECTORY, whose parent then holds the global log), keeps the newest 30, and starts the
// heartbeat. Session-log-only calls do nothing until this has run. PS_SESSION_LOG=0 turns the
// session log off.
void ps_diag_begin_session(const char *process_name);

// The path of this process's session log once a session has begun, otherwise NULL. The path of the
// global log, which may not exist yet.
const char *ps_diag_session_log_path(void);
const char *ps_diag_global_log_path(void);

// Copies `line` into `out` with what identifies a person removed: the account name and home
// folder, the host name, email and network addresses, the Roblox account's id and name, and
// login secrets. Returns the length written, always terminated when `capacity` is at least one.
size_t ps_diag_scrub(const char *line, char *out, size_t capacity);

// A line for the session log only. The tag becomes the second column.
void ps_diag_event(const char *tag, const char *line);

// A source writes a short "name=value" text that the heartbeat appends to its line. It runs on
// the diagnostics queue every few seconds, so it may only read values that are safe to read
// from any thread, and it must never wait for a lock.
typedef void (*PSHeartbeatSource)(char *out, size_t capacity);
void ps_diag_add_heartbeat_source(PSHeartbeatSource source);

#ifdef __cplusplus
}
#endif
