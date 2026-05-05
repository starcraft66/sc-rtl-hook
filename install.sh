#!/usr/bin/env bash
#
# install.sh — bake libscrtlhook into StarCraft Remastered.
#
# Adds an LC_LOAD_WEAK_DYLIB load command to the StarCraft binary so
# our hook is loaded by dyld on every launch, regardless of whether
# the game is started from Battle.net, the dock, the launcher, etc.
#
# The original binary is preserved at <bundle-parent>/StarCraft.original
# (deliberately *outside* the .app, so codesign doesn't try to validate
# it as a bundle component) and can be restored with uninstall.sh.
#
# Copyright 2026 The sc-rtl-hook authors
# Licensed under the Apache License, Version 2.0.
# See LICENSE for details.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
GAME_APP="${SC_APP:-/Applications/StarCraft/x86_64/StarCraft.app}"
GAME_BIN="${GAME_APP}/Contents/MacOS/StarCraft"
GAME_FRAMEWORKS="${GAME_APP}/Contents/Frameworks"
INFO_PLIST="${GAME_APP}/Contents/Info.plist"

# Backup lives next to (not inside) the .app bundle to avoid being
# treated as a bundle component by codesign.
GAME_BIN_BAK="$(dirname "${GAME_APP}")/StarCraft.original"

HOOK_DYLIB_SRC="${SCRIPT_DIR}/libscrtlhook.dylib"
HOOK_DYLIB_DST="${GAME_FRAMEWORKS}/libscrtlhook.dylib"
PATCHER="${SCRIPT_DIR}/tools/insert_dylib_lc.py"

# ---------- pre-flight checks -----------------------------------------

if [[ ! -f "${HOOK_DYLIB_SRC}" ]]; then
    echo "error: ${HOOK_DYLIB_SRC} not found." >&2
    echo "       Build it first with:  make" >&2
    exit 1
fi
if [[ ! -x "${PATCHER}" ]]; then
    echo "error: patcher not executable: ${PATCHER}" >&2
    exit 1
fi
if [[ ! -d "${GAME_APP}" ]]; then
    echo "error: StarCraft.app not found at ${GAME_APP}" >&2
    echo "       Set SC_APP=<path> if it's installed somewhere else." >&2
    exit 1
fi
if [[ ! -f "${GAME_BIN}" ]]; then
    echo "error: game binary missing: ${GAME_BIN}" >&2
    exit 1
fi
if [[ -e "${GAME_BIN_BAK}" ]]; then
    echo "error: backup already exists: ${GAME_BIN_BAK}" >&2
    echo "       Looks like the hook is already installed." >&2
    echo "       Run ./uninstall.sh first, or remove the backup manually." >&2
    exit 1
fi
if [[ ! -d "${GAME_FRAMEWORKS}" ]]; then
    echo "error: Frameworks dir missing: ${GAME_FRAMEWORKS}" >&2
    exit 1
fi

# Identity / version banner
SC_VERSION="$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "${INFO_PLIST}" 2>/dev/null || echo unknown)"
SC_ID="$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "${INFO_PLIST}" 2>/dev/null || echo unknown)"
echo "[install] target: ${GAME_APP}"
echo "[install]   bundle id:      ${SC_ID}"
echo "[install]   bundle version: ${SC_VERSION}"

# Refuse if it's not StarCraft. Soft check; user can override with SC_FORCE=1.
if [[ "${SC_ID}" != "com.blizzard.Starcraft" && "${SC_FORCE:-0}" != "1" ]]; then
    echo "error: bundle id '${SC_ID}' is not com.blizzard.Starcraft" >&2
    echo "       Set SC_FORCE=1 to bypass this check." >&2
    exit 1
fi

# ---------- backup (outside the bundle) -------------------------------

echo "[install] backing up: ${GAME_BIN##*/} -> ${GAME_BIN_BAK}"
cp -p "${GAME_BIN}" "${GAME_BIN_BAK}"

# ---------- copy dylib ------------------------------------------------

echo "[install] copying dylib into bundle Frameworks"
cp -p "${HOOK_DYLIB_SRC}" "${HOOK_DYLIB_DST}"

# ---------- patch -----------------------------------------------------

echo "[install] inserting LC_LOAD_WEAK_DYLIB"
python3 "${PATCHER}" "${GAME_BIN}"

# ---------- re-sign ---------------------------------------------------

# We modified the binary's bytes; the kernel will refuse to load it
# unless its CDHash matches its embedded signature. Ad-hoc-sign just
# the affected files: the binary and our dylib.
#
# We deliberately do NOT do `codesign --deep` on the entire .app:
# StarCraft's bundle contains a Chromium Embedded Framework subtree
# inside Contents/XPCServices/BrowserProxy.xpc with non-standard
# Helper layouts that codesign --deep can't resign cleanly. Since
# the host binary has no library validation and no hardened runtime,
# the bundle's outer signature is irrelevant at runtime — only the
# binary's own CDHash matters, which we re-establish here.
echo "[install] re-signing binary and dylib (ad-hoc)"
codesign --force --sign - "${GAME_BIN}"
codesign --force --sign - "${HOOK_DYLIB_DST}"

# ---------- verify ----------------------------------------------------

echo "[install] verifying:"

# (a) Our LC reference is present.
if otool -L "${GAME_BIN}" | grep -F "libscrtlhook.dylib" >/dev/null; then
    echo "  [ok] libscrtlhook.dylib reference present in StarCraft binary"
else
    echo "  [fail] libscrtlhook.dylib reference NOT found" >&2
    exit 1
fi

# (b) The binary's own embedded signature is internally consistent.
# Use --no-strict so we don't get false-failed by the bundle's now-stale
# outer resource seal (which doesn't matter at runtime).
if codesign -v --no-strict "${GAME_BIN}" >/dev/null 2>&1; then
    echo "  [ok] binary code signature valid (ad-hoc)"
else
    # Bundle outer seal is expected to be inconsistent now; check more
    # narrowly that the binary's own CodeDirectory is intact.
    if codesign -dv "${GAME_BIN}" 2>&1 | grep -q "Signature=adhoc"; then
        echo "  [ok] binary self-signature is ad-hoc (bundle outer seal stale, harmless)"
    else
        echo "  [fail] binary lacks valid self-signature" >&2
        exit 1
    fi
fi

# (c) Dylib in place.
if [[ -f "${HOOK_DYLIB_DST}" ]]; then
    echo "  [ok] dylib in place: ${HOOK_DYLIB_DST}"
else
    echo "  [fail] dylib missing from ${HOOK_DYLIB_DST}" >&2
    exit 1
fi

# (d) Backup in place.
if [[ -f "${GAME_BIN_BAK}" ]]; then
    echo "  [ok] backup at: ${GAME_BIN_BAK}"
else
    echo "  [fail] backup missing" >&2
    exit 1
fi

cat <<EOF

[install] DONE.

Launch StarCraft however you like (Battle.net, dock, etc.). The hook
will load automatically.

To enable diagnostic logging on the next launch:
  launchctl setenv SC_HOOK_LOG 1
  launchctl setenv SC_HOOK_LOG_FILE /tmp/sc-rtl.log
  # then launch the game; tail -f /tmp/sc-rtl.log to watch
  # turn it back off with:
  launchctl unsetenv SC_HOOK_LOG
  launchctl unsetenv SC_HOOK_LOG_FILE

To uninstall:  ./uninstall.sh
EOF
