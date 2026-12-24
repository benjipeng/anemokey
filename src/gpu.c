#include "gpu.h"

#include <CoreFoundation/CoreFoundation.h>
#include <string.h>

static int read_cf_int32_prop(io_service_t service, CFStringRef key, int32_t *out) {
    CFTypeRef ref = IORegistryEntryCreateCFProperty(service, key, kCFAllocatorDefault, 0);
    if (ref == NULL) {
        return 0;
    }
    int ok = 0;
    if (CFGetTypeID(ref) == CFNumberGetTypeID()) {
        int64_t v = 0;
        if (CFNumberGetValue((CFNumberRef)ref, kCFNumberSInt64Type, &v)) {
            *out = (int32_t)v;
            ok = 1;
        }
    }
    CFRelease(ref);
    return ok;
}

static int read_dict_int64(CFDictionaryRef dict, CFStringRef key, int64_t *out) {
    CFTypeRef val = CFDictionaryGetValue(dict, key);
    if (val == NULL || CFGetTypeID(val) != CFNumberGetTypeID()) {
        return 0;
    }
    return CFNumberGetValue((CFNumberRef)val, kCFNumberSInt64Type, out) ? 1 : 0;
}

int gpu_open(io_service_t *service_out) {
    if (service_out == NULL) {
        return kIOReturnBadArgument;
    }
    *service_out = 0;
    CFMutableDictionaryRef match = IOServiceMatching("AGXAccelerator");
    if (match == NULL) {
        return kIOReturnNoMemory;
    }
    io_service_t svc = IOServiceGetMatchingService(kIOMainPortDefault, match);
    if (svc == 0) {
        return kIOReturnNotFound;
    }
    *service_out = svc;
    return KERN_SUCCESS;
}

void gpu_close(io_service_t service) {
    if (service != 0) {
        IOObjectRelease(service);
    }
}

int gpu_read_snapshot(io_service_t service, GpuSnapshot *out) {
    if (service == 0 || out == NULL) {
        return 0;
    }
    memset(out, 0, sizeof *out);
    out->filtered_power_mw = -1; /* -1 = not reported */
    out->device_util_pct = -1;
    int got_max = read_cf_int32_prop(service, CFSTR("MaxGPUAbsolutePower"), &out->max_power_mw);
    int got_flt = read_cf_int32_prop(service, CFSTR("FilteredGPUPower"), &out->filtered_power_mw);

    CFTypeRef perf = IORegistryEntryCreateCFProperty(
        service, CFSTR("PerformanceStatistics"), kCFAllocatorDefault, 0);
    if (perf != NULL) {
        if (CFGetTypeID(perf) == CFDictionaryGetTypeID()) {
            CFDictionaryRef dict = (CFDictionaryRef)perf;
            int64_t v = 0;
            if (read_dict_int64(dict, CFSTR("Device Utilization %"), &v)) {
                out->device_util_pct = (int32_t)v;
            }
            if (read_dict_int64(dict, CFSTR("Renderer Utilization %"), &v)) {
                out->renderer_util_pct = (int32_t)v;
            }
            if (read_dict_int64(dict, CFSTR("Alloc system memory"), &v) && v >= 0) {
                out->alloc_mem_bytes = (uint64_t)v;
            }
            if (read_dict_int64(dict, CFSTR("In use system memory"), &v) && v >= 0) {
                out->in_use_mem_bytes = (uint64_t)v;
            }
        }
        CFRelease(perf);
    }

    out->ok = (got_max || got_flt) ? 1 : 0;
    return out->ok;
}

static kern_return_t write_gpu_absolute_target(io_service_t service, int32_t target_mw, int32_t *readback_mw) {
    if (service == 0) {
        return kIOReturnBadArgument;
    }
    CFMutableDictionaryRef dict = CFDictionaryCreateMutable(
        kCFAllocatorDefault, 2, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    if (dict == NULL) {
        return kIOReturnNoMemory;
    }
    int64_t target64 = (int64_t)target_mw;
    CFNumberRef num = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt64Type, &target64);
    if (num == NULL) {
        CFRelease(dict);
        return kIOReturnNoMemory;
    }

    CFDictionarySetValue(dict, CFSTR("SetMaxGPUAbsolutePower"), kCFBooleanTrue);
    CFDictionarySetValue(dict, CFSTR("AbsoluteTarget"), num);

    kern_return_t kr = IORegistryEntrySetCFProperties(service, dict);
    CFRelease(num);
    CFRelease(dict);

    if (kr == KERN_SUCCESS && readback_mw != NULL) {
        int32_t rb = 0;
        if (!read_cf_int32_prop(service, CFSTR("MaxGPUAbsolutePower"), &rb)) {
            return kIOReturnError;
        }
        *readback_mw = rb;
    }
    return kr;
}

kern_return_t gpu_set_power_cap_mw(io_service_t service, int32_t target_mw, int32_t *accepted_mw) {
    if (target_mw < kGpuMinCapMw || target_mw > kGpuMaxCapMw) {
        return kIOReturnBadArgument;
    }
    int32_t rb = 0;
    kern_return_t kr = write_gpu_absolute_target(service, target_mw, &rb);
    if (kr != KERN_SUCCESS) {
        return kr;
    }
    if (rb <= 0) {
        return kIOReturnError;
    }
    if (accepted_mw != NULL) {
        *accepted_mw = rb;
    }
    return KERN_SUCCESS;
}

kern_return_t gpu_uncap_power(io_service_t service, int32_t *restored_mw) {
    return write_gpu_absolute_target(service, kGpuUncapTargetMw, restored_mw);
}
