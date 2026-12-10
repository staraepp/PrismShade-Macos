#!/bin/bash
set -euo pipefail

# game loader: delivers the runtime into any inspected single-player Metal game. The game
# inspector (tools/psdev game inspect, ADR 0036) reads the bundle's signature and entitlements
# and names the delivery, and this script carries it out:
#
#   dyldInsert        exec the game's executable with DYLD_INSERT_LIBRARIES
#   debuggerAttach    open the game, then attach LLDB to the process that renders and dlopen
#   resignThenInsert  re-sign ad hoc (after the player confirms), then dyldInsert
#   resignThenAttach  re-sign ad hoc (after the player confirms), then debuggerAttach
#   unavailable       refused: anti-cheat, Mac App Store or system app
#
# PS_GAME_APP names the game bundle. Re-signing replaces the developer's signature, so prepare
# does nothing to the game until PS_CONFIRM_RESIGN=1 says the player agreed. See ../README.md for
# the loader contract.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../../.." && pwd)"
APP="${PS_GAME_APP:-}"
COMMAND="${1:-}"
LAUNCH_TIMEOUT="${PS_ATTACH_TIMEOUT:-180}"
SETTLE_SECONDS=4
RECORDS_DIRECTORY="$HOME/Library/Application Support/PrismShade/resign-records"

# Reads one field of the inspector's JSON report from standard input, such as delivery or
# signature.kind. Booleans print as true and false.
report_field() {
   python3 -c '
import json, sys
value = json.load(sys.stdin)
for part in sys.argv[1].split("."):
    value = value[part]
print(value if isinstance(value, str) else json.dumps(value))
' "$1"
}

require_app() {
   if [[ -z "$APP" ]]; then
      echo "error: PS_GAME_APP is not set; point it at the game bundle, such as /Applications/Game.app" >&2
      exit 2
   fi

   if [[ ! -d "$APP/Contents" ]]; then
      echo "error: $APP is not an app bundle" >&2
      exit 1
   fi
}

inspect_game() {
   if [[ -n "${PS_INSPECT_BIN:-}" ]]; then
      "$PS_INSPECT_BIN" --json "$APP"
   else
      "$ROOT/tools/psdev" game inspect --json "$APP"
   fi
}

print_warnings() {
   printf "%s" "$1" | python3 -c '
import json, sys
labels = {"info": "note", "caution": "CAUTION", "blocked": "BLOCKED"}
for warning in json.load(sys.stdin)["warnings"]:
    print("   [%s] %s" % (labels[warning["severity"]], warning["message"]))
'
}

executable_of() {
   printf "%s" "$1" | report_field executable
}

# The state the loader contract's status command reports, from a fresh inspection.
status() {
   require_app

   local report delivery
   report="$(inspect_game)"
   delivery="$(printf "%s" "$report" | report_field delivery)"

   case "$delivery" in
      unavailable)
         echo "blocked: PrismShade will not load into this game"
         print_warnings "$report" >&2
         return 1
         ;;
      resignThenInsert|resignThenAttach)
         echo "not prepared: this game is not ad-hoc signed for loading (delivery $delivery)"
         return 1
         ;;
      debuggerAttach)
         if ! xcrun -f lldb >/dev/null 2>&1; then
            echo "not prepared: lldb not found (install Xcode or its command line tools)"
            return 1
         fi
         ;;
   esac

   echo "prepared: $delivery"
}

# Entitlements to sign with: the game's own, minus the ones only a provisioning profile can
# grant (an ad-hoc signature cannot carry them), plus the three that let code load in.
write_entitlements() {
   local source_app="$1"
   local destination="$2"

   codesign -d --entitlements :- "$source_app" 2>/dev/null | python3 -c '
import plistlib, sys
raw = sys.stdin.buffer.read()
entitlements = plistlib.loads(raw) if raw.strip() else {}
needs_profile = ("com.apple.developer.", "com.apple.application-identifier", "keychain-access-groups",
                 "com.apple.security.application-groups")
kept = {key: value for key, value in entitlements.items() if not key.startswith(needs_profile)}
kept["com.apple.security.get-task-allow"] = True
kept["com.apple.security.cs.allow-dyld-environment-variables"] = True
kept["com.apple.security.cs.disable-library-validation"] = True
with open(sys.argv[1], "wb") as destination:
    plistlib.dump(kept, destination)
' "$destination"
}

resign() {
   local report="$1"
   local main_executable work entitlements record
   main_executable="$(executable_of "$report")"
   work="$(mktemp -d)"
   entitlements="$work/entitlements.plist"

   mkdir -p "$RECORDS_DIRECTORY"
   record="$RECORDS_DIRECTORY/$(basename "$APP" .app)-$(date +%Y%m%d-%H%M%S).txt"

   {
      echo "Original signature of $APP before PrismShade re-signed it:"
      codesign -dvv "$APP" 2>&1 || true
      codesign -d --entitlements :- "$APP" 2>&1 || true
   } > "$record"

   echo "==> The original signature is recorded in $record"
   write_entitlements "$APP" "$entitlements"

   echo "==> Re-signing nested code first, then the game"

   # Deepest first, so each seal covers code that is already signed. Executable files are
   # recognised by their Mach-O header, since helper tools sit outside the usual folders.
   while IFS= read -r -d "" nested; do
      if [[ "$nested" == "$main_executable" ]]; then
         continue
      fi

      echo "    $nested"
      codesign --force --sign - --timestamp=none "$nested"
   done < <(python3 - "$APP/Contents" <<'PY'
import os
import sys

BUNDLE_SUFFIXES = (".framework", ".app", ".xpc", ".bundle")
LIBRARY_SUFFIXES = (".dylib", ".so")
MACH_O_MAGIC = {
    bytes.fromhex(value)
    for value in ("feedface", "feedfacf", "cefaedfe", "cffaedfe", "cafebabe", "bebafeca", "cafebabf", "bfbafeca")
}

def is_mach_o(path):
    try:
        with open(path, "rb") as handle:
            return handle.read(4) in MACH_O_MAGIC
    except OSError:
        return False

found = []
for folder, directories, files in os.walk(sys.argv[1]):
    for directory in directories:
        if directory.endswith(BUNDLE_SUFFIXES):
            found.append(os.path.join(folder, directory))
    for name in files:
        path = os.path.join(folder, name)
        if os.path.islink(path):
            continue
        if name.endswith(LIBRARY_SUFFIXES) or is_mach_o(path):
            found.append(path)

found.sort(key=lambda path: path.count(os.sep), reverse=True)
sys.stdout.buffer.write(b"".join(path.encode() + b"\0" for path in found))
PY
   )

   codesign --force --sign - --entitlements "$entitlements" --timestamp=none "$APP"
   codesign --verify --verbose=2 "$main_executable"
   rm -rf "$work"
   echo "==> Done."
}

prepare() {
   require_app

   local report delivery
   report="$(inspect_game)"
   delivery="$(printf "%s" "$report" | report_field delivery)"

   case "$delivery" in
      unavailable)
         echo "error: PrismShade will not load into this game" >&2
         print_warnings "$report" >&2
         exit 1
         ;;
      resignThenInsert|resignThenAttach)
         if [[ "${PS_CONFIRM_RESIGN:-}" != "1" ]]; then
            echo "This game has to be re-signed before PrismShade can load into it:" >&2
            print_warnings "$report" >&2
            echo "Nothing was changed. Run again with PS_CONFIRM_RESIGN=1 to agree to the re-sign." >&2
            exit 3
         fi

         resign "$report"
         ;;
      *)
         echo "Nothing to prepare: $delivery"
         ;;
   esac
}

process_age_seconds() {
   local elapsed
   elapsed="$(ps -o etime= -p "$1" 2>/dev/null | tr -d " ")"

   if [[ -z "$elapsed" ]]; then
      echo 0
      return
   fi

   local days=0
   local clock="$elapsed"

   if [[ "$elapsed" == *-* ]]; then
      days="${elapsed%%-*}"
      clock="${elapsed#*-}"
   fi

   local seconds=0
   local part
   IFS=":" read -r -a parts <<< "$clock"

   for part in "${parts[@]}"; do
      seconds=$((seconds * 60 + 10#$part))
   done

   echo $((days * 86400 + seconds))
}

# The process of the game that renders. A store such as the EA app starts a fresh copy with its
# own launch variables; when PS_HANDOFF_ENV names one, only the process carrying that variable
# counts (its name is tested, never its value). Otherwise the oldest process of the executable
# counts.
rendering_game_pid() {
   local executable="$1"
   local candidate

   for candidate in $(pgrep -f "^$executable\$" || true); do
      if [[ -z "${PS_HANDOFF_ENV:-}" ]] ||
         ps eww -o command= -p "$candidate" 2>/dev/null | grep -q " ${PS_HANDOFF_ENV}="; then
         echo "$candidate"
         return 0
      fi
   done

   return 1
}

attach() {
   local executable="$1"
   local dylib="$2"
   local game_pid=""

   if game_pid="$(rendering_game_pid "$executable")"; then
      echo "==> Attaching to the running game (pid=$game_pid)"
   else
      echo "==> Starting the game"
      open "$APP"

      local deadline=$((SECONDS + LAUNCH_TIMEOUT))

      while [[ $SECONDS -lt $deadline ]]; do
         if game_pid="$(rendering_game_pid "$executable")"; then
            break
         fi

         sleep 1
      done

      if [[ -z "$game_pid" ]]; then
         echo "error: the game did not start within ${LAUNCH_TIMEOUT}s" >&2
         exit 1
      fi
   fi

   while [[ "$(process_age_seconds "$game_pid")" -lt "$SETTLE_SECONDS" ]]; do
      sleep 1
   done

   if [[ -n "${PS_CLIENT_PID_FILE:-}" ]]; then
      echo "$game_pid" > "$PS_CLIENT_PID_FILE"
   fi

   echo "==> Loading $dylib into pid $game_pid"

   # The game took its environment from whatever started it, so the PS_ and MTL_ launch probes
   # of this shell are set inside it before the runtime's constructor reads them.
   local lldb_commands=()
   local name value

   while IFS= read -r name; do
      value="${!name}"
      value="${value//\\/\\\\}"
      value="${value//\"/\\\"}"
      lldb_commands+=(-o "expr -l objc -- (int)setenv(\"$name\", \"$value\", 1)")
   done < <(compgen -e | grep -E "^(PS_|MTL_)" | grep -vE "^PS_(CLIENT_PID_FILE|GAME_APP|HANDOFF_ENV|CONFIRM_RESIGN)$" || true)

   local attach_output handle
   attach_output="$(xcrun lldb --batch -p "$game_pid" \
      ${lldb_commands[@]+"${lldb_commands[@]}"} \
      -o "expr -l objc -- (void *)dlopen(\"$dylib\", 2)" \
      -o "detach" 2>&1 || true)"

   handle="$(printf "%s\n" "$attach_output" | grep -A1 "dlopen(" | grep -Eo "= 0x[0-9a-f]+" | head -1 || true)"

   if [[ -z "$handle" || "$handle" == "= 0x0000000000000000" ]]; then
      echo "error: dlopen did not return a handle" >&2
      printf "%s\n" "$attach_output" | tail -20 >&2
      exit 1
   fi

   echo "==> Runtime loaded into pid $game_pid ($handle)"
}

launch() {
   require_app

   local dylib="${1:-}"

   if [[ -z "$dylib" || ! -f "$dylib" ]]; then
      echo "error: dylib ${dylib:-<none>} not found" >&2
      exit 1
   fi

   shift

   # Tells the runtime this is the generic loader: the game gets its own profile if it has one,
   # the generic profile if not, and never Roblox's.
   export PS_GAME_PROFILE="${PS_GAME_PROFILE:-game}"

   local report delivery executable
   report="$(inspect_game)"
   delivery="$(printf "%s" "$report" | report_field delivery)"
   executable="$(executable_of "$report")"

   case "$delivery" in
      dyldInsert)
         echo "==> Launching with DYLD_INSERT_LIBRARIES=$dylib"

         # The Mach-O is launched directly, not through open, so the environment reaches this
         # exact process.
         # Anything already inserted stays, so a launcher's own overlay is not displaced.
         DYLD_INSERT_LIBRARIES="$dylib${DYLD_INSERT_LIBRARIES:+:$DYLD_INSERT_LIBRARIES}" exec "$executable" "$@"
         ;;
      debuggerAttach)
         attach "$executable" "$dylib"
         ;;
      *)
         echo "error: this game is not ready (delivery $delivery); run prepare first" >&2
         print_warnings "$report" >&2
         exit 1
         ;;
   esac
}

case "$COMMAND" in
   describe)
      echo "game: any inspected single-player Metal game, loaded the way its signature allows"
      ;;
   status)
      status
      ;;
   prepare)
      prepare
      ;;
   launch)
      launch "${@:2}"
      ;;
   persist|unpersist|persistent-status)
      echo "unsupported: a game opened any other way stays vanilla"
      exit 3
      ;;
   *)
      echo "usage: loader.sh {describe|status|prepare|launch <dylib> [client-args...]}" >&2
      exit 2
      ;;
esac
