#ifndef ANEMOKEY_CHIP_ENERGY_H
#define ANEMOKEY_CHIP_ENERGY_H

/* Energy counters that AppleCLPC, the macOS power controller, keeps for each part of the chip.
   They are readable without root. They are macOS estimates, not sensor readings. */
typedef struct ChipEnergy ChipEnergy;

typedef struct {
    double cpu_w;
    double gpu_w;
    double ane_w;
    double dram_w;
    double dcs_w;     /* memory controller */
    double package_w; /* the whole chip with its DRAM, including all of the above */
} ChipPower;

/* NULL when this Mac or macOS version does not offer the counters. */
ChipEnergy *chip_energy_open(void);
void chip_energy_close(ChipEnergy *c);

/* Average watts since the previous call. A call within 50 ms repeats the last answer.
   Returns 0 when the counters did not all answer. */
int chip_energy_read(ChipEnergy *c, ChipPower *out);

/* What the chip spends outside the CPU, GPU, Neural Engine, and DRAM: caches, the memory
   controller, and the links between them. The app shows GPU SRAM (NAN if unknown) with the GPU,
   so it is taken out here. That it is part of the package total is an assumption; if it is not,
   this reads low by at most that much. NAN when the counters contradict each other. */
double chip_energy_caches_w(const ChipPower *p, double gpu_usage_pct, double gpu_sram_w);

#endif
