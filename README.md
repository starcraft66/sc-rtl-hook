# sc-rtl-hook

[![License: Apache 2.0](https://img.shields.io/badge/License-Apache%202.0-blue.svg)](LICENSE)

Re-enables the **Real-time Lighting** option in StarCraft Remastered on
Apple Silicon Macs.

> The "Real-time Lighting" graphics option in StarCraft Remastered is
> greyed-out on Apple Silicon (and on any Mac with an integrated Apple
> GPU) because the game's hardware probe expects a non-zero
> `VRAM,totalMB` value from IOKit, which doesn't exist on
> unified-memory architectures. This is a runtime hook — a small dylib
> baked into the StarCraft binary's load commands — that intercepts
> that one IOKit query and reports the system's actual unified-memory
> capacity instead. The lighting toggle becomes selectable, the
> setting works correctly in-game.
>
> No source-code modifications, no SIP changes, no kernel extensions.

## What it does

StarCraft Remastered queries IOKit at startup for the GPU's
`VRAM,totalMB` / `VRAM,totalsize` properties. On Intel Macs with
discrete GPUs those keys hold the card's VRAM size in megabytes /
bytes, and the game uses them to decide whether to enable real-time
lighting. On Apple Silicon (unified memory) the IOAccelerator entry
doesn't expose those keys at all — they come back NULL — so the game
falls back to "no VRAM detected" and forces the option off.

This project ships `libscrtlhook.dylib`, an `x86_64` dylib that
interposes `IORegistryEntryCreateCFProperty` and
`IORegistryEntrySearchCFProperty`. When the game queries the GPU
entry for the two VRAM keys, the hook returns the host's actual
unified-memory capacity (from `sysctl hw.memsize`) instead of NULL.
Same idea as the Linux/wine fixes ([dxvk #4396][dxvk],
[wine MR 4466][wine]) but adapted to macOS IOKit.

The hook is deliberately minimal: only the two VRAM keys are
synthesised, on the GPU subtree only. Every other registry key the
game reads — `vendor-id`, `device-id`, `model`, `MetalPluginName`,
`PerformanceStatistics`, etc. — passes through to the real value
unmodified. The game doesn't query those for the lighting check, and
not touching them avoids any chance of inconsistent state.

[dxvk]: https://github.com/doitsujin/dxvk/issues/4396
[wine]: https://gitlab.winehq.org/wine/wine/-/merge_requests/4466

## How injection works

The hook is injected by adding an `LC_LOAD_WEAK_DYLIB` load command
to the StarCraft Mach-O binary, pointing at the dylib placed in the
app's `Contents/Frameworks/`. The binary is re-signed ad-hoc after
modification.

**Why not `DYLD_INSERT_LIBRARIES`?** StarCraft, when launched outside
the Battle.net process tree, bounces back through the Battle.net
launcher to be re-spawned. Battle.net's helper has hardened runtime,
which strips `DYLD_*` env vars from spawned children. Baking the dylib
into the binary's load commands sidesteps that — dyld loads it
unconditionally, regardless of how the game was started.

The binary has `codesign` flags `0x0` (no hardened runtime, no library
validation), which is what makes ad-hoc re-signing acceptable to
the kernel and the dyld loader.

## Build

```
make
```

Produces `libscrtlhook.dylib`, ad-hoc signed. Always built `x86_64`
even on Apple Silicon hosts because StarCraft is x86_64 (Rosetta 2)
and a loaded dylib must match the host arch.

## Install

```
./install.sh                # or: make install
```

What it does:

1. Backs up `StarCraft` → `StarCraft.bak`.
2. Copies `libscrtlhook.dylib` into the bundle's `Frameworks/` dir.
3. Inserts an `LC_LOAD_WEAK_DYLIB` load command (`tools/insert_dylib_lc.py`).
4. Re-signs the binary ad-hoc.
5. Verifies `otool -L` shows our dylib reference and the new signature is valid.

After install, **launch StarCraft normally** — Battle.net, dock icon,
LaunchPad, anything works. The hook is loaded automatically.

## Uninstall

```
./uninstall.sh              # or: make uninstall
```

Restores `StarCraft.bak` over the patched binary and removes the dylib.
After uninstall the binary has its original Blizzard developer-id
signature again.

## Diagnostic logging

Because the hook is now permanently injected, env vars set in your
shell don't reach Battle.net-spawned game processes. To enable
logging globally for the next StarCraft launch:

```
launchctl setenv SC_HOOK_LOG 1
launchctl setenv SC_HOOK_LOG_FILE /tmp/sc-rtl.log
# launch StarCraft (Battle.net, etc.)
tail -f /tmp/sc-rtl.log

# when done:
launchctl unsetenv SC_HOOK_LOG
launchctl unsetenv SC_HOOK_LOG_FILE
```

You should see lines like:

```
[sc-rtl-hook] === log start … ===
[sc-rtl-hook] cfg: vram=65536 MB (68719476736 bytes) totalsize_as_cfnumber=0 disabled=0
[sc-rtl-hook] IOKit hooks armed (interpose: …)
[sc-rtl-hook] CreateCFProperty[GPU] entry=AGXAcceleratorG13X … key=VRAM,totalMB real=<NULL> -> spoofed=CFNumber<65536>
[sc-rtl-hook] CreateCFProperty[GPU] entry=AGXAcceleratorG13X … key=PerformanceStatistics -> CFDictionary[11] (passthrough)
…
```

If you don't see any `[sc-rtl-hook]` lines, the dylib isn't being
loaded. Most likely the install was overwritten by a Battle.net
update — re-run `./install.sh`.

## Configuration (env vars)

All optional. Read once at hook load (constructor).

| Variable                          | Default              | What |
| --------------------------------- | -------------------- | ---- |
| `SC_HOOK_LOG=1`                   | off                  | Enable diagnostic logging. |
| `SC_HOOK_LOG_FILE=/path/file.log` | stderr               | Redirect log output to a file. Required for Battle.net-spawned game (no stderr). |
| `SC_HOOK_DISABLE=1`               | off                  | Kill switch: load dylib but pass everything through unchanged. |
| `SC_FAKE_VRAM_MB=N`               | `hw.memsize` in MB   | Override the reported VRAM size. By default we report the host's physical unified-memory capacity. |
| `SC_VRAM_TOTALSIZE_AS_CFNUMBER=1` | off                  | Return `VRAM,totalsize` as a `CFNumber` (uint64) instead of `CFData` (8 bytes LE). Try if the default doesn't unlock RTL on a future SC version. |

Persistent values for everyone (apply via `launchctl setenv` like the
log vars above).

## Verifying it worked

1. `./install.sh`.
2. Launch the game.
3. **Options → Video → Real-time Lighting**. The checkbox should be
   enabled (no longer greyed-out / forced off).
4. Toggle it on, exit, re-launch — `defaults read com.blizzard.Starcraft RealtimeLightingEnabled` should be `1`.
5. Load any mission with explosions/casters. Confirm dynamic
   point-lights render on units.

## Internals

* **Mach-O patching.** `tools/insert_dylib_lc.py` is a ~150-line
  pure-Python 3 patcher (no deps; uses macOS-bundled python3). It
  reads the 64-bit Mach-O header, refuses if not a thin x86_64
  binary, finds the smallest section file offset to compute available
  load-command headroom, and writes a new
  `LC_LOAD_WEAK_DYLIB` into the zero padding between the existing
  load commands and the first section. Header `ncmds` and
  `sizeofcmds` are bumped accordingly. Idempotent.

* **`LC_LOAD_WEAK_DYLIB` (not `LC_LOAD_DYLIB`).** Weak means: if the
  dylib is missing or unloadable, dyld continues without it instead
  of failing the launch. Important safety property — deleting
  `Frameworks/libscrtlhook.dylib` doesn't brick the game.

* **Why interpose `IORegistryEntryCreateCFProperty`.** Strings in the
  StarCraft binary explicitly call out IOKit functions
  (`IOServiceMatching`, `IORegistryEntryCreateCFProperty`,
  `IORegistryEntrySearchCFProperty`, `IORegistryEntryGetParentEntry`,
  …) and the property keys it reads — including the two we care
  about, `VRAM,totalsize` and `VRAM,totalMB`. Interposing the
  property reader is the single chokepoint that catches both.

* **Why `entry_is_gpu` filtering.** Even though we only spoof VRAM
  keys (which are GPU-specific), the filter is kept as defence-in-
  depth: it ensures the hook can never alter a non-GPU entry's
  properties even if a future change broadens the spoof set.

* **The encrypted `__text` section** (Blizzard's anti-tamper) is
  irrelevant: we don't patch any code, only add a load command and
  intercept exported system APIs. The decryption happens during
  `__INIT0` long after dyld has loaded our dylib.

### Known issue: Battle.net's NGDP repair overwrites the patch

Battle.net's content-distribution agent runs an integrity check on
the StarCraft install (typically: when the game exits, on launcher
startup, or periodically). When it detects our patched binary, it
restores the original from CDN — silently, often labelled as a
"~46 MB update" in the Battle.net UI. After this happens, RTL goes
back to being greyed-out and you need to re-run `./install.sh`.

Workarounds that work today:

* **Accept the re-install workflow.** Run `./install.sh` whenever
  RTL goes missing. Takes ~1 second.

* **Quit Battle.net before launching the game** (right-click tray
  → Quit), and **launch the binary directly**:
  ```sh
  /Applications/StarCraft/x86_64/StarCraft.app/Contents/MacOS/StarCraft -launch -uid s1
  ```
  No Agent running → no repair triggered. (You'll lose Battle.net
  presence/friends/online but for offline play this is fine.)

Future-work options to make the patch durable across Battle.net
checks:

* A LaunchAgent that watches the StarCraft binary and re-runs
  `install.sh` whenever the file changes.
* Reverse-engineer Battle.net Agent's hash-check and short-circuit
  it (more invasive; would need a second hook in Agent.app).
* Single-player / offline only. The hook is single-process: if
  you launch via Battle.net, the dylib loads in the StarCraft
  process and Battle.net itself is untouched.

## Contributing

Bug reports and PRs welcome. If you're filing an issue, please include:

* macOS version (`sw_vers`)
* Mac model / chip (`sysctl machdep.cpu.brand_string`)
* StarCraft Remastered version (`/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" /Applications/StarCraft/x86_64/StarCraft.app/Contents/Info.plist`)
* Output of a logged session:
  ```sh
  launchctl setenv SC_HOOK_LOG 1
  launchctl setenv SC_HOOK_LOG_FILE /tmp/sc-rtl.log
  # launch and reproduce, then:
  launchctl unsetenv SC_HOOK_LOG
  launchctl unsetenv SC_HOOK_LOG_FILE
  cat /tmp/sc-rtl.log
  ```

By submitting a contribution you agree it is licensed under the same
terms as the rest of the project (Apache License 2.0; see [LICENSE](LICENSE)).

## Disclaimer

This project is not affiliated with, endorsed by, or sponsored by
Blizzard Entertainment, Inc. **"Blizzard Entertainment"**, **"Battle.net"**,
**"StarCraft"**, and **"StarCraft Remastered"** are trademarks or
registered trademarks of Blizzard Entertainment, Inc.

Modifying the StarCraft binary may violate the StarCraft Remastered
End-User License Agreement. Use at your own risk. The authors of this
project assume no responsibility for any consequences arising from
the use of this software, including but not limited to account bans,
data loss, or other damages.
