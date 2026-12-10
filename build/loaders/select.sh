#!/bin/bash

# Sourced helper. Resolves PS_LOADER to its delivery script so callers never
# name a concrete loader. Sets LOADER_NAME and LOADER_SCRIPT.

LOADERS_DIRECTORY="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LOADER_NAME="${PS_LOADER:-dyld-insert}"
LOADER_SCRIPT="$LOADERS_DIRECTORY/$LOADER_NAME/loader.sh"

if [[ ! -x "$LOADER_SCRIPT" ]]; then
   echo "error: unknown loader '$LOADER_NAME' (no executable $LOADER_SCRIPT)" >&2
   echo "known loaders:" >&2

   for candidate in "$LOADERS_DIRECTORY"/*/loader.sh; do
      echo "   $(basename "$(dirname "$candidate")")" >&2
   done

   exit 2
fi
