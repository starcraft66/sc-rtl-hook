/*
 * hook_iokit.m — IORegistry property spoofing for StarCraft Remastered.
 *
 * StarCraft uses IOKit (`IOServiceMatching("IOAccelerator")` ->
 * `IORegistryEntryCreateCFProperty`) to discover the GPU's VRAM size
 * via the legacy keys `VRAM,totalsize` / `VRAM,totalMB`. On Apple
 * Silicon those VRAM keys don't exist (unified memory has no separate
 * VRAM), which trips StarCraft's gating logic and disables real-time
 * lighting.
 *
 * We interpose `IORegistryEntryCreateCFProperty` and
 * `IORegistryEntrySearchCFProperty`. When called against an entry on
 * the GPU/IOAccelerator subtree for one of the two VRAM keys, we
 * synthesise a value (defaulting to the host's physical unified memory
 * capacity). Everything else passes through to the real implementation
 * untouched.
 *
 * dyld interposing reference:
 *   https://opensource.apple.com/source/dyld/dyld-852.2/include/mach-o/dyld-interposing.h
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

#import <Foundation/Foundation.h>
#include <IOKit/IOKitLib.h>
#include <CoreFoundation/CoreFoundation.h>

#include <stdint.h>
#include <string.h>


/* ---------- dyld interpose helper ----------------------------------- */

#define DYLD_INTERPOSE(_replacement, _replacee)                          \
    __attribute__((used)) static struct {                                \
        const void *replacement;                                         \
        const void *replacee;                                            \
    } _interpose_ ## _replacee                                           \
        __attribute__((section("__DATA,__interpose"))) = {               \
            (const void *)(unsigned long) &_replacement,                 \
            (const void *)(unsigned long) &_replacee                     \
        }


/* ---------- entry classification ------------------------------------ */

/* Walk up the parent chain (kIOServicePlane) checking for class names
 * that mark this entry as part of the GPU/accelerator subtree. We only
 * spoof when this returns true — `vendor-id` is a generic IOKit key
 * also used by USB/PCI devices, and we don't want to break unrelated
 * lookups. */
static bool
sc_entry_is_gpu(io_registry_entry_t entry)
{
    if (entry == 0 || entry == MACH_PORT_NULL) {
        return false;
    }

    /* Hard cap on parent walks to keep this constant-time. */
    enum { kMaxDepth = 8 };

    io_registry_entry_t cur = entry;
    bool                cur_owned = false; /* whether we own a ref to cur */

    for (int depth = 0; depth < kMaxDepth; ++depth) {
        io_name_t className = {0};
        kern_return_t kr = IOObjectGetClass(cur, className);
        if (kr == KERN_SUCCESS) {
            /* Apple Silicon uses AGXAcceleratorGxx. Intel Mac uses
             * IOAccelerator subclasses with names like AMDRadeonX5000.
             * Catch both with substring tests. */
            if (strstr(className, "Accelerator") != NULL ||
                strstr(className, "AGX")         != NULL ||
                strstr(className, "AppleGPU")    != NULL ||
                strstr(className, "GPUWrangler") != NULL) {
                if (cur_owned) IOObjectRelease(cur);
                return true;
            }
        }

        io_registry_entry_t parent = MACH_PORT_NULL;
        kr = IORegistryEntryGetParentEntry(cur, kIOServicePlane, &parent);
        if (cur_owned) {
            IOObjectRelease(cur);
        }
        if (kr != KERN_SUCCESS || parent == MACH_PORT_NULL) {
            return false;
        }
        cur = parent;
        cur_owned = true;
    }

    if (cur_owned) IOObjectRelease(cur);
    return false;
}


/* ---------- spoof value factories ----------------------------------- */

/* `VRAM,totalsize` on Intel Macs is a CFData blob containing 8 bytes
 * little-endian (uint64 byte count). `VRAM,totalMB` is a CFNumber
 * (sint32 megabyte count). Empirically, StarCraft Remastered queries
 * `VRAM,totalMB` (only) on this version. */
static CFDataRef
sc_make_le_data_u64(uint64_t value)
{
    uint8_t buf[8];
    for (size_t i = 0; i < 8; ++i) {
        buf[i] = (uint8_t)((value >> (8 * i)) & 0xFF);
    }
    return CFDataCreate(kCFAllocatorDefault, buf, 8);
}

static CFNumberRef
sc_make_number_u32(uint32_t value)
{
    int32_t v = (int32_t)value;
    return CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &v);
}

static CFNumberRef
sc_make_number_u64(uint64_t value)
{
    int64_t v = (int64_t)value;
    return CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt64Type, &v);
}


/* ---------- spoof dispatch ------------------------------------------ */

/* Returns a +1 retained CF object the caller must release, or NULL
 * if we don't want to spoof this key. We deliberately keep the spoof
 * surface minimal: only the two VRAM keys, since on Apple Silicon
 * those are the only ones missing from the IOAccelerator entry, and
 * those are what StarCraft uses to gate real-time lighting. */
static CFTypeRef
sc_spoof_for_key(CFStringRef cfKey)
{
    if (cfKey == NULL) return NULL;

    char keyBuf[64];
    if (!CFStringGetCString(cfKey, keyBuf, sizeof(keyBuf), kCFStringEncodingUTF8)) {
        return NULL;
    }

    if (strcmp(keyBuf, "VRAM,totalsize") == 0) {
        if (g_sc_cfg.vram_totalsize_as_cfnumber) {
            return sc_make_number_u64(g_sc_cfg.vram_bytes);
        }
        return sc_make_le_data_u64(g_sc_cfg.vram_bytes);
    }
    if (strcmp(keyBuf, "VRAM,totalMB") == 0) {
        return sc_make_number_u32(g_sc_cfg.vram_mb);
    }

    return NULL;
}


/* Format a CFTypeRef into the supplied buffer for logging. Best-effort. */
static void
sc_describe_cftype(CFTypeRef obj, char *out, size_t outsz)
{
    if (out == NULL || outsz == 0) return;
    out[0] = '\0';
    if (obj == NULL) {
        snprintf(out, outsz, "<NULL>");
        return;
    }
    CFTypeID tid = CFGetTypeID(obj);
    if (tid == CFDataGetTypeID()) {
        CFDataRef d = (CFDataRef)obj;
        CFIndex n = CFDataGetLength(d);
        const uint8_t *p = CFDataGetBytePtr(d);
        size_t pos = 0;
        pos += (size_t)snprintf(out + pos, outsz - pos, "CFData[%ld]<", (long)n);
        for (CFIndex i = 0; i < n && pos + 3 < outsz; ++i) {
            pos += (size_t)snprintf(out + pos, outsz - pos, "%02x", p[i]);
        }
        if (pos + 1 < outsz) {
            out[pos++] = '>';
            out[pos]   = '\0';
        }
    } else if (tid == CFNumberGetTypeID()) {
        long long llv = 0;
        CFNumberGetValue((CFNumberRef)obj, kCFNumberLongLongType, &llv);
        snprintf(out, outsz, "CFNumber<%lld>", llv);
    } else if (tid == CFStringGetTypeID()) {
        char tmp[128];
        if (!CFStringGetCString((CFStringRef)obj, tmp, sizeof(tmp), kCFStringEncodingUTF8)) {
            tmp[0] = '?'; tmp[1] = '\0';
        }
        snprintf(out, outsz, "CFString<\"%s\">", tmp);
    } else if (tid == CFBooleanGetTypeID()) {
        snprintf(out, outsz, "CFBoolean<%s>",
                 CFBooleanGetValue((CFBooleanRef)obj) ? "true" : "false");
    } else if (tid == CFDictionaryGetTypeID()) {
        snprintf(out, outsz, "CFDictionary[%ld]",
                 (long)CFDictionaryGetCount((CFDictionaryRef)obj));
    } else if (tid == CFArrayGetTypeID()) {
        snprintf(out, outsz, "CFArray[%ld]",
                 (long)CFArrayGetCount((CFArrayRef)obj));
    } else {
        snprintf(out, outsz, "CFType<tid=%lu>", (unsigned long)tid);
    }
}


/* ---------- the actual interpositions ------------------------------- */

CFTypeRef
sc_replacement_IORegistryEntryCreateCFProperty(io_registry_entry_t entry,
                                               CFStringRef          key,
                                               CFAllocatorRef       allocator,
                                               IOOptionBits         options)
{
    /* Kill switch: full pass-through. */
    if (g_sc_cfg.disabled) {
        return IORegistryEntryCreateCFProperty(entry, key, allocator, options);
    }

    /* Optional logging, always cheap when disabled. */
    char keyBuf[64] = {0};
    if (g_sc_cfg.log_enabled) {
        if (key) {
            (void)CFStringGetCString(key, keyBuf, sizeof(keyBuf), kCFStringEncodingUTF8);
        }
    }

    if (sc_entry_is_gpu(entry)) {
        CFTypeRef spoof = sc_spoof_for_key(key);
        if (spoof != NULL) {
            if (g_sc_cfg.log_enabled) {
                /* Also fetch what the real call would have returned for diagnostics. */
                CFTypeRef real = IORegistryEntryCreateCFProperty(entry, key, allocator, options);
                char realdesc[256];
                char fakedesc[256];
                sc_describe_cftype(real, realdesc, sizeof(realdesc));
                sc_describe_cftype(spoof, fakedesc, sizeof(fakedesc));
                io_name_t cls = {0}, name = {0};
                IOObjectGetClass(entry, cls);
                IORegistryEntryGetName(entry, name);
                sc_logf("CreateCFProperty[GPU] entry=%s(%s) key=%s real=%s -> spoofed=%s",
                        name, cls, keyBuf, realdesc, fakedesc);
                if (real) CFRelease(real);
            }
            return spoof;
        }
    }

    CFTypeRef real = IORegistryEntryCreateCFProperty(entry, key, allocator, options);

    if (g_sc_cfg.log_enabled && key) {
        /* Only log GPU-tree lookups so we don't drown in noise from random USB calls. */
        if (sc_entry_is_gpu(entry)) {
            char realdesc[256];
            sc_describe_cftype(real, realdesc, sizeof(realdesc));
            io_name_t cls = {0}, name = {0};
            IOObjectGetClass(entry, cls);
            IORegistryEntryGetName(entry, name);
            sc_logf("CreateCFProperty[GPU] entry=%s(%s) key=%s -> %s (passthrough)",
                    name, cls, keyBuf, realdesc);
        }
    }

    return real;
}

CFTypeRef
sc_replacement_IORegistryEntrySearchCFProperty(io_registry_entry_t entry,
                                               const io_name_t     plane,
                                               CFStringRef         key,
                                               CFAllocatorRef      allocator,
                                               IOOptionBits        options)
{
    if (g_sc_cfg.disabled) {
        return IORegistryEntrySearchCFProperty(entry, plane, key, allocator, options);
    }

    char keyBuf[64] = {0};
    if (g_sc_cfg.log_enabled && key) {
        (void)CFStringGetCString(key, keyBuf, sizeof(keyBuf), kCFStringEncodingUTF8);
    }

    if (sc_entry_is_gpu(entry)) {
        CFTypeRef spoof = sc_spoof_for_key(key);
        if (spoof != NULL) {
            if (g_sc_cfg.log_enabled) {
                CFTypeRef real = IORegistryEntrySearchCFProperty(entry, plane, key, allocator, options);
                char realdesc[256], fakedesc[256];
                sc_describe_cftype(real, realdesc, sizeof(realdesc));
                sc_describe_cftype(spoof, fakedesc, sizeof(fakedesc));
                io_name_t cls = {0}, name = {0};
                IOObjectGetClass(entry, cls);
                IORegistryEntryGetName(entry, name);
                sc_logf("SearchCFProperty[GPU] entry=%s(%s) plane=%s key=%s real=%s -> spoofed=%s",
                        name, cls, plane ? plane : "(null)", keyBuf, realdesc, fakedesc);
                if (real) CFRelease(real);
            }
            return spoof;
        }
    }

    CFTypeRef real = IORegistryEntrySearchCFProperty(entry, plane, key, allocator, options);

    if (g_sc_cfg.log_enabled && key && sc_entry_is_gpu(entry)) {
        char realdesc[256];
        sc_describe_cftype(real, realdesc, sizeof(realdesc));
        io_name_t cls = {0}, name = {0};
        IOObjectGetClass(entry, cls);
        IORegistryEntryGetName(entry, name);
        sc_logf("SearchCFProperty[GPU] entry=%s(%s) plane=%s key=%s -> %s (passthrough)",
                name, cls, plane ? plane : "(null)", keyBuf, realdesc);
    }

    return real;
}


/* The interpose tables. The dyld linker sees __DATA,__interpose at
 * load time and rewrites all references in the host process. */
DYLD_INTERPOSE(sc_replacement_IORegistryEntryCreateCFProperty,
               IORegistryEntryCreateCFProperty);
DYLD_INTERPOSE(sc_replacement_IORegistryEntrySearchCFProperty,
               IORegistryEntrySearchCFProperty);


/* No-op installer; the interpose tables are wired up by dyld
 * automatically. The function exists so init.m has something to call
 * when it wants an explicit "we're alive" log line. */
void
sc_install_iokit_hooks(void)
{
    sc_logf("IOKit hooks armed (interpose: IORegistryEntryCreateCFProperty, "
            "IORegistryEntrySearchCFProperty)");
}
