# Anemokey

Native M5 Max (`Mac17,7`, macOS 27) thermal plateau controller and telemetry menu bar app.

Combines three hardware interfaces without kernel extensions, without disabling SIP, and without requiring any permanent background daemon:
- **Apple SMC (`AppleSMCKeysEndpoint`)**: fan control (`F0md`/`F1md`, `F0Tg`/`F1Tg`), die/palm temperatures (`Tp*`, `Tg*`, `Ts0P`/`Ts1P`), and total/SoC/GPU-SRAM/DRAM power (`PSTR`, `PHPC`, `PS2b`, `PZD1`).
- **Apple GPU (`AGXAcceleratorG17X`)**: live `FilteredGPUPower`, `MaxGPUAbsolutePower`, and hard wattage plateau via `IORegistryEntrySetCFProperties` (`SetMaxGPUAbsolutePower` + `AbsoluteTarget`).
- **IOReport (`libIOReport.dylib`) & Mach**: unprivileged CPU/GPU/ANE utilization, memory usage & AMCC bandwidth (`PMP0`), and CPU cluster power.

## Zero-Install Session Mode (Default)

`build/Anemokey.app` is self-contained and bundles its session helper (`Contents/MacOS/anemokeyd`):
- Opening `Anemokey.app` prompts **once** via macOS native Touch ID (when `/etc/pam.d/sudo_local` enables `pam_tid.so`) or password fallback to launch a session-only helper with `--uid <uid> --watch-pid <app_pid>`.
  To enable Touch ID for `sudo` (survives macOS updates):
  ```bash
  sed 's/^#auth/auth/' /etc/pam.d/sudo_local.template | sudo tee /etc/pam.d/sudo_local
  ```
- No `/Library/LaunchDaemons` plist, no `/etc/sudoers.d` rule, and no background process left behind after quitting.
- While open, GPU presets (`7W`, `12W`, `25W`, `Auto`) and independent `Fan Override` sliders talk over `/var/run/dev.ac.anemokeyd/sock` (`<uid>:wheel 0600` + `getpeereid()` check) with zero further prompts. Changing GPU cap presets never modifies active fan settings.
- **Automatic cleanup & safety**: on `Quit`, crash, or `SIGKILL`, both socket EOF and `kqueue(EVFILT_PROC, NOTE_EXIT)` immediately restore automatic fans (`F*md=0`) and uncapped GPU (`AbsoluteTarget=-1000`), delete the socket directory, and exit the helper. Pre-sleep restore (`IORegisterForSystemPower`) and a boost-only thermal guard (sustained `>= 100°C` for 6s raises manual fans to at least `6000 rpm`, clearing at `<= 90°C`, never slowing a higher manual RPM and never yielding down to slower macOS Auto) run throughout the session.
- Canceling the launch prompt keeps `Anemokey.app` running in read-only telemetry mode with an `Unlock` button in the popover.

## Build & Run

```bash
make
open build/Anemokey.app
```

### CLI Tools

```bash
./build/anemokey                                    # Unprivileged SMC + AGX probe
./build/anemokey --json                             # Unprivileged live telemetry JSON snapshot
sudo ./build/anemokey --gpu-watts 45                # Foreground GPU plateau hold (Ctrl-C restores)
sudo ./build/anemokey --gpu-watts 45 --rpm 4000     # Foreground GPU + fan hold (Ctrl-C restores)
```

*(CLI `--rpm` / `--gpu-watts` holds refuse to run while `anemokeyd` holds `/var/run/dev.ac.anemokeyd/lock`, so they cannot clobber an active app session. Note that zero-install session mode elevates `Contents/MacOS/anemokeyd` inside the app bundle; keep `Anemokey.app` in a trusted directory or use optional LaunchDaemon mode if you require a root-owned helper path.)*

### Optional Permanent LaunchDaemon Mode

If you ever prefer zero auth prompts across restarts instead of one-time launch authentication:

```bash
sudo ./scripts/install-daemon.sh
sudo ./scripts/uninstall-daemon.sh
```
