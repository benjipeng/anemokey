#ifndef ANEMOKEY_FAN_POLICY_H
#define ANEMOKEY_FAN_POLICY_H

/* While the user holds a fan speed, run the fans at whichever is higher: their speed or the one
   macOS wants. The SMC does not show what macOS wants while the fans are held, so when the chip
   runs hot the fans are handed to macOS and its target is read from there. Anemokey never picks a
   speed of its own. Pure logic, no hardware access. */

typedef enum {
    FAN_KEEP = 0,
    FAN_HAND_OVER, /* give the fans to macOS */
    FAN_TAKE_BACK  /* return to the user's speed */
} FanAction;

typedef struct {
    int system_has_fans;
    int system_wanted_more; /* macOS asked for more than the user's speed during this handover */
    int below_ticks;
    int missed_reads;
    int have_avg;
    double avg_c;           /* hottest die sensor, averaged so a momentary spike does nothing */
    double avg_at_handover;
    double since_s;         /* time since the last change of hands */
    double wait_s;          /* minimum hold before asking macOS again */
} FanPolicy;

void fan_policy_reset(FanPolicy *p);

/* The user picked a speed: honour it now and let the temperature average carry on. */
void fan_policy_user_set(FanPolicy *p);

/* peak_c: hottest die sensor, or NAN if unreadable.
   system_rpm: macOS's current target, or NAN. Only used while macOS has the fans. */
FanAction fan_policy_step(FanPolicy *p, double peak_c, double system_rpm,
                          double user_rpm, double max_rpm, double dt_s);

#endif
