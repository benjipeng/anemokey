#ifndef ANEMOKEY_GPU_H
#define ANEMOKEY_GPU_H

#include <IOKit/IOKitLib.h>
#include <stdint.h>

enum {
    kGpuMinCapMw = 5000,
    kGpuMaxCapMw = 120000,
    kGpuUncapTargetMw = -1000
};

typedef struct {
    int ok;
    int32_t max_power_mw;
    int32_t filtered_power_mw;
    int32_t device_util_pct;
    int32_t renderer_util_pct;
    uint64_t alloc_mem_bytes;
    uint64_t in_use_mem_bytes;
} GpuSnapshot;

/* Open the AGXAccelerator IOKit service (works unprivileged for reads). */
int gpu_open(io_service_t *service_out);
void gpu_close(io_service_t service);

/* Read current live GPU power, active power ceiling, utilization, and memory. */
int gpu_read_snapshot(io_service_t service, GpuSnapshot *out);

/* Write an absolute GPU power cap in milliwatts (requires root).
   Enforces [kGpuMinCapMw, kGpuMaxCapMw] and returns live MaxGPUAbsolutePower read-back
   in accepted_mw (may exceed target_mw immediately if macOS CLPC overrides under load). */
kern_return_t gpu_set_power_cap_mw(io_service_t service, int32_t target_mw, int32_t *accepted_mw);

/* Remove any GPU power cap (writes AbsoluteTarget = -1000) and reads back MaxGPUAbsolutePower. */
kern_return_t gpu_uncap_power(io_service_t service, int32_t *restored_mw);

#endif
