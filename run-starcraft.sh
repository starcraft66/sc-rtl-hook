#!/usr/bin/env bash
#
# run-starcraft.sh — launch StarCraft Remastered with libscrtlhook.dylib
# injected, bypassing the Battle.net launcher.
#
# Copyright 2026 The sc-rtl-hook authors
# Licensed under the Apache License, Version 2.0.
# See LICENSE for details.
#
# Why bypass the Battle.net launcher: the launcher binary uses Apple's
# hardened runtime, which causes dyld to strip DYLD_INSERT_LIBRARIES
# from spawned children. Launching the game's own binary directly
# preserves the env vars all the way through.
#
# Usage:
#   ./run-starcraft.sh                 # run with logging off
#   SC_HOOK_LOG=1 ./run-starcraft.sh   # log to stderr
#   SC_HOOK_LOG=1 SC_HOOK_LOG_FILE=/tmp/sc-rtl.log ./run-starcraft.sh
#
# Override the spoof at launch time:
#   SC_FAKE_VRAM_MB=4096 SC_FAKE_VENDOR_ID=0x10de ./run-starcraft.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HOOK_DYLIB="${SCRIPT_DIR}/libscrtlhook.dylib"
GAME_BIN="/Applications/StarCraft/x86_64/StarCraft.app/Contents/MacOS/StarCraft"

if [[ ! -f "${HOOK_DYLIB}" ]]; then
    echo "error: ${HOOK_DYLIB} not found. Run 'make' first." >&2
    exit 1
fi

if [[ ! -x "${GAME_BIN}" ]]; then
    echo "error: StarCraft binary not found at ${GAME_BIN}" >&2
    exit 1
fi

# DYLD_INSERT_LIBRARIES will be stripped by the dynamic loader if the
# target is hardened-runtime; we already verified StarCraft itself is
# *not* hardened (codesign flags=0x0), so this works as-is.
export DYLD_INSERT_LIBRARIES="${HOOK_DYLIB}"

# Optional: keep the rosetta-translated process from being killed by
# AMFI when something looks slightly off. (Harmless if unset.)
export DYLD_FORCE_FLAT_NAMESPACE="${DYLD_FORCE_FLAT_NAMESPACE:-0}"

echo "[run-starcraft] injecting: ${HOOK_DYLIB}"
echo "[run-starcraft] launching: ${GAME_BIN}"
if [[ "${SC_HOOK_LOG:-0}" != "0" ]]; then
    echo "[run-starcraft] logging:   SC_HOOK_LOG=${SC_HOOK_LOG} SC_HOOK_LOG_FILE=${SC_HOOK_LOG_FILE:-(stderr)}"
fi
echo

# exec so signals (Cmd-C in the terminal) propagate cleanly.
exec "${GAME_BIN}" "$@"
