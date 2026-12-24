#include "ssd.h"

#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOCFPlugIn.h>
#include <IOKit/IOKitLib.h>

#include <stdlib.h>

/* Interface published by Apple's NVMeSMARTLib.plugin; it has no public header. Only the leading
   members are declared because SMARTReadData is the only call made here. */
typedef struct {
    IUNKNOWN_C_GUTS;
    UInt16 version;
    UInt16 revision;
    IOReturn (*SMARTReadData)(void *self, void *log);
} NvmeSmartInterface;

enum {
    kSmartLogBytes = 512,
    kBytesPerDataUnit = 512000 /* NVMe counts data in units of 1,000 x 512 bytes. */
};

struct SsdReader {
    IOCFPlugInInterface **plugin;
    NvmeSmartInterface **smart;
};

static uint64_t read_le64(const uint8_t *p) {
    uint64_t v = 0;
    for (int i = 7; i >= 0; i--) {
        v = (v << 8) | p[i];
    }
    return v;
}

static int is_internal(io_service_t svc) {
    int internal = 0;
    CFTypeRef proto = IORegistryEntryCreateCFProperty(
        svc, CFSTR("Protocol Characteristics"), kCFAllocatorDefault, 0);
    if (proto != NULL) {
        if (CFGetTypeID(proto) == CFDictionaryGetTypeID()) {
            CFTypeRef loc = CFDictionaryGetValue(proto, CFSTR("Physical Interconnect Location"));
            internal = (loc != NULL && CFEqual(loc, CFSTR("Internal")));
        }
        CFRelease(proto);
    }
    return internal;
}

static SsdReader *open_service(io_service_t svc) {
    CFUUIDRef type = CFUUIDGetConstantUUIDWithBytes(
        NULL, 0xAA, 0x0F, 0xA6, 0xF9, 0xC2, 0xD6, 0x45, 0x7F, 0xB1, 0x0B, 0x59, 0xA1, 0x32, 0x53, 0x29, 0x2F);
    CFUUIDRef iface = CFUUIDGetConstantUUIDWithBytes(
        NULL, 0xCC, 0xD1, 0xDB, 0x19, 0xFD, 0x9A, 0x4D, 0xAF, 0xBF, 0x95, 0x12, 0x45, 0x4B, 0x23, 0x0A, 0xB6);

    IOCFPlugInInterface **plugin = NULL;
    SInt32 score = 0;
    if (IOCreatePlugInInterfaceForService(svc, type, kIOCFPlugInInterfaceID, &plugin, &score) != KERN_SUCCESS ||
        plugin == NULL) {
        return NULL;
    }
    NvmeSmartInterface **smart = NULL;
    (void)(*plugin)->QueryInterface(plugin, CFUUIDGetUUIDBytes(iface), (LPVOID *)&smart);
    SsdReader *r = (smart != NULL) ? calloc(1, sizeof *r) : NULL;
    if (r == NULL) {
        if (smart != NULL) (*smart)->Release(smart);
        IODestroyPlugInInterface(plugin);
        return NULL;
    }
    r->plugin = plugin;
    r->smart = smart;
    return r;
}

SsdReader *ssd_open(void) {
    CFMutableDictionaryRef match = CFDictionaryCreateMutable(
        kCFAllocatorDefault, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    CFMutableDictionaryRef props = CFDictionaryCreateMutable(
        kCFAllocatorDefault, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    if (match == NULL || props == NULL) {
        if (match != NULL) CFRelease(match);
        if (props != NULL) CFRelease(props);
        return NULL;
    }
    CFDictionarySetValue(props, CFSTR("NVMe SMART Capable"), kCFBooleanTrue);
    CFDictionarySetValue(match, CFSTR("IOPropertyMatch"), props);
    CFRelease(props);

    io_iterator_t it = 0;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, match, &it) != KERN_SUCCESS) {
        return NULL;
    }
    SsdReader *r = NULL;
    io_service_t svc;
    while ((svc = IOIteratorNext(it)) != 0) {
        if (r == NULL && is_internal(svc)) {
            r = open_service(svc);
        }
        IOObjectRelease(svc);
    }
    IOObjectRelease(it);
    return r;
}

void ssd_close(SsdReader *r) {
    if (r == NULL) {
        return;
    }
    (*r->smart)->Release(r->smart);
    IODestroyPlugInInterface(r->plugin);
    free(r);
}

int ssd_read(SsdReader *r, SsdHealth *out) {
    if (r == NULL || out == NULL) {
        return 0;
    }
    uint8_t log[kSmartLogBytes] = {0};
    if ((*r->smart)->SMARTReadData(r->smart, log) != kIOReturnSuccess) {
        return 0;
    }
    uint64_t written_units = read_le64(log + 48);
    if (written_units == 0) {
        return 0; /* An all-zero log is a failed read, never a real boot drive. */
    }
    out->bytes_written = written_units * kBytesPerDataUnit;
    out->bytes_read = read_le64(log + 32) * kBytesPerDataUnit;
    out->media_errors = read_le64(log + 160);
    out->percent_used = log[5];
    out->spare_pct = log[3];
    out->temp_c = (int)(log[1] | (log[2] << 8)) - 273;
    return 1;
}
