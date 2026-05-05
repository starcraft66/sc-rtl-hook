#!/usr/bin/env python3
"""
insert_dylib_lc.py — append an LC_LOAD_WEAK_DYLIB to a 64-bit Mach-O.

Idempotent: if the requested dylib path is already referenced by any
existing dylib load command, the binary is left untouched.

The new LC is written into the zero-padding region between the end of
the existing load commands and the file offset of the first section.
File size therefore does not change.

Usage:
    insert_dylib_lc.py <path-to-mach-o> [dylib_path]

If dylib_path is omitted, defaults to
    @loader_path/../Frameworks/libscrtlhook.dylib

The Mach-O must be re-signed afterwards (e.g. ad-hoc via
`codesign --force --sign - <path>`), since we changed the bytes and the
existing CDHash is now invalid.

Copyright 2026 The sc-rtl-hook authors

Licensed under the Apache License, Version 2.0 (the "License");
you may not use this file except in compliance with the License.
You may obtain a copy of the License at

    http://www.apache.org/licenses/LICENSE-2.0

Unless required by applicable law or agreed to in writing, software
distributed under the License is distributed on an "AS IS" BASIS,
WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
See the License for the specific language governing permissions and
limitations under the License.
"""

import os
import struct
import sys


# ---------- Mach-O constants -----------------------------------------

MH_MAGIC_64           = 0xFEEDFACF

LC_REQ_DYLD           = 0x80000000

LC_SEGMENT_64         = 0x19
LC_LOAD_DYLIB         = 0x0C
LC_LOAD_WEAK_DYLIB    = 0x18 | LC_REQ_DYLD
LC_REEXPORT_DYLIB     = 0x1F | LC_REQ_DYLD
LC_LOAD_UPWARD_DYLIB  = 0x23 | LC_REQ_DYLD
LC_LAZY_LOAD_DYLIB    = 0x20

DYLIB_LIKE_CMDS = {
    LC_LOAD_DYLIB,
    LC_LOAD_WEAK_DYLIB,
    LC_REEXPORT_DYLIB,
    LC_LOAD_UPWARD_DYLIB,
    LC_LAZY_LOAD_DYLIB,
}

MACH_HEADER_64_SIZE   = 32   # struct mach_header_64
SEGMENT_64_HEADER     = 72   # struct segment_command_64 (without sections)
SECTION_64_SIZE       = 80   # struct section_64

DEFAULT_DYLIB = "@loader_path/../Frameworks/libscrtlhook.dylib"


# ---------- helpers --------------------------------------------------

def die(msg):
    sys.stderr.write(f"insert_dylib_lc: error: {msg}\n")
    sys.exit(1)


def round_up(n, alignment):
    return (n + alignment - 1) & ~(alignment - 1)


def find_first_section_offset(data, ncmds):
    """Smallest non-zero file offset across all sections in all
    LC_SEGMENT_64 commands. That's the high-water mark for how much
    headroom we have after the load-command region."""
    off = MACH_HEADER_64_SIZE
    min_off = None
    for _ in range(ncmds):
        cmd, cmdsize = struct.unpack_from("<II", data, off)
        if cmd == LC_SEGMENT_64:
            nsects = struct.unpack_from("<I", data, off + 64)[0]
            for j in range(nsects):
                soff = off + SEGMENT_64_HEADER + j * SECTION_64_SIZE
                sec_file_off = struct.unpack_from("<I", data, soff + 48)[0]
                if sec_file_off != 0 and (min_off is None or sec_file_off < min_off):
                    min_off = sec_file_off
        off += cmdsize
    return min_off


def already_patched(data, ncmds, dylib_path):
    off = MACH_HEADER_64_SIZE
    for _ in range(ncmds):
        cmd, cmdsize = struct.unpack_from("<II", data, off)
        if cmd in DYLIB_LIKE_CMDS:
            name_off = struct.unpack_from("<I", data, off + 8)[0]
            name_start = off + name_off
            try:
                name_end = data.index(b"\x00", name_start, off + cmdsize)
            except ValueError:
                name_end = off + cmdsize
            existing = bytes(data[name_start:name_end]).decode("utf-8", errors="replace")
            if existing == dylib_path:
                return True
        off += cmdsize
    return False


def build_load_dylib_lc(cmd_id, dylib_path):
    """Construct a `dylib_command` followed by the NUL-terminated path,
    8-byte aligned. Returns the bytes."""
    name_bytes = dylib_path.encode("utf-8") + b"\x00"
    cmdsize = round_up(24 + len(name_bytes), 8)

    buf = bytearray(cmdsize)
    # struct dylib_command {
    #   uint32_t cmd;
    #   uint32_t cmdsize;
    #   /* dylib */
    #   uint32_t name.offset;       // offset from start of LC
    #   uint32_t timestamp;
    #   uint32_t current_version;
    #   uint32_t compatibility_version;
    # };
    struct.pack_into("<II", buf, 0, cmd_id, cmdsize)
    struct.pack_into("<I", buf, 8, 24)         # name.offset
    struct.pack_into("<I", buf, 12, 2)         # timestamp (cosmetic)
    struct.pack_into("<I", buf, 16, 0x00010000) # current_version 1.0
    struct.pack_into("<I", buf, 20, 0x00010000) # compat_version 1.0
    buf[24:24 + len(name_bytes)] = name_bytes
    return bytes(buf)


# ---------- main entry point -----------------------------------------

def main(argv):
    if len(argv) < 2 or argv[1] in ("-h", "--help"):
        sys.stdout.write(__doc__)
        sys.exit(0 if len(argv) >= 2 else 2)

    path = argv[1]
    dylib_path = argv[2] if len(argv) > 2 else DEFAULT_DYLIB

    with open(path, "rb") as f:
        data = bytearray(f.read())

    if len(data) < MACH_HEADER_64_SIZE:
        die("file is too small to be Mach-O")

    magic = struct.unpack_from("<I", data, 0)[0]
    if magic != MH_MAGIC_64:
        die(f"not a 64-bit Mach-O thin file (magic=0x{magic:08x}); "
            "fat/multi-arch binaries must be sliced first")

    ncmds, sizeofcmds = struct.unpack_from("<II", data, 16)
    if ncmds == 0 or sizeofcmds == 0:
        die("malformed header: no load commands")

    if already_patched(data, ncmds, dylib_path):
        print(f"insert_dylib_lc: already patched (LC for '{dylib_path}' present)")
        return 0

    first_section_off = find_first_section_offset(data, ncmds)
    if first_section_off is None:
        die("no LC_SEGMENT_64 sections found; refusing to patch")

    end_of_lcs = MACH_HEADER_64_SIZE + sizeofcmds
    free_space = first_section_off - end_of_lcs
    if free_space < 0:
        die(f"computed negative free space (sizeofcmds={sizeofcmds}, "
            f"first_section_off={first_section_off})")

    new_lc = build_load_dylib_lc(LC_LOAD_WEAK_DYLIB, dylib_path)
    if len(new_lc) > free_space:
        die(f"not enough headroom in load-command region: "
            f"new LC needs {len(new_lc)} bytes, have {free_space} free")

    # Sanity-check: the headroom we're about to write into must currently
    # be all zeros, otherwise we'd be clobbering real data.
    region = data[end_of_lcs:end_of_lcs + len(new_lc)]
    if any(b != 0 for b in region):
        die(f"refusing to patch: bytes [{end_of_lcs:#x}..{end_of_lcs+len(new_lc):#x}) "
            "are not all zero")

    # Overwrite zero padding with the new LC; file size unchanged.
    data[end_of_lcs:end_of_lcs + len(new_lc)] = new_lc

    # Bump ncmds and sizeofcmds in the mach_header_64.
    new_ncmds = ncmds + 1
    new_sizeofcmds = sizeofcmds + len(new_lc)
    struct.pack_into("<II", data, 16, new_ncmds, new_sizeofcmds)

    # Atomic-ish write: write to a sibling, then rename.
    tmp_path = path + ".tmp_insert_dylib"
    with open(tmp_path, "wb") as f:
        f.write(data)
    os.chmod(tmp_path, os.stat(path).st_mode)
    os.replace(tmp_path, path)

    print(f"insert_dylib_lc: patched {path}")
    print(f"  added LC_LOAD_WEAK_DYLIB -> {dylib_path}")
    print(f"  ncmds: {ncmds} -> {new_ncmds}")
    print(f"  sizeofcmds: {sizeofcmds} -> {new_sizeofcmds}")
    print(f"  free space remaining: {free_space - len(new_lc)} bytes")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv) or 0)
