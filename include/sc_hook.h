/*
 * sc_hook.h — shared declarations for libscrtlhook
 *
 * StarCraft Remastered "Real-time Lighting" enabler for Apple Silicon.
 * Intercepts IOKit registry queries that would otherwise return NULL
 * for VRAM-related keys on Apple Silicon, returning a non-NULL value
 * derived from `hw.memsize` so the game enables real-time lighting.
 *
 * Copyright 2026 The sc-rtl-hook authors
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *     http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */
#ifndef SC_HOOK_H
#define SC_HOOK_H

#include <stdbool.h>
#include <stdint.h>
#include <stdarg.h>

#ifdef __cplusplus
extern "C" {
#endif

/* ---------- configuration (populated from env in init.m) ---------- */

typedef struct {
    bool        disabled;          /* SC_HOOK_DISABLE=1 -> all hooks pass-through */
    bool        log_enabled;       /* SC_HOOK_LOG=1 */
    const char *log_file_path;     /* SC_HOOK_LOG_FILE (NULL -> stderr) */

    /* Reported VRAM size. Default is the system's physical unified
     * memory size (hw.memsize). The whole point of the hook is to
     * make `VRAM,totalMB` / `VRAM,totalsize` resolve to a non-NULL
     * sane number on Apple Silicon, where they would otherwise be
     * absent. SC_FAKE_VRAM_MB overrides. */
    uint64_t    vram_bytes;
    uint32_t    vram_mb;

    /* CFType for VRAM,totalsize: 0 = CFData(8 bytes LE u64), 1 = CFNumber(SInt64).
     * Default 0 since that's what Intel Macs natively reported and is
     * what observation says StarCraft Remastered expects. */
    int         vram_totalsize_as_cfnumber;  /* SC_VRAM_TOTALSIZE_AS_CFNUMBER */
} sc_hook_config_t;

extern sc_hook_config_t g_sc_cfg;

/* ---------- logging ---------- */

void sc_log_init(void);
void sc_log_shutdown(void);

/* No-op when logging disabled. */
__attribute__((format(printf, 1, 2)))
void sc_logf(const char *fmt, ...);

/* ---------- hook installation ---------- */

void sc_install_iokit_hooks(void);

#ifdef __cplusplus
}
#endif

#endif /* SC_HOOK_H */
