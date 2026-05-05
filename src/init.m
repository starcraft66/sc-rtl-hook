/*
 * init.m — library constructor for libscrtlhook.
 *
 * Runs before main() (when injected via DYLD_INSERT_LIBRARIES or via
 * an LC_LOAD_*_DYLIB load command). Reads environment variables to
 * populate g_sc_cfg, then bootstraps logging and prints a one-line
 * "armed" banner so users can confirm injection succeeded.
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

#include "sc_hook.h"

#include <ctype.h>
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/sysctl.h>
#include <sys/types.h>


/* Single global config. The default VRAM number is the host's physical
 * unified memory (hw.memsize), populated at constructor time. The
 * point isn't to lie about hardware capacity — it's to make
 * `VRAM,totalMB` resolve to a non-NULL sane number on Apple Silicon,
 * where the IOAccelerator entry doesn't expose that key at all
 * (because there's no separate VRAM in unified-memory architectures). */
sc_hook_config_t g_sc_cfg = {
    .disabled                   = false,
    .log_enabled                = false,
    .log_file_path              = NULL,

    .vram_bytes                 = 0,   /* filled in at runtime from sysctl */
    .vram_mb                    = 0,

    .vram_totalsize_as_cfnumber = 0,
};


/* ---------- env parsing helpers ------------------------------------- */

static bool
env_truthy(const char *name)
{
    const char *v = getenv(name);
    if (v == NULL || *v == '\0') return false;
    if (v[0] == '0' && v[1] == '\0') return false;
    if (strcasecmp(v, "false") == 0) return false;
    if (strcasecmp(v, "no")    == 0) return false;
    if (strcasecmp(v, "off")   == 0) return false;
    return true;
}

/* Parse a u64 with optional 0x/0X prefix; returns false on parse error. */
static bool
env_u64(const char *name, uint64_t *out)
{
    const char *v = getenv(name);
    if (v == NULL || *v == '\0') return false;
    while (isspace((unsigned char)*v)) ++v;

    int base = 10;
    if (v[0] == '0' && (v[1] == 'x' || v[1] == 'X')) {
        base = 16;
        v += 2;
    }
    char *end = NULL;
    errno = 0;
    unsigned long long val = strtoull(v, &end, base);
    if (errno != 0 || end == v) {
        return false;
    }
    *out = (uint64_t)val;
    return true;
}

static bool
env_u32(const char *name, uint32_t *out)
{
    uint64_t tmp = 0;
    if (!env_u64(name, &tmp)) return false;
    if (tmp > UINT32_MAX) return false;
    *out = (uint32_t)tmp;
    return true;
}


/* Read total physical memory via sysctl. Returns 0 on failure. */
static uint64_t
sc_query_physmem_bytes(void)
{
    uint64_t v = 0;
    size_t   sz = sizeof(v);
    if (sysctlbyname("hw.memsize", &v, &sz, NULL, 0) != 0) {
        return 0;
    }
    return v;
}


/* ---------- the constructor ----------------------------------------- */

__attribute__((constructor))
static void
sc_hook_init(void)
{
    /* Logging gates first so we can log subsequent decisions. */
    g_sc_cfg.log_enabled   = env_truthy("SC_HOOK_LOG");
    g_sc_cfg.log_file_path = getenv("SC_HOOK_LOG_FILE");
    g_sc_cfg.disabled      = env_truthy("SC_HOOK_DISABLE");

    /* Default VRAM = host's unified memory size. */
    uint64_t physmem = sc_query_physmem_bytes();
    if (physmem == 0) {
        /* Fallback if sysctl fails for some weird reason. */
        physmem = 8ULL * 1024ULL * 1024ULL * 1024ULL;
    }
    g_sc_cfg.vram_bytes = physmem;
    g_sc_cfg.vram_mb    = (uint32_t)(physmem / (1024ULL * 1024ULL));

    /* SC_FAKE_VRAM_MB overrides. */
    uint32_t v32;
    if (env_u32("SC_FAKE_VRAM_MB", &v32)) {
        g_sc_cfg.vram_mb    = v32;
        g_sc_cfg.vram_bytes = (uint64_t)v32 * 1024ULL * 1024ULL;
    }

    if (env_truthy("SC_VRAM_TOTALSIZE_AS_CFNUMBER")) {
        g_sc_cfg.vram_totalsize_as_cfnumber = 1;
    }

    sc_log_init();

    if (g_sc_cfg.disabled) {
        sc_logf("SC_HOOK_DISABLE=1, all interpositions are pass-through");
    } else {
        sc_install_iokit_hooks();
    }
}

__attribute__((destructor))
static void
sc_hook_fini(void)
{
    sc_logf("=== exit ===");
    sc_log_shutdown();
}
