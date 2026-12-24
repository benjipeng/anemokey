# Anemokey: fan control and power monitor for Apple silicon Macs

Anemokey is a native macOS menu bar app. It shows where your Mac's power goes, sets the fan speed, limits the GPU's power, and tracks SSD wear. It was made for long local AI jobs, such as running models with MLX, where heat, watts, and SSD writes add up.

**Tested in detail on an M5 Max MacBook Pro** (`Mac17,7`, macOS 27.3.1). The numbers below were measured on that machine. Other Apple silicon Macs are untested, and because sensor names differ between chips, some readings and controls may not work there without changes.

It reads undocumented Apple interfaces, so a macOS update can break parts of it. It needs no kernel extension and works with System Integrity Protection on.

## What it does

- **Menu bar:** total watts above a small plot of the last 40 seconds, with CPU load rising above the line and GPU load falling below it.
- **Power:** total watts split into CPU, GPU, memory, caches, screen, SSD, and everything else, with a chart of the last 90 seconds.
- **Apps:** the six busiest, with CPU, GPU, memory, and process ID. Hover for the full command, or right-click to quit.
- **SSD wear:** how much was written each day, the share of rated life used, and a warning on unusually heavy days.
- **Controls:** a GPU power limit and a manual fan speed. Both go back to automatic when you quit.

**Open in window** turns the popover into a window you can keep on screen.

## Getting started

Building needs Xcode or its command line tools.

```bash
make
open build/Anemokey.app
```

At launch the app asks for Touch ID or your password once, because changing the fans and the GPU limit needs root. If you cancel, everything except the controls still works, and **Unlock fan and GPU controls** asks again later.

To use Touch ID for this, turn it on for `sudo` once. The setting survives macOS updates.

```bash
sed 's/^#auth/auth/' /etc/pam.d/sudo_local.template | sudo tee /etc/pam.d/sudo_local
```

## Which numbers to trust

Compare jobs by **total watts minus idle**. The rows below the total show roughly where the power goes, and several of them are estimates.

| Reading | Source | How good it is |
|---|---|---|
| Total | sensor | The best one here, though never compared with a power meter. Excludes battery charging. |
| Screen | sensor | About 8% low. Built-in display only. |
| SSD | sensor | Followed the total in read tests. Not checked under heavy writes. |
| CPU | macOS estimate | Usually within 1 W of `powermetrics`, which is also an estimate. |
| GPU | macOS estimate | Can be several watts off. Two test jobs both read about 16.5 W while the whole Mac drew 20 W in one and 25 W in the other. |
| Memory | probably an estimate | Rises and falls with traffic. The absolute value is unconfirmed. |
| Caches | macOS estimate | Covers the memory controller too. About 1 W at idle and 4 W in matrix multiplication. |
| Other | total minus the rest | The logic board, wireless, power conversion, and every error above. |

Memory in use, SSD bytes written, and fan speeds matched independent checks closely. Memory bandwidth is approximate and may read 10 to 20% low.

A value that can't be read shows as `–`, never as zero, and the app keeps trying to read it.

A few more things help when reading the display:

- **Chart:** the height of a bar is on a log scale, and the top of the scale follows the highest reading on screen. The colours inside a bar show plain shares of the total.
- **Yellow watts:** Low Power Mode is on, so every power reading runs lower.
- **Blue watts in the menu bar:** a GPU limit or fan speed is set.
- **`SSD!` in the menu bar:** today's writes passed 500 GB or three times your median day, whichever is higher. Opening the popover clears it for the day.
- **App shares:** CPU is a share of all cores together. GPU is the share of time the app kept the GPU busy. The list covers your own processes only and leaves out those that end within 2 seconds.

## Controls

**GPU limit** caps average power at 7, 12, or 25 W, or at a value you choose. Single seconds can go over, so the app warns only when the 10-second average is more than 10% too high. macOS sometimes raises the ceiling on its own, and Anemokey sets it back within about half a second.

**Fans** start on Auto. Manual holds one speed, starting from the last one you used, or 4,000 rpm the first time. When the hottest part of the chip averages 100 °C for about 10 seconds, macOS gets the fans and keeps them for as long as it wants them faster than you do. Your speed then returns.

**Quitting an app** from the list works like quitting from the Dock. A command-line tool gets a terminate signal, for the listed process only. Force Quit asks first.

A small root helper applies the limits, and it runs only while the app does. It puts the fans and GPU back to automatic when the app quits or crashes, and before the Mac sleeps. The helper is started from inside the app bundle, so keep the app in a folder that only you can write to.

## Common questions

**Can you limit GPU power on an Apple silicon Mac?** On this M5 Max, yes. The GPU driver accepts a power ceiling from root, and Anemokey keeps it in place. A 12 W limit averaged 11.5 W across three test loads.

**Why is total power so much higher than CPU plus GPU?** Moving data costs power too, and macOS underestimates some GPU work. In one MLX matrix multiplication the whole Mac drew 27 W, while the CPU and GPU together read about 9 W. Memory took 5.5 W and the caches about 4 W. The rest was the screen, the logic board, and estimates that ran low.

**Is it normal for the fans to be off?** Yes. macOS stops them completely while the chip is cool. Once they start, about 2,300 rpm is the slowest they turn.

**Does watching SSD writes wear out the SSD?** No. The counters are only read.

**Can it limit the CPU as well?** No. Low Power Mode is the built-in way to lower CPU power, and Anemokey shows when it is on.

## What it costs to run

The app reads once a second, or every 10 seconds while the display is off. The app list and most temperature readings stop or slow down when neither the popover nor the window can be seen.

It writes very little to the SSD: a history file of a few KB, saved at most once an hour, at midnight, and on quit, plus a log in `~/Library/Logs/Anemokey` that is capped at 768 KB. Commands shown in the app list are never logged.

## Command line

```bash
./build/anemokey                                  # raw sensor values
./build/anemokey --json                           # one snapshot; null means not measured or not set
sudo ./build/anemokey --gpu-watts 45 --rpm 4000   # hold until Ctrl-C; either option works alone
```

Holding the fans this way has no heat protection: they stay at your speed until Ctrl-C, however hot the chip gets. The command refuses to run while the app's helper is active.

## Starting without a password

To skip the prompt at every launch, install the helper permanently. It then runs in the background all the time.

```bash
sudo ./scripts/install-daemon.sh
sudo ./scripts/uninstall-daemon.sh
```

## Where the data comes from

| Interface | Used for |
|---|---|
| System Management Controller (SMC) | Fans, temperatures, and total (`PSTR`), memory (`PZD1`), screen (`PDBR`), and SSD (`PHCR` + `PH0R`) power |
| `AGXAccelerator` driver | GPU power, the GPU limit, and GPU time per app |
| `IOReport` | CPU power, GPU load, and memory bandwidth |
| `AppleCLPC`, the macOS power controller | Cache and memory controller power |
| NVMe SMART | SSD writes, wear, and temperature |

The `AppleCLPC` counter IDs come from the [macmon](https://github.com/vladkens/macmon) and macpow projects (MIT). A wrong ID reads as zero, which the app treats as missing.

`make test` checks the SSD daily totals, the fan handover, the app list, and the cache estimate.
