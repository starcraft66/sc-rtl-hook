#!/usr/bin/env bash
#
# uninstall.sh — undo install.sh.
#
# Restores the original (Blizzard-signed) StarCraft binary from its
# .original sibling and removes the injected dylib.
#
# Copyright 2026 The sc-rtl-hook authors
# Licensed under the Apache License, Version 2.0.
# See LICENSE for details.

set -euo pipefail

GAME_APP="${SC_APP:-/Applications/StarCraft/x86_64/StarCraft.app}"
GAME_BIN="${GAME_APP}/Contents/MacOS/StarCraft"
GAME_BIN_BAK="$(dirname "${GAME_APP}")/StarCraft.original"
# Legacy backup location used by an earlier install.sh — also handled.
GAME_BIN_BAK_LEGACY="${GAME_BIN}.bak"
HOOK_DYLIB_DST="${GAME_APP}/Contents/Frameworks/libscrtlhook.dylib"

# Resolve which backup to use.
if [[ -f "${GAME_BIN_BAK}" ]]; then
    BAK_SRC="${GAME_BIN_BAK}"
elif [[ -f "${GAME_BIN_BAK_LEGACY}" ]]; then
    BAK_SRC="${GAME_BIN_BAK_LEGACY}"
else
    echo "error: no backup found." >&2
    echo "       Looked at: ${GAME_BIN_BAK}" >&2
    echo "       Looked at: ${GAME_BIN_BAK_LEGACY}" >&2
    echo "       Nothing to uninstall." >&2
    exit 1
fi

echo "[uninstall] restoring original binary from: ${BAK_SRC}"
mv -f "${BAK_SRC}" "${GAME_BIN}"

if [[ -f "${HOOK_DYLIB_DST}" ]]; then
    echo "[uninstall] removing injected dylib"
    rm -f "${HOOK_DYLIB_DST}"
fi

echo "[uninstall] verifying:"
if otool -L "${GAME_BIN}" 2>/dev/null | grep -F "libscrtlhook.dylib" >/dev/null; then
    echo "  [fail] libscrtlhook reference still present — restore failed" >&2
    exit 1
fi
echo "  [ok] libscrtlhook reference removed"

if codesign -v --no-strict "${GAME_BIN}" 2>/dev/null; then
    echo "  [ok] binary code signature valid (Blizzard original)"
else
    echo "  [warn] binary code signature did not verify"
    echo "         (this is unexpected; the .original should have been pristine)"
fi

echo "[uninstall] DONE."
