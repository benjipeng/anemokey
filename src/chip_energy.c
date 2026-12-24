#include "chip_energy.h"

#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <math.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

/* Private libIOReport.dylib entry points. */
extern CFTypeRef IOReportCreateSubscription(
    void *a, CFMutableDictionaryRef channels, CFMutableDictionaryRef *out, uint64_t b, CFTypeRef reserved);
extern CFDictionaryRef IOReportCreateSamples(
    CFTypeRef sub, CFMutableDictionaryRef channels, CFTypeRef reserved);
extern CFDictionaryRef IOReportCreateSamplesDelta(
    CFDictionaryRef a, CFDictionaryRef b, CFTypeRef reserved);
extern void IOReportIterate(CFDictionaryRef samples, int (^block)(CFDictionaryRef));
extern CFStringRef IOReportChannelGetChannelName(CFDictionaryRef ch);
extern int64_t IOReportSimpleGetIntegerValue(CFDictionaryRef ch, int32_t idx);

enum { kCpu, kGpu, kAne, kDram, kDcs, kPackage, kCounterCount };

/* AppleCLPC does not list these channels, so we describe them ourselves. The IDs come from macmon
   and macpow (MIT) and were checked on an M5 Max with macOS 27.3.1. The names are our own labels.
   A wrong ID is not an error: the counter then stays at zero, which chip_energy_read() rejects. */
static const struct {
    const char *name;
    uint32_t index;
    uint32_t key;
} kCounters[kCounterCount] = {
    [kCpu] = {"CPU", 16, 0xd3ab60bb},
    [kGpu] = {"GPU", 25, 0x27cd4ce5},
    [kAne] = {"ANE", 24, 0x8c0f1c59},
    [kDram] = {"DRAM", 26, 0xf3c81737},
    [kDcs] = {"DCS", 27, 0x3d89affa},
    [kPackage] = {"Package", 9, 0x958cfda5},
};

static const int64_t kChannelFormat = 1 | (2 << 16) | (1ll << 32); /* one cumulative integer */
static const int64_t kUnitNanojoule = (3ll << 56) | (118ll << 32);

struct ChipEnergy {
    CFTypeRef sub;
    CFMutableDictionaryRef channels;
    CFDictionaryRef prev;
    uint64_t prev_ns;
    ChipPower last;
    int has_last;
};

static void set_int(CFMutableDictionaryRef d, CFStringRef key, int64_t v) {
    CFNumberRef n = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt64Type, &v);
    CFDictionarySetValue(d, key, n);
    CFRelease(n);
}

static CFMutableDictionaryRef new_dict(void) {
    return CFDictionaryCreateMutable(
        kCFAllocatorDefault, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
}

static CFDictionaryRef copy_channel(int i, uint64_t driver_id) {
    int64_t id = ((int64_t)kCounters[i].index << 32) | kCounters[i].key;
    const void *legend[3] = {
        CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt64Type, &id),
        CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt64Type, &kChannelFormat),
        CFStringCreateWithCString(kCFAllocatorDefault, kCounters[i].name, kCFStringEncodingUTF8),
    };
    CFArrayRef legend_arr = CFArrayCreate(kCFAllocatorDefault, legend, 3, &kCFTypeArrayCallBacks);
    for (int k = 0; k < 3; k++) {
        CFRelease(legend[k]);
    }
    CFMutableDictionaryRef info = new_dict();
    set_int(info, CFSTR("IOReportChannelUnit"), kUnitNanojoule);

    CFMutableDictionaryRef ch = new_dict();
    set_int(ch, CFSTR("DriverID"), (int64_t)driver_id);
    CFDictionarySetValue(ch, CFSTR("DriverName"), CFSTR("AppleCLPC"));
    CFDictionarySetValue(ch, CFSTR("IOReportGroupName"), CFSTR("CLPC"));
    CFDictionarySetValue(ch, CFSTR("IOReportSubGroupName"), CFSTR("Energy Counters"));
    CFDictionarySetValue(ch, CFSTR("IOReportChannelInfo"), info);
    CFDictionarySetValue(ch, CFSTR("LegendChannel"), legend_arr);
    CFRelease(info);
    CFRelease(legend_arr);
    return ch;
}

ChipEnergy *chip_energy_open(void) {
    io_service_t svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleCLPC"));
    if (svc == IO_OBJECT_NULL) {
        return NULL;
    }
    uint64_t driver_id = 0;
    kern_return_t kr = IORegistryEntryGetRegistryEntryID(svc, &driver_id);
    IOObjectRelease(svc);
    if (kr != KERN_SUCCESS) {
        return NULL;
    }

    CFMutableArrayRef list = CFArrayCreateMutable(kCFAllocatorDefault, kCounterCount, &kCFTypeArrayCallBacks);
    for (int i = 0; i < kCounterCount; i++) {
        CFDictionaryRef ch = copy_channel(i, driver_id);
        CFArrayAppendValue(list, ch);
        CFRelease(ch);
    }
    CFMutableDictionaryRef want = new_dict();
    CFDictionarySetValue(want, CFSTR("IOReportChannels"), list);
    CFRelease(list);

    CFMutableDictionaryRef granted = NULL;
    CFTypeRef sub = IOReportCreateSubscription(NULL, want, &granted, 0, NULL);
    CFRelease(want);
    ChipEnergy *c = (sub != NULL && granted != NULL) ? calloc(1, sizeof *c) : NULL;
    if (c == NULL) {
        if (sub != NULL) CFRelease(sub);
        if (granted != NULL) CFRelease(granted);
        return NULL;
    }
    c->sub = sub;
    c->channels = granted;
    ChipPower first;
    (void)chip_energy_read(c, &first); /* sets the baseline */
    return c;
}

void chip_energy_close(ChipEnergy *c) {
    if (c == NULL) {
        return;
    }
    if (c->prev != NULL) CFRelease(c->prev);
    CFRelease(c->channels);
    CFRelease(c->sub);
    free(c);
}

int chip_energy_read(ChipEnergy *c, ChipPower *out) {
    if (c == NULL || out == NULL) {
        return 0;
    }
    uint64_t t = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    double dt_s = (double)(t - c->prev_ns) / 1e9;
    if (c->prev != NULL && dt_s < 0.05) {
        if (c->has_last) *out = c->last;
        return c->has_last;
    }
    c->has_last = 0;
    CFDictionaryRef cur = IOReportCreateSamples(c->sub, c->channels, NULL);
    if (cur == NULL) {
        return 0;
    }
    CFDictionaryRef delta = c->prev != NULL ? IOReportCreateSamplesDelta(c->prev, cur, NULL) : NULL;
    if (c->prev != NULL) CFRelease(c->prev);
    c->prev = cur;
    c->prev_ns = t;
    if (delta == NULL) {
        return 0;
    }

    __block ChipPower p = {NAN, NAN, NAN, NAN, NAN, NAN};
    double *slots[kCounterCount] = {&p.cpu_w, &p.gpu_w, &p.ane_w, &p.dram_w, &p.dcs_w, &p.package_w};
    double *const *slot = slots;
    IOReportIterate(delta, ^int(CFDictionaryRef item) {
        char name[16] = "";
        CFStringRef s = IOReportChannelGetChannelName(item);
        if (s != NULL && CFStringGetCString(s, name, sizeof name, kCFStringEncodingUTF8)) {
            for (int i = 0; i < kCounterCount; i++) {
                if (strcmp(name, kCounters[i].name) == 0) {
                    *slot[i] = (double)IOReportSimpleGetIntegerValue(item, 0) / 1e9 / dt_s;
                }
            }
        }
        return 0;
    });
    CFRelease(delta);

    /* An idle GPU or Neural Engine really is zero. The others always use something. */
    if (!(p.cpu_w > 0.0 && p.dram_w > 0.0 && p.dcs_w > 0.0 && p.package_w > 0.0 && p.gpu_w >= 0.0 && p.ane_w >= 0.0)) {
        return 0;
    }
    c->last = p;
    c->has_last = 1;
    *out = p;
    return 1;
}

double chip_energy_caches_w(const ChipPower *p, double gpu_usage_pct, double gpu_sram_w) {
    /* A busy GPU that used no energy means its counter ID no longer works on this macOS. */
    if (p->gpu_w == 0.0 && gpu_usage_pct > 20.0) {
        return NAN;
    }
    double rest = p->package_w - p->cpu_w - p->gpu_w - p->ane_w - p->dram_w;
    /* The memory controller is part of what is left, so less than that cannot be right. */
    if (!(rest >= p->dcs_w)) {
        return NAN;
    }
    return isfinite(gpu_sram_w) ? fmax(0.0, rest - gpu_sram_w) : rest;
}
