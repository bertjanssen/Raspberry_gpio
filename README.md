# Raspberry_gpio

`gpiorelay.sh` is a dependency-free Bash script that controls relay boards
wired to the GPIO header of a Raspberry Pi. It switches relays on and off,
toggles them, pulses them, and reports their state, from the command line,
from cron jobs, or from other scripts.

Version 2 is a complete rewrite. The original script used the sysfs GPIO
interface (`/sys/class/gpio`), which was removed from the Raspberry Pi kernel
in 2024 and never worked on the Raspberry Pi 5. The new script talks to the
kernel GPIO character device through libgpiod and falls back to the Raspberry
Pi `pinctrl` and `raspi-gpio` utilities, so it runs unchanged on every Pi model
and every current Raspberry Pi OS release.

```console
$ gpiorelay.sh on 1
relay 1 (GPIO 17): on
$ gpiorelay.sh status
relay 1: on  (GPIO 17 level 0)
relay 2: off (GPIO 10 level 1)
...
```

## Contents

- [Compatibility](#compatibility)
- [Installation](#installation)
- [Permissions](#permissions)
- [Usage](#usage)
- [Configuration](#configuration)
- [How the GPIO is driven (backends)](#how-the-gpio-is-driven-backends)
- [Wiring and pin mapping](#wiring-and-pin-mapping)
- [Switching relays off at boot](#switching-relays-off-at-boot)
- [Scripting and automation](#scripting-and-automation)
- [Troubleshooting](#troubleshooting)
- [Migrating from version 1](#migrating-from-version-1)
- [Development and tests](#development-and-tests)

## Compatibility

| Board | Status | Notes |
|---|---|---|
| Raspberry Pi 5, 500, CM5 | Supported | GPIO lives on the RP1 chip. The script finds it by label, so it does not matter whether the kernel calls it `gpiochip4` (6.1) or `gpiochip0` (6.6 and later). |
| Raspberry Pi 4, 400, CM4 | Supported | |
| Raspberry Pi 3, 2, 1, Zero, Zero 2 | Supported | |

| Operating system | Status | Backend that gets used |
|---|---|---|
| Raspberry Pi OS Trixie (Debian 13) | Supported | libgpiod v2 (`gpiod` package) or `pinctrl` |
| Raspberry Pi OS Bookworm (Debian 12) | Supported | libgpiod v1 (`gpiod` package) with `pinctrl` for reading, or `pinctrl` alone |
| Raspberry Pi OS Bullseye (Debian 11) | Supported | `raspi-gpio`, libgpiod v1, or sysfs |
| Ubuntu and other distributions on a Pi | Supported | libgpiod (v1 or v2) |

Requirements: Bash 4 or newer, and at least one of the tools listed under
[backends](#how-the-gpio-is-driven-backends). On Raspberry Pi OS the
`pinctrl` tool is installed by default (package `raspi-utils`), so the script
works out of the box. Installing `gpiod` is recommended:

```bash
sudo apt install gpiod
```

## Installation

Quick start, straight from the repository:

```bash
git clone https://github.com/bertjanssen/Raspberry_gpio.git
cd Raspberry_gpio
./gpiorelay.sh init
./gpiorelay.sh toggle 1
```

System-wide installation (puts the script in `/usr/local/bin` and a default
configuration in `/etc/gpiorelay.conf`):

```bash
sudo make install
gpiorelay.sh status
```

To also switch every relay off automatically at boot, install the systemd
unit as well:

```bash
sudo make install-service
```

`sudo make uninstall` removes the script and the service again. The
configuration file in `/etc` is left in place.

## Permissions

GPIO access is restricted to root and members of the `gpio` group. If you get
`Permission denied`, either run the script with `sudo` or add your user to the
group once and log in again:

```bash
sudo usermod -aG gpio "$USER"
```

Raspberry Pi OS creates the `gpio` group and the matching udev rules for
`/dev/gpiochip*` and `/dev/gpiomem*` by default. On other distributions you may
need to add such a rule yourself, for example
`/etc/udev/rules.d/60-gpio.rules`:

```
SUBSYSTEM=="gpio", KERNEL=="gpiochip*", GROUP="gpio", MODE="0660"
```

## Usage

```
gpiorelay.sh [options] <command> [relay ...]
```

Relays are numbered from 1. Wherever a relay number is accepted you can pass
several numbers, or `all`.

### Commands

| Command | What it does |
|---|---|
| `init` | Configures every relay pin as an output and switches all relays off. Run this once after boot (or install the [systemd service](#switching-relays-off-at-boot)). |
| `on <relay\|all> ...` | Switches the given relay(s) on. |
| `off <relay\|all> ...` | Switches the given relay(s) off. |
| `toggle <relay\|all> ...` | Inverts the current state of the given relay(s). |
| `pulse <relay> [seconds]` | Switches one relay on, waits (default 1 second, fractions allowed), and switches it off again. The relay is switched off even when the script is interrupted with Ctrl-C. |
| `onoff <relay> [seconds]` | Same as `pulse`. Kept so existing scripts keep working. |
| `status [relay\|all] ...` | Prints the state of the given relays, or of all relays when none is given. |
| `readstatus <relay>` | Prints `status=<gpio level>` exactly like version 1 did. |
| `is-on <relay>` | Prints nothing. Exits with 0 when the relay is on and 1 when it is off, for use in `if` statements. |
| `list` | Prints the relay to GPIO mapping from the active configuration. |
| `info` | Prints the detected board, backend, GPIO chip and libgpiod version. Useful when reporting a problem. |
| `help`, `version` | Show the help text or the version. |

### Options

| Option | Effect |
|---|---|
| `-b, --backend <name>` | Force a backend: `auto` (default), `gpiod`, `pinctrl`, `raspi-gpio` or `sysfs`. |
| `-c, --config <file>` | Load an additional configuration file after the standard ones. |
| `-j, --json` | Print `status`, `list` and `info` as JSON. |
| `-q, --quiet` | Print only errors. |
| `-v, --verbose` | Print every external command that is executed. |
| `-h, --help`, `-V, --version` | Help and version. |

### Examples

```bash
gpiorelay.sh init                 # all relays off, pins configured as outputs
gpiorelay.sh on 1                 # relay 1 on
gpiorelay.sh off 1 2 3            # relays 1, 2 and 3 off
gpiorelay.sh toggle all           # invert every relay
gpiorelay.sh pulse 4 0.5          # relay 4 on for half a second
gpiorelay.sh status               # human readable overview
gpiorelay.sh --json status 1 2    # [{"relay":1,"gpio":17,"level":0,"state":"on"},...]
gpiorelay.sh -v --backend pinctrl on 2   # force pinctrl and show what runs
```

### Exit codes

| Code | Meaning |
|---|---|
| 0 | Success (for `is-on`: the relay is on). |
| 1 | Invalid usage: unknown command, bad relay number, bad option, bad configuration (for `is-on`: the relay is off). |
| 2 | Hardware or backend problem: no backend found, permission denied, GPIO line busy. |

## Configuration

The defaults match the common 8-channel relay HATs (see
[wiring](#wiring-and-pin-mapping)). To change them, copy
`gpiorelay.conf.example` to one of the locations below and edit it. Files are
read in this order and later files override earlier ones:

1. `gpiorelay.conf` next to the script
2. `/etc/gpiorelay.conf`
3. `~/.config/gpiorelay.conf`
4. the file named in the `GPIORELAY_CONFIG` environment variable
5. the file given with `--config`

The file is plain Bash syntax:

```bash
# BCM GPIO number of every relay, in order. The first entry is relay 1.
RELAY_PINS=(17 10 22 23 24 25 8 7)

# 1 = the relay switches ON when the GPIO is driven LOW (most boards).
# 0 = the relay switches ON when the GPIO is driven HIGH.
ACTIVE_LOW=1

# Default pulse duration in seconds.
PULSE_SECONDS=1

# auto | gpiod | pinctrl | raspi-gpio | sysfs
BACKEND=auto

# libgpiod only: skip chip detection and use this chip.
#GPIO_CHIP=gpiochip0
```

Any number of relays is supported. A two-relay board on GPIO 5 and 6 is simply
`RELAY_PINS=(5 6)`.

Every setting can also be given as an environment variable of the same name,
which is convenient for a one-off command:

```bash
ACTIVE_LOW=0 gpiorelay.sh on 1
```

## How the GPIO is driven (backends)

The Raspberry Pi has had several generations of GPIO interfaces. The script
picks the best one that is present, in this order, and `gpiorelay.sh info`
shows which one is active.

| Backend | Tools | Where you find it | Notes |
|---|---|---|---|
| `gpiod` | `gpioset`, `gpioget`, `gpiodetect` | `apt install gpiod` on any distribution. Bookworm ships libgpiod 1.6, Trixie ships libgpiod 2.x. | The kernel's official interface (GPIO character device). Both command line syntaxes are supported. With libgpiod v2 the script uses `gpioset -t 0`, which sets the value and exits; the Pi keeps the pin state. |
| `pinctrl` | `pinctrl` | Package `raspi-utils`, installed by default on Raspberry Pi OS Bookworm and Trixie. Works on all models including the Pi 5. | Talks to the hardware registers directly. Used on its own, or for reading pins when only libgpiod v1 is installed. |
| `raspi-gpio` | `raspi-gpio` | Older Raspberry Pi OS releases (Bullseye and before). | Predecessor of `pinctrl`. |
| `sysfs` | none | `/sys/class/gpio`, only on kernels older than 6.6. | Deprecated. The script handles the dynamic numbering base (for example GPIO 17 being `gpio588`) that broke most old sysfs scripts. |

Why the extra care for reading pins: with libgpiod v1, `gpioget` reconfigures
the pin as an input in order to read it, which would drop the drive and switch
the relay. The script therefore never uses v1 `gpioget`. It reads through
`pinctrl` or `raspi-gpio` instead, and if neither exists it uses the level it
last wrote (cached in `/tmp/gpiorelay`, overridable with `GPIORELAY_STATE_DIR`)
and prints a warning. libgpiod v2 has `gpioget --as-is`, which reads without
touching the configuration, so on Trixie no workaround is needed.

## Wiring and pin mapping

The default mapping is for the widespread 8-channel relay HATs. Numbers are BCM
GPIO numbers, not physical header pins:

| Relay | GPIO (BCM) | Header pin |
|---|---|---|
| 1 | 17 | 11 |
| 2 | 10 | 19 |
| 3 | 22 | 15 |
| 4 | 23 | 16 |
| 5 | 24 | 18 |
| 6 | 25 | 22 |
| 7 | 8 | 24 |
| 8 | 7 | 26 |

These boards are active-low: the relay is energised when the GPIO is driven
low, and released when it is driven high. `init` therefore drives every pin
high. If your relays behave inverted (they click on at `init`), set
`ACTIVE_LOW=0`.

Note that GPIO 7, 8 and 10 are also the SPI0 chip-select and MOSI pins. Leave
SPI disabled in `raspi-config` when using a board on these pins.

## Switching relays off at boot

After a reboot the GPIO pins come up as inputs, so relays on an active-low
board can sit in an undefined state until the first command. Running `init`
at boot fixes that. `systemd/gpiorelay-init.service` does exactly this:

```bash
sudo make install-service          # or manually:
sudo cp systemd/gpiorelay-init.service /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now gpiorelay-init.service
```

The unit expects the script at `/usr/local/bin/gpiorelay.sh`, which is where
`make install` puts it.

## Scripting and automation

From cron (`crontab -e`), switching a relay on at 07:00 and off at 22:00:

```cron
0 7  * * * /usr/local/bin/gpiorelay.sh --quiet on 1
0 22 * * * /usr/local/bin/gpiorelay.sh --quiet off 1
```

From another shell script:

```bash
if gpiorelay.sh is-on 2; then
  echo "pump is running"
fi

# JSON for other tools
gpiorelay.sh --json status | jq '.[] | select(.state == "on") | .relay'
```

From Home Assistant, Node-RED or similar, call the script with `--quiet` and
check the exit code, or parse the `--json` output.

## Troubleshooting

**`error: no GPIO backend found`**  
None of the supported tools is installed. Run `sudo apt install gpiod` (any
distribution) or `sudo apt install raspi-utils` (Raspberry Pi OS).

**`Permission denied` or `Operation not permitted`**  
See [Permissions](#permissions). Run with `sudo` or join the `gpio` group.

**`Device or resource busy`**  
Another process holds the GPIO line. Typical causes are an old script that
exported the pin through sysfs (`echo 17 > /sys/class/gpio/unexport` releases
it), a `gpioset -z` daemon, or a kernel overlay (SPI, 1-Wire, an LED
overlay) that claimed the pin. `gpioinfo` shows who is using it.

**`warning: could not identify the Raspberry Pi GPIO chip`**  
The chip label was not one of the known ones. Run `gpiodetect`, find the
chip with the header pins (54 or 58 lines), and set `GPIO_CHIP=gpiochipN`
in the configuration.

**`warning: GPIO 17 level read from cache`**  
Only libgpiod v1 is installed, so the script cannot read the pin without
changing it. Install `raspi-utils` (for `pinctrl`) or upgrade to libgpiod v2
to get live values.

**Relays click on at `init` or behave inverted**  
Your board is active-high. Set `ACTIVE_LOW=0`.

Still stuck? Run `gpiorelay.sh -v info` and include its output when asking for
help.

## Migrating from version 1

All version 1 commands still work: `init`, `toggle N`, `onoff N` and
`readstatus N` behave the same and `readstatus` prints the same
`status=<level>` line. Differences to be aware of:

- The script no longer uses sysfs unless nothing else is available. If you
  previously ran `init` on an old kernel, unexport the pins once
  (`for p in 17 10 22 23 24 25 8 7; do echo $p > /sys/class/gpio/unexport; done`)
  so the new backends can claim them.
- Pin mapping, polarity and pulse duration are configurable instead of hard
  coded (see [Configuration](#configuration)).
- New commands: `on`, `off`, `pulse` with a duration, `status` for all relays,
  `is-on`, `list`, `info`, and `all` as a relay selector.
- Invalid input now exits with a non-zero code instead of printing a message
  and exiting with 0.

## Development and tests

The test suite runs on any Linux machine. It replaces the GPIO tools with
stubs that record what they were called with, so every backend and both
libgpiod command line syntaxes are exercised without hardware:

```bash
make test      # runs tests/run_tests.sh
make lint      # shellcheck
```

Both run in GitHub Actions on every push.
