#!/bin/bash
set -euo pipefail

# Controls for build/loaders/dyld-insert/loadcmd.pl, the tool persistent mode uses to put a weak
# load command for the runtime into Roblox's player (ADR 0058). A toy program and a stub library
# stand in for Roblox and the runtime, so nothing here touches a real client.
#
#    positive: with the command and a signature, the stub loads before main
#    negative: without the command, or after remove, it does not
#    fail open: with the command and no library at that path, the program still runs
#    exact: remove restores the original bytes, in thin and universal files

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TOOL="${1:-$HERE/../../build/loaders/dyld-insert/loadcmd.pl}"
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

   if [[ "$actual" == "$expected" ]]; then pass "$description"; else fail "$description (exit $actual, expected $expected: $(cat "$WORK/last-output"))"; fi
}

cat > "$WORK/toy.c" <<'C'
#include <stdio.h>
int main(void) { puts("toy running"); return 0; }
C

cat > "$WORK/stub.c" <<'C'
#include <stdio.h>
__attribute__((constructor)) static void hello(void) { puts("stub loaded"); }
C

ARCH="$(uname -m)"
xcrun clang -arch "$ARCH" -Wl,-headerpad,0x80 "$WORK/toy.c" -o "$WORK/toy"
mkdir -p "$WORK/runtime"
xcrun clang -arch "$ARCH" -dynamiclib "$WORK/stub.c" -o "$WORK/runtime/PrismShade.dylib"
codesign --force --sign - "$WORK/runtime/PrismShade.dylib" > /dev/null 2>&1

STUB="$WORK/runtime/PrismShade.dylib"
cp "$WORK/toy" "$WORK/pristine"

expect_equal "the plain program does not load the stub" "$("$WORK/toy" 2>&1)" "toy running"
expect_status "status reports a program without the command as absent" 1 perl "$TOOL" status "$WORK/toy" "$STUB"

perl "$TOOL" add "$WORK/toy" "$STUB" > /dev/null
codesign --force --sign - "$WORK/toy" > /dev/null 2>&1
expect_status "status reports the command once it is added" 0 perl "$TOOL" status "$WORK/toy" "$STUB"
expect_equal "the stub loads before main (positive control)" "$("$WORK/toy" 2>&1 | tr '\n' ' ')" "stub loaded toy running "

cp "$WORK/toy" "$WORK/after-add"
perl "$TOOL" add "$WORK/toy" "$STUB" > /dev/null
expect_equal "adding twice changes nothing" "$(cmp "$WORK/toy" "$WORK/after-add" && echo same)" "same"

mv "$STUB" "$STUB.away"
expect_equal "a missing library leaves the program running (fail open)" "$("$WORK/toy" 2>&1 | tr '\n' ' ')" "toy running "
expect_status "the program exits cleanly without the library" 0 "$WORK/toy"
mv "$STUB.away" "$STUB"

expect_status "a different path is reported as not matching" 3 perl "$TOOL" status "$WORK/toy" "$WORK/other/PrismShade.dylib"

perl "$TOOL" remove "$WORK/toy" > /dev/null
codesign --force --sign - "$WORK/toy" > /dev/null 2>&1
expect_equal "the stub no longer loads after remove (negative control)" "$("$WORK/toy" 2>&1)" "toy running"
expect_status "status reports the command gone" 1 perl "$TOOL" status "$WORK/toy" "$STUB"

cp "$WORK/pristine" "$WORK/round"
perl "$TOOL" add "$WORK/round" "$STUB" > /dev/null
perl "$TOOL" remove "$WORK/round" "$STUB" > /dev/null
expect_equal "remove restores the original bytes" "$(cmp "$WORK/round" "$WORK/pristine" && echo same)" "same"

LONG="$WORK/$(printf 'd%.0s' $(seq 1 150))/PrismShade.dylib"
cp "$WORK/pristine" "$WORK/tight"
perl "$TOOL" add "$WORK/tight" "$STUB" > /dev/null
cp "$WORK/tight" "$WORK/tight-before"
expect_status "a command that does not fit is refused" 2 perl "$TOOL" add "$WORK/tight" "$LONG"
expect_equal "a refused edit leaves the file as it was" "$(cmp "$WORK/tight" "$WORK/tight-before" && echo same)" "same"

xcrun clang -arch arm64 -arch x86_64 -Wl,-headerpad,0x80 "$WORK/toy.c" -o "$WORK/fat"
cp "$WORK/fat" "$WORK/fat-pristine"
expect_equal "a universal file reports both slices" "$(perl "$TOOL" info "$WORK/fat" | wc -l | tr -d ' ')" "2"
perl "$TOOL" add "$WORK/fat" "$STUB" > /dev/null
expect_status "every slice of a universal file takes the command" 0 perl "$TOOL" status "$WORK/fat" "$STUB"
perl "$TOOL" remove "$WORK/fat" > /dev/null
expect_equal "remove restores a universal file byte for byte" "$(cmp "$WORK/fat" "$WORK/fat-pristine" && echo same)" "same"

cp /etc/hosts "$WORK/not-macho"
expect_status "a file that is not Mach-O is refused" 2 perl "$TOOL" add "$WORK/not-macho" "$STUB"
expect_status "a relative library path is refused" 2 perl "$TOOL" add "$WORK/toy" "runtime/PrismShade.dylib"

perl "$TOOL" add "$WORK/round" "$WORK/old-place/PrismShade.dylib" > /dev/null
expect_status "a command under another path is reported as stale" 3 perl "$TOOL" status "$WORK/round" "$STUB"
perl "$TOOL" remove "$WORK/round" > /dev/null
expect_equal "remove without a path clears a stale command" "$(cmp "$WORK/round" "$WORK/pristine" && echo same)" "same"

if [[ "$FAILURES" != "0" ]]; then
   echo "$FAILURES check(s) failed" >&2
   exit 1
fi

echo "All load command checks passed."
