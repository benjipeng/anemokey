#ifndef ANEMOKEY_SENSORS_H
#define ANEMOKEY_SENSORS_H

#include <stdint.h>

typedef struct AnemokeySensors AnemokeySensors;

/* Any double that could not be measured is NAN. Check with isfinite() before formatting it.
   fan_min_rpm and fan_max_rpm are 0 when the fan limits are unknown. */
typedef struct {
    /* CPU */
    double cpu_usage_pct;
    double cpu_temp_c;
    double cpu_peak_temp_c;
    double cpu_power_w; /* From a power histogram with 2 W bins: good to about 1 W, coarse when nearly idle. */

    /* GPU */
    double gpu_usage_pct;
    double gpu_temp_c;
    double gpu_peak_temp_c;
    double gpu_power_w;
    double gpu_sram_power_w; /* SMC PS2b (GPU SRAM / NAX fabric rail on M5 Max) */
    int32_t gpu_cap_mw;
    int32_t gpu_stock_mw;
    int gpu_is_capped;

    /* Memory & ANE */
    double mem_used_gb;
    double mem_total_gb;
    double mem_bw_gbs;
    double dram_power_w;
    double caches_power_w; /* macOS estimate: caches, memory controller, links. See chip_energy.h. */
    double ane_bw_gbs;

    /* System Power & Thermals */
    double total_power_w;    /* SMC PSTR: what the Mac itself uses, without battery charging */
    double screen_power_w;   /* SMC PDBR: built-in display backlight, about 8% under its effect on total power */
    double ssd_power_w;      /* SMC PHCR + PH0R: 0.1 W idle, about 4 W at 11 GB/s of reads */
    double soc_power_w;      /* SMC PHPC (instant SoC package power) */
    double palm_temp_c;
    double die_peak_temp_c;
    int thermal_level; /* 0=Nominal, 1=Moderate, 2=Heavy, 3=Trapping or worse, -1=not measured */

    /* Fans */
    unsigned fan_count;
    double fan_rpm[2];
    double fan_min_rpm;
    double fan_max_rpm;
    uint8_t fan_mode[2];
} TelemetrySample;

/* Create an unprivileged telemetry collector for M5 Max (SMC + AGX + IOReport + Mach). */
AnemokeySensors *sensors_create(void);

/* Create a lightweight SMC-only die temperature monitor for anemokeyd (fails if no sensors found). */
AnemokeySensors *sensors_create_smc_only(void);

void sensors_destroy(AnemokeySensors *s);

/* Collect one live sample. Delta-based metrics (CPU%, GPU%, BW, CPU/GPU IOReport W)
   measure the elapsed interval since the previous sensors_sample() call. */
int sensors_sample(AnemokeySensors *s, TelemetrySample *out);

/* Configure SMC die-temp/palm/fan read cadence (1 = every sample, 2 = every other sample).
   Power keys, AGX, Mach, and IOReport continue sampling on every sensors_sample() call. */
void sensors_set_temp_stride(AnemokeySensors *s, unsigned stride);

/* Number of IOReport channels visited in the most recent sample/subscription. */
unsigned sensors_ioreport_channel_count(const AnemokeySensors *s);

/* Fast SMC-only peak CPU/GPU die temperature read (used by daemon thermal safety guard). */
int sensors_read_die_peak_c(AnemokeySensors *s, double *peak_c_out);

#endif
