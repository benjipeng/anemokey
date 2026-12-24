# Anemokey: GPU power limit, fan control, and power monitor for Apple silicon Macs

Anemokey is a native macOS menu bar app that shows where your Mac's power goes. It can also limit how much power the GPU uses, set the fan speed, and keep track of how much is written to the SSD. We built it because AI agents and local models can keep a Mac busy for hours, and we wanted to see what that does to its power, heat, and SSD.

**We tested it in detail on an M5 Max MacBook Pro** (`Mac17,7`, macOS 27.3.1), and every number below was measured on that machine. We haven't tried it on other Apple silicon Macs. Apple changes the sensor names between chips, so some readings and controls may need code changes there.

Apple doesn't document most of the interfaces that Anemokey reads, so a macOS update can break parts of it. You don't need a kernel extension, and System Integrity Protection can stay on.

## What it does

- **The menu bar** shows total watts above a small plot of the last 40 seconds. CPU load rises above the line and GPU load drops below it.
- **The power section** splits total watts into CPU, GPU, memory, caches, screen, SSD, and everything else, and charts the last 90 seconds.
- **The app list** shows the six busiest apps with their CPU, GPU, memory, and process ID. You can hover a row to see the full command, or right-click it to quit the app.
- **The SSD section** counts what was written each day and how much of the drive's rated life is used, and it warns you when a day is unusually heavy.
- **The controls** set a GPU power limit and a fan speed. Both go back to automatic when you quit.

If you want to keep all this on screen, click **Open in window** and drag the window wherever you like.

## Getting started

You need Xcode or its command line tools to build it.

```bash
make
open build/Anemokey.app
```

The app asks for Touch ID or your password once at launch, because only root can change the fans and the GPU limit. If you cancel, you can still see every reading, and the **Unlock fan and GPU controls** button lets you try again later.

If you'd rather use Touch ID than type your password, turn it on for `sudo` with this command. You only need to run it once, because macOS updates leave the setting alone.

```bash
sed 's/^#auth/auth/' /etc/pam.d/sudo_local.template | sudo tee /etc/pam.d/sudo_local
```

## Which numbers to trust

When you want to know which of two jobs uses more power, compare **total watts minus idle**. The total comes from a sensor, while several of the rows below it are estimates that macOS makes, so use those to see roughly where the power goes.

| Reading | Source | How good it is |
|---|---|---|
| Total | sensor | The most reliable one here, though we haven't compared it with a power meter. It leaves out battery charging. |
| Screen | sensor | Reads about 8% low, and covers only the built-in display. |
| SSD | sensor | Rose and fell with the total when we read large files. We haven't tested heavy writes. |
| CPU | macOS estimate | Usually within 1 W of `powermetrics`, which is also an estimate. |
| GPU | macOS estimate | Can be several watts off. In two of our tests the GPU read about 16.5 W both times, but the whole Mac drew 20 W in one and 25 W in the other. |
| Memory | probably an estimate | Rises and falls with memory traffic, but we couldn't confirm the exact value. |
| Caches | macOS estimate | Includes the memory controller. We saw about 1 W at idle and 4 W while multiplying matrices. |
| Other | total minus the rest | The logic board, wireless, power conversion, and every error above. |

We checked three other readings against something we could count or compare. Three 8 GiB allocations raised memory in use by 7.98, 8.00, and 8.44 GiB, and a 1.000 GB file raised the SSD's write count by 1.002 GB. The fan speeds stayed within 2 rpm of what mactop showed. Memory bandwidth is only approximate and may read 10 to 20% low.

If a sensor stops answering, you see `–` instead of a zero, and the app keeps trying to read it.

- **The chart** uses a log scale for the height of each bar, so you can still see idle power next to a burst. The scale changes with the highest reading of the last 90 seconds. The colours inside a bar show each part's plain share of the total.
- **Yellow watts** mean that Low Power Mode is on, which lowers every power reading.
- **Blue watts** in the menu bar mean that you have set a GPU limit or a fan speed.
- **`SSD!`** in the menu bar means that today's writes passed 500 GB or three times your median day, whichever is higher. It goes away for the day once you open the popover.
- **The app list** gives CPU as a share of all cores together, and GPU as the share of time that an app kept the GPU busy. It covers only your own processes, and it can miss one that ends within 2 seconds.

## Controls

**GPU limit** holds average GPU power at 7, 12, or 25 W, or at a value you choose. A single second can still go over, so the app warns you only when the 10-second average is more than 10% too high. macOS sometimes raises the ceiling by itself, and when it does, Anemokey sets it back within about half a second.

**Fans** start on Auto every time you open the app. When you choose Manual, they go to the last speed you set, or to 4,000 rpm the first time. If the hottest part of the chip averages 100 °C for about 10 seconds, Anemokey hands the fans to macOS. macOS keeps them for as long as it wants them to run faster than you do, and then your speed comes back.

**Quit** in the app list asks an app to close, the same way the Dock does. For a command-line tool, it sends a terminate signal to the process you see listed and leaves other copies of that tool running. Force Quit asks you to confirm first.

A small helper runs as root to apply the limits. It starts and stops with the app, and it puts the fans and the GPU back on automatic when the app quits, when it crashes, and before the Mac sleeps. Because the helper starts from inside the app bundle, keep the app in a folder that only you can write to.

## Common questions

**Can you limit GPU power on an Apple silicon Mac?** Yes, at least on the M5 Max we tested. The GPU driver accepts a power ceiling from root, and Anemokey keeps that ceiling in place. When we set 12 W, the GPU averaged 11.5 W across three test loads.

**Why is total power so much higher than CPU plus GPU?** Moving data between memory and the chip uses power too, and macOS underestimates some GPU work. When we multiplied large matrices in MLX, the whole Mac drew 27 W, but the CPU and GPU together read only about 9 W. Memory took another 5.5 W and the caches about 4 W. What was left went to the screen, the logic board, and work that macOS had underestimated.

**Is it normal for the fans to be off?** Yes. macOS stops them completely while the chip is cool. On this Mac they turn at about 2,300 rpm or faster once they start.

**Does tracking SSD writes wear out the SSD?** No, because Anemokey only reads a counter that the drive already keeps.

**Can Anemokey limit the CPU too?** No. If you want the CPU to use less power, turn on Low Power Mode in macOS.

## What it costs to run

Anemokey reads the sensors once a second, and every 10 seconds while the display is off. When you can't see the popover or the window, it stops updating the app list and reads temperatures less often.

It also writes very little to your SSD. It saves a history file of a few KB when you quit, at midnight, and at most once an hour in between. It keeps a log in `~/Library/Logs/Anemokey` that never grows past 768 KB, and it leaves the commands from the app list out of that log.

## Command line

```bash
./build/anemokey                                  # raw sensor values
./build/anemokey --json                           # one snapshot; null means not measured or not set
sudo ./build/anemokey --gpu-watts 45 --rpm 4000   # hold until Ctrl-C; either option works alone
```

Be careful when you hold the fans this way, because nothing hands them back to macOS if the chip gets hot. They stay at your speed until you press Ctrl-C. While the app's helper is running, the command refuses to start, so the two can't fight over the fans.

## Starting without a password

If you don't want to be asked at every launch, you can install the helper permanently. It will then run in the background all the time, even when the app is closed.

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

We took the `AppleCLPC` counter IDs from the [macmon](https://github.com/vladkens/macmon) and macpow projects, which are both MIT licensed. If macOS changes an ID, its counter reads zero, and the app shows that as missing.

Run `make test` to check the daily SSD totals, the fan handover, the app list, and the cache estimate.
