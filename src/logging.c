/*
 * logging.c — minimal logger for libscrtlhook.
 *
 * Writes to stderr by default; redirect to a file with SC_HOOK_LOG_FILE.
 * The sc_logf hot path early-outs when logging is disabled so it costs
 * essentially nothing in release configuration.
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

#include <errno.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/time.h>
#include <time.h>
#include <unistd.h>

static FILE          *g_log_fp     = NULL;
static pthread_mutex_t g_log_mu    = PTHREAD_MUTEX_INITIALIZER;

void
sc_log_init(void)
{
    if (!g_sc_cfg.log_enabled) {
        return;
    }

    if (g_sc_cfg.log_file_path != NULL && g_sc_cfg.log_file_path[0] != '\0') {
        /* Append + line-buffered so a `tail -f` shows progress live. */
        g_log_fp = fopen(g_sc_cfg.log_file_path, "a");
        if (g_log_fp != NULL) {
            setvbuf(g_log_fp, NULL, _IOLBF, 0);
        } else {
            /* Fall back to stderr if the file can't be opened. */
            fprintf(stderr, "[sc-rtl-hook] WARN could not open log file '%s': %s\n",
                    g_sc_cfg.log_file_path, strerror(errno));
            g_log_fp = stderr;
        }
    } else {
        g_log_fp = stderr;
    }

    /* Header so tail -f users can confirm a fresh launch. */
    struct timeval tv;
    gettimeofday(&tv, NULL);
    struct tm tm;
    localtime_r(&tv.tv_sec, &tm);
    char ts[32];
    strftime(ts, sizeof(ts), "%Y-%m-%d %H:%M:%S", &tm);

    fprintf(g_log_fp,
            "\n[sc-rtl-hook] === log start %s.%03d (pid %d) ===\n",
            ts, (int)(tv.tv_usec / 1000), (int)getpid());
    fprintf(g_log_fp,
            "[sc-rtl-hook] cfg: vram=%u MB (%llu bytes) "
            "totalsize_as_cfnumber=%d disabled=%d\n",
            g_sc_cfg.vram_mb,
            (unsigned long long)g_sc_cfg.vram_bytes,
            g_sc_cfg.vram_totalsize_as_cfnumber,
            g_sc_cfg.disabled);
    fflush(g_log_fp);
}

void
sc_log_shutdown(void)
{
    pthread_mutex_lock(&g_log_mu);
    if (g_log_fp != NULL && g_log_fp != stderr) {
        fclose(g_log_fp);
    }
    g_log_fp = NULL;
    pthread_mutex_unlock(&g_log_mu);
}

void
sc_logf(const char *fmt, ...)
{
    if (!g_sc_cfg.log_enabled || g_log_fp == NULL) {
        return;
    }

    /* Build prefix once. We serialize the entire write under the mutex
     * so concurrent calls don't interleave their lines. */
    pthread_mutex_lock(&g_log_mu);

    fputs("[sc-rtl-hook] ", g_log_fp);

    va_list ap;
    va_start(ap, fmt);
    vfprintf(g_log_fp, fmt, ap);
    va_end(ap);

    /* Caller does not include trailing newline; we add it for them. */
    fputc('\n', g_log_fp);
    fflush(g_log_fp);

    pthread_mutex_unlock(&g_log_mu);
}
