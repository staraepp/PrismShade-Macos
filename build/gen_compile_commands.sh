#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
PROFILE="${PS_PROFILE:-development}"

cmake --preset "$PROFILE" -S "$PROJECT_ROOT"
ln -sfn "$PROJECT_ROOT/out/$PROFILE/compile_commands.json" "$PROJECT_ROOT/compile_commands.json"

echo "[gen] linked compile_commands.json from the $PROFILE build"
