#include "../src/chip_energy.h"

#include <math.h>
#include <stdio.h>

static int failures = 0;

static void check(int ok, const char *what) {
    printf("%s %s\n", ok ? "ok  " : "FAIL", what);
    if (!ok) failures++;
}

static int near(double a, double b) {
    return fabs(a - b) < 0.001;
}

int main(void) {
    /* Matrix multiplication on an M5 Max in Low Power Mode. */
    const ChipPower busy = {.cpu_w = 0.6, .gpu_w = 5.8, .ane_w = 0.0, .dram_w = 5.5, .dcs_w = 1.6, .package_w = 18.1};
    check(near(chip_energy_caches_w(&busy, 100, NAN), 6.2), "caches are what the named parts leave over");
    check(near(chip_energy_caches_w(&busy, 100, 1.3), 4.9), "GPU SRAM shown with the GPU is not counted twice");

    ChipPower p = busy;
    p.gpu_w = 0.0;
    check(isnan(chip_energy_caches_w(&p, 100, NAN)), "a busy GPU at 0 W means a dead counter, so nothing is shown");

    const ChipPower idle = {.cpu_w = 0.4, .gpu_w = 0.0, .ane_w = 0.0, .dram_w = 0.2, .dcs_w = 0.2, .package_w = 1.3};
    check(near(chip_energy_caches_w(&idle, 0, 0.02), 0.68), "an idle GPU at 0 W is a real reading");

    p = busy;
    p.package_w = 12.0;
    check(isnan(chip_energy_caches_w(&p, 100, NAN)), "parts that add up to more than the package are rejected");
    p.package_w = NAN;
    check(isnan(chip_energy_caches_w(&p, 100, NAN)), "a missing package total stays missing");

    ChipPower out;
    check(!chip_energy_read(NULL, &out), "no counters, no reading");

    printf(failures ? "%d chip energy tests failed\n" : "chip energy tests passed\n", failures);
    return failures != 0;
}
