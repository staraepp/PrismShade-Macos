#!/bin/bash
set -euo pipefail

# Controls for the dyld-insert loader's persistent commands (ADR 0058) against a fake Roblox bundle:
# a toy RobloxPlayer signed with the hardened runtime, as Roblox ships, and a stub runtime. Nothing
# here touches a real client or starts Roblox.
#
#    persist makes the player load the runtime without any environment, and keeps it prepared
#    unpersist undoes it; a missing runtime or an open player is refused and changes nothing
#    persistent-status tells the two states and a client the updater replaced apart

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LOADER="${1:-$HERE/../../build/loaders/dyld-insert/loader.sh}"
WORK="$(mktemp -d)"
FAILURES=0

trap 'rm -rf "$WORK"' EXIT

pass() { echo "ok: $1"; }
fail() { echo "FAIL: $1" >&2; FAILURES=$((FAILURES + 1)); }

expect_equal() {
   if [[ "$2" == "$3" ]]; then pass "$1"; else fail "$1 (got '$2', expected '$3')"; fi
}

expect_status() {
   local description="$1" expected="$2"
   shift 2
   local actual=0
   "$@" > "$WORK/last-output" 2>&1 || actual=$?

   if [[ "$actual" == "$expected" ]]; then pass "$description"; else fail "$description (exit $actual, expected $expected: $(tail -3 "$WORK/last-output"))"; fi
}

cat > "$WORK/toy.c" <<'C'
#include <stdio.h>
#include <unistd.h>
int main(int argc, char **argv) {
   (void)argv;
   puts("toy running");
   fflush(stdout);
   if (argc > 1) sleep(60);
   return 0;
}
C

cat > "$WORK/stub.c" <<'C'
#include <stdio.h>
__attribute__((constructor)) static void hello(void) { puts("stub loaded"); }
C

ARCH="$(uname -m)"
APP="$WORK/Roblox.app"
PLAYER="$APP/Contents/MacOS/RobloxPlayer"
STUB="$WORK/runtime/PrismShade.dylib"
export ROBLOX_APP="$APP"

mkdir -p "$APP/Contents/MacOS/ClientSettings" "$WORK/runtime"
xcrun clang -arch "$ARCH" -Wl,-headerpad,0x80 "$WORK/toy.c" -o "$PLAYER"
xcrun clang -arch "$ARCH" -dynamiclib "$WORK/stub.c" -o "$STUB"
codesign --force --sign - "$STUB" > /dev/null 2>&1

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>RobloxPlayer</string>
<key>CFBundleIdentifier</key><string>com.roblox.RobloxPlayer</string>
<key>CFBundleName</key><string>Roblox</string>
<key>CFBundlePackageType</key><string>APPL</string>
</dict></plist>
PLIST

# Shipped as Roblox ships it: the hardened runtime on.
mv "$APP/Contents/MacOS/ClientSettings" "$WORK/ClientSettings"
codesign --force --sign - --options runtime "$APP" > /dev/null 2>&1
mv "$WORK/ClientSettings" "$APP/Contents/MacOS/ClientSettings"

expect_status "a freshly shipped client is not prepared" 1 "$LOADER" status
expect_status "persistent status is off before anything is done" 1 "$LOADER" persistent-status "$STUB"

expect_status "a missing runtime is refused" 1 "$LOADER" persist "$WORK/runtime/missing/PrismShade.dylib"
expect_status "a relative runtime path is refused" 1 "$LOADER" persist "runtime/PrismShade.dylib"
expect_status "a refused persist leaves the client unprepared" 1 "$LOADER" status

"$LOADER" persist "$STUB" > "$WORK/persist-output" 2>&1 || { cat "$WORK/persist-output" >&2; fail "persist failed"; }
expect_status "the client is prepared after persist" 0 "$LOADER" status
expect_status "persistent status is on after persist" 0 "$LOADER" persistent-status "$STUB"
expect_equal "a normal launch of the player loads the runtime, with no environment (positive control)" \
   "$(env -i "$PLAYER" 2>&1 | tr '\n' ' ')" "stub loaded toy running "
expect_equal "the launch environment and the load command together load it once" \
   "$(env -i DYLD_INSERT_LIBRARIES="$STUB" "$PLAYER" 2>&1 | tr '\n' ' ')" "stub loaded toy running "
expect_status "the player's signature is valid" 0 codesign --verify "$PLAYER"
expect_equal "the entitlements that let the runtime load are kept" \
   "$(codesign -d --entitlements - "$PLAYER" 2>&1 | grep -c 'get-task-allow')" "1"
expect_equal "the settings folder is back inside the bundle" "$([[ -d "$APP/Contents/MacOS/ClientSettings" ]] && echo present)" "present"
expect_equal "no scratch file is left in the bundle" "$(ls -A "$APP/Contents/MacOS" | grep -c '^\.RobloxPlayer')" "0"
expect_status "persisting again says it is already on" 0 "$LOADER" persist "$STUB"

mv "$STUB" "$STUB.away"
expect_equal "the player still runs when the runtime is gone (fail open)" "$(env -i "$PLAYER" 2>&1 | tr '\n' ' ')" "toy running "
mv "$STUB.away" "$STUB"

expect_status "a different runtime path reads as off" 1 "$LOADER" persistent-status "$WORK/elsewhere/PrismShade.dylib"

"$LOADER" unpersist > "$WORK/unpersist-output" 2>&1 || { cat "$WORK/unpersist-output" >&2; fail "unpersist failed"; }
expect_equal "the runtime no longer loads after unpersist (negative control)" "$(env -i "$PLAYER" 2>&1)" "toy running"
expect_status "persistent status is off after unpersist" 1 "$LOADER" persistent-status "$STUB"
expect_status "the client stays prepared after unpersist" 0 "$LOADER" status
expect_equal "launching with the environment still loads it, as before" \
   "$(env -i DYLD_INSERT_LIBRARIES="$STUB" "$PLAYER" 2>&1 | tr '\n' ' ')" "stub loaded toy running "
expect_status "unpersisting again changes nothing and succeeds" 0 "$LOADER" unpersist

# What the updater leaves: the original bundle, hardened runtime and no load command.
"$LOADER" persist "$STUB" > /dev/null 2>&1
mv "$APP/Contents/MacOS/ClientSettings" "$WORK/ClientSettings"
xcrun clang -arch "$ARCH" -Wl,-headerpad,0x80 "$WORK/toy.c" -o "$PLAYER"
codesign --force --sign - --options runtime "$APP" > /dev/null 2>&1
mv "$WORK/ClientSettings" "$APP/Contents/MacOS/ClientSettings"
expect_status "a client the updater replaced reads as off" 1 "$LOADER" persistent-status "$STUB"
expect_status "a client the updater replaced is not prepared" 1 "$LOADER" status

"$LOADER" persist "$STUB" > /dev/null 2>&1
expect_equal "persisting again after an update loads the runtime" "$(env -i "$PLAYER" 2>&1 | tr '\n' ' ')" "stub loaded toy running "

# An open player is refused, and nothing changes.
"$LOADER" unpersist > /dev/null 2>&1
"$PLAYER" hold > /dev/null 2>&1 &
HELD=$!
sleep 1
cp "$PLAYER" "$WORK/before-refusals"
expect_status "persist is refused while the player is open" 1 "$LOADER" persist "$STUB"
expect_equal "the refusal says Roblox is open" "$(grep -c 'Roblox is running' "$WORK/last-output")" "1"
expect_status "unpersist is refused while the player is open" 1 "$LOADER" unpersist
expect_equal "refusing an open player leaves its file as it was" "$(cmp "$PLAYER" "$WORK/before-refusals" && echo same)" "same"
kill "$HELD" 2> /dev/null || true
wait "$HELD" 2> /dev/null || true

expect_status "the game loader says persistent mode is unsupported" 3 \
   "$HERE/../../build/loaders/game/loader.sh" persistent-status "$STUB"

if [[ "$FAILURES" != "0" ]]; then
   echo "$FAILURES check(s) failed" >&2
   exit 1
fi

echo "All persistent loader checks passed."
