#!/bin/bash
set -euo pipefail

# Launch the client through the selected loader (PS_LOADER, default
# dyld-insert). The client must already be prepared for that loader; see
# `tools/psdev loader status` and `tools/psdev loader prepare`.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
PROFILE="${PS_PROFILE:-development}"
DYLIB="${INJECT_DYLIB:-$ROOT/out/$PROFILE/artifacts/PrismShade.dylib}"

source "$HERE/loaders/select.sh"

exec "$LOADER_SCRIPT" launch "$DYLIB" "$@"
