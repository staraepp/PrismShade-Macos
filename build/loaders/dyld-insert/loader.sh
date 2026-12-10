#!/bin/bash
set -euo pipefail

# dyld-insert loader: ad-hoc re-signs the client without the hardened runtime,
# then execs RobloxPlayer with DYLD_INSERT_LIBRARIES. The runtime starts from
# the dylib constructor. See SIGNING-NOTES.md for the signing rationale and
# ../README.md for the loader contract.
#
# Persistent mode (persist, unpersist, persistent-status) also adds a weak load command for the
# runtime to RobloxPlayer, so a Roblox opened any other way loads it too. See ADR 0058.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP="${ROBLOX_APP:-/Applications/Roblox.app}"
MACOS="$APP/Contents/MacOS"
PLAYER="$MACOS/RobloxPlayer"
LOADCMD="$HERE/loadcmd.pl"
ENTS="$HERE/entitlements.plist"
COMMAND="${1:-}"

require_player() {
   if [[ ! -x "$PLAYER" ]]; then
      echo "error: $PLAYER not found or not executable" >&2
      exit 1
   fi
}

status() {
   require_player

   local signature_flags
   signature_flags="$(codesign -dvv "$PLAYER" 2>&1 | grep -i "^CodeDirectory" || true)"
   local has_hardened_runtime=0
   local is_adhoc=0

   if [[ "$signature_flags" == *runtime* ]]; then
      has_hardened_runtime=1
   fi

   if [[ "$signature_flags" == *adhoc* ]]; then
      is_adhoc=1
   fi

   if [[ "$has_hardened_runtime" == "1" || "$is_adhoc" == "0" ]]; then
      echo "not prepared: RobloxPlayer carries its original hardened signature (client update?)"
      return 1
   fi

   echo "prepared: RobloxPlayer is ad-hoc signed without the hardened runtime"
}

prepare() {
   exec "$HERE/resign.sh"
}

launch() {
   require_player

   local dylib="${1:-}"

   if [[ -z "$dylib" || ! -f "$dylib" ]]; then
      echo "error: dylib ${dylib:-<none>} not found" >&2
      exit 1
   fi

   shift
   echo "==> Launching with DYLD_INSERT_LIBRARIES=$dylib"

   # Launch the Mach-O directly, not through `open` or the roblox-player:// URL,
   # so the environment reaches this exact process. Launch arguments normally
   # supplied by the URL handler can follow the dylib path.
   DYLD_INSERT_LIBRARIES="$dylib" exec "$PLAYER" "$@"
}

require_runtime() {
   local dylib="${1:-}"

   if [[ -z "$dylib" || "$dylib" != /* ]]; then
      echo "error: the runtime path must be absolute: ${dylib:-<none>}" >&2
      exit 1
   fi

   if [[ ! -f "$dylib" ]]; then
      echo "error: runtime $dylib not found" >&2
      exit 1
   fi
}

# Looks at this client's own executable, so another Roblox copy or an unrelated process of the
# same name does not matter.
require_roblox_closed() {
   if lsof -t -- "$PLAYER" > /dev/null 2>&1; then
      echo "error: Roblox is running; quit it first" >&2
      exit 1
   fi
}

# Reads the player only. Exit 0 when a normal launch loads the runtime at this path.
persistent_status() {
   require_player

   local dylib="${1:-}"
   local result
   local code=0

   result="$(perl "$LOADCMD" status "$PLAYER" "$dylib" 2>&1)" || code=$?

   if [[ "$code" == "0" ]]; then
      if status > /dev/null; then
         echo "persistent: on: RobloxPlayer loads $dylib"
         return 0
      fi

      echo "persistent: off: RobloxPlayer names the runtime but is not prepared (client update?)"
      return 1
   fi

   if [[ "$code" == "1" ]]; then
      echo "persistent: off: RobloxPlayer does not load the runtime"
      return 1
   fi

   echo "persistent: off: $result"
   return 1
}

# Edits a copy of the player and signs the copy, then swaps it in with one rename, so every
# step before the swap leaves a Roblox that still launches, and a failure after it leaves one
# with a valid signature. The bundle is sealed again last, as prepare does.
swap_in_edited_player() {
   local edit="$1"
   local dylib="${2:-}"
   local scratch="$MACOS/.RobloxPlayer.prismshade-edit"
   local identifier

   identifier="$(codesign -dv "$PLAYER" 2>&1 | sed -n 's/^Identifier=//p')"
   rm -f "$scratch"
   trap "rm -f '$scratch'" EXIT

   cp -c "$PLAYER" "$scratch" 2> /dev/null || cp -p "$PLAYER" "$scratch"

   case "$edit" in
      add)
         perl "$LOADCMD" remove "$scratch" > /dev/null
         perl "$LOADCMD" add "$scratch" "$dylib"
         ;;
      remove)
         local outcome
         outcome="$(perl "$LOADCMD" remove "$scratch")"

         if [[ "$outcome" == "nothing to remove" ]]; then
            echo "persistent: already off"
            return 0
         fi
         ;;
   esac

   codesign --force --sign - --entitlements "$ENTS" --timestamp=none \
      ${identifier:+--identifier "$identifier"} "$scratch"
   mv -f "$scratch" "$PLAYER"
   "$HERE/resign.sh"
}

persist() {
   require_player
   require_runtime "${1:-}"
   require_roblox_closed

   local dylib="$1"

   if persistent_status "$dylib" > /dev/null; then
      echo "persistent: already on"
      return 0
   fi

   if ! status > /dev/null; then
      "$HERE/resign.sh"
   fi

   echo "==> Adding a weak load command for $dylib to RobloxPlayer"
   swap_in_edited_player add "$dylib"
   persistent_status "$dylib"
}

unpersist() {
   require_player
   require_roblox_closed

   echo "==> Removing the runtime's load command from RobloxPlayer"
   swap_in_edited_player remove
   echo "persistent: off"
}

case "$COMMAND" in
   describe)
      echo "dyld-insert: re-signed client launched with DYLD_INSERT_LIBRARIES"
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
   persist)
      persist "${2:-}"
      ;;
   unpersist)
      unpersist
      ;;
   persistent-status)
      persistent_status "${2:-}"
      ;;
   *)
      echo "usage: loader.sh {describe|status|prepare|launch <dylib> [client-args...]|persist <dylib>|unpersist|persistent-status <dylib>}" >&2
      exit 2
      ;;
esac
