/* Anemokey privileged helper (dev.ac.anemokeyd).
 *
 * Runs either in zero-install session mode (bundled inside Anemokey.app,
 * launched with --uid <uid> --watch-pid <app_pid>, exits automatically when
 * the app quits/crashes/is killed) or as an optional permanent LaunchDaemon
 * (/Library/PrivilegedHelperTools/dev.ac.anemokeyd).
 *
 * Security & lifecycle invariants:
 * - Creates root-owned directory /var/run/dev.ac.anemokeyd (0755 root:wheel),
 *   holds an exclusive flock on /var/run/dev.ac.anemokeyd/lock (with inode
 *   verification), and binds /var/run/dev.ac.anemokeyd/sock (<uid>:wheel 0600),
 *   re-verifying getpeereid() == allowed_uid (or 0) on every accept().
 * - Restores automatic fans (F*md=0) and uncapped GPU (AbsoluteTarget=-1000)
 *   on startup, on client socket EOF (app quit/crash/SIGKILL), before system
 *   sleep (sequenced ack with 2.5s budget), and on SIGTERM/SIGINT/SIGHUP.
 * - Mandatory SMC thermal sensor monitor: throttled 2s watchdog boosts manual
 *   fans upward to at least 6000 rpm (never slowing a higher manual RPM and
 *   never yielding to slower macOS Auto) if peak CPU/GPU die temp stays
 *   >= 100.0 C for 6s (clears <= 90.0 C).
 * - No system()/popen()/exec*()/dlopen(); ignores environment variables.
 */

#include "daemon_log.h"
#include "gpu.h"
#include "sensors.h"
#include "smc.h"

#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOMessage.h>
#include <IOKit/pwr_mgt/IOPMLib.h>
#include <mach/mach_error.h>

#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <math.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/event.h>
#include <sys/file.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>

enum {
    kMaxFans = 2,
    kLineMax = 64,
    kGpuWatchdogMs = 500,
    kWatchdogMs = 2000,
    kSleepAckTimeoutMs = 2500,
    kSessionConnectTimeoutMs = 15000
};

static const char *const kDefaultSocketDir = "/var/run/dev.ac.anemokeyd";
static const char *const kDefaultSocketPath = "/var/run/dev.ac.anemokeyd/sock";
static const char *const kDefaultLockPath = "/var/run/dev.ac.anemokeyd/lock";
static const double kThermalTripC = 100.0;
static const double kThermalClearC = 90.0;
static const int kThermalHotTicks = 3;      /* 3 x 2s watchdog ticks = 6s sustained >= 100 C */
static const int32_t kThermalBoostRpm = 6000;
static const uint64_t kGpuDriftSummaryNs = 300ULL * 1000000000ULL;
static const uint64_t kGpuTransitionLogCooldownNs = 30ULL * 1000000000ULL;

typedef struct {
    io_connect_t smc_conn;
    io_service_t agx_svc;
    AnemokeySensors *sensors;

    unsigned fan_count;
    char fan_mode_keys[kMaxFans][5];
    SmcKeySpec fan_ac_specs[kMaxFans];
    int has_fan_ac[kMaxFans];
    SmcKeySpec fan_mode_specs[kMaxFans];
    int has_fan_mode[kMaxFans];
    float fan_min_rpm;
    float fan_max_rpm;
    int32_t gpu_stock_mw;

    /* Active lease state requested by the connected client. */
    int gpu_capped;
    int32_t gpu_target_mw;
    int gpu_overridden;
    int gpu_logged_overridden;
    int gpu_hold_ticks;
    uint32_t gpu_drift_count;
    uint32_t gpu_last_suppressed_ticks;
    uint32_t gpu_suppressed_transitions;
    int32_t gpu_drift_min_mw;
    int32_t gpu_drift_max_mw;
    uint64_t gpu_drift_last_log_ns;
    uint64_t gpu_transition_last_log_ns;
    int fan_manual;
    int32_t fan_target_rpm;
    int thermal_override;
    int thermal_hot_count;
    int thermal_fail_count;
    int suspended;
    double last_die_peak_c;
    uint64_t last_watchdog_ns;
    uint64_t last_gpu_watchdog_ns;
} DaemonState;

static DaemonLogRing g_log;

static volatile sig_atomic_t g_stop = 0;
static int g_power_pipe[2] = {-1, -1};
static int g_sleep_ack_pipe[2] = {-1, -1};
static unsigned g_sleep_seq = 0;

static pthread_mutex_t g_pwr_mtx = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_pwr_cond = PTHREAD_COND_INITIALIZER;
static int g_pwr_ready = 0;
static int g_pwr_stop = 0;
static io_connect_t g_root_power_port = 0;
static IONotificationPortRef g_power_notify_port = NULL;
static io_object_t g_power_notifier = 0;
static CFRunLoopRef g_power_runloop = NULL;

static uint64_t mono_ns(void) {
    return clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
}

static void on_signal(int sig) {
    (void)sig;
    g_stop = 1;
    if (g_power_pipe[1] >= 0) {
        char c = 'Q';
        (void)write(g_power_pipe[1], &c, 1);
    }
}

static void drain_nonblock_fd(int fd) {
    if (fd < 0) return;
    char tmp[32];
    while (read(fd, tmp, sizeof tmp) > 0) {
    }
}

static void power_callback(void *refcon, io_service_t service, natural_t msg_type, void *msg_arg) {
    (void)refcon;
    (void)service;
    switch (msg_type) {
    case kIOMessageCanSystemSleep:
        IOAllowPowerChange(g_root_power_port, (intptr_t)msg_arg);
        break;
    case kIOMessageSystemWillSleep:
        if (!g_stop && g_power_pipe[1] >= 0 && g_sleep_ack_pipe[0] >= 0) {
            drain_nonblock_fd(g_sleep_ack_pipe[0]);
            char seq = (char)('A' + (g_sleep_seq++ % 26u));
            char msg[2] = {'S', seq};
            if (write(g_power_pipe[1], msg, 2) == 2) {
                uint64_t deadline = mono_ns() + (uint64_t)kSleepAckTimeoutMs * 1000000ULL;
                for (;;) {
                    if (g_stop) break;
                    uint64_t now = mono_ns();
                    if (now >= deadline) break;
                    int wait_ms = (int)((deadline - now) / 1000000ULL);
                    if (wait_ms < 1) wait_ms = 1;
                    struct pollfd pfd = {.fd = g_sleep_ack_pipe[0], .events = POLLIN};
                    int rc = poll(&pfd, 1, wait_ms);
                    if (rc > 0) {
                        if (pfd.revents & POLLIN) {
                            char ack = 0;
                            ssize_t nr = 0;
                            while ((nr = read(g_sleep_ack_pipe[0], &ack, 1)) == 1) {
                                if (ack == seq) {
                                    goto sleep_acked;
                                }
                            }
                            if (nr == 0) {
                                goto sleep_acked;
                            }
                        }
                        if (pfd.revents & (POLLHUP | POLLERR | POLLNVAL)) {
                            goto sleep_acked;
                        }
                    } else if (rc == 0) {
                        break;
                    }
                }
            }
        }
sleep_acked:
        IOAllowPowerChange(g_root_power_port, (intptr_t)msg_arg);
        break;
    case kIOMessageSystemHasPoweredOn:
        if (g_power_pipe[1] >= 0) {
            char c = 'W';
            (void)write(g_power_pipe[1], &c, 1);
        }
        break;
    default:
        break;
    }
}

static void *power_thread_main(void *arg) {
    (void)arg;
    g_root_power_port = IORegisterForSystemPower(
        NULL, &g_power_notify_port, power_callback, &g_power_notifier);
    if (g_root_power_port == 0 || g_power_notify_port == NULL) {
        daemon_log_append(&g_log, "WARN", "power_notify_init_fail sleep_restore=disabled");
        if (g_power_notifier != 0) IODeregisterForSystemPower(&g_power_notifier);
        if (g_root_power_port != 0) IOServiceClose(g_root_power_port);
        if (g_power_notify_port != NULL) IONotificationPortDestroy(g_power_notify_port);
        g_root_power_port = 0;
        g_power_notify_port = NULL;
        pthread_mutex_lock(&g_pwr_mtx);
        g_pwr_ready = 1;
        pthread_cond_broadcast(&g_pwr_cond);
        pthread_mutex_unlock(&g_pwr_mtx);
        return NULL;
    }

    CFRunLoopRef rl = CFRunLoopGetCurrent();
    CFRunLoopAddSource(
        rl,
        IONotificationPortGetRunLoopSource(g_power_notify_port),
        kCFRunLoopDefaultMode);

    pthread_mutex_lock(&g_pwr_mtx);
    g_power_runloop = rl;
    g_pwr_ready = 1;
    int should_stop = g_pwr_stop;
    pthread_cond_broadcast(&g_pwr_cond);
    pthread_mutex_unlock(&g_pwr_mtx);

    if (!should_stop) {
        CFRunLoopRun();
    }

    pthread_mutex_lock(&g_pwr_mtx);
    g_power_runloop = NULL;
    pthread_mutex_unlock(&g_pwr_mtx);

    IODeregisterForSystemPower(&g_power_notifier);
    IOServiceClose(g_root_power_port);
    IONotificationPortDestroy(g_power_notify_port);
    g_root_power_port = 0;
    g_power_notify_port = NULL;
    return NULL;
}

static void fan_key_name(char out[5], unsigned fan, const char *suffix) {
    out[0] = 'F';
    out[1] = (char)('0' + fan);
    out[2] = suffix[0];
    out[3] = suffix[1];
    out[4] = '\0';
}

static int ok_smc(const SmcValue *v) {
    return v->kr == KERN_SUCCESS && v->smc_result == 0 && !v->size_rejected;
}

static int restore_fans_auto(DaemonState *st) {
    if (st->smc_conn == 0) {
        return 0;
    }
    int failed = 0;
    uint8_t zero = 0;
    for (unsigned f = 0; f < st->fan_count; f++) {
        if (st->fan_mode_keys[f][0] == '\0') {
            continue;
        }
        int restored = 0;
        /* Bounded to <= 480ms total across 2 fans so pre-sleep ack finishes comfortably. */
        for (int attempt = 0; attempt < 3; attempt++) {
            SmcValue w = smc_write(st->smc_conn, st->fan_mode_keys[f], &zero, 1);
            if (w.kr == KERN_SUCCESS && w.smc_result == 0) {
                usleep(40000);
                SmcValue rb = st->has_fan_mode[f]
                    ? smc_read_spec(st->smc_conn, &st->fan_mode_specs[f])
                    : smc_read(st->smc_conn, st->fan_mode_keys[f]);
                if (ok_smc(&rb) && rb.size >= 1 && rb.bytes[0] == 0) {
                    restored = 1;
                    break;
                }
            }
            usleep(40000);
        }
        if (!restored) {
            daemon_log_append(&g_log, "ERR", "smc_restore_fail key=%s", st->fan_mode_keys[f]);
            failed = 1;
        }
    }
    return failed == 0;
}

static int apply_fans_manual(DaemonState *st, int32_t rpm) {
    if (st->smc_conn == 0 || st->fan_count == 0) {
        return 0;
    }
    if ((float)rpm < st->fan_min_rpm || (float)rpm > st->fan_max_rpm) {
        return 0;
    }
    uint8_t manual = 1;
    uint8_t encoded[4];
    smc_encode_flt((float)rpm, encoded);

    for (unsigned f = 0; f < st->fan_count; f++) {
        if (st->fan_mode_keys[f][0] == '\0') {
            (void)restore_fans_auto(st);
            return 0;
        }
        SmcValue mw = smc_write(st->smc_conn, st->fan_mode_keys[f], &manual, 1);
        if (mw.kr != KERN_SUCCESS || mw.smc_result != 0) {
            (void)restore_fans_auto(st);
            return 0;
        }
        SmcValue mrb = st->has_fan_mode[f]
            ? smc_read_spec(st->smc_conn, &st->fan_mode_specs[f])
            : smc_read(st->smc_conn, st->fan_mode_keys[f]);
        if (!ok_smc(&mrb) || mrb.size < 1 || mrb.bytes[0] != 1) {
            (void)restore_fans_auto(st);
            return 0;
        }
        char tg_key[5];
        fan_key_name(tg_key, f, "Tg");
        SmcValue tw = smc_write(st->smc_conn, tg_key, encoded, 4);
        if (tw.kr != KERN_SUCCESS || tw.smc_result != 0) {
            (void)restore_fans_auto(st);
            return 0;
        }
    }
    return 1;
}

static void clear_gpu_override_episode(DaemonState *st) {
    st->gpu_overridden = 0;
    st->gpu_hold_ticks = 0;
    st->gpu_drift_count = 0;
    st->gpu_drift_min_mw = 0;
    st->gpu_drift_max_mw = 0;
}

static void reset_gpu_override_tracking(DaemonState *st) {
    clear_gpu_override_episode(st);
    st->gpu_logged_overridden = 0;
    st->gpu_last_suppressed_ticks = 0;
    st->gpu_suppressed_transitions = 0;
    st->gpu_drift_last_log_ns = 0;
    st->gpu_transition_last_log_ns = 0;
}

static int restore_gpu_uncap(DaemonState *st) {
    if (st->agx_svc == 0) {
        return 0;
    }
    int32_t rb = 0;
    kern_return_t kr = gpu_uncap_power(st->agx_svc, &rb);
    if (kr != KERN_SUCCESS) {
        daemon_log_append(&g_log, "ERR", "gpu_uncap_fail kr=0x%x", (unsigned)kr);
        return 0;
    }
    if (rb > kGpuMaxCapMw) {
        st->gpu_stock_mw = rb;
    }
    return 1;
}

static int32_t thermal_boost_rpm(const DaemonState *st) {
    int32_t boost = kThermalBoostRpm;
    if ((float)boost > st->fan_max_rpm) {
        boost = (int32_t)st->fan_max_rpm;
    }
    if ((float)boost < st->fan_min_rpm) {
        boost = (int32_t)st->fan_min_rpm;
    }
    return boost;
}

static int32_t effective_manual_rpm(const DaemonState *st) {
    int32_t target = st->fan_target_rpm;
    if (st->thermal_override) {
        int32_t boost = thermal_boost_rpm(st);
        if (boost > target) {
            target = boost;
        }
    }
    return target;
}

static void restore_all(DaemonState *st, int clear_lease) {
    (void)restore_fans_auto(st);
    (void)restore_gpu_uncap(st);
    reset_gpu_override_tracking(st);
    if (clear_lease) {
        st->gpu_capped = 0;
        st->gpu_target_mw = 0;
        st->fan_manual = 0;
        st->fan_target_rpm = 0;
        st->thermal_override = 0;
        st->thermal_hot_count = 0;
    }
}

static void reapply_lease(DaemonState *st) {
    reset_gpu_override_tracking(st);
    if (st->gpu_capped && st->gpu_target_mw >= kGpuMinCapMw) {
        int32_t acc = 0;
        if (gpu_set_power_cap_mw(st->agx_svc, st->gpu_target_mw, &acc) != KERN_SUCCESS) {
            daemon_log_append(&g_log, "WARN", "gpu_reapply_fail target_mw=%d", st->gpu_target_mw);
            (void)restore_gpu_uncap(st);
            st->gpu_capped = 0;
            st->gpu_target_mw = 0;
        }
    } else {
        (void)restore_gpu_uncap(st);
    }
    if (st->fan_manual && st->fan_target_rpm > 0) {
        if (!apply_fans_manual(st, effective_manual_rpm(st))) {
            daemon_log_append(&g_log, "WARN", "fan_reapply_fail target_rpm=%d", effective_manual_rpm(st));
            st->fan_manual = 0;
            st->fan_target_rpm = 0;
            st->thermal_override = 0;
            st->thermal_hot_count = 0;
        }
    } else {
        (void)restore_fans_auto(st);
    }
}

static void watchdog_tick(DaemonState *st, int force) {
    uint64_t now = mono_ns();

    /* Fast 500ms AGX cap check: re-assert GPU wattage plateau if macOS/CLPC releases
       MaxGPUAbsolutePower upward, without ever overriding a stricter lower thermal cap.
       Coalesce repetitive CLPC overrides so the ring buffer never churns. */
    if (!st->suspended && st->gpu_capped && st->gpu_target_mw > 0 && st->agx_svc != 0 &&
        (force || st->last_gpu_watchdog_ns == 0 ||
         (now - st->last_gpu_watchdog_ns) >= (uint64_t)kGpuWatchdogMs * 1000000ULL)) {
        st->last_gpu_watchdog_ns = now;
        GpuSnapshot gs;
        if (gpu_read_snapshot(st->agx_svc, &gs)) {
            if (gs.max_power_mw <= 0 || gs.max_power_mw > st->gpu_target_mw + 500) {
                int32_t acc = 0;
                if (gpu_set_power_cap_mw(st->agx_svc, st->gpu_target_mw, &acc) == KERN_SUCCESS) {
                    st->gpu_hold_ticks = 0;
                    if (!st->gpu_overridden) {
                        st->gpu_overridden = 1;
                        st->gpu_drift_count = 0;
                        st->gpu_drift_min_mw = gs.max_power_mw;
                        st->gpu_drift_max_mw = gs.max_power_mw;
                        if (st->gpu_drift_last_log_ns == 0) {
                            st->gpu_drift_last_log_ns = now;
                        }
                        if (st->gpu_logged_overridden) {
                            st->gpu_suppressed_transitions++;
                        }
                    } else {
                        st->gpu_drift_count++;
                        if (st->gpu_drift_count == 1) {
                            st->gpu_drift_min_mw = gs.max_power_mw;
                            st->gpu_drift_max_mw = gs.max_power_mw;
                        } else {
                            if (gs.max_power_mw < st->gpu_drift_min_mw) {
                                st->gpu_drift_min_mw = gs.max_power_mw;
                            }
                            if (gs.max_power_mw > st->gpu_drift_max_mw) {
                                st->gpu_drift_max_mw = gs.max_power_mw;
                            }
                        }
                        if (st->gpu_logged_overridden &&
                            (now - st->gpu_drift_last_log_ns) >= kGpuDriftSummaryNs) {
                            daemon_log_append(&g_log, "INFO",
                                              "gpu_cap_override_active ticks=%u range_mw=%d..%d target_mw=%d",
                                              st->gpu_drift_count,
                                              st->gpu_drift_min_mw,
                                              st->gpu_drift_max_mw,
                                              st->gpu_target_mw);
                            st->gpu_drift_count = 0;
                            st->gpu_drift_min_mw = gs.max_power_mw;
                            st->gpu_drift_max_mw = gs.max_power_mw;
                            st->gpu_drift_last_log_ns = now;
                        }
                    }
                } else {
                    daemon_log_append(&g_log, "ERR",
                                      "gpu_cap_reapply_fail target_mw=%d actual_mw=%d",
                                      st->gpu_target_mw, gs.max_power_mw);
                    st->gpu_capped = 0;
                    st->gpu_target_mw = 0;
                    reset_gpu_override_tracking(st);
                }
            } else if (st->gpu_overridden) {
                st->gpu_hold_ticks++;
                if (st->gpu_hold_ticks >= 2) {
                    st->gpu_last_suppressed_ticks += st->gpu_drift_count;
                    if (!st->gpu_logged_overridden) {
                        st->gpu_suppressed_transitions++;
                    }
                    clear_gpu_override_episode(st);
                }
            }

            /* Rate-limit override/holding transition logs to at most once per 30s
               while always converging to the current settled state. */
            if (st->gpu_capped &&
                st->gpu_overridden != st->gpu_logged_overridden &&
                (st->gpu_transition_last_log_ns == 0 ||
                 (now - st->gpu_transition_last_log_ns) >= kGpuTransitionLogCooldownNs)) {
                if (st->gpu_overridden) {
                    if (st->gpu_suppressed_transitions > 0) {
                        daemon_log_append(&g_log, "WARN",
                                          "gpu_cap_overridden target_mw=%d actual_mw=%d flaps=%u",
                                          st->gpu_target_mw, gs.max_power_mw,
                                          st->gpu_suppressed_transitions);
                    } else {
                        daemon_log_append(&g_log, "WARN",
                                          "gpu_cap_overridden target_mw=%d actual_mw=%d",
                                          st->gpu_target_mw, gs.max_power_mw);
                    }
                    st->gpu_logged_overridden = 1;
                    st->gpu_drift_last_log_ns = now;
                } else {
                    if (st->gpu_suppressed_transitions > 0) {
                        daemon_log_append(&g_log, "INFO",
                                          "gpu_cap_holding target_mw=%d actual_mw=%d suppressed_ticks=%u flaps=%u",
                                          st->gpu_target_mw, gs.max_power_mw,
                                          st->gpu_last_suppressed_ticks,
                                          st->gpu_suppressed_transitions);
                    } else {
                        daemon_log_append(&g_log, "INFO",
                                          "gpu_cap_holding target_mw=%d actual_mw=%d suppressed_ticks=%u",
                                          st->gpu_target_mw, gs.max_power_mw,
                                          st->gpu_last_suppressed_ticks);
                    }
                    st->gpu_logged_overridden = 0;
                    st->gpu_last_suppressed_ticks = 0;
                    st->gpu_drift_last_log_ns = 0;
                }
                st->gpu_transition_last_log_ns = now;
                st->gpu_suppressed_transitions = 0;
            }
        }
    }

    if (!force && st->last_watchdog_ns != 0 &&
        (now - st->last_watchdog_ns) < (uint64_t)kWatchdogMs * 1000000ULL) {
        return;
    }
    st->last_watchdog_ns = now;

    double peak = 0.0;
    if (st->sensors != NULL && sensors_read_die_peak_c(st->sensors, &peak)) {
        st->thermal_fail_count = 0;
        st->last_die_peak_c = peak;
        int32_t boost_rpm = thermal_boost_rpm(st);
        if (!st->thermal_override && st->fan_manual && st->fan_target_rpm < boost_rpm) {
            if (peak >= kThermalTripC) {
                st->thermal_hot_count++;
                if (st->thermal_hot_count >= kThermalHotTicks) {
                    st->thermal_override = 1;
                    daemon_log_append(&g_log, "WARN",
                                      "thermal_boost_on peak_c=%.1f from_rpm=%d to_rpm=%d",
                                      peak, st->fan_target_rpm, boost_rpm);
                    if (!st->suspended && !apply_fans_manual(st, boost_rpm)) {
                        st->fan_manual = 0;
                        st->fan_target_rpm = 0;
                        st->thermal_override = 0;
                        st->thermal_hot_count = 0;
                    }
                }
            } else {
                st->thermal_hot_count = 0;
            }
        } else if (st->thermal_override && peak <= kThermalClearC) {
            daemon_log_append(&g_log, "INFO",
                              "thermal_boost_off peak_c=%.1f restore_rpm=%d",
                              peak, st->fan_target_rpm);
            st->thermal_override = 0;
            st->thermal_hot_count = 0;
            if (!st->suspended && st->fan_manual && st->fan_target_rpm > 0) {
                if (!apply_fans_manual(st, st->fan_target_rpm)) {
                    st->fan_manual = 0;
                    st->fan_target_rpm = 0;
                }
            }
        } else if (!st->fan_manual || st->fan_target_rpm >= boost_rpm) {
            st->thermal_hot_count = 0;
            st->thermal_override = 0;
        }
    } else {
        st->thermal_fail_count++;
        int32_t boost_rpm = thermal_boost_rpm(st);
        if (!st->thermal_override && st->fan_manual && st->thermal_fail_count >= 3 &&
            st->fan_target_rpm < boost_rpm) {
            daemon_log_append(&g_log, "WARN",
                              "thermal_sensor_fail fails=%d boost_rpm=%d",
                              st->thermal_fail_count, boost_rpm);
            st->thermal_override = 1;
            if (!st->suspended && !apply_fans_manual(st, boost_rpm)) {
                st->fan_manual = 0;
                st->fan_target_rpm = 0;
                st->thermal_override = 0;
            }
        }
    }

    /* Detect if macOS thermalmonitord reclaimed manual fans externally so STATUS stays truthful. */
    if (!st->suspended && st->fan_manual && st->smc_conn != 0) {
        int any_read = 0;
        int any_manual = 0;
        for (unsigned f = 0; f < st->fan_count; f++) {
            SmcValue mv = st->has_fan_mode[f]
                ? smc_read_spec(st->smc_conn, &st->fan_mode_specs[f])
                : smc_read(st->smc_conn, st->fan_mode_keys[f]);
            if (ok_smc(&mv) && mv.size >= 1) {
                any_read = 1;
                if (mv.bytes[0] != 0) {
                    any_manual = 1;
                }
            }
        }
        if (any_read && !any_manual) {
            daemon_log_append(&g_log, "WARN", "external_fan_reset");
            st->fan_manual = 0;
            st->fan_target_rpm = 0;
            st->thermal_override = 0;
            st->thermal_hot_count = 0;
        }
    }
}

static void write_all(int fd, const char *s) {
    size_t len = strlen(s);
    size_t off = 0;
    while (off < len) {
        ssize_t n = write(fd, s + off, len - off);
        if (n < 0) {
            if (errno == EINTR) continue;
            break;
        }
        if (n == 0) break;
        off += (size_t)n;
    }
}

static void emit_fd_line(void *ctx, const char *line) {
    int fd = *(int *)ctx;
    write_all(fd, line);
}

static int parse_int32_exact(const char *s, int32_t *out) {
    if (s == NULL || s[0] == '\0') return 0;
    errno = 0;
    char *end = NULL;
    long v = strtol(s, &end, 10);
    if (errno != 0 || end == s || *end != '\0' || v < INT32_MIN || v > INT32_MAX) {
        return 0;
    }
    *out = (int32_t)v;
    return 1;
}

static int parse_uint64_exact(const char *s, uint64_t *out) {
    if (s == NULL || s[0] < '0' || s[0] > '9') return 0;
    errno = 0;
    char *end = NULL;
    unsigned long long v = strtoull(s, &end, 10);
    if (errno != 0 || end == s || *end != '\0') {
        return 0;
    }
    *out = (uint64_t)v;
    return 1;
}

static void handle_status(DaemonState *st, int fd) {
    GpuSnapshot gs;
    memset(&gs, 0, sizeof gs);
    (void)gpu_read_snapshot(st->agx_svc, &gs);

    double f_rpm[2] = {0.0, 0.0};
    unsigned f_mode = 0;
    for (unsigned f = 0; f < st->fan_count; f++) {
        double rpm = 0.0;
        if (st->has_fan_ac[f]) {
            if (smc_read_flt_spec(st->smc_conn, &st->fan_ac_specs[f], &rpm)) {
                f_rpm[f] = rpm;
            }
        } else {
            char ac[5];
            fan_key_name(ac, f, "Ac");
            SmcValue v = smc_read(st->smc_conn, ac);
            if (ok_smc(&v) && strcmp(v.type, "flt ") == 0 && v.size >= 4) {
                f_rpm[f] = (double)smc_decode_flt(v.bytes);
            }
        }
        SmcValue mv = st->has_fan_mode[f]
            ? smc_read_spec(st->smc_conn, &st->fan_mode_specs[f])
            : smc_read(st->smc_conn, st->fan_mode_keys[f]);
        if (ok_smc(&mv) && mv.size >= 1 && mv.bytes[0] != 0) {
            f_mode = mv.bytes[0];
        }
    }

    char resp[640];
    snprintf(
        resp, sizeof resp,
        "OK {\"gpu_cap_mw\":%d,\"gpu_stock_mw\":%d,\"gpu_power_mw\":%d,"
        "\"gpu_capped\":%d,\"gpu_target_mw\":%d,\"gpu_overridden\":%d,"
        "\"fan_mode\":%u,\"fan_manual\":%d,"
        "\"fan_target_rpm\":%d,\"fan0_rpm\":%.1f,\"fan1_rpm\":%.1f,"
        "\"fan_min_rpm\":%.0f,\"fan_max_rpm\":%.0f,\"die_peak_c\":%.1f,"
        "\"thermal_override\":%d,\"log_seq\":%llu}\n",
        gs.max_power_mw,
        st->gpu_stock_mw,
        gs.filtered_power_mw,
        st->gpu_capped,
        st->gpu_target_mw,
        st->gpu_overridden,
        f_mode,
        st->fan_manual,
        st->fan_target_rpm,
        f_rpm[0],
        f_rpm[1],
        (double)st->fan_min_rpm,
        (double)st->fan_max_rpm,
        st->last_die_peak_c,
        st->thermal_override,
        (unsigned long long)daemon_log_head_seq(&g_log));
    write_all(fd, resp);
}

static void rollback_gpu(DaemonState *st, int prev_capped, int32_t prev_target_mw) {
    reset_gpu_override_tracking(st);
    if (prev_capped && prev_target_mw >= kGpuMinCapMw) {
        int32_t acc = 0;
        if (gpu_set_power_cap_mw(st->agx_svc, prev_target_mw, &acc) == KERN_SUCCESS) {
            st->gpu_capped = 1;
            st->gpu_target_mw = prev_target_mw;
            return;
        }
        daemon_log_append(&g_log, "WARN", "gpu_rollback_set_fail target_mw=%d", prev_target_mw);
    }
    if (!restore_gpu_uncap(st)) {
        daemon_log_append(&g_log, "ERR", "gpu_rollback_uncap_fail");
    }
    st->gpu_capped = 0;
    st->gpu_target_mw = 0;
}

static void handle_line(DaemonState *st, int fd, char *line) {
    size_t len = strlen(line);
    while (len > 0 && (line[len - 1] == '\n' || line[len - 1] == '\r')) {
        line[--len] = '\0';
    }
    if (len == 0) {
        return;
    }

    if (strcmp(line, "PING") == 0) {
        write_all(fd, "OK pong\n");
        return;
    }
    if (strcmp(line, "STATUS") == 0) {
        handle_status(st, fd);
        return;
    }
    if (strcmp(line, "LOGS") == 0 || strncmp(line, "LOGS ", 5) == 0) {
        uint64_t since_seq = 0;
        if (strncmp(line, "LOGS ", 5) != 0 || !parse_uint64_exact(line + 5, &since_seq)) {
            write_all(fd, "ERR bad seq\n");
            return;
        }
        daemon_log_write_protocol(&g_log, since_seq, emit_fd_line, &fd);
        return;
    }
    if (strcmp(line, "RESET") == 0) {
        restore_all(st, 1);
        daemon_log_append(&g_log, "INFO", "control_reset");
        write_all(fd, "OK reset\n");
        return;
    }
    if (strncmp(line, "SET ", 4) == 0) {
        if (st->suspended) {
            write_all(fd, "ERR system suspending\n");
            return;
        }
        int want_gpu = -1;
        int32_t gpu_mw = 0;
        int want_fan = -1;
        int32_t fan_rpm = 0;

        char *p = line + 4;
        while (*p != '\0') {
            while (*p == ' ') p++;
            if (*p == '\0') break;
            char *tok = p;
            while (*p != '\0' && *p != ' ') p++;
            if (*p == ' ') {
                *p++ = '\0';
            }
            if (strncmp(tok, "gpu=", 4) == 0) {
                const char *val = tok + 4;
                if (strcmp(val, "auto") == 0) {
                    want_gpu = 0;
                } else if (parse_int32_exact(val, &gpu_mw) &&
                           gpu_mw >= kGpuMinCapMw && gpu_mw <= kGpuMaxCapMw) {
                    want_gpu = 1;
                } else {
                    write_all(fd, "ERR invalid gpu target (must be auto or 5000..120000 mW)\n");
                    return;
                }
            } else if (strncmp(tok, "rpm=", 4) == 0) {
                const char *val = tok + 4;
                if (strcmp(val, "auto") == 0) {
                    want_fan = 0;
                } else if (parse_int32_exact(val, &fan_rpm) &&
                           (float)fan_rpm >= st->fan_min_rpm &&
                           (float)fan_rpm <= st->fan_max_rpm) {
                    want_fan = 1;
                } else {
                    write_all(fd, "ERR invalid rpm target (outside firmware min..max)\n");
                    return;
                }
            } else {
                write_all(fd, "ERR unknown SET key\n");
                return;
            }
        }

        if (want_gpu == -1 && want_fan == -1) {
            write_all(fd, "ERR empty SET\n");
            return;
        }

        int prev_gpu_capped = st->gpu_capped;
        int32_t prev_gpu_target = st->gpu_target_mw;
        int gpu_changed = 0;

        if (want_gpu == 0) {
            if (!restore_gpu_uncap(st)) {
                write_all(fd, "ERR gpu uncap failed\n");
                return;
            }
            st->gpu_capped = 0;
            st->gpu_target_mw = 0;
            reset_gpu_override_tracking(st);
            gpu_changed = 1;
        } else if (want_gpu == 1) {
            int32_t accepted = 0;
            kern_return_t kr = gpu_set_power_cap_mw(st->agx_svc, gpu_mw, &accepted);
            if (kr != KERN_SUCCESS) {
                daemon_log_append(&g_log, "WARN", "control_set_gpu_fail target_mw=%d kr=0x%x", gpu_mw, (unsigned)kr);
                rollback_gpu(st, prev_gpu_capped, prev_gpu_target);
                write_all(fd, "ERR gpu cap write failed\n");
                return;
            }
            st->gpu_capped = 1;
            st->gpu_target_mw = gpu_mw;
            reset_gpu_override_tracking(st);
            gpu_changed = 1;
        }

        if (want_fan == 0) {
            if (!restore_fans_auto(st)) {
                if (gpu_changed) rollback_gpu(st, prev_gpu_capped, prev_gpu_target);
                write_all(fd, "ERR fan auto restore failed\n");
                return;
            }
            st->fan_manual = 0;
            st->fan_target_rpm = 0;
            st->thermal_override = 0;
            st->thermal_hot_count = 0;
        } else if (want_fan == 1) {
            int32_t boost_rpm = thermal_boost_rpm(st);
            if (fan_rpm >= boost_rpm) {
                /* User target is already at or above the thermal boost floor. */
                st->thermal_override = 0;
                st->thermal_hot_count = 0;
            }
            int32_t applied_rpm = (st->thermal_override && boost_rpm > fan_rpm) ? boost_rpm : fan_rpm;
            if (!apply_fans_manual(st, applied_rpm)) {
                /* apply_fans_manual() yields fans back to auto on failure; keep lease state accurate. */
                st->fan_manual = 0;
                st->fan_target_rpm = 0;
                st->thermal_override = 0;
                st->thermal_hot_count = 0;
                if (gpu_changed) rollback_gpu(st, prev_gpu_capped, prev_gpu_target);
                write_all(fd, "ERR fan manual write failed\n");
                return;
            }
            st->fan_manual = 1;
            st->fan_target_rpm = fan_rpm;
        }

        char resp[128];
        char gpu_s[24], rpm_s[24];
        if (st->gpu_capped) snprintf(gpu_s, sizeof gpu_s, "%d", st->gpu_target_mw);
        else snprintf(gpu_s, sizeof gpu_s, "auto");
        if (st->fan_manual) snprintf(rpm_s, sizeof rpm_s, "%d", effective_manual_rpm(st));
        else snprintf(rpm_s, sizeof rpm_s, "auto");
        snprintf(resp, sizeof resp, "OK gpu=%s rpm=%s override=%d\n", gpu_s, rpm_s, st->thermal_override);
        daemon_log_append(&g_log, "INFO", "control_set gpu=%s rpm=%s override=%d", gpu_s, rpm_s, st->thermal_override);
        write_all(fd, resp);
        return;
    }

    write_all(fd, "ERR unknown command\n");
}

static void cleanup_hardware(DaemonState *st) {
    sensors_destroy(st->sensors);
    st->sensors = NULL;
    gpu_close(st->agx_svc);
    st->agx_svc = 0;
    smc_close(st->smc_conn);
    st->smc_conn = 0;
}

static int init_hardware(DaemonState *st) {
    memset(st, 0, sizeof *st);
    int services = 0;
    if (smc_open(&st->smc_conn, &services) != KERN_SUCCESS || st->smc_conn == 0) {
        fprintf(stderr, "anemokeyd: failed to open AppleSMCKeysEndpoint\n");
        return 0;
    }

    uint32_t *keys = NULL;
    size_t key_count = 0;
    uint8_t end_res = 0;
    if (smc_enumerate(st->smc_conn, &keys, &key_count, &end_res) != 0) {
        fprintf(stderr, "anemokeyd: failed to enumerate SMC keys\n");
        cleanup_hardware(st);
        return 0;
    }

    SmcValue fnum = smc_read(st->smc_conn, "FNum");
    if (!ok_smc(&fnum) || fnum.size < 1 || fnum.bytes[0] == 0) {
        free(keys);
        fprintf(stderr, "anemokeyd: invalid FNum\n");
        cleanup_hardware(st);
        return 0;
    }
    st->fan_count = fnum.bytes[0] > kMaxFans ? kMaxFans : fnum.bytes[0];

    const char *suffixes[] = {"md", "Md", "MD", "mD"};
    float common_min = 0.0f;
    float common_max = 1e9f;
    for (unsigned f = 0; f < st->fan_count; f++) {
        int found_mode = 0;
        for (size_t i = 0; i < 4; i++) {
            char cand[5];
            fan_key_name(cand, f, suffixes[i]);
            if (smc_index_has(keys, key_count, cand)) {
                memcpy(st->fan_mode_keys[f], cand, 5);
                found_mode = 1;
                break;
            }
        }
        if (!found_mode) {
            free(keys);
            fprintf(stderr, "anemokeyd: missing mode key for fan %u\n", f);
            cleanup_hardware(st);
            return 0;
        }
        st->has_fan_mode[f] = smc_lookup_key(st->smc_conn, st->fan_mode_keys[f], &st->fan_mode_specs[f]);
        char ac_key[5];
        fan_key_name(ac_key, f, "Ac");
        st->has_fan_ac[f] = (smc_lookup_key(st->smc_conn, ac_key, &st->fan_ac_specs[f]) &&
                             st->fan_ac_specs[f].size >= 4 &&
                             strcmp(st->fan_ac_specs[f].type, "flt ") == 0);
        char mn_key[5], mx_key[5];
        fan_key_name(mn_key, f, "Mn");
        fan_key_name(mx_key, f, "Mx");
        SmcValue mn = smc_read(st->smc_conn, mn_key);
        SmcValue mx = smc_read(st->smc_conn, mx_key);
        if (!ok_smc(&mn) || !ok_smc(&mx) ||
            strcmp(mn.type, "flt ") != 0 || strcmp(mx.type, "flt ") != 0 ||
            mn.size < 4 || mx.size < 4) {
            free(keys);
            fprintf(stderr, "anemokeyd: failed reading fan %u limits\n", f);
            cleanup_hardware(st);
            return 0;
        }
        float fmin = smc_decode_flt(mn.bytes);
        float fmax = smc_decode_flt(mx.bytes);
        if (!isfinite(fmin) || !isfinite(fmax) || fmin <= 0.0f || fmax <= fmin || fmax > 20000.0f) {
            free(keys);
            fprintf(stderr, "anemokeyd: invalid fan %u range %.1f..%.1f\n", f, (double)fmin, (double)fmax);
            cleanup_hardware(st);
            return 0;
        }
        if (fmin > common_min) common_min = fmin;
        if (fmax < common_max) common_max = fmax;
    }
    free(keys);

    if (!isfinite(common_min) || !isfinite(common_max) ||
        !(common_min > 0.0f && common_max > common_min && common_max <= 20000.0f)) {
        fprintf(stderr, "anemokeyd: unusable fan range\n");
        cleanup_hardware(st);
        return 0;
    }
    st->fan_min_rpm = common_min;
    st->fan_max_rpm = common_max;

    if (gpu_open(&st->agx_svc) != KERN_SUCCESS || st->agx_svc == 0) {
        fprintf(stderr, "anemokeyd: failed to open AGXAccelerator\n");
        cleanup_hardware(st);
        return 0;
    }

    /* Require a working SMC die temperature monitor so the 95 C guard can never silently disable. */
    st->sensors = sensors_create_smc_only();
    if (st->sensors == NULL) {
        fprintf(stderr, "anemokeyd: failed to initialize mandatory SMC thermal monitor\n");
        cleanup_hardware(st);
        return 0;
    }
    (void)sensors_read_die_peak_c(st->sensors, &st->last_die_peak_c);
    return 1;
}

static int ensure_root_socket_dir(const char *dir_path) {
    if (mkdir(dir_path, 0755) != 0 && errno != EEXIST) {
        perror("mkdir socket dir");
        return 0;
    }
    int dfd = open(dir_path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW);
    if (dfd < 0) {
        fprintf(stderr, "anemokeyd: %s is not a real directory (errno=%d)\n", dir_path, errno);
        return 0;
    }
    struct stat st;
    if (fstat(dfd, &st) != 0 || !S_ISDIR(st.st_mode) || st.st_uid != 0) {
        fprintf(stderr, "anemokeyd: refusing non-root socket dir %s\n", dir_path);
        close(dfd);
        return 0;
    }
    if (fchown(dfd, 0, 0) != 0 || fchmod(dfd, 0755) != 0) {
        perror("fchown/fchmod socket dir");
        close(dfd);
        return 0;
    }
    if (fstat(dfd, &st) != 0 || st.st_uid != 0 || st.st_gid != 0 || (st.st_mode & 0022) != 0) {
        fprintf(stderr, "anemokeyd: unsafe socket dir %s\n", dir_path);
        close(dfd);
        return 0;
    }
    close(dfd);
    return 1;
}

static int acquire_daemon_lock(const char *lock_path) {
    int lfd = open(lock_path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0600);
    if (lfd < 0) {
        perror("open lock");
        return -1;
    }
    struct stat st;
    if (fstat(lfd, &st) != 0 || !S_ISREG(st.st_mode) || st.st_uid != 0) {
        fprintf(stderr, "anemokeyd: unsafe lockfile %s\n", lock_path);
        close(lfd);
        return -1;
    }
    if (flock(lfd, LOCK_EX | LOCK_NB) != 0) {
        fprintf(stderr, "anemokeyd: another instance already holds %s\n", lock_path);
        close(lfd);
        return -1;
    }
    struct stat st_path;
    if (lstat(lock_path, &st_path) != 0 || st_path.st_dev != st.st_dev || st_path.st_ino != st.st_ino) {
        fprintf(stderr, "anemokeyd: lockfile %s changed during acquire\n", lock_path);
        close(lfd);
        return -1;
    }
    return lfd;
}

static int create_server_socket(const char *path, uid_t allowed_uid, int *lock_fd_out) {
    *lock_fd_out = -1;
    if (!ensure_root_socket_dir(kDefaultSocketDir)) {
        return -1;
    }
    int lfd = acquire_daemon_lock(kDefaultLockPath);
    if (lfd < 0) {
        return -1;
    }
    *lock_fd_out = lfd;
    struct sockaddr_un addr;
    memset(&addr, 0, sizeof addr);
    if (strlen(path) >= sizeof addr.sun_path) {
        fprintf(stderr, "anemokeyd: socket path too long\n");
        if (*lock_fd_out >= 0) { close(*lock_fd_out); *lock_fd_out = -1; }
        return -1;
    }

    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) {
        perror("socket");
        if (*lock_fd_out >= 0) { close(*lock_fd_out); *lock_fd_out = -1; }
        return -1;
    }
    (void)unlink(path);
    addr.sun_family = AF_UNIX;
    snprintf(addr.sun_path, sizeof addr.sun_path, "%s", path);
    if (bind(fd, (struct sockaddr *)&addr, sizeof addr) != 0) {
        perror("bind");
        close(fd);
        if (*lock_fd_out >= 0) { close(*lock_fd_out); *lock_fd_out = -1; }
        return -1;
    }
    struct stat sb;
    if (lstat(path, &sb) != 0 || !S_ISSOCK(sb.st_mode)) {
        fprintf(stderr, "anemokeyd: bound path is not a socket\n");
        (void)unlink(path);
        close(fd);
        if (*lock_fd_out >= 0) { close(*lock_fd_out); *lock_fd_out = -1; }
        return -1;
    }
    if (lchown(path, allowed_uid, 0) != 0 || chmod(path, 0600) != 0) {
        perror("lchown/chmod socket");
        (void)unlink(path);
        close(fd);
        if (*lock_fd_out >= 0) { close(*lock_fd_out); *lock_fd_out = -1; }
        return -1;
    }
    if (listen(fd, 4) != 0) {
        perror("listen");
        (void)unlink(path);
        close(fd);
        if (*lock_fd_out >= 0) { close(*lock_fd_out); *lock_fd_out = -1; }
        return -1;
    }
    int flags = fcntl(fd, F_GETFL, 0);
    if (flags >= 0) {
        (void)fcntl(fd, F_SETFL, flags | O_NONBLOCK);
    }
    return fd;
}

static void configure_client_fd(int cfd) {
    /* On BSD/macOS accept() inherits O_NONBLOCK from listen_fd; switch back to blocking + timeouts. */
    int flags = fcntl(cfd, F_GETFL, 0);
    if (flags >= 0) {
        (void)fcntl(cfd, F_SETFL, flags & ~O_NONBLOCK);
    }
    int one = 1;
    (void)setsockopt(cfd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one);
    struct timeval tv = {.tv_sec = 0, .tv_usec = 500000};
    (void)setsockopt(cfd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
    (void)setsockopt(cfd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof tv);
}

static int watch_parent_pid(pid_t pid) {
    int kq = kqueue();
    if (kq < 0) {
        perror("kqueue");
        return -1;
    }
    struct kevent ev;
    EV_SET(&ev, (uintptr_t)pid, EVFILT_PROC, EV_ADD | EV_ONESHOT, NOTE_EXIT, 0, NULL);
    if (kevent(kq, &ev, 1, NULL, 0, NULL) < 0) {
        int saved = errno;
        close(kq);
        errno = saved;
        return -1;
    }
    return kq;
}

int main(int argc, char **argv) {
    uid_t allowed_uid = 0;
    pid_t watch_pid = 0;
    const char *sock_path = kDefaultSocketPath;
    int use_default_dir = 1;

    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--uid") == 0 && i + 1 < argc) {
            int32_t u = 0;
            if (!parse_int32_exact(argv[++i], &u) || u <= 0) {
                fprintf(stderr, "anemokeyd: invalid --uid\n");
                return 1;
            }
            allowed_uid = (uid_t)u;
        } else if (strcmp(argv[i], "--watch-pid") == 0 && i + 1 < argc) {
            int32_t p = 0;
            if (!parse_int32_exact(argv[++i], &p) || p <= 1) {
                fprintf(stderr, "anemokeyd: invalid --watch-pid\n");
                return 1;
            }
            watch_pid = (pid_t)p;
        } else if (strcmp(argv[i], "--socket") == 0 && i + 1 < argc) {
            sock_path = argv[++i];
            use_default_dir = (strcmp(sock_path, kDefaultSocketPath) == 0);
        } else {
            fprintf(stderr, "usage: anemokeyd --uid <uid> [--watch-pid <pid>] [--socket <path>]\n");
            return 1;
        }
    }

    if (allowed_uid == 0) {
        fprintf(stderr, "anemokeyd: --uid <non-zero uid> is required\n");
        return 1;
    }
    if (geteuid() != 0) {
        fprintf(stderr, "anemokeyd: must run as root\n");
        return 2;
    }
    /* macOS AuthorizationExecuteWithPrivileges / osascript sets euid=0 with caller ruid;
       promote ruid to 0 so unprivileged uid-501 processes cannot SIGKILL mid-hold. */
    if (getuid() != 0 && setuid(0) != 0) {
        perror("setuid(0)");
        return 2;
    }

    int session_mode = (watch_pid > 0);
    if (session_mode) {
        (void)setsid();
        (void)chdir("/");
        /* Detach stdio from any parent PTY (e.g. Touch ID sudo -b via /usr/bin/script)
           so the launcher exits immediately while the session helper stays alive. */
        int devnull = open("/dev/null", O_RDWR);
        if (devnull >= 0) {
            (void)dup2(devnull, STDIN_FILENO);
            (void)dup2(devnull, STDOUT_FILENO);
            (void)dup2(devnull, STDERR_FILENO);
            if (devnull > STDERR_FILENO) {
                close(devnull);
            }
        }
    }

    umask(0077);
    for (int fd = 3; fd < 256; fd++) {
        (void)close(fd);
    }
    signal(SIGPIPE, SIG_IGN);

    int kq_fd = -1;
    if (session_mode) {
        kq_fd = watch_parent_pid(watch_pid);
        if (kq_fd < 0) {
            /* Parent already exited (ESRCH) or kqueue failed; exit cleanly without leaving a daemon. */
            return (errno == ESRCH) ? 0 : 1;
        }
    }

    struct sigaction sa;
    memset(&sa, 0, sizeof sa);
    sa.sa_handler = on_signal;
    sigaction(SIGINT, &sa, NULL);
    sigaction(SIGTERM, &sa, NULL);
    if (session_mode) {
        /* Session mode exits via kqueue NOTE_EXIT and client EOF; ignore SIGHUP from launcher PTY close. */
        signal(SIGHUP, SIG_IGN);
    } else {
        sigaction(SIGHUP, &sa, NULL);
    }

    if (pipe(g_power_pipe) != 0 || pipe(g_sleep_ack_pipe) != 0) {
        perror("pipe");
        return 1;
    }
    (void)fcntl(g_power_pipe[0], F_SETFL, O_NONBLOCK);
    (void)fcntl(g_power_pipe[1], F_SETFL, O_NONBLOCK);
    (void)fcntl(g_sleep_ack_pipe[0], F_SETFL, O_NONBLOCK);
    (void)fcntl(g_sleep_ack_pipe[1], F_SETFL, O_NONBLOCK);

    daemon_log_init(&g_log);

    DaemonState st;
    if (!init_hardware(&st)) {
        daemon_log_destroy(&g_log);
        return 1;
    }

    int lock_fd = -1;
    int listen_fd = create_server_socket(sock_path, allowed_uid, &lock_fd);
    if (listen_fd < 0) {
        /* Only restore hardware if no other daemon held the lock; if lock failed, leave active daemon untouched. */
        cleanup_hardware(&st);
        if (kq_fd >= 0) close(kq_fd);
        daemon_log_destroy(&g_log);
        return 1;
    }

    /* Clean start once we exclusively hold the daemon lock. */
    restore_all(&st, 1);

    pthread_t pwr_thr;
    int have_pwr_thr = (pthread_create(&pwr_thr, NULL, power_thread_main, NULL) == 0);
    if (!have_pwr_thr) {
        daemon_log_append(&g_log, "WARN", "power_thread_create_fail sleep_restore=disabled");
    }

    daemon_log_append(&g_log, "INFO",
                      "daemon_start uid=%u fans=%.0f..%.0f stock_mw=%d mode=%s",
                      (unsigned)allowed_uid,
                      (double)st.fan_min_rpm,
                      (double)st.fan_max_rpm,
                      st.gpu_stock_mw,
                      session_mode ? "session" : "daemon");

    int client_fd = -1;
    int ever_connected = 0;
    uint64_t start_ns = mono_ns();
    char rx_buf[kLineMax + 2];
    size_t rx_len = 0;

    while (!g_stop) {
        struct pollfd pfds[4];
        pfds[0].fd = listen_fd;
        pfds[0].events = POLLIN;
        pfds[1].fd = g_power_pipe[0];
        pfds[1].events = POLLIN;
        nfds_t nfds = 2;
        int kq_idx = -1;
        int client_idx = -1;
        if (kq_fd >= 0) {
            kq_idx = (int)nfds;
            pfds[nfds].fd = kq_fd;
            pfds[nfds].events = POLLIN;
            nfds++;
        }
        if (client_fd >= 0) {
            client_idx = (int)nfds;
            pfds[nfds].fd = client_fd;
            pfds[nfds].events = POLLIN;
            nfds++;
        }

        int rc = poll(pfds, nfds, kGpuWatchdogMs);
        if (rc < 0) {
            if (errno == EINTR) continue;
            break;
        }

        /* Parent app exited in session mode -> restore hardware and exit immediately. */
        if (kq_idx >= 0 && (pfds[kq_idx].revents & POLLIN)) {
            daemon_log_append(&g_log, "INFO", "daemon_exit reason=watched_pid_exit pid=%d", (int)watch_pid);
            break;
        }

        /* Session orphan guard: if no client connects within 15s of launch, exit cleanly. */
        if (session_mode && !ever_connected && client_fd < 0 &&
            (mono_ns() - start_ns) >= (uint64_t)kSessionConnectTimeoutMs * 1000000ULL) {
            daemon_log_append(&g_log, "WARN", "daemon_exit reason=connect_timeout");
            break;
        }

        /* Sleep / wake / quit notifications. */
        if (pfds[1].revents & POLLIN) {
            char ev = 0;
            while (read(g_power_pipe[0], &ev, 1) == 1) {
                if (ev == 'S') {
                    char seq = 0;
                    for (int tries = 0; tries < 10; tries++) {
                        if (read(g_power_pipe[0], &seq, 1) == 1) break;
                        usleep(1000);
                    }
                    daemon_log_append(&g_log, "INFO", "system_sleep");
                    st.suspended = 1;
                    restore_all(&st, 0);
                    if (seq != 0) {
                        (void)write(g_sleep_ack_pipe[1], &seq, 1);
                    }
                } else if (ev == 'W') {
                    /* Refresh die temp while still suspended so the external-reset probe
                       does not mistake our own pre-sleep Auto restore for an external reset. */
                    watchdog_tick(&st, 1);
                    st.suspended = 0;
                    daemon_log_append(&g_log, "INFO", "system_wake action=%s",
                                      client_fd >= 0 ? "reapply" : "auto");
                    if (client_fd >= 0) {
                        reapply_lease(&st);
                    }
                }
            }
        }
        if (g_stop) {
            break;
        }

        /* Accept new client connections. */
        if (pfds[0].revents & POLLIN) {
            int cfd = accept(listen_fd, NULL, NULL);
            if (cfd >= 0) {
                configure_client_fd(cfd);
                uid_t puid = (uid_t)-1;
                gid_t pgid = (gid_t)-1;
                if (getpeereid(cfd, &puid, &pgid) != 0 || (puid != allowed_uid && puid != 0)) {
                    daemon_log_append(&g_log, "WARN", "peer_rejected uid=%u", (unsigned)puid);
                    close(cfd);
                } else if (client_fd >= 0) {
                    write_all(cfd, "ERR busy\n");
                    close(cfd);
                } else {
                    client_fd = cfd;
                    ever_connected = 1;
                    rx_len = 0;
                    daemon_log_append(&g_log, "INFO", "client_connect uid=%u", (unsigned)puid);
                }
            }
        }

        /* Read commands from active lease client. */
        if (client_fd >= 0 && client_idx >= 0 && (pfds[client_idx].revents & (POLLIN | POLLHUP | POLLERR))) {
            char chunk[128];
            ssize_t n = read(client_fd, chunk, sizeof chunk);
            if (n < 0 && (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK)) {
                /* Transient signal/timeout; keep lease intact. */
            } else if (n <= 0) {
                close(client_fd);
                client_fd = -1;
                rx_len = 0;
                daemon_log_append(&g_log, "INFO", "client_disconnect reason=eof");
                restore_all(&st, 1);
                if (session_mode) {
                    /* Session-scoped helper exits cleanly when its app disconnects. */
                    break;
                }
            } else {
                for (ssize_t i = 0; i < n; i++) {
                    char ch = chunk[i];
                    if (ch == '\0') {
                        write_all(client_fd, "ERR invalid byte\n");
                        close(client_fd);
                        client_fd = -1;
                        rx_len = 0;
                        daemon_log_append(&g_log, "WARN", "client_disconnect reason=invalid_byte");
                        restore_all(&st, 1);
                        if (session_mode) g_stop = 1;
                        break;
                    }
                    if (ch == '\n') {
                        rx_buf[rx_len] = '\0';
                        handle_line(&st, client_fd, rx_buf);
                        rx_len = 0;
                    } else if (rx_len < kLineMax) {
                        rx_buf[rx_len++] = ch;
                    } else {
                        write_all(client_fd, "ERR line too long\n");
                        close(client_fd);
                        client_fd = -1;
                        rx_len = 0;
                        daemon_log_append(&g_log, "WARN", "client_disconnect reason=line_too_long");
                        restore_all(&st, 1);
                        if (session_mode) g_stop = 1;
                        break;
                    }
                }
            }
        }

        watchdog_tick(&st, 0);
    }

    g_stop = 1;
    /* Unblock any in-flight WillSleep poll immediately before tearing down the power thread. */
    if (g_sleep_ack_pipe[1] >= 0) {
        close(g_sleep_ack_pipe[1]);
        g_sleep_ack_pipe[1] = -1;
    }
    if (have_pwr_thr) {
        pthread_mutex_lock(&g_pwr_mtx);
        g_pwr_stop = 1;
        while (!g_pwr_ready) {
            pthread_cond_wait(&g_pwr_cond, &g_pwr_mtx);
        }
        CFRunLoopRef rl = g_power_runloop;
        if (rl != NULL) {
            CFRetain(rl);
        }
        pthread_mutex_unlock(&g_pwr_mtx);
        if (rl != NULL) {
            CFRunLoopPerformBlock(rl, kCFRunLoopCommonModes, ^{
                CFRunLoopStop(rl);
            });
            CFRunLoopWakeUp(rl);
            CFRelease(rl);
        }
        pthread_join(pwr_thr, NULL);
    }

    if (client_fd >= 0) {
        close(client_fd);
    }
    if (kq_fd >= 0) {
        close(kq_fd);
    }
    close(listen_fd);
    (void)unlink(sock_path);
    restore_all(&st, 1);
    if (lock_fd >= 0) {
        (void)unlink(kDefaultLockPath);
    }
    if (use_default_dir || lock_fd >= 0) {
        (void)rmdir(kDefaultSocketDir);
    }
    if (lock_fd >= 0) {
        close(lock_fd);
    }

    close(g_power_pipe[0]);
    close(g_power_pipe[1]);
    close(g_sleep_ack_pipe[0]);
    cleanup_hardware(&st);
    daemon_log_destroy(&g_log);
    return 0;
}
