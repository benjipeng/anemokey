#ifndef ANEMOKEY_SSD_H
#define ANEMOKEY_SSD_H

#include <stdint.h>

typedef struct SsdReader SsdReader;

/* Counters kept by the drive itself (NVMe SMART health log). Host writes, not NAND writes. */
typedef struct {
    uint64_t bytes_written;
    uint64_t bytes_read;
    uint64_t media_errors;
    int percent_used;
    int spare_pct;
    int temp_c;
} SsdHealth;

/* Open the internal SSD. Unprivileged. Returns NULL if no internal drive reports SMART data. */
SsdReader *ssd_open(void);
void ssd_close(SsdReader *r);

/* Read the live health log. Returns 1 on success and leaves *out untouched on failure. */
int ssd_read(SsdReader *r, SsdHealth *out);

#endif
