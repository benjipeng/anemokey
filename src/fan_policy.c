#include "fan_policy.h"

#include <math.h>
#include <string.h>

static const double kHotC = 100.0;
static const double kCoolC = 95.0;
static const double kAverageS = 10.0;
static const double kSettleS = 6.0;      /* time for macOS to choose a target after a handover */
static const double kMinHoldS = 10.0;
static const double kRetryS = 60.0;      /* macOS wanted less: ask again later, then less often */
static const double kRetryMaxS = 240.0;
static const double kHotterC = 3.0;      /* ...unless the chip has warmed this much since */
static const double kClearlyMoreRpm = 50.0; /* a leftover copy of the user's own target is not a request */
static const int kConfirmTicks = 3;

void fan_policy_reset(FanPolicy *p) {
    memset(p, 0, sizeof *p);
}

void fan_policy_user_set(FanPolicy *p) {
    p->system_has_fans = 0;
    p->system_wanted_more = 0;
    p->below_ticks = 0;
    p->since_s = 0.0;
    p->wait_s = kMinHoldS;
    p->avg_at_handover = p->avg_c;
}

static FanAction hand_over(FanPolicy *p) {
    p->system_has_fans = 1;
    p->system_wanted_more = 0;
    p->below_ticks = 0;
    p->since_s = 0.0;
    p->avg_at_handover = p->avg_c;
    return FAN_HAND_OVER;
}

FanAction fan_policy_step(FanPolicy *p, double peak_c, double system_rpm,
                          double user_rpm, double max_rpm, double dt_s) {
    p->since_s += dt_s;
    if (isfinite(peak_c)) {
        p->missed_reads = 0;
        p->avg_c = p->have_avg ? p->avg_c + (peak_c - p->avg_c) * (1.0 - exp(-dt_s / kAverageS)) : peak_c;
        p->have_avg = 1;
    } else {
        p->missed_reads++;
    }

    if (!p->system_has_fans) {
        if (user_rpm + kClearlyMoreRpm >= max_rpm) {
            return FAN_KEEP; /* macOS cannot ask for clearly more than this */
        }
        if (p->missed_reads >= kConfirmTicks) {
            return hand_over(p); /* flying blind: macOS has its own sensors */
        }
        if (p->have_avg && p->avg_c < kCoolC) {
            p->wait_s = 0.0;
        }
        int due = p->since_s >= p->wait_s ||
                  (p->since_s >= kMinHoldS && p->avg_c >= p->avg_at_handover + kHotterC);
        return (p->missed_reads == 0 && p->avg_c >= kHotC && due) ? hand_over(p) : FAN_KEEP;
    }

    if (p->since_s < kSettleS || p->missed_reads > 0 || !isfinite(system_rpm)) {
        return FAN_KEEP;
    }
    if (system_rpm > user_rpm + kClearlyMoreRpm) {
        p->system_wanted_more = 1;
        p->below_ticks = 0;
        return FAN_KEEP;
    }
    p->below_ticks++;
    if (p->system_wanted_more && p->below_ticks < kConfirmTicks) {
        return FAN_KEEP;
    }
    p->wait_s = p->system_wanted_more ? kMinHoldS : fmin(fmax(p->wait_s * 2.0, kRetryS), kRetryMaxS);
    p->system_has_fans = 0;
    p->since_s = 0.0;
    return FAN_TAKE_BACK;
}
