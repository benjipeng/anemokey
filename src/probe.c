#include "probe.h"
#include "gpu.h"
#include "sensors.h"
#include "ssd.h"
#include "smc.h"

#include <mach/mach_error.h>

#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/sysctl.h>
#include <unistd.h>

static int g_privilege_stop = 0;

static void note_privilege(kern_return_t kr) {
    if (!smc_is_privilege_error(kr) || g_privilege_stop) {
        return;
    }
    g_privilege_stop = 1;
    fprintf(stderr,
            "read requires privilege: %s (0x%x). uid %u. not retrying as root.\n",
            mach_error_string(kr),
            kr,
            getuid());
}

static void print_raw(const uint8_t *bytes, unsigned size) {
    for (unsigned i = 0; i < size; i++) {
        printf("%02x", bytes[i]);
    }
}

/* Fan flt values on this firmware are little-endian IEEE-754.
   Multi-byte integer SMC types stay big-endian. */
static void print_value(const char type[5], const uint8_t *bytes, unsigned size, int as_rpm) {
    if (strcmp(type, "ui8 ") == 0 && size >= 1) {
        printf("value %u", bytes[0]);
        return;
    }
    if (strcmp(type, "ui16") == 0 && size >= 2) {
        unsigned value = ((unsigned)bytes[0] << 8) | bytes[1];
        printf("value %u", value);
        return;
    }
    if (strcmp(type, "ui32") == 0 && size >= 4) {
        unsigned value = ((unsigned)bytes[0] << 24) | ((unsigned)bytes[1] << 16) |
                         ((unsigned)bytes[2] << 8) | bytes[3];
        printf("value %u", value);
        return;
    }
    if (strcmp(type, "flt ") == 0 && size >= 4) {
        if (as_rpm) {
            printf("value %.1f rpm", smc_decode_flt(bytes));
        } else {
            printf("value %.6g", smc_decode_flt(bytes));
        }
        return;
    }
    if (strcmp(type, "fpe2") == 0 && size >= 2) {
        unsigned fixed = ((unsigned)bytes[0] << 8) | bytes[1];
        if (as_rpm) {
            printf("value %.2f rpm", fixed / 4.0);
        } else {
            printf("value %.2f", fixed / 4.0);
        }
        return;
    }
    printf("value undecoded");
}

static void print_smc_result(uint8_t result) {
    if (result == kSmcKeyNotFound) {
        printf("smc_result %u key not found", result);
        return;
    }
    if (result == kSmcIndexOutOfRange) {
        printf("smc_result %u index out of range", result);
        return;
    }
    printf("smc_result %u", result);
}

static int print_read_error(const char *name, const SmcValue *read) {
    printf("%s ", name);
    if (read->kr != KERN_SUCCESS) {
        printf("iokit %s (0x%x)\n", mach_error_string(read->kr), read->kr);
        return 1;
    }
    if (read->size_rejected) {
        printf("key info size %u exceeds 32\n", read->reported_size);
        return 1;
    }
    print_smc_result(read->smc_result);
    printf("\n");
    return read->smc_result == 0 ? 0 : 1;
}

static int print_key(io_connect_t conn, const char *role, const char *name, int as_rpm, SmcValue *out) {
    SmcValue read = smc_read(conn, name);
    note_privilege(read.kr);
    if (out != NULL) {
        *out = read;
    }
    if (g_privilege_stop) {
        return 1;
    }
    if (read.kr != KERN_SUCCESS || read.smc_result != 0 || read.size_rejected) {
        if (role != NULL) {
            printf("%s ", role);
        }
        return print_read_error(name, &read);
    }

    if (role != NULL) {
        printf("%s ", role);
    }
    printf("%s type \"%s\" size %u attr 0x%02x ", name, read.type, read.size, read.attr);
    print_value(read.type, read.bytes, read.size, as_rpm);
    printf(" raw ");
    print_raw(read.bytes, read.size);
    printf("\n");
    return 0;
}

static void fan_key_name(char out[5], int fan, const char *suffix) {
    out[0] = 'F';
    out[1] = (char)('0' + fan);
    out[2] = suffix[0];
    out[3] = suffix[1];
    out[4] = '\0';
}

static int report_missing(io_connect_t conn, const char *name) {
    printf("missing ");
    SmcValue read = smc_read(conn, name);
    note_privilege(read.kr);
    if (g_privilege_stop) {
        return 1;
    }
    return print_read_error(name, &read);
}

int anemokey_probe(void) {
    char model[64] = {0};
    size_t model_len = sizeof model;
    if (sysctlbyname("hw.model", model, &model_len, NULL, 0) != 0) {
        snprintf(model, sizeof model, "unknown");
    }

    printf("model %s\n", model);
    printf("uid %u\n", getuid());
    printf("service AppleSMCKeysEndpoint\n");

    io_connect_t conn = 0;
    int services = 0;
    kern_return_t open_kr = smc_open(&conn, &services);
    printf("service_count %d\n", services);
    if (open_kr != KERN_SUCCESS || conn == 0) {
        if (services != 1 && !smc_is_privilege_error(open_kr)) {
            fprintf(stderr, "expected one AppleSMCKeysEndpoint\n");
        } else {
            fprintf(stderr, "IOServiceOpen: %s (0x%x)\n", mach_error_string(open_kr), open_kr);
        }
        note_privilege(open_kr);
        return g_privilege_stop ? 2 : 1;
    }
    printf("open ok\n");

    uint32_t *keys = NULL;
    size_t key_count = 0;
    uint8_t end_result = 0;
    if (smc_enumerate(conn, &keys, &key_count, &end_result) != 0) {
        fprintf(stderr, "key index read failed\n");
        smc_close(conn);
        return 1;
    }
    printf("keys %zu\n", key_count);
    printf("index_end ");
    print_smc_result(end_result);
    printf("\n");
    int failed = end_result != kSmcIndexOutOfRange;

    unsigned fan_count = 0;
    int have_count = 0;
    if (!failed) {
        SmcValue count_read;
        memset(&count_read, 0, sizeof count_read);
        failed |= print_key(conn, "count", "FNum", 0, &count_read);
        if (!failed && strcmp(count_read.type, "ui8 ") == 0 && count_read.size >= 1) {
            fan_count = count_read.bytes[0];
            have_count = 1;
        } else if (!failed) {
            printf("FNum type \"%s\" is not a one-byte count\n", count_read.type);
            failed = 1;
        }
    }
    if (have_count && fan_count > 9) {
        printf("FNum value %u uses more than one key digit\n", fan_count);
        failed = 1;
        have_count = 0;
    }

    if (have_count) {
        const char *mode_suffixes[] = {"md", "Md", "MD", "mD"};
        for (unsigned fan = 0; fan < fan_count && !g_privilege_stop; fan++) {
            char name[5];
            fan_key_name(name, (int)fan, "Ac");
            failed |= print_key(conn, "actual", name, 1, NULL);
            if (g_privilege_stop) {
                break;
            }
            fan_key_name(name, (int)fan, "Mn");
            failed |= print_key(conn, "minimum", name, 1, NULL);
            if (g_privilege_stop) {
                break;
            }
            fan_key_name(name, (int)fan, "Mx");
            failed |= print_key(conn, "maximum", name, 1, NULL);
            if (g_privilege_stop) {
                break;
            }

            int mode_found = 0;
            for (size_t s = 0; s < sizeof mode_suffixes / sizeof mode_suffixes[0]; s++) {
                fan_key_name(name, (int)fan, mode_suffixes[s]);
                if (!smc_index_has(keys, key_count, name)) {
                    continue;
                }
                failed |= print_key(conn, "mode", name, 0, NULL);
                mode_found = 1;
                if (g_privilege_stop) {
                    break;
                }
            }
            if (!mode_found && !g_privilege_stop) {
                fan_key_name(name, (int)fan, "md");
                failed |= report_missing(conn, name);
                fan_key_name(name, (int)fan, "Md");
                failed |= report_missing(conn, name);
            }
        }
    }

    if (!g_privilege_stop) {
        const char *alternates[] = {"F0Md", "F1Md", "Ftst"};
        for (size_t i = 0; i < sizeof alternates / sizeof alternates[0]; i++) {
            if (smc_index_has(keys, key_count, alternates[i])) {
                failed |= print_key(conn, "present", alternates[i], 0, NULL);
            } else {
                report_missing(conn, alternates[i]);
            }
            if (g_privilege_stop) {
                break;
            }
        }
    }

    if (!g_privilege_stop) {
        io_service_t agx = 0;
        if (gpu_open(&agx) == KERN_SUCCESS && agx != 0) {
            GpuSnapshot gs;
            if (gpu_read_snapshot(agx, &gs)) {
                printf("gpu_max_power %d mW\n", gs.max_power_mw);
                printf("gpu_filtered_power %d mW\n", gs.filtered_power_mw);
                printf("gpu_device_util %d%%\n", gs.device_util_pct);
            }
            gpu_close(agx);
        }
    }

    free(keys);
    smc_close(conn);
    if (g_privilege_stop) {
        return 2;
    }
    return failed ? 1 : 0;
}

/* An unavailable reading prints as null, so a consumer cannot mistake it for zero. */
static void json_num(const char *name, double v, int decimals) {
    if (isfinite(v)) {
        printf("\"%s\":%.*f,", name, decimals, v);
    } else {
        printf("\"%s\":null,", name);
    }
}

int anemokey_probe_json(void) {
    AnemokeySensors *s = sensors_create();
    if (s == NULL) {
        fprintf(stderr, "sensors init failed\n");
        return 1;
    }
    /* 500ms window spans >= 2 PMP0 (~250ms) flush intervals for reliable BW/CPU power. */
    usleep(500000);
    TelemetrySample t;
    if (!sensors_sample(s, &t)) {
        sensors_destroy(s);
        fprintf(stderr, "sensors sample failed\n");
        return 1;
    }
    sensors_destroy(s);

    const char *thermal_names[] = {"Nominal", "Moderate", "Heavy", "Trapping"};
    const char *th = (t.thermal_level >= 0 && t.thermal_level <= 3) ? thermal_names[t.thermal_level] : NULL;
    SsdHealth ssd;
    SsdReader *reader = ssd_open();
    int have_ssd = ssd_read(reader, &ssd);
    ssd_close(reader);

    printf("{");
    json_num("cpu_pct", t.cpu_usage_pct, 1);
    json_num("cpu_temp_c", t.cpu_temp_c, 1);
    json_num("cpu_peak_c", t.cpu_peak_temp_c, 1);
    json_num("cpu_w", t.cpu_power_w, 2);
    json_num("gpu_pct", t.gpu_usage_pct, 1);
    json_num("gpu_temp_c", t.gpu_temp_c, 1);
    json_num("gpu_peak_c", t.gpu_peak_temp_c, 1);
    json_num("gpu_w", t.gpu_power_w, 2);
    json_num("gpu_sram_w", t.gpu_sram_power_w, 2);
    json_num("gpu_cap_mw", t.gpu_cap_mw > 0 ? t.gpu_cap_mw : NAN, 0); /* null = no limit */
    json_num("mem_used_gb", t.mem_used_gb, 2);
    json_num("mem_total_gb", t.mem_total_gb, 0);
    json_num("mem_bw_gbs", t.mem_bw_gbs, 1);
    json_num("dram_w", t.dram_power_w, 2);
    json_num("caches_w", t.caches_power_w, 2);
    json_num("ane_bw_gbs", t.ane_bw_gbs, 2);
    json_num("soc_w", t.soc_power_w, 2);
    json_num("screen_w", t.screen_power_w, 2);
    json_num("ssd_w", t.ssd_power_w, 2);
    json_num("total_w", t.total_power_w, 2);
    json_num("palm_temp_c", t.palm_temp_c, 1);
    json_num("fan0_rpm", t.fan_rpm[0], 1);
    json_num("fan1_rpm", t.fan_rpm[1], 1);
    int have_range = t.fan_max_rpm > t.fan_min_rpm;
    json_num("fan_min_rpm", have_range ? t.fan_min_rpm : NAN, 0);
    json_num("fan_max_rpm", have_range ? t.fan_max_rpm : NAN, 0);
    json_num("ssd_written_tb", have_ssd ? (double)ssd.bytes_written / 1e12 : NAN, 3);
    json_num("ssd_life_used_pct", have_ssd ? ssd.percent_used : NAN, 0);
    json_num("ssd_spare_pct", have_ssd ? ssd.spare_pct : NAN, 0);
    json_num("ssd_media_errors", have_ssd ? (double)ssd.media_errors : NAN, 0);
    json_num("ssd_temp_c", have_ssd ? ssd.temp_c : NAN, 0);
    json_num("fan0_mode", t.fan_mode[0] >= 0 ? t.fan_mode[0] : NAN, 0);
    json_num("fan1_mode", t.fan_mode[1] >= 0 ? t.fan_mode[1] : NAN, 0);
    if (th != NULL) printf("\"thermal\":\"%s\"}\n", th);
    else printf("\"thermal\":null}\n");
    return 0;
}
