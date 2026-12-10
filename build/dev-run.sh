#!/bin/bash
set -euo pipefail

# One-shot dev loop: kill, prepare, build, sign, launch, verify. The selected
# loader (PS_LOADER, default dyld-insert) prepares the client only when its
# status reports that preparation was lost, for example after a client update.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
APP="${ROBLOX_APP:-/Applications/Roblox.app}"
PLAYER="$APP/Contents/MacOS/RobloxPlayer"
PROFILE="${PS_PROFILE:-strict}"
DYLIB="$ROOT/out/$PROFILE/artifacts/PrismShade.dylib"
LAUNCH_LOG="/tmp/rbx_launch.log"

source "$HERE/loaders/select.sh"

if [[ ! -x "$PLAYER" ]]; then
   echo "FAIL: $PLAYER not found or not executable" >&2
   exit 1
fi

echo "==> Stopping any running client"
pkill -TERM -f "$PLAYER" 2>/dev/null || true
pkill -TERM -f "$APP/Contents/MacOS/RobloxCrashHandler" 2>/dev/null || true
sleep 1
pkill -KILL -f "$PLAYER" 2>/dev/null || true
pkill -KILL -f "$APP/Contents/MacOS/RobloxCrashHandler" 2>/dev/null || true

echo "==> Checking client preparation for loader: $LOADER_NAME"

if loader_status="$("$LOADER_SCRIPT" status)"; then
   echo "    $loader_status"
else
   echo "    $loader_status"
   echo "==> Preparing client for loader: $LOADER_NAME"
   "$LOADER_SCRIPT" prepare
fi

echo "==> Verifying profile: $PROFILE"
PS_PROFILE="$PROFILE" PS_LOADER="$LOADER_NAME" "$ROOT/tools/psdev" verify

echo "==> Signing dylib"
codesign -f -s - "$DYLIB"
codesign --verify --verbose=2 "$DYLIB"

# Wipe the diagnostics so anything we read afterwards belongs to this run only.
diagnostics=(
   /tmp/prismshade_ae.txt
   /tmp/prismshade_capture.txt
   /tmp/prismshade_config.txt
   /tmp/prismshade_deband.txt
   /tmp/prismshade_depth.txt
   /tmp/prismshade_flare.txt
   /tmp/prismshade_fx.txt
   /tmp/prismshade_fps.txt
   /tmp/prismshade_framehist.txt
   /tmp/prismshade_godray.txt
   /tmp/prismshade_grade.txt
   /tmp/prismshade_lut.txt
   /tmp/prismshade_pacing.txt
   /tmp/prismshade_perf.txt
   /tmp/prismshade_pixels.txt
   /tmp/prismshade_rce.txt
   /tmp/prismshade_rim.txt
   /tmp/prismshade_run.txt
   /tmp/prismshade_scene.txt
   /tmp/prismshade_sharp.txt
   /tmp/prismshade_ssr.txt
   /tmp/prismshade_ui.txt
   /tmp/prismshade_vsync.txt
   "$LAUNCH_LOG"
)
rm -f -- "${diagnostics[@]}"

echo "==> Launching"
# The checks below read the per-channel files. A person's run writes only the session log and
# the global log (ADR 0059), so a developer's run asks for the files as well.
export PS_DIAG_CHANNEL_FILES=1

# Loaders exec into the client, so this PID is the client PID the load banner
# must report.
PS_PROFILE="$PROFILE" PS_LOADER="$LOADER_NAME" INJECT_DYLIB="$DYLIB" \
   nohup "$HERE/launch.sh" "$@" >"$LAUNCH_LOG" 2>&1 &
client_pid=$!

echo "==> Waiting for the load banner"
deadline=$((SECONDS + 30))
banner=""
expected_banner="profile=$PROFILE loaded pid=$client_pid loader=$LOADER_NAME"

while [[ $SECONDS -lt $deadline ]]; do
   if [[ -f /tmp/prismshade_scene.txt ]]; then
      banner="$(grep -Fm1 "$expected_banner" /tmp/prismshade_scene.txt || true)"
   fi

   if [[ -n "$banner" ]]; then
      break
   fi

   sleep 1
done

if [[ -z "$banner" ]]; then
   echo "FAIL: no load banner after 30s -- runtime did not start through loader $LOADER_NAME"
   echo "--- launch log ---"
   tail -20 "$LAUNCH_LOG" 2>/dev/null || echo "(no log)"
   exit 1
fi

echo "OK: $banner"

if ! kill -0 "$client_pid" 2>/dev/null; then
   echo "FAIL: RobloxPlayer exited after initialization" >&2
   tail -40 "$LAUNCH_LOG" 2>/dev/null || true
   exit 1
fi

echo "==> Waiting for the hook control"
deadline=$((SECONDS + 15))
hook_control=""

while [[ $SECONDS -lt $deadline ]]; do
   hook_control="$(grep -Fm1 "nextDrawable hook installed pid=$client_pid " /tmp/prismshade_scene.txt 2>/dev/null || true)"

   if [[ -n "$hook_control" ]]; then
      break
   fi

   sleep 1
done

if [[ -z "$hook_control" ]]; then
   echo "FAIL: runtime started but the CAMetalLayer hook did not install" >&2
   tail -40 /tmp/prismshade_scene.txt 2>/dev/null || true
   exit 1
fi

echo "OK: $hook_control"

echo "==> Checking client stability"
stability_deadline=$((SECONDS + 8))

while [[ $SECONDS -lt $stability_deadline ]]; do
   if ! kill -0 "$client_pid" 2>/dev/null; then
      echo "FAIL: RobloxPlayer exited during the stability window" >&2
      tail -40 "$LAUNCH_LOG" 2>/dev/null || true
      exit 1
   fi

   sleep 1
done

process_name="$(ps -p "$client_pid" -o comm= 2>/dev/null || true)"

if [[ "$process_name" != "$PLAYER" ]]; then
   echo "FAIL: pid $client_pid is not the expected RobloxPlayer process" >&2
   echo "    observed command: ${process_name:-none}" >&2
   exit 1
fi

echo "OK: RobloxPlayer remained active for 8s (pid=$client_pid)"

artifact_sha256="$(shasum -a 256 "$DYLIB" | awk '{print $1}')"
run_metadata="pid=$client_pid profile=$PROFILE loader=$LOADER_NAME sha256=$artifact_sha256 dylib=$DYLIB"
printf '%s\n%s\n' "$banner" "$run_metadata" > /tmp/prismshade_run.txt

# The validation layers announce themselves with "Metal API/GPU Validation Enabled", which
# is not a report. GPU validation prints its reports as "Invalid Metal usage" only when
# MTL_SHADER_VALIDATION_REPORT_TO_STDERR is set.
validation_errors="$(grep -Ev "Metal (API|GPU) Validation Enabled" "$LAUNCH_LOG" 2>/dev/null \
   | grep -Eic "Metal.*(validation|error)|Invalid Metal usage|command buffer was aborted|failed assertion" || true)"
echo "    Metal validation errors: ${validation_errors:-0}"

if [[ "${validation_errors:-0}" -ne 0 ]]; then
   echo "FAIL: Metal validation errors were reported"
   exit 1
fi

echo
echo "Hooked render targets (positive control):"
head -5 /tmp/prismshade_rce.txt 2>/dev/null || echo "    (none yet -- no frames rendered)"

echo
echo "Grade activity:"
tail -3 /tmp/prismshade_scene.txt 2>/dev/null | grep "GRADE" || \
   echo "    (no GRADE lines yet -- join a game, then: tail -3 /tmp/prismshade_scene.txt)"

echo
echo "Build identity: $banner"
echo "Artifact SHA-256: $artifact_sha256"
echo "Dev run is active (pid=$client_pid profile=$PROFILE loader=$LOADER_NAME dylib=$DYLIB)"
