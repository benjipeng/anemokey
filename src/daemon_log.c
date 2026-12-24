#include "daemon_log.h"

#include <inttypes.h>
#include <stdarg.h>
#include <stdio.h>
#include <string.h>
#include <sys/time.h>

static int64_t wall_epoch_ms(void) {
    struct timeval tv;
    if (gettimeofday(&tv, NULL) != 0) {
        return 0;
    }
    return (int64_t)tv.tv_sec * 1000LL + (int64_t)(tv.tv_usec / 1000);
}

static void sanitize_single_line(char *s) {
    for (char *p = s; *p != '\0'; p++) {
        unsigned char c = (unsigned char)*p;
        if (c == '\r' || c == '\n' || c < 0x20 || c == 0x7f) {
            *p = ' ';
        }
    }
}

void daemon_log_init(DaemonLogRing *ring) {
    if (ring == NULL) {
        return;
    }
    memset(ring, 0, sizeof *ring);
    pthread_mutex_init(&ring->mtx, NULL);
    ring->next_seq = 1;
}

void daemon_log_destroy(DaemonLogRing *ring) {
    if (ring == NULL) {
        return;
    }
    pthread_mutex_destroy(&ring->mtx);
}

void daemon_log_append(DaemonLogRing *ring, const char *level, const char *fmt, ...) {
    if (ring == NULL || fmt == NULL) {
        return;
    }

    DaemonLogEntry entry;
    memset(&entry, 0, sizeof entry);
    entry.epoch_ms = wall_epoch_ms();
    snprintf(entry.level, sizeof entry.level, "%s", (level != NULL && level[0] != '\0') ? level : "INFO");
    sanitize_single_line(entry.level);

    va_list ap;
    va_start(ap, fmt);
    vsnprintf(entry.msg, sizeof entry.msg, fmt, ap);
    va_end(ap);
    sanitize_single_line(entry.msg);

    pthread_mutex_lock(&ring->mtx);
    entry.seq = ring->next_seq++;
    ring->entries[ring->write_idx] = entry;
    ring->write_idx = (ring->write_idx + 1) % kDaemonLogCap;
    if (ring->count < kDaemonLogCap) {
        ring->count++;
    }
    pthread_mutex_unlock(&ring->mtx);
}

uint64_t daemon_log_head_seq(DaemonLogRing *ring) {
    if (ring == NULL) {
        return 0;
    }
    pthread_mutex_lock(&ring->mtx);
    uint64_t head = (ring->next_seq > 1) ? (ring->next_seq - 1) : 0;
    pthread_mutex_unlock(&ring->mtx);
    return head;
}

size_t daemon_log_drain(DaemonLogRing *ring,
                        uint64_t since_seq,
                        DaemonLogEntry *out,
                        size_t max_out,
                        uint64_t *dropped_out,
                        uint64_t *head_seq_out) {
    if (dropped_out != NULL) *dropped_out = 0;
    if (head_seq_out != NULL) *head_seq_out = 0;
    if (ring == NULL) {
        return 0;
    }

    pthread_mutex_lock(&ring->mtx);
    uint64_t head = (ring->next_seq > 1) ? (ring->next_seq - 1) : 0;
    if (head_seq_out != NULL) {
        *head_seq_out = head;
    }
    if (ring->count == 0) {
        pthread_mutex_unlock(&ring->mtx);
        return 0;
    }

    size_t oldest_idx = (ring->write_idx + kDaemonLogCap - ring->count) % kDaemonLogCap;
    uint64_t oldest_seq = ring->entries[oldest_idx].seq;
    if (dropped_out != NULL && since_seq > 0 && oldest_seq > 1 && since_seq < oldest_seq - 1) {
        *dropped_out = (oldest_seq - 1) - since_seq;
    }

    size_t copied = 0;
    for (size_t i = 0; i < ring->count; i++) {
        size_t idx = (oldest_idx + i) % kDaemonLogCap;
        if (ring->entries[idx].seq > since_seq) {
            if (out != NULL && copied < max_out) {
                out[copied++] = ring->entries[idx];
            }
        }
    }
    pthread_mutex_unlock(&ring->mtx);
    return copied;
}

void daemon_log_write_protocol(DaemonLogRing *ring,
                               uint64_t since_seq,
                               void (*emit)(void *ctx, const char *line),
                               void *ctx) {
    if (emit == NULL) {
        return;
    }
    DaemonLogEntry batch[kDaemonLogCap];
    uint64_t dropped = 0;
    uint64_t head_seq = 0;
    size_t n = daemon_log_drain(ring, since_seq, batch, kDaemonLogCap, &dropped, &head_seq);

    char line[256];
    if (dropped > 0) {
        snprintf(line, sizeof line, "DROPPED %" PRIu64 "\n", dropped);
        emit(ctx, line);
    }
    for (size_t i = 0; i < n; i++) {
        snprintf(line, sizeof line, "LOG %" PRIu64 " %" PRId64 " %s %s\n",
                 batch[i].seq, batch[i].epoch_ms, batch[i].level, batch[i].msg);
        emit(ctx, line);
    }
    snprintf(line, sizeof line, "OK logs %" PRIu64 "\n", head_seq);
    emit(ctx, line);
}
