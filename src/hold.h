#ifndef ANEMOKEY_HOLD_H
#define ANEMOKEY_HOLD_H

/* Hold fan RPM and/or GPU power cap (watts) in the foreground until signal,
   then restore both automatically. Pass NULL to leave either axis automatic. */
int anemokey_hold(const char *rpm_text, const char *gpu_watts_text);

#endif
