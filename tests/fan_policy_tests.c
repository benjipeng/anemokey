#include "../src/fan_policy.h"

#include <math.h>
#include <stdio.h>

static int failures;

static void expect(int ok, const char *what) {
    printf("%s  %s\n", ok ? "ok  " : "FAIL", what);
    failures += !ok;
}

/* Run n two-second ticks; returns the number of handovers. *last is the final non-KEEP action. */
static int run(FanPolicy *p, int n, double peak, double sys, double user, FanAction *last) {
    int handovers = 0;
    for (int i = 0; i < n; i++) {
        FanAction a = fan_policy_step(p, peak, sys, user, 7826, 2.0);
        handovers += a == FAN_HAND_OVER;
        if (a != FAN_KEEP && last != NULL) *last = a;
    }
    return handovers;
}

int main(void) {
    FanPolicy p;
    FanAction last = FAN_KEEP;

    fan_policy_reset(&p);
    run(&p, 20, 85, NAN, 4500, NULL);
    expect(run(&p, 2, 108, NAN, 4500, NULL) == 0, "a 4 s spike to 108 does nothing");
    run(&p, 10, 85, NAN, 4500, NULL);
    expect(!p.system_has_fans, "and is forgotten afterwards");

    expect(run(&p, 30, 104, 6200, 4500, &last) == 1 && p.system_has_fans, "sustained heat hands the fans to macOS once");
    expect(run(&p, 300, 104, 6200, 4500, &last) == 0 && p.system_has_fans, "macOS keeps them while it wants more");
    run(&p, 2, 97, 4300, 4500, &last);
    expect(p.system_has_fans, "a brief dip in its target does not bounce the fans");
    run(&p, 1, 97, 4300, 4500, &last);
    expect(!p.system_has_fans && last == FAN_TAKE_BACK, "they come back as soon as macOS wants less, even at 97 degrees");

    fan_policy_reset(&p);
    int n = run(&p, 300, 103, 3000, 4500, &last);
    expect(n >= 3 && n <= 6, "if macOS wants less, it is asked again only occasionally (10 min, still hot)");
    run(&p, 4, 103, 3000, 4500, &last);
    expect(!p.system_has_fans, "and the user's faster speed is what runs in between");

    fan_policy_reset(&p);
    run(&p, 5, 101, 4500, 4500, NULL);
    expect(!p.system_has_fans, "a stale target equal to the user's speed is not taken as macOS wanting more");

    fan_policy_reset(&p);
    run(&p, 5, 101, 3000, 4500, NULL);
    expect(!p.system_has_fans, "declined handover returns to the user's speed");
    expect(run(&p, 12, 109, 7000, 4500, NULL) == 1, "getting hotter asks macOS again without waiting");

    fan_policy_reset(&p);
    run(&p, 20, 104, 6500, 4500, NULL);
    fan_policy_user_set(&p);
    expect(!p.system_has_fans && run(&p, 4, 104, 6500, 5000, NULL) == 0, "a new user speed takes effect at once");
    expect(run(&p, 4, 104, 6500, 5000, NULL) == 1, "and macOS can still step in after 10 s");

    fan_policy_reset(&p);
    expect(run(&p, 60, 110, NAN, 7826, NULL) == 0, "fans already at maximum stay with the user");

    fan_policy_reset(&p);
    run(&p, 5, 70, NAN, 3000, NULL);
    expect(run(&p, 2, NAN, NAN, 3000, NULL) == 0, "two missed readings are tolerated");
    expect(run(&p, 1, NAN, NAN, 3000, NULL) == 1, "three hand the fans to macOS");
    run(&p, 50, NAN, 2317, 3000, NULL);
    expect(p.system_has_fans, "where they stay while the sensors are dead");
    run(&p, 1, 70, 2317, 3000, NULL);
    expect(!p.system_has_fans, "until readings return");

    printf(failures ? "%d failed.\n" : "All fan policy tests passed.\n", failures);
    return failures != 0;
}
