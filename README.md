# Anemokey

Native M5 Max (`Mac17,7`, macOS 27) thermal plateau controller and telemetry menu bar app.

Combines three hardware interfaces without kernel extensions, without disabling SIP, and without requiring any permanent background daemon:
- **Apple SMC (`AppleSMCKeysEndpoint`)**: fan control (`F0md`/`F1md`, `F0Tg`/`F1Tg`), die/palm temperatures (`Tp*`, `Tg*`, `Ts0P`/`Ts1P`), and total/SoC/GPU-SRAM/DRAM power (`PSTR`, `PHPC`, `PS2b`, `PZD1`).
- **Apple GPU (`AGXAcceleratorG17X`)**: live `FilteredGPUPower`, `MaxGPUAbsolutePower`, and hard wattage plateau via `IORegistryEntrySetCFProperties` (`SetMaxGPUAbsolutePower` + `AbsoluteTarget`).
- **IOReport (`libIOReport.dylib`) & Mach**: unprivileged CPU/GPU/ANE utilization, memory usage & AMCC bandwidth (`PMP0`), CPU cluster power, and the chip energy counters of `AppleCLPC`.

- **NVMe SMART (`NVMeSMARTLib.plugin`)**: the SSD's own lifetime write counter and wear estimate, read without root.

## Reading the Numbers

- A value that cannot be measured shows as `–` in the app and `null` in `--json`, never as zero. Failed sensors are retried every 30 seconds.
- **CPU watts** are good to about 1 W, so they show without decimals. Checked against `powermetrics` on an M5 Max (macOS 27.3.1) from idle to all cores busy, with Low Power Mode on and off. The least certain case is a CPU held at its lowest clock while the GPU uses the power budget: it read 2.7 W where `powermetrics` had shown 3.7 W.
- **GPU and cache watts are macOS estimates**, and how far off they are depends on the work. We ran two GPU jobs that do the same kind of arithmetic and barely touch memory. macOS put the GPU at about 16.5 W in both, but the whole Mac drew 20 W in one and 25 W in the other. Use total watts minus idle to judge a job.
- **Memory watts** (SMC `PZD1`) match the macOS power controller's own DRAM counter to within about 0.2 W under steady load. The two probably share a source, so treat this one as an estimate too.
- **Caches** also covers the memory controller and the links between them. It is what the power controller (`AppleCLPC`) counts for the chip beyond the CPU, GPU, Neural Engine, and memory. Matrix multiplication in MLX raises it from about 1 W to about 4 W. Apple doesn't document these counters, and the IDs we use were checked on macOS 27.3.1. If an update changes them, the row should show `–` and its watts move to "Other".
- **Other** is the total minus everything else: the logic board, wireless, power conversion, and whatever the estimates miss. In Low Power Mode it was 2 to 4 W at idle, 5 to 8 W with MLX keeping the GPU busy, and about 1 W while the CPU copied memory. That last figure is lower than idle, so the estimates can also run high.
- **Screen watts** (SMC `PDBR`) cover the built-in backlight only. Going from full to minimum brightness moved the key by 4.4 W and the whole-Mac total by 4.75 W, so it reads about 8% low, and the difference lands in "Other". The backlight dims by zone, so a white page draws more than a dark one at the same brightness.
- **SSD watts** (SMC `PHCR` + `PH0R`) were identified by alternating uncached reads with rest: together they went from 0.1 W to 4.0 W at about 11 GB/s, while the whole-Mac total rose by 4.7 W. Not checked under heavy writes.
- **The GPU limit** is an average, not a ceiling: single seconds can overshoot. The popover warns only when the 10 second average exceeds the limit by more than 10% (at least 1 W). macOS sometimes moves the ceiling by itself; at most once a minute, a `gpu_limit_context` line in `~/Library/Logs/Anemokey/anemokey.log` records what the Mac was doing.
- **The Memory row** shows swap, current bandwidth (reads plus writes, possibly 10 to 20% low), and memory in use.
- **The power chart** has a log scale that starts at 1 W, so idle and a burst in the same minute are both readable. Its top is the first of 10, 20, 50, 100, 200, or 500 W that holds the highest reading of the last 90 seconds. Only the height of a bar is logarithmic. The colours inside it show each part's plain share of the total.
- **Open in window** moves the popover's content into a window that you can place anywhere. While it is open, clicking the menu bar item brings it forward. A window that is fully covered updates no more than a closed popover. The window is clear glass over a backing layer. By calculation, small text keeps a contrast of at least 4.5:1 even with pure white or black behind it.
- **Busiest apps** covers your own processes, with an app's helpers added together, ranked by CPU plus GPU share. Click a column title to sort by that column, and "Busiest apps" to go back. CPU is a share of the whole Mac, and GPU is the share of the time that the app kept it busy. The number after the name is a process ID you can select and copy: the main process of an app, or the busiest copy of a command-line tool. Hover a row for the full command, which is never logged. The list holds still while the pointer is on it. Right-click a row to quit: an app is asked to quit as from the Dock, and a command-line tool gets a terminate signal for the listed process only. Force Quit asks first. Processes that start and finish between two samples (2 s) are missed.
- **SSD writes** come from the drive's counter, so writes made while Anemokey is closed still count. If that stretch crosses midnight it is reported separately, because it cannot be split by day.
- The menu bar shows total watts and the last 40 seconds of load: CPU rises above the line, GPU falls below it. Each half is green below 50%, orange from 50%, and pink from 80%, averaged over 5 seconds. Hover for the percentages.
- Total watts turn yellow while Low Power Mode is on, because it lowers every power reading. In the menu bar, blue (a GPU limit or fan speed is held) takes precedence.
- The menu bar shows `SSD!` when one day's writes pass 500 GB or three times your median day, whichever is higher. The median needs seven fully counted days. Opening the popover clears the flag for that day.
- With the display off, the app reads every 10 seconds instead of every second and stops drawing. The helper reads temperatures only while you hold the fans.
- Anemokey keeps its own writes small: the SSD history is one file of a few KB, saved at most hourly, at midnight, and on quit; the event log is capped at 768 KB.

## Zero-Install Session Mode (Default)

`build/Anemokey.app` is self-contained and bundles its session helper (`Contents/MacOS/anemokeyd`):
- Opening `Anemokey.app` prompts **once** via macOS native Touch ID (when `/etc/pam.d/sudo_local` enables `pam_tid.so`) or password fallback to launch a session-only helper with `--uid <uid> --watch-pid <app_pid>`.
  To enable Touch ID for `sudo` (survives macOS updates):
  ```bash
  sed 's/^#auth/auth/' /etc/pam.d/sudo_local.template | sudo tee /etc/pam.d/sudo_local
  ```
- No `/Library/LaunchDaemons` plist, no `/etc/sudoers.d` rule, and no background process left behind after quitting.
- While open, the GPU limit (`Auto`, `7 W`, `12 W`, `25 W`, `Custom`) and the independent `Fans` control (`Auto`, `Manual`) talk over `/var/run/dev.ac.anemokeyd/sock` (`<uid>:wheel 0600` + `getpeereid()` check) with zero further prompts. Changing GPU cap presets never modifies active fan settings. `Manual` starts from the last fan speed you set, or 4,000 rpm the first time.
- **Automatic cleanup & safety**: on `Quit`, crash, or `SIGKILL`, both socket EOF and `kqueue(EVFILT_PROC, NOTE_EXIT)` immediately restore automatic fans (`F*md=0`) and uncapped GPU (`AbsoluteTarget=-1000`), delete the socket directory, and exit the helper. Pre-sleep restore (`IORegisterForSystemPower`) and a fan handover policy: when the hottest die sensor averages `>= 100°C` over about 10 s, the fans go to macOS. If macOS wants more than your speed it keeps them, and your speed returns as soon as it wants less, so Anemokey never picks a speed of its own. Both run throughout the session.
- Canceling the launch prompt keeps `Anemokey.app` running in read-only telemetry mode with an `Unlock fan and GPU controls` button in the popover.

## Build & Run

```bash
make
make test    # SSD daily totals, fan handover, and chip energy logic
open build/Anemokey.app
```

### CLI Tools

```bash
./build/anemokey                                    # Unprivileged SMC + AGX probe
./build/anemokey --json                             # Unprivileged live telemetry JSON snapshot
sudo ./build/anemokey --gpu-watts 45                # Foreground GPU plateau hold (Ctrl-C restores)
sudo ./build/anemokey --gpu-watts 45 --rpm 4000     # Foreground GPU + fan hold (Ctrl-C restores)
```

A CLI fan hold has no heat protection: it keeps the speed you gave until Ctrl-C, however hot the chip gets. In the app, the helper hands the fans to macOS instead.

*(CLI `--rpm` / `--gpu-watts` holds refuse to run while `anemokeyd` holds `/var/run/dev.ac.anemokeyd/lock`, so they cannot clobber an active app session. Note that zero-install session mode elevates `Contents/MacOS/anemokeyd` inside the app bundle; keep `Anemokey.app` in a trusted directory or use optional LaunchDaemon mode if you require a root-owned helper path.)*

### Optional Permanent LaunchDaemon Mode

If you ever prefer zero auth prompts across restarts instead of one-time launch authentication:

```bash
sudo ./scripts/install-daemon.sh
sudo ./scripts/uninstall-daemon.sh
```
