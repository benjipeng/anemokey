#include "sensors.h"

#include "chip_energy.h"
#include "gpu.h"
#include "smc.h"

#include <CoreFoundation/CoreFoundation.h>
#include <mach/mach.h>
#include <mach/processor_info.h>
#include <math.h>
#include <notify.h>
#include <stdlib.h>
#include <string.h>
#include <sys/sysctl.h>
#include <time.h>

/* Private libIOReport.dylib entry points (unprivileged, same interface used by mactop/asitop). */
extern CFDictionaryRef IOReportCopyChannelsInGroup(
    CFStringRef group, CFStringRef subgroup, uint64_t a, uint64_t b, uint64_t c);
extern void IOReportMergeChannels(CFDictionaryRef a, CFDictionaryRef b, CFTypeRef reserved);
extern CFTypeRef IOReportCreateSubscription(
    void *a, CFMutableDictionaryRef channels, CFMutableDictionaryRef *out, uint64_t b, CFTypeRef reserved);
extern CFDictionaryRef IOReportCreateSamples(
    CFTypeRef sub, CFMutableDictionaryRef channels, CFTypeRef reserved);
extern CFDictionaryRef IOReportCreateSamplesDelta(
    CFDictionaryRef a, CFDictionaryRef b, CFTypeRef reserved);
extern void IOReportIterate(CFDictionaryRef samples, int (^block)(CFDictionaryRef));
extern CFStringRef IOReportChannelGetGroup(CFDictionaryRef ch);
extern CFStringRef IOReportChannelGetSubGroup(CFDictionaryRef ch);
extern CFStringRef IOReportChannelGetChannelName(CFDictionaryRef ch);
extern CFStringRef IOReportChannelGetUnitLabel(CFDictionaryRef ch);
extern int32_t IOReportChannelGetFormat(CFDictionaryRef ch);
extern int64_t IOReportSimpleGetIntegerValue(CFDictionaryRef ch, int32_t idx);
extern int32_t IOReportStateGetCount(CFDictionaryRef ch);
extern int64_t IOReportStateGetResidency(CFDictionaryRef ch, int32_t idx);
extern CFStringRef IOReportStateGetNameForIndex(CFDictionaryRef ch, int32_t idx);

enum {
    kMaxTempKeys = 128
};

/* A die sensor outside this range is powered down or misreporting, so that reading is skipped. */
static const double kDieTempMinC = 15.0;
static const double kDieTempMaxC = 130.0;

/* How often to look again for hardware that could not be opened or read at launch. */
static const uint64_t kDiscoveryRetryNs = 30ull * 1000000000ull;

/* Empirical PMP0 tick rate on Apple M5 Max (~4395.0 Hz measured over 1-2s windows). */
static const double kPmpNominalHz = 4395.0;

struct AnemokeySensors {
    io_connect_t smc_conn;
    io_service_t agx_svc;
    ChipEnergy *chip_energy;

    /* Set when something that exists could not be read; retried every kDiscoveryRetryNs. */
    int smc_only;
    int smc_incomplete;
    int smc_stale;
    uint64_t last_discovery_ns;

    /* Cached Mach host port & page size (avoids per-sample mach_host_self() ref leak). */
    mach_port_t host_port;
    vm_size_t page_size;

    /* Cached 1-IPC SMC sensor specs discovered on this Mac. */
    SmcKeySpec cpu_temp_specs[kMaxTempKeys];
    int cpu_temp_count;
    SmcKeySpec gpu_temp_specs[kMaxTempKeys];
    int gpu_temp_count;
    SmcKeySpec fan_ac_specs[2];
    int has_fan_ac[2];
    SmcKeySpec fan_mode_specs[2];
    int has_fan_mode[2];
    unsigned fan_count;
    double fan_min_rpm;
    double fan_max_rpm;
    SmcKeySpec spec_pstr;
    SmcKeySpec spec_pdtr;
    SmcKeySpec spec_phpc;
    SmcKeySpec spec_ps2b;
    SmcKeySpec spec_pzd1;
    SmcKeySpec spec_pdbr;
    SmcKeySpec spec_ssd[2];
    SmcKeySpec spec_ts0p;
    SmcKeySpec spec_ts1p;
    int has_pstr;
    int has_pdtr;
    int has_phpc;
    int has_ps2b;
    int has_pzd1;
    int has_pdbr;
    int has_ssd;
    int has_ts0p;
    int has_ts1p;

    /* Slow SMC sensor stride (1 = every tick, 2 = 0.5 Hz when popover is closed). */
    unsigned temp_stride;
    uint64_t sample_tick;
    int has_cached_slow;
    double cached_cpu_temp_c;
    double cached_cpu_peak_temp_c;
    double cached_gpu_temp_c;
    double cached_gpu_peak_temp_c;
    double cached_die_peak_temp_c;
    double cached_palm_temp_c;
    double cached_fan_rpm[2];
    uint8_t cached_fan_mode[2];

    /* Stock GPU ceiling recorded when uncapped. */
    int32_t gpu_stock_mw;

    /* Mach CPU tick baseline. */
    int has_prev_cpu;
    uint64_t prev_cpu_active;
    uint64_t prev_cpu_total;
    double mem_total_gb;

    /* Thermal pressure notification token. */
    int thermal_token;
    int has_thermal_token;

    /* Persistent IOReport subscription (filtered to exact 11 active channels). */
    CFTypeRef ior_sub;
    CFMutableDictionaryRef ior_sub_ch;
    CFDictionaryRef ior_prev_sample;
    unsigned ior_channel_count;
    uint64_t prev_ns;

    /* Cached delta values preserved if sensors_sample() is invoked with dt < 50ms. */
    double last_cpu_pct;
    double last_cpu_power_w;
    double last_gpu_power_w;
    int has_last_gpu_power;
    double last_gpu_usage_pct;
    int has_last_gpu_usage;
    double last_mem_bw_gbs;
    double last_ane_bw_gbs;
};

static uint64_t now_ns(void) {
    return clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
}

static void cf_copy_cstr(CFStringRef s, char *buf, size_t n) {
    if (s == NULL || !CFStringGetCString(s, buf, (CFIndex)n, kCFStringEncodingUTF8)) {
        buf[0] = '\0';
    }
}

/* A key missing from the index does not exist on this Mac. A key that is listed but cannot be
   looked up is a failure worth retrying. */
static int lookup_flt_spec(AnemokeySensors *s, const uint32_t *keys, size_t count,
                           const char *name, SmcKeySpec *out) {
    if (!smc_index_has(keys, count, name)) {
        return 0;
    }
    if (!smc_lookup_key(s->smc_conn, name, out)) {
        s->smc_incomplete = 1;
        return 0;
    }
    return (out->size >= 4 && strcmp(out->type, "flt ") == 0) ? 1 : 0;
}

static void discover_smc_keys(AnemokeySensors *s) {
    uint32_t *keys = NULL;
    size_t count = 0;
    uint8_t end_res = 0;
    s->smc_incomplete = 0;
    s->cpu_temp_count = 0;
    s->gpu_temp_count = 0;
    if (smc_enumerate(s->smc_conn, &keys, &count, &end_res) != 0) {
        s->smc_incomplete = 1;
        return;
    }

    s->has_pstr = lookup_flt_spec(s, keys, count, "PSTR", &s->spec_pstr);
    s->has_pdtr = lookup_flt_spec(s, keys, count, "PDTR", &s->spec_pdtr);
    s->has_phpc = lookup_flt_spec(s, keys, count, "PHPC", &s->spec_phpc);
    s->has_ps2b = lookup_flt_spec(s, keys, count, "PS2b", &s->spec_ps2b);
    s->has_pzd1 = lookup_flt_spec(s, keys, count, "PZD1", &s->spec_pzd1);
    s->has_pdbr = lookup_flt_spec(s, keys, count, "PDBR", &s->spec_pdbr);
    s->has_ssd = lookup_flt_spec(s, keys, count, "PHCR", &s->spec_ssd[0]) &&
                 lookup_flt_spec(s, keys, count, "PH0R", &s->spec_ssd[1]);
    s->has_ts0p = lookup_flt_spec(s, keys, count, "Ts0P", &s->spec_ts0p);
    s->has_ts1p = lookup_flt_spec(s, keys, count, "Ts1P", &s->spec_ts1p);

    SmcValue fnum = smc_read(s->smc_conn, "FNum");
    if (fnum.kr == KERN_SUCCESS && fnum.smc_result == 0 && fnum.size >= 1) {
        s->fan_count = fnum.bytes[0] > 2 ? 2 : fnum.bytes[0];
    }

    const char *suffixes[] = {"md", "Md", "MD", "mD"};
    double common_min = 0.0;
    double common_max = 1e9;
    int got_limits = 0;
    for (unsigned f = 0; f < s->fan_count; f++) {
        char ac_key[5] = {'F', (char)('0' + f), 'A', 'c', '\0'};
        s->has_fan_ac[f] = lookup_flt_spec(s, keys, count, ac_key, &s->fan_ac_specs[f]);

        for (size_t k = 0; k < 4; k++) {
            char cand[5] = {'F', (char)('0' + f), suffixes[k][0], suffixes[k][1], '\0'};
            if (smc_index_has(keys, count, cand) &&
                smc_lookup_key(s->smc_conn, cand, &s->fan_mode_specs[f]) &&
                s->fan_mode_specs[f].size >= 1) {
                s->has_fan_mode[f] = 1;
                break;
            }
        }
        char mn_key[5] = {'F', (char)('0' + f), 'M', 'n', '\0'};
        char mx_key[5] = {'F', (char)('0' + f), 'M', 'x', '\0'};
        SmcKeySpec mn_spec, mx_spec;
        double fmin = 0.0, fmax = 0.0;
        if (lookup_flt_spec(s, keys, count, mn_key, &mn_spec) &&
            lookup_flt_spec(s, keys, count, mx_key, &mx_spec) &&
            smc_read_flt_spec(s->smc_conn, &mn_spec, &fmin) &&
            smc_read_flt_spec(s->smc_conn, &mx_spec, &fmax) &&
            fmax > fmin) {
            if (fmin > common_min) common_min = fmin;
            if (fmax < common_max) common_max = fmax;
            got_limits = 1;
        }
    }
    if (got_limits && common_max > common_min) {
        s->fan_min_rpm = common_min;
        s->fan_max_rpm = common_max;
    }

    /* Keep every Tp* (CPU die) and Tg* (GPU die) key whatever it reads right now. Each sample is
       range-checked instead, so a sensor that is asleep at launch joins in as soon as it wakes. */
    for (size_t i = 0; i < count; i++) {
        char name[5] = {
            (char)((keys[i] >> 24) & 0xff),
            (char)((keys[i] >> 16) & 0xff),
            (char)((keys[i] >> 8) & 0xff),
            (char)(keys[i] & 0xff),
            '\0'
        };
        if (name[0] != 'T' || (name[1] != 'p' && name[1] != 'g')) {
            continue;
        }
        SmcKeySpec *specs = (name[1] == 'p') ? s->cpu_temp_specs : s->gpu_temp_specs;
        int *n = (name[1] == 'p') ? &s->cpu_temp_count : &s->gpu_temp_count;
        if (*n < kMaxTempKeys && lookup_flt_spec(s, keys, count, name, &specs[*n])) {
            (*n)++;
        }
    }

    free(keys);
}

/* Match only the exact 11 (group, subgroup, channel) tuples consumed by sensors_sample().
   PMP0 reuses channel names across subgroups, so subgroup matching is mandatory. */
static int want_ioreport_channel(CFDictionaryRef item) {
    char grp[64], subg[64], chn[128];
    cf_copy_cstr(IOReportChannelGetGroup(item), grp, sizeof grp);
    cf_copy_cstr(IOReportChannelGetSubGroup(item), subg, sizeof subg);
    cf_copy_cstr(IOReportChannelGetChannelName(item), chn, sizeof chn);

    if (strcmp(grp, "Energy Model") == 0 && strcmp(chn, "GPU Energy") == 0) {
        return 1;
    }
    if (strcmp(grp, "GPU Stats") == 0 && strcmp(chn, "GPUPH") == 0) {
        return 1;
    }
    if (strcmp(grp, "PMP0") == 0) {
        if (strcmp(subg, "DCS BW") == 0 &&
            (strcmp(chn, "AMCC RD+WR") == 0 ||
             strcmp(chn, "ANE L0 RD+WR") == 0 ||
             strcmp(chn, "ANE L1 RD+WR") == 0)) {
            return 1;
        }
        if (strcmp(subg, "Energy") == 0 &&
            (strcmp(chn, "MACC0") == 0 || strcmp(chn, "MACC0 SRAM") == 0 ||
             strcmp(chn, "MACC1") == 0 || strcmp(chn, "MACC1 SRAM") == 0 ||
             strcmp(chn, "PACC") == 0 || strcmp(chn, "PACC SRAM") == 0)) {
            return 1;
        }
    }
    return 0;
}

static void init_ioreport(AnemokeySensors *s) {
    const char *groups[] = {"Energy Model", "GPU Stats", "PMP0", NULL};
    CFMutableDictionaryRef merged = NULL;
    for (int i = 0; groups[i] != NULL; i++) {
        CFStringRef gs = CFStringCreateWithCString(
            kCFAllocatorDefault, groups[i], kCFStringEncodingUTF8);
        if (gs == NULL) {
            continue;
        }
        CFDictionaryRef ch = IOReportCopyChannelsInGroup(gs, NULL, 0, 0, 0);
        CFRelease(gs);
        if (ch == NULL) {
            continue;
        }
        if (merged == NULL) {
            merged = CFDictionaryCreateMutableCopy(kCFAllocatorDefault, 0, ch);
        } else {
            IOReportMergeChannels(merged, ch, NULL);
        }
        CFRelease(ch);
    }
    if (merged == NULL) {
        return;
    }

    /* Prune the subscription dictionary from ~1,118 channels down to the exact 11 needed.
       Falls back safely to the unfiltered dictionary if the private layout ever changes. */
    CFTypeRef arr_val = CFDictionaryGetValue(merged, CFSTR("IOReportChannels"));
    if (arr_val != NULL && CFGetTypeID(arr_val) == CFArrayGetTypeID()) {
        CFArrayRef arr = (CFArrayRef)arr_val;
        CFIndex n = CFArrayGetCount(arr);
        CFMutableArrayRef kept = CFArrayCreateMutable(kCFAllocatorDefault, 16, &kCFTypeArrayCallBacks);
        if (kept != NULL) {
            for (CFIndex i = 0; i < n; i++) {
                CFTypeRef item = CFArrayGetValueAtIndex(arr, i);
                if (item != NULL && CFGetTypeID(item) == CFDictionaryGetTypeID() &&
                    want_ioreport_channel((CFDictionaryRef)item)) {
                    CFArrayAppendValue(kept, item);
                }
            }
            if (CFArrayGetCount(kept) > 0) {
                CFDictionarySetValue(merged, CFSTR("IOReportChannels"), kept);
            }
            CFRelease(kept);
        }
    }

    CFMutableDictionaryRef sub_ch = NULL;
    CFTypeRef sub = IOReportCreateSubscription(NULL, merged, &sub_ch, 0, NULL);
    CFRelease(merged);
    if (sub == NULL || sub_ch == NULL) {
        if (sub != NULL) CFRelease(sub);
        if (sub_ch != NULL) CFRelease(sub_ch);
        return;
    }
    s->ior_sub = sub;
    s->ior_sub_ch = sub_ch;
    s->ior_prev_sample = IOReportCreateSamples(s->ior_sub, s->ior_sub_ch, NULL);
    if (s->ior_prev_sample != NULL) {
        __block unsigned cnt = 0;
        IOReportIterate(s->ior_prev_sample, ^int(CFDictionaryRef item) {
            (void)item;
            cnt++;
            return 0;
        });
        s->ior_channel_count = cnt;
    }
    s->prev_ns = now_ns();
}

static double sample_mach_cpu_pct(AnemokeySensors *s) {
    if (s->host_port == MACH_PORT_NULL) {
        return NAN;
    }
    natural_t ncpu = 0;
    processor_info_array_t info = NULL;
    mach_msg_type_number_t count = 0;
    if (host_processor_info(s->host_port, PROCESSOR_CPU_LOAD_INFO, &ncpu, &info, &count) != KERN_SUCCESS) {
        return s->last_cpu_pct;
    }
    uint64_t active = 0;
    uint64_t total = 0;
    for (natural_t i = 0; i < ncpu; i++) {
        uint64_t u = (uint64_t)info[i * CPU_STATE_MAX + CPU_STATE_USER];
        uint64_t sys = (uint64_t)info[i * CPU_STATE_MAX + CPU_STATE_SYSTEM];
        uint64_t nice = (uint64_t)info[i * CPU_STATE_MAX + CPU_STATE_NICE];
        uint64_t idle = (uint64_t)info[i * CPU_STATE_MAX + CPU_STATE_IDLE];
        active += u + sys + nice;
        total += u + sys + nice + idle;
    }
    vm_deallocate(mach_task_self(), (vm_address_t)info, (vm_size_t)count * sizeof(integer_t));

    double pct = s->last_cpu_pct;
    if (s->has_prev_cpu && total > s->prev_cpu_total) {
        uint64_t d_active = active - s->prev_cpu_active;
        uint64_t d_total = total - s->prev_cpu_total;
        pct = 100.0 * (double)d_active / (double)d_total;
        s->last_cpu_pct = pct;
    }
    s->prev_cpu_active = active;
    s->prev_cpu_total = total;
    s->has_prev_cpu = 1;
    return pct;
}

static double sample_mem_used_gb(AnemokeySensors *s) {
    if (s->host_port == MACH_PORT_NULL || s->page_size == 0) {
        return NAN;
    }
    vm_statistics64_data_t vm;
    mach_msg_type_number_t count = HOST_VM_INFO64_COUNT;
    if (host_statistics64(s->host_port, HOST_VM_INFO64, (host_info64_t)&vm, &count) != KERN_SUCCESS) {
        return NAN;
    }
    uint64_t app_pages = vm.internal_page_count > vm.purgeable_count
        ? (vm.internal_page_count - vm.purgeable_count)
        : 0;
    uint64_t used_bytes = (app_pages + vm.wire_count + vm.compressor_page_count) * (uint64_t)s->page_size;
    return (double)used_bytes / (1024.0 * 1024.0 * 1024.0);
}

static double parse_leading_double(const char *label) {
    while (*label == ' ' || *label == '\t') {
        label++;
    }
    char *end = NULL;
    double v = strtod(label, &end);
    return (end != label && v > 0.0) ? v : 0.0;
}

/* Residency-weighted sum over PMP0 histogram bins. Higher bins count at their midpoint. The first
   bin starts at zero, so where readings sit inside it depends on the channel:
   - Bandwidth idles near the bottom of a wide bin, so it counts at 0.25 of the upper edge.
   - CPU power counts at the midpoint. A cluster held at its lowest clock puts every reading in the
     0..2 W bin; at 0.25 that read 1.7 W where powermetrics measured 3.7 W (M5 Max, 27.3.1). */
static const double kFirstBinBandwidth = 0.25;
static const double kFirstBinPower = 0.5;

static double hist_weighted_sum(CFDictionaryRef item, double first_bin, int64_t *res_sum_out) {
    int32_t n = IOReportStateGetCount(item);
    double acc = 0.0;
    double prev_upper = 0.0;
    int64_t res_sum = 0;
    for (int32_t k = 0; k < n; k++) {
        char lbl[32];
        cf_copy_cstr(IOReportStateGetNameForIndex(item, k), lbl, sizeof lbl);
        double upper = parse_leading_double(lbl);
        int64_t res = IOReportStateGetResidency(item, k);
        if (upper > 0.0) {
            double weight = (prev_upper == 0.0) ? (first_bin * upper) : (0.5 * (prev_upper + upper));
            if (res > 0) {
                acc += (double)res * weight;
                res_sum += res;
            }
            prev_upper = upper;
        }
    }
    if (res_sum_out != NULL) {
        *res_sum_out = res_sum;
    }
    return acc;
}

static int read_die_temp(AnemokeySensors *s, const SmcKeySpec *spec, double *out) {
    double v = 0.0;
    if (!smc_read_flt_spec(s->smc_conn, spec, &v) || !isfinite(v) || v <= kDieTempMinC || v >= kDieTempMaxC) {
        return 0;
    }
    *out = v;
    return 1;
}

/* Returns how many sensors answered; mean and peak are written only when at least one did. */
static int read_die_group(AnemokeySensors *s, const SmcKeySpec *specs, int count, double *mean, double *peak) {
    double sum = 0.0, hi = 0.0, v = 0.0;
    int n = 0;
    for (int i = 0; i < count; i++) {
        if (read_die_temp(s, &specs[i], &v)) {
            sum += v;
            if (v > hi) hi = v;
            n++;
        }
    }
    if (n > 0) {
        *mean = sum / n;
        *peak = hi;
    }
    return n;
}

static void open_smc(AnemokeySensors *s) {
    int sc = 0;
    if (s->smc_conn == 0 && smc_open(&s->smc_conn, &sc) != KERN_SUCCESS) {
        s->smc_conn = 0;
    }
    if (s->smc_conn != 0) {
        discover_smc_keys(s);
    }
}

static void open_gpu(AnemokeySensors *s) {
    GpuSnapshot gs;
    if (gpu_open(&s->agx_svc) == KERN_SUCCESS && gpu_read_snapshot(s->agx_svc, &gs) &&
        gs.max_power_mw > kGpuMaxCapMw) {
        s->gpu_stock_mw = gs.max_power_mw;
    }
}

static void retry_discovery_if_needed(AnemokeySensors *s) {
    int smc_bad = s->smc_conn == 0 || s->smc_incomplete || s->smc_stale;
    int gpu_bad = !s->smc_only && s->agx_svc == 0;
    int ior_bad = !s->smc_only && s->ior_sub == NULL;
    int chip_bad = !s->smc_only && s->chip_energy == NULL;
    if (!smc_bad && !gpu_bad && !ior_bad && !chip_bad) {
        return;
    }
    uint64_t t = now_ns();
    if (t - s->last_discovery_ns < kDiscoveryRetryNs) {
        return;
    }
    s->last_discovery_ns = t;

    if (smc_bad) {
        if (s->smc_stale && s->smc_conn != 0) {
            smc_close(s->smc_conn);
            s->smc_conn = 0;
        }
        s->smc_stale = 0;
        AnemokeySensors before = *s;
        open_smc(s);
        /* Never trade a working key set for a worse one. */
        if (s->smc_conn != 0 && s->smc_conn == before.smc_conn &&
            s->cpu_temp_count + s->gpu_temp_count < before.cpu_temp_count + before.gpu_temp_count) {
            *s = before;
        }
    }
    if (gpu_bad) open_gpu(s);
    if (ior_bad) init_ioreport(s);
    if (chip_bad) s->chip_energy = chip_energy_open();
}

AnemokeySensors *sensors_create_smc_only(void) {
    AnemokeySensors *s = calloc(1, sizeof *s);
    if (s == NULL) {
        return NULL;
    }
    s->smc_only = 1;
    s->last_discovery_ns = now_ns();
    open_smc(s);
    double peak = 0.0;
    if (!sensors_read_die_peak_c(s, &peak)) {
        smc_close(s->smc_conn);
        free(s);
        return NULL;
    }
    return s;
}

AnemokeySensors *sensors_create(void) {
    AnemokeySensors *s = calloc(1, sizeof *s);
    if (s == NULL) {
        return NULL;
    }
    s->temp_stride = 1;
    s->host_port = mach_host_self();
    if (s->host_port != MACH_PORT_NULL) {
        (void)host_page_size(s->host_port, &s->page_size);
    }

    uint64_t mem_bytes = 0;
    size_t mlen = sizeof mem_bytes;
    if (sysctlbyname("hw.memsize", &mem_bytes, &mlen, NULL, 0) == 0) {
        s->mem_total_gb = (double)mem_bytes / (1024.0 * 1024.0 * 1024.0);
    }

    s->last_cpu_pct = NAN;
    s->last_cpu_power_w = NAN;
    s->last_mem_bw_gbs = NAN;
    s->last_ane_bw_gbs = NAN;

    s->last_discovery_ns = now_ns();
    open_smc(s);
    open_gpu(s);
    if (notify_register_check("com.apple.system.thermalpressurelevel", &s->thermal_token) == NOTIFY_STATUS_OK) {
        s->has_thermal_token = 1;
    }

    (void)sample_mach_cpu_pct(s);
    init_ioreport(s);
    s->chip_energy = chip_energy_open();
    return s;
}

void sensors_destroy(AnemokeySensors *s) {
    if (s == NULL) {
        return;
    }
    if (s->ior_prev_sample != NULL) CFRelease(s->ior_prev_sample);
    if (s->ior_sub_ch != NULL) CFRelease(s->ior_sub_ch);
    if (s->ior_sub != NULL) CFRelease(s->ior_sub);
    if (s->has_thermal_token) notify_cancel(s->thermal_token);
    if (s->host_port != MACH_PORT_NULL) {
        mach_port_deallocate(mach_task_self(), s->host_port);
    }
    chip_energy_close(s->chip_energy);
    gpu_close(s->agx_svc);
    smc_close(s->smc_conn);
    free(s);
}

void sensors_set_temp_stride(AnemokeySensors *s, unsigned stride) {
    if (s == NULL) {
        return;
    }
    unsigned clamped = (stride < 1) ? 1 : stride;
    if (s->temp_stride != clamped) {
        s->temp_stride = clamped;
        s->sample_tick = 0;
    }
}

unsigned sensors_ioreport_channel_count(const AnemokeySensors *s) {
    return (s != NULL) ? s->ior_channel_count : 0;
}

int sensors_read_die_peak_c(AnemokeySensors *s, double *peak_c_out) {
    if (s == NULL || peak_c_out == NULL) {
        return 0;
    }
    retry_discovery_if_needed(s);
    if (s->smc_conn == 0) {
        return 0;
    }
    double mean = 0.0, cpu_peak = 0.0, gpu_peak = 0.0;
    int n = read_die_group(s, s->cpu_temp_specs, s->cpu_temp_count, &mean, &cpu_peak);
    n += read_die_group(s, s->gpu_temp_specs, s->gpu_temp_count, &mean, &gpu_peak);
    s->smc_stale = (n == 0);
    if (n == 0) {
        return 0;
    }
    *peak_c_out = fmax(cpu_peak, gpu_peak);
    return 1;
}

int sensors_sample(AnemokeySensors *s, TelemetrySample *out) {
    if (s == NULL || out == NULL) {
        return 0;
    }
    retry_discovery_if_needed(s);

    /* NAN means "not measured". Zero is a real reading and must never stand in for a failure. */
    *out = (TelemetrySample){
        .cpu_usage_pct = NAN, .cpu_temp_c = NAN, .cpu_peak_temp_c = NAN, .cpu_power_w = NAN,
        .gpu_usage_pct = NAN, .gpu_temp_c = NAN, .gpu_peak_temp_c = NAN, .gpu_power_w = NAN,
        .gpu_sram_power_w = NAN, .mem_used_gb = NAN, .mem_bw_gbs = NAN, .dram_power_w = NAN,
        .caches_power_w = NAN, .ane_bw_gbs = NAN, .total_power_w = NAN, .soc_power_w = NAN,
        .screen_power_w = NAN, .ssd_power_w = NAN, .palm_temp_c = NAN,
        .die_peak_temp_c = NAN, .fan_rpm = {NAN, NAN},
    };

    out->mem_total_gb = s->mem_total_gb;
    out->mem_used_gb = sample_mem_used_gb(s);
    out->fan_count = s->fan_count;
    out->fan_min_rpm = s->fan_min_rpm;
    out->fan_max_rpm = s->fan_max_rpm;

    if (s->has_thermal_token) {
        uint64_t level = 0;
        if (notify_get_state(s->thermal_token, &level) == NOTIFY_STATUS_OK) {
            if (level >= 30) out->thermal_level = 3;
            else if (level >= 20) out->thermal_level = 2;
            else if (level >= 10) out->thermal_level = 1;
            else out->thermal_level = 0;
        }
    }

    /* SMC power (always 1 Hz), plus die temps, palm, and fans (strided when popover is closed). */
    if (s->smc_conn != 0) {
        double p = 0.0;
        if (s->has_phpc && smc_read_flt_spec(s->smc_conn, &s->spec_phpc, &p) && isfinite(p) && p > 0.0) {
            out->soc_power_w = p;
        }
        double pdtr = 0.0, pstr = 0.0;
        int got_pdtr = s->has_pdtr && smc_read_flt_spec(s->smc_conn, &s->spec_pdtr, &pdtr) && isfinite(pdtr) && pdtr > 0.0;
        int got_pstr = s->has_pstr && smc_read_flt_spec(s->smc_conn, &s->spec_pstr, &pstr) && isfinite(pstr) && pstr > 0.0;
        double soc = isfinite(out->soc_power_w) ? out->soc_power_w : 0.0;
        double total = 0.0;
        if (got_pdtr && pdtr > 0.5 && pdtr >= soc * 0.8) {
            total = pdtr;
        } else if (got_pstr) {
            total = pstr;
        } else if (got_pdtr) {
            total = pdtr;
        }
        total = fmax(total, soc);
        if (total > 0.0) {
            out->total_power_w = total;
        }
        if (s->has_ps2b && smc_read_flt_spec(s->smc_conn, &s->spec_ps2b, &p) && isfinite(p) && p >= 0.0) {
            out->gpu_sram_power_w = p;
        }
        if (s->has_pzd1 && smc_read_flt_spec(s->smc_conn, &s->spec_pzd1, &p) && isfinite(p) && p >= 0.0) {
            out->dram_power_w = p;
        }
        if (s->has_pdbr && smc_read_flt_spec(s->smc_conn, &s->spec_pdbr, &p) && isfinite(p) && p >= 0.0) {
            out->screen_power_w = p;
        }
        double q = 0.0;
        if (s->has_ssd && smc_read_flt_spec(s->smc_conn, &s->spec_ssd[0], &p) &&
            smc_read_flt_spec(s->smc_conn, &s->spec_ssd[1], &q) && isfinite(p + q) && p >= 0.0 && q >= 0.0) {
            out->ssd_power_w = p + q;
        }

        int read_slow = (s->temp_stride <= 1 || !s->has_cached_slow || (s->sample_tick % s->temp_stride) == 0);
        if (read_slow) {
            int n = read_die_group(s, s->cpu_temp_specs, s->cpu_temp_count,
                                   &out->cpu_temp_c, &out->cpu_peak_temp_c);
            n += read_die_group(s, s->gpu_temp_specs, s->gpu_temp_count,
                                &out->gpu_temp_c, &out->gpu_peak_temp_c);
            s->smc_stale = (n == 0);
            out->die_peak_temp_c = fmax(out->cpu_peak_temp_c, out->gpu_peak_temp_c); /* fmax ignores NAN */

            double ts0 = 0.0, ts1 = 0.0;
            int ts_n = 0;
            if (s->has_ts0p && smc_read_flt_spec(s->smc_conn, &s->spec_ts0p, &ts0) &&
                isfinite(ts0) && ts0 > 10.0 && ts0 < 80.0) {
                ts_n++;
            } else {
                ts0 = 0.0;
            }
            if (s->has_ts1p && smc_read_flt_spec(s->smc_conn, &s->spec_ts1p, &ts1) &&
                isfinite(ts1) && ts1 > 10.0 && ts1 < 80.0) {
                ts_n++;
            } else {
                ts1 = 0.0;
            }
            if (ts_n > 0) {
                out->palm_temp_c = (ts0 + ts1) / ts_n;
            }

            for (unsigned f = 0; f < s->fan_count; f++) {
                double rpm = 0.0;
                if (s->has_fan_ac[f] && smc_read_flt_spec(s->smc_conn, &s->fan_ac_specs[f], &rpm) && isfinite(rpm)) {
                    out->fan_rpm[f] = rpm;
                }
                if (s->has_fan_mode[f]) {
                    SmcValue mv = smc_read_spec(s->smc_conn, &s->fan_mode_specs[f]);
                    if (mv.kr == KERN_SUCCESS && mv.smc_result == 0 && mv.size >= 1) {
                        out->fan_mode[f] = mv.bytes[0];
                    }
                }
            }

            s->cached_cpu_temp_c = out->cpu_temp_c;
            s->cached_cpu_peak_temp_c = out->cpu_peak_temp_c;
            s->cached_gpu_temp_c = out->gpu_temp_c;
            s->cached_gpu_peak_temp_c = out->gpu_peak_temp_c;
            s->cached_die_peak_temp_c = out->die_peak_temp_c;
            s->cached_palm_temp_c = out->palm_temp_c;
            s->cached_fan_rpm[0] = out->fan_rpm[0];
            s->cached_fan_rpm[1] = out->fan_rpm[1];
            s->cached_fan_mode[0] = out->fan_mode[0];
            s->cached_fan_mode[1] = out->fan_mode[1];
            s->has_cached_slow = 1;
        } else {
            out->cpu_temp_c = s->cached_cpu_temp_c;
            out->cpu_peak_temp_c = s->cached_cpu_peak_temp_c;
            out->gpu_temp_c = s->cached_gpu_temp_c;
            out->gpu_peak_temp_c = s->cached_gpu_peak_temp_c;
            out->die_peak_temp_c = s->cached_die_peak_temp_c;
            out->palm_temp_c = s->cached_palm_temp_c;
            out->fan_rpm[0] = s->cached_fan_rpm[0];
            out->fan_rpm[1] = s->cached_fan_rpm[1];
            out->fan_mode[0] = s->cached_fan_mode[0];
            out->fan_mode[1] = s->cached_fan_mode[1];
        }
        s->sample_tick++;
    }

    /* AGXAccelerator GPU live power, ceiling, and utilization fallback.
       Authoritative cap state comes from anemokeyd's lease; do not guess from dynamic CLPC ceilings. */
    GpuSnapshot gs;
    if (s->agx_svc != 0 && gpu_read_snapshot(s->agx_svc, &gs)) {
        if (gs.filtered_power_mw >= 0) out->gpu_power_w = (double)gs.filtered_power_mw / 1000.0;
        out->gpu_cap_mw = gs.max_power_mw;
        if (gs.max_power_mw > kGpuMaxCapMw) {
            s->gpu_stock_mw = gs.max_power_mw;
        }
        out->gpu_stock_mw = s->gpu_stock_mw;
        out->gpu_is_capped = 0;
        if (gs.device_util_pct >= 0) out->gpu_usage_pct = (double)gs.device_util_pct;
    }

    ChipPower chip;
    if (chip_energy_read(s->chip_energy, &chip)) {
        out->caches_power_w = chip_energy_caches_w(&chip, out->gpu_usage_pct, out->gpu_sram_power_w);
    }

    /* Time-windowed deltas (Mach CPU % + IOReport). Preserve baseline if dt < 50 ms. */
    uint64_t t_now = now_ns();
    double dt_s = (t_now > s->prev_ns) ? ((double)(t_now - s->prev_ns) / 1e9) : 0.0;

    if (s->ior_sub != NULL && s->ior_sub_ch != NULL) {
        if (s->ior_prev_sample == NULL) {
            s->ior_prev_sample = IOReportCreateSamples(s->ior_sub, s->ior_sub_ch, NULL);
            s->prev_ns = t_now;
            out->cpu_usage_pct = sample_mach_cpu_pct(s);
            return 1;
        }

        if (dt_s < 0.05) {
            /* Too soon since last delta: keep baseline intact and return cached rates. */
            out->cpu_usage_pct = s->last_cpu_pct;
            out->cpu_power_w = s->last_cpu_power_w;
            if (s->has_last_gpu_power) out->gpu_power_w = s->last_gpu_power_w;
            if (s->has_last_gpu_usage) out->gpu_usage_pct = s->last_gpu_usage_pct;
            out->mem_bw_gbs = s->last_mem_bw_gbs;
            out->ane_bw_gbs = s->last_ane_bw_gbs;
            return 1;
        }

        out->cpu_usage_pct = sample_mach_cpu_pct(s);
        CFDictionaryRef cur = IOReportCreateSamples(s->ior_sub, s->ior_sub_ch, NULL);
        if (cur != NULL) {
            CFDictionaryRef delta = IOReportCreateSamplesDelta(s->ior_prev_sample, cur, NULL);
            if (delta != NULL) {
                __block double gpu_energy_w = -1.0;
                __block double gpu_active_pct = -1.0;
                __block double amcc_bw_weighted = 0.0;
                __block int64_t amcc_ticks = 0;
                __block double ane_bw_weighted = 0.0;
                __block double cpu_w_weighted = 0.0;
                __block int64_t cpu_max_ticks = 0;
                __block unsigned visited = 0;
                __block int saw_amcc = 0, saw_ane = 0, saw_cpu = 0;

                IOReportIterate(delta, ^int(CFDictionaryRef item) {
                    visited++;
                    char grp[64], subg[64], chn[128], unit[32];
                    cf_copy_cstr(IOReportChannelGetGroup(item), grp, sizeof grp);
                    cf_copy_cstr(IOReportChannelGetSubGroup(item), subg, sizeof subg);
                    cf_copy_cstr(IOReportChannelGetChannelName(item), chn, sizeof chn);
                    cf_copy_cstr(IOReportChannelGetUnitLabel(item), unit, sizeof unit);
                    int32_t fmt = IOReportChannelGetFormat(item);

                    if (fmt == 1 && strcmp(grp, "Energy Model") == 0 && strcmp(chn, "GPU Energy") == 0) {
                        int64_t raw = IOReportSimpleGetIntegerValue(item, 0);
                        if (raw >= 0) {
                            double scale = 0.0;
                            if (strcmp(unit, "nJ") == 0) scale = 1e-9;
                            else if (strcmp(unit, "uJ") == 0) scale = 1e-6;
                            else if (strcmp(unit, "mJ") == 0) scale = 1e-3;
                            if (scale > 0.0) {
                                gpu_energy_w = ((double)raw * scale) / dt_s;
                            }
                        }
                    } else if (fmt == 2 && strcmp(grp, "GPU Stats") == 0 && strcmp(chn, "GPUPH") == 0) {
                        int32_t n = IOReportStateGetCount(item);
                        int64_t tot = 0, act = 0;
                        for (int32_t k = 0; k < n; k++) {
                            char sn[32];
                            cf_copy_cstr(IOReportStateGetNameForIndex(item, k), sn, sizeof sn);
                            int64_t res = IOReportStateGetResidency(item, k);
                            tot += res;
                            if (strcmp(sn, "IDLE") != 0 && strcmp(sn, "OFF") != 0 && strcmp(sn, "DOWN") != 0) {
                                act += res;
                            }
                        }
                        if (tot > 0) {
                            gpu_active_pct = 100.0 * (double)act / (double)tot;
                        }
                    } else if (fmt == 2 && strcmp(grp, "PMP0") == 0) {
                        if (strcmp(subg, "DCS BW") == 0 && strcmp(chn, "AMCC RD+WR") == 0) {
                            saw_amcc = 1;
                            amcc_bw_weighted = hist_weighted_sum(item, kFirstBinBandwidth, &amcc_ticks);
                        } else if (strcmp(subg, "DCS BW") == 0 &&
                                   (strcmp(chn, "ANE L0 RD+WR") == 0 || strcmp(chn, "ANE L1 RD+WR") == 0)) {
                            saw_ane = 1;
                            ane_bw_weighted += hist_weighted_sum(item, kFirstBinBandwidth, NULL);
                        } else if (strcmp(subg, "Energy") == 0 &&
                                   (strcmp(chn, "MACC0") == 0 || strcmp(chn, "MACC0 SRAM") == 0 ||
                                    strcmp(chn, "MACC1") == 0 || strcmp(chn, "MACC1 SRAM") == 0 ||
                                    strcmp(chn, "PACC") == 0 || strcmp(chn, "PACC SRAM") == 0)) {
                            int64_t res = 0;
                            saw_cpu = 1;
                            cpu_w_weighted += hist_weighted_sum(item, kFirstBinPower, &res);
                            if (res > cpu_max_ticks) cpu_max_ticks = res;
                        }
                    }
                    return 0;
                });
                s->ior_channel_count = visited;

                if (gpu_energy_w >= 0.0) {
                    out->gpu_power_w = gpu_energy_w;
                    s->last_gpu_power_w = gpu_energy_w;
                    s->has_last_gpu_power = 1;
                }
                if (gpu_active_pct >= 0.0) {
                    out->gpu_usage_pct = gpu_active_pct;
                    s->last_gpu_usage_pct = gpu_active_pct;
                    s->has_last_gpu_usage = 1;
                }

                /* Guard against AMCC clock-gating inflating averages by flooring denom with wall-clock PMP ticks. */
                int64_t wall_ticks = (int64_t)(dt_s * kPmpNominalHz);
                int64_t denom = amcc_ticks > cpu_max_ticks ? amcc_ticks : cpu_max_ticks;
                if (wall_ticks > denom) {
                    denom = wall_ticks;
                }
                if (denom > 0) {
                    if (saw_amcc) out->mem_bw_gbs = amcc_bw_weighted / (double)denom;
                    if (saw_ane) out->ane_bw_gbs = ane_bw_weighted / (double)denom;
                    if (saw_cpu) out->cpu_power_w = cpu_w_weighted / (double)denom;
                    s->last_mem_bw_gbs = out->mem_bw_gbs;
                    s->last_ane_bw_gbs = out->ane_bw_gbs;
                    s->last_cpu_power_w = out->cpu_power_w;
                }
                CFRelease(delta);
            }
            CFRelease(s->ior_prev_sample);
            s->ior_prev_sample = cur;
            s->prev_ns = t_now;
        }
    } else {
        out->cpu_usage_pct = sample_mach_cpu_pct(s);
    }

    return 1;
}
