# Changelog

## 2.0.0

Complete rewrite for current Raspberry Pi hardware and operating systems.

- Works on the Raspberry Pi 5 and on Raspberry Pi OS Bookworm and Trixie,
  where the sysfs GPIO interface used by version 1 no longer exists.
- GPIO access through libgpiod (v1 and v2 command line syntax), `pinctrl`
  (raspi-utils) and `raspi-gpio`, with sysfs as a last resort. The backend is
  detected automatically and can be forced with `--backend`.
- The GPIO chip is found by its label, so Pi 5 kernels that expose the header
  as `gpiochip4` or `gpiochip0` both work.
- Reading pins never reconfigures them (libgpiod v1 `gpioget` is avoided).
- New commands `on`, `off`, `pulse <relay> [seconds]`, `status` for all relays,
  `is-on`, `list`, `info`; `all` as relay selector; `--json`, `--quiet`,
  `--verbose` options.
- Relay pin mapping, polarity (`ACTIVE_LOW`) and pulse duration are
  configurable through `/etc/gpiorelay.conf`, `~/.config/gpiorelay.conf`,
  environment variables or `--config`.
- Proper exit codes, input validation and error messages with hints.
- `pulse` releases the relay when interrupted.
- systemd unit to switch all relays off at boot, Makefile installer, test suite
  with stubbed backends and a GitHub Actions workflow.
- Backwards compatible: `init`, `toggle N`, `onoff N` and `readstatus N` keep
  working and `readstatus` prints the same `status=<level>` output.

## 1.0

Original sysfs based script.
