#ifndef ANEMOKEY_DAEMON_LOG_H
#define ANEMOKEY_DAEMON_LOG_H

#include <pthread.h>
#include <stddef.h>
#include <stdint.h>

enum {
    kDaemonLogCap = 128,
    kDaemonLogMsgMax = 160
};

typedef struct {
    uint64_t seq;
    int64_t epoch_ms;
    char level[5];
    char msg[kDaemonLogMsgMax];
} DaemonLogEntry;

typedef struct {
    pthread_mutex_t mtx;
    DaemonLogEntry entries[kDaemonLogCap];
    size_t write_idx;
    size_t count;
    uint64_t next_seq;
} DaemonLogRing;

void daemon_log_init(DaemonLogRing *ring);
void daemon_log_destroy(DaemonLogRing *ring);

/* Append a formatted single-line event to the in-memory ring buffer (zero malloc). */
void daemon_log_append(DaemonLogRing *ring, const char *level, const char *fmt, ...)
    __attribute__((format(printf, 3, 4)));

/* Return the latest sequence number stored (0 if empty). */
uint64_t daemon_log_head_seq(DaemonLogRing *ring);

/* Copy entries with seq > since_seq in ascending order without holding the mutex during I/O. */
size_t daemon_log_drain(DaemonLogRing *ring,
                        uint64_t since_seq,
                        DaemonLogEntry *out,
                        size_t max_out,
                        uint64_t *dropped_out,
                        uint64_t *head_seq_out);

/* Emit wire protocol lines for `LOGS <since_seq>`:
   optional `DROPPED <n>\n`, `LOG <seq> <epoch_ms> <level> <msg>\n` lines, and `OK logs <head>\n`. */
void daemon_log_write_protocol(DaemonLogRing *ring,
                               uint64_t since_seq,
                               void (*emit)(void *ctx, const char *line),
                               void *ctx);

#endif
