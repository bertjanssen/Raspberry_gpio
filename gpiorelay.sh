#!/usr/bin/env bash
#
# gpiorelay.sh - control relay boards wired to Raspberry Pi GPIO pins.
#
# Works on every Raspberry Pi model (Zero .. Pi 5) and on current Raspberry Pi
# OS releases (Bullseye, Bookworm, Trixie).  The legacy sysfs interface
# (/sys/class/gpio) has been removed from recent kernels, so this script talks
# to the GPIO character device through libgpiod (v1 or v2), falls back to the
# Raspberry Pi "pinctrl"/"raspi-gpio" utilities and only uses sysfs as a last
# resort on old systems.
#
# Author: Bert Janssen <bert@firezone.org>
#
set -Eeuo pipefail

readonly VERSION="2.0.0"
readonly SCRIPT_NAME="${0##*/}"

# ---------------------------------------------------------------------------
# Defaults - override them in a config file (see gpiorelay.conf.example) or
# with environment variables of the same name.
# ---------------------------------------------------------------------------

# BCM GPIO number for every relay. Index 0 is relay 1, index 1 is relay 2, ...
RELAY_PINS=(17 10 22 23 24 25 8 7)

# Most relay boards are "active low": driving the GPIO low energises the relay.
# Set to 0 for boards that switch on with a high level.
ACTIVE_LOW="${ACTIVE_LOW:-1}"

# Default duration (seconds, fractions allowed) for the "pulse" command.
PULSE_SECONDS="${PULSE_SECONDS:-1}"

# Backend: auto | gpiod | pinctrl | raspi-gpio | sysfs
BACKEND="${BACKEND:-auto}"

# Explicit GPIO chip for libgpiod (e.g. gpiochip0). Empty = detect it.
GPIO_CHIP="${GPIO_CHIP:-}"

# Where the last written level is cached. Only consulted when no backend can
# read a pin without reconfiguring it (libgpiod v1 without pinctrl/raspi-gpio).
STATE_DIR="${GPIORELAY_STATE_DIR:-/tmp/gpiorelay}"

# Root of the sysfs GPIO tree (overridable for tests).
SYSFS_GPIO="${GPIORELAY_SYSFS:-/sys/class/gpio}"

# ---------------------------------------------------------------------------
# Output helpers
# ---------------------------------------------------------------------------
QUIET=0
VERBOSE=0
JSON=0

if [[ -t 2 ]]; then
  C_RED=$'\033[31m' C_YEL=$'\033[33m' C_DIM=$'\033[2m' C_RST=$'\033[0m'
else
  C_RED='' C_YEL='' C_DIM='' C_RST=''
fi

log()   { (( QUIET )) || printf '%s\n' "$*"; }
debug() { (( VERBOSE )) && printf '%s%s%s\n' "$C_DIM" "$*" "$C_RST" >&2 || true; }
warn()  { printf '%swarning:%s %s\n' "$C_YEL" "$C_RST" "$*" >&2; }
die()   { printf '%serror:%s %s\n' "$C_RED" "$C_RST" "$1" >&2; exit "${2:-1}"; }

usage() {
  cat <<EOF
Usage: $SCRIPT_NAME [options] <command> [relay ...]

Control relays connected to Raspberry Pi GPIO pins.

Commands:
  init                     Configure every relay pin as output and switch all relays off
  on <relay|all> ...       Switch relay(s) on
  off <relay|all> ...      Switch relay(s) off
  toggle <relay|all> ...   Toggle relay(s)
  pulse <relay> [seconds]  Switch a relay on for a while (default ${PULSE_SECONDS}s), then off
  onoff <relay> [seconds]  Alias for "pulse" (kept for backwards compatibility)
  status [relay|all] ...   Show the state of relay(s) (default: all)
  readstatus <relay>       Print "status=<gpio level>" (legacy output format)
  is-on <relay>            Exit 0 when the relay is on, 1 when it is off
  list                     Show the relay -> GPIO mapping
  info                     Show board, backend and chip detection results
  help                     Show this help
  version                  Show the version

Options:
  -b, --backend <name>     Force a backend: auto, gpiod, pinctrl, raspi-gpio, sysfs
  -c, --config <file>      Load an extra configuration file
  -j, --json               Machine readable output for status/list/info
  -q, --quiet              Only print errors
  -v, --verbose            Print what is being executed
  -h, --help               Show this help
  -V, --version            Show the version

Configuration files are read from (later files override earlier ones):
  <script dir>/gpiorelay.conf, /etc/gpiorelay.conf, ~/.config/gpiorelay.conf,
  \$GPIORELAY_CONFIG and finally --config.

Examples:
  $SCRIPT_NAME init
  $SCRIPT_NAME on 1
  $SCRIPT_NAME toggle 3
  $SCRIPT_NAME pulse 2 0.5
  $SCRIPT_NAME status
  $SCRIPT_NAME --json status 1 2
EOF
}

# ---------------------------------------------------------------------------
# Configuration
# ---------------------------------------------------------------------------
load_config_file() {
  local file=$1
  [[ -f $file ]] || return 0
  debug "loading config $file"
  # shellcheck disable=SC1090
  source "$file" || die "failed to load config file $file"
}

load_config() {
  local script_dir
  script_dir=$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)
  load_config_file "$script_dir/gpiorelay.conf"
  load_config_file "/etc/gpiorelay.conf"
  load_config_file "${XDG_CONFIG_HOME:-$HOME/.config}/gpiorelay.conf"
  [[ -n ${GPIORELAY_CONFIG:-} ]] && load_config_file "$GPIORELAY_CONFIG"
  return 0
}

validate_config() {
  (( ${#RELAY_PINS[@]} > 0 )) || die "RELAY_PINS is empty"
  local pin
  for pin in "${RELAY_PINS[@]}"; do
    [[ $pin =~ ^[0-9]+$ ]] || die "invalid GPIO number in RELAY_PINS: '$pin'"
  done
  [[ $ACTIVE_LOW == 0 || $ACTIVE_LOW == 1 ]] || die "ACTIVE_LOW must be 0 or 1"
  is_duration "$PULSE_SECONDS" || die "PULSE_SECONDS must be a positive number"
  case $BACKEND in
    auto|gpiod|pinctrl|raspi-gpio|sysfs) ;;
    *) die "unknown backend '$BACKEND' (use auto, gpiod, pinctrl, raspi-gpio or sysfs)" ;;
  esac
}

# ---------------------------------------------------------------------------
# Small helpers
# ---------------------------------------------------------------------------
relay_count() { echo "${#RELAY_PINS[@]}"; }

is_duration() { [[ $1 =~ ^[0-9]+([.][0-9]+)?$ ]] && [[ $1 != 0 && $1 != 0.0 ]]; }

# relay number -> GPIO number
relay_pin() { echo "${RELAY_PINS[$(( $1 - 1 ))]}"; }

# relay state (on/off) -> GPIO level (0/1)
state_to_level() {
  case $1 in
    on)  (( ACTIVE_LOW )) && echo 0 || echo 1 ;;
    off) (( ACTIVE_LOW )) && echo 1 || echo 0 ;;
    *)   die "internal error: unknown state '$1'" ;;
  esac
}

# GPIO level (0/1) -> relay state (on/off)
level_to_state() {
  if (( ACTIVE_LOW )); then
    [[ $1 == 0 ]] && echo on || echo off
  else
    [[ $1 == 1 ]] && echo on || echo off
  fi
}

# Expand "all" / relay numbers into a validated list of relay numbers.
resolve_relays() {
  local arg out=() n
  (( $# > 0 )) || die "no relay number given (1-$(relay_count) or 'all')"
  for arg in "$@"; do
    if [[ $arg == all ]]; then
      for (( n = 1; n <= $(relay_count); n++ )); do out+=("$n"); done
    elif [[ $arg =~ ^[0-9]+$ ]] && (( arg >= 1 && arg <= $(relay_count) )); then
      out+=("$arg")
    else
      die "invalid relay '$arg': choose a relay number 1-$(relay_count) or 'all'"
    fi
  done
  printf '%s\n' "${out[@]}"
}

# Like resolve_relays but accepts exactly one relay number (no "all").
resolve_one_relay() {
  local n
  n=$(resolve_relays "$1") || exit $?
  [[ $n == *$'\n'* ]] && die "this command takes a single relay number, not 'all'"
  echo "$n"
}

board_model() {
  local model=""
  [[ -r /proc/device-tree/model ]] && model=$(tr -d '\0' </proc/device-tree/model)
  echo "${model:-unknown}"
}

permission_hint() {
  cat >&2 <<EOF
hint: GPIO access was refused. Run the command as root (sudo) or add your user
      to the gpio group:  sudo usermod -aG gpio \$USER   (then log in again)
EOF
}

# Run a backend command; on failure show its output and a hint.
run_tool() {
  local out rc=0
  debug "+ $*"
  out=$("$@" 2>&1) || rc=$?
  if (( rc != 0 )); then
    printf '%s\n' "$out" >&2
    case $out in
      *"ermission denied"*|*"Operation not permitted"*) permission_hint ;;
      *"busy"*|*"Busy"*)
        printf 'hint: another process (or a sysfs export) holds this GPIO line.\n' >&2 ;;
    esac
    return "$rc"
  fi
  printf '%s' "$out"
}

# ---------------------------------------------------------------------------
# State cache (last resort when a backend cannot read back a pin)
# ---------------------------------------------------------------------------
cache_write() {
  local pin=$1 level=$2
  { mkdir -p "$STATE_DIR" && printf '%s\n' "$level" >"$STATE_DIR/gpio$pin"; } 2>/dev/null || true
}

cache_read() {
  local pin=$1
  local file="$STATE_DIR/gpio$pin"
  [[ -r $file ]] || return 1
  tr -d '[:space:]' <"$file"
}

# ---------------------------------------------------------------------------
# Backend: libgpiod (gpioset / gpioget / gpiodetect), v1 and v2 CLI syntax
# ---------------------------------------------------------------------------
GPIOD_MAJOR=""

gpiod_version() {
  [[ -n $GPIOD_MAJOR ]] && return 0
  local ver
  ver=$(gpiodetect --version 2>/dev/null | head -n1 || true)
  if [[ $ver =~ v([0-9]+)\.([0-9]+) ]]; then
    GPIOD_MAJOR=${BASH_REMATCH[1]}
  else
    # Older/odd builds: v2 understands --chip, v1 does not.
    if grep -q -- '--chip' < <(gpioget --help 2>&1); then GPIOD_MAJOR=2; else GPIOD_MAJOR=1; fi
  fi
  debug "libgpiod major version: $GPIOD_MAJOR"
}

# Find the chip that carries the 40-pin header. The label depends on the SoC:
#   pinctrl-bcm2835  Pi 1/2/3/Zero     pinctrl-bcm2711  Pi 4/400/CM4
#   pinctrl-rp1      Pi 5/500/CM5 (gpiochip4 on kernel 6.1, gpiochip0 on 6.6+)
gpiod_chip() {
  if [[ -z $GPIO_CHIP ]]; then
    local line
    while IFS= read -r line; do
      if [[ $line =~ ^(gpiochip[0-9]+)\ \[(pinctrl-(rp1|bcm27[0-9]+|bcm28[0-9]+))\] ]]; then
        GPIO_CHIP=${BASH_REMATCH[1]}
        debug "detected GPIO chip $GPIO_CHIP (${BASH_REMATCH[2]})"
        break
      fi
    done < <(gpiodetect 2>/dev/null || true)
    if [[ -z $GPIO_CHIP ]]; then
      GPIO_CHIP=gpiochip0
      warn "could not identify the Raspberry Pi GPIO chip, assuming $GPIO_CHIP (set GPIO_CHIP to override)"
    fi
  fi
  echo "$GPIO_CHIP"
}

# gpiod_set <pin=level> ...
gpiod_set() {
  local chip
  chip=$(gpiod_chip)
  gpiod_version
  if (( GPIOD_MAJOR >= 2 )); then
    # libgpiod v2 keeps the line requested until the process exits; "-t 0"
    # sets the value and exits immediately. The Pi keeps the pin state.
    run_tool gpioset -c "$chip" -t 0 "$@"
  else
    run_tool gpioset "$chip" "$@"
  fi
}

# gpiod_get <pin> -> prints the level or returns 1 when not possible
gpiod_get() {
  local chip pin=$1 out
  gpiod_version
  (( GPIOD_MAJOR >= 2 )) || return 1
  chip=$(gpiod_chip)
  # --as-is keeps the line configured as output while reading its level.
  out=$(run_tool gpioget -c "$chip" --as-is --numeric "$pin") || return 1
  [[ $out =~ ^[01]$ ]] || { warn "unexpected gpioget output: $out"; return 1; }
  echo "$out"
}

# ---------------------------------------------------------------------------
# Backend: pinctrl (raspi-utils, Raspberry Pi OS Bookworm/Trixie, all models)
# ---------------------------------------------------------------------------
pinctrl_set() {
  local pin=$1 level=$2 drive=dl
  [[ $level == 1 ]] && drive=dh
  run_tool pinctrl set "$pin" op "$drive" >/dev/null
}

pinctrl_get() {
  local pin=$1 out
  out=$(run_tool pinctrl get "$pin") || return 1
  # e.g. "17: op dh pd | hi // GPIO17 = output"
  if [[ $out =~ \|[[:space:]]*(hi|lo) ]]; then
    [[ ${BASH_REMATCH[1]} == hi ]] && echo 1 || echo 0
  else
    warn "unexpected pinctrl output: $out"; return 1
  fi
}

# ---------------------------------------------------------------------------
# Backend: raspi-gpio (older Raspberry Pi OS releases)
# ---------------------------------------------------------------------------
raspigpio_set() {
  local pin=$1 level=$2 drive=dl
  [[ $level == 1 ]] && drive=dh
  run_tool raspi-gpio set "$pin" op "$drive" >/dev/null
}

raspigpio_get() {
  local pin=$1 out
  out=$(run_tool raspi-gpio get "$pin") || return 1
  # e.g. "GPIO 17: level=1 fsel=1 func=OUTPUT"
  if [[ $out =~ level=([01]) ]]; then
    echo "${BASH_REMATCH[1]}"
  else
    warn "unexpected raspi-gpio output: $out"; return 1
  fi
}

# ---------------------------------------------------------------------------
# Backend: sysfs (deprecated, only on old kernels)
# ---------------------------------------------------------------------------
SYSFS_BASE=""

# Newer kernels number sysfs GPIOs from a dynamic base (e.g. 512 or 571), so the
# header pin N is exported as base+N. Detect the base from the chip label.
sysfs_base() {
  [[ -n $SYSFS_BASE ]] && { echo "$SYSFS_BASE"; return; }
  local chip label
  for chip in "$SYSFS_GPIO"/gpiochip*/; do
    [[ -r $chip/label ]] || continue
    label=$(<"$chip/label")
    if [[ $label =~ ^pinctrl-(rp1|bcm27|bcm28) ]] && [[ -r $chip/base ]]; then
      SYSFS_BASE=$(<"$chip/base")
      debug "sysfs base $SYSFS_BASE from $chip ($label)"
      break
    fi
  done
  SYSFS_BASE=${SYSFS_BASE:-0}
  echo "$SYSFS_BASE"
}

sysfs_pin_dir() { echo "$SYSFS_GPIO/gpio$(( $(sysfs_base) + $1 ))"; }

sysfs_export() {
  local pin=$1 dir n i
  dir=$(sysfs_pin_dir "$pin")
  n=$(( $(sysfs_base) + pin ))
  if [[ ! -d $dir ]]; then
    debug "exporting sysfs gpio $n"
    echo "$n" >"$SYSFS_GPIO/export" 2>/dev/null || { permission_hint; die "cannot export GPIO $pin via sysfs" 2; }
    # udev applies group permissions asynchronously after the export.
    for (( i = 0; i < 20; i++ )); do
      [[ -w $dir/direction ]] && break
      sleep 0.05
    done
  fi
  echo "$dir"
}

sysfs_set() {
  local pin=$1 level=$2 dir
  dir=$(sysfs_export "$pin")
  if [[ $(<"$dir/direction") != out ]]; then
    # "high"/"low" sets direction and initial value atomically (no glitch).
    { [[ $level == 1 ]] && echo high || echo low; } >"$dir/direction" 2>/dev/null \
      || { permission_hint; die "cannot configure GPIO $pin as output via sysfs" 2; }
  fi
  echo "$level" >"$dir/value" 2>/dev/null \
    || { permission_hint; die "cannot write GPIO $pin via sysfs" 2; }
}

sysfs_get() {
  local pin=$1 dir
  dir=$(sysfs_export "$pin")
  tr -d '[:space:]' <"$dir/value"
}

# ---------------------------------------------------------------------------
# Backend selection and dispatch
# ---------------------------------------------------------------------------
have() { command -v "$1" >/dev/null 2>&1; }

detect_backend() {
  if [[ $BACKEND == auto ]]; then
    if have gpioset && have gpiodetect; then BACKEND=gpiod
    elif have pinctrl; then BACKEND=pinctrl
    elif have raspi-gpio; then BACKEND=raspi-gpio
    elif [[ -w $SYSFS_GPIO/export ]]; then BACKEND=sysfs
    else
      die "no GPIO backend found. Install libgpiod tools (sudo apt install gpiod) or raspi-utils." 2
    fi
    debug "auto-selected backend: $BACKEND"
  else
    case $BACKEND in
      gpiod)      { have gpioset && have gpiodetect; } || die "backend gpiod requested but gpioset/gpiodetect not installed (sudo apt install gpiod)" 2 ;;
      pinctrl)    have pinctrl || die "backend pinctrl requested but pinctrl not installed (sudo apt install raspi-utils)" 2 ;;
      raspi-gpio) have raspi-gpio || die "backend raspi-gpio requested but raspi-gpio not installed" 2 ;;
      sysfs)      [[ -e $SYSFS_GPIO/export ]] || die "backend sysfs requested but $SYSFS_GPIO is not available on this kernel" 2 ;;
    esac
  fi
}

# set_levels <pin=level> ...  (writes several pins in one go where possible)
set_levels() {
  local spec pin level
  case $BACKEND in
    gpiod)
      gpiod_set "$@" >/dev/null || die "failed to set GPIO via libgpiod" 2 ;;
    pinctrl|raspi-gpio|sysfs)
      for spec in "$@"; do
        pin=${spec%%=*}; level=${spec##*=}
        case $BACKEND in
          pinctrl)    pinctrl_set "$pin" "$level"   || die "failed to set GPIO $pin via pinctrl" 2 ;;
          raspi-gpio) raspigpio_set "$pin" "$level" || die "failed to set GPIO $pin via raspi-gpio" 2 ;;
          sysfs)      sysfs_set "$pin" "$level" ;;
        esac
      done ;;
  esac
  for spec in "$@"; do
    cache_write "${spec%%=*}" "${spec##*=}"
  done
}

# get_level <pin> -> prints 0/1
get_level() {
  local pin=$1 level=""
  case $BACKEND in
    gpiod)
      level=$(gpiod_get "$pin") && { echo "$level"; return; }
      # libgpiod v1 cannot read an output line without turning it into an
      # input (which would switch the relay), so try the Pi native tools.
      if have pinctrl; then
        pinctrl_get "$pin" && return
      elif have raspi-gpio; then
        raspigpio_get "$pin" && return
      fi
      if level=$(cache_read "$pin"); then
        warn "GPIO $pin level read from cache ($STATE_DIR); install raspi-utils or libgpiod v2 for live values"
        echo "$level"; return
      fi
      die "cannot read GPIO $pin: libgpiod v1 cannot read outputs safely and no pinctrl/raspi-gpio found. Run '$SCRIPT_NAME init' first or install raspi-utils." 2 ;;
    pinctrl)    pinctrl_get "$pin"   || die "failed to read GPIO $pin via pinctrl" 2 ;;
    raspi-gpio) raspigpio_get "$pin" || die "failed to read GPIO $pin via raspi-gpio" 2 ;;
    sysfs)      sysfs_get "$pin" ;;
  esac
}

# ---------------------------------------------------------------------------
# Commands
# ---------------------------------------------------------------------------
cmd_init() {
  local specs=() pin level
  level=$(state_to_level off)
  for pin in "${RELAY_PINS[@]}"; do specs+=("$pin=$level"); done
  log "initialising ${#RELAY_PINS[@]} relay pins (${RELAY_PINS[*]}) as output, all relays off (backend: $BACKEND)"
  set_levels "${specs[@]}"
  log "done"
}

# cmd_switch <on|off> <relay ...>
cmd_switch() {
  local state=$1; shift
  local relays specs=() n pin level
  relays=$(resolve_relays "$@") || exit $?
  mapfile -t relays <<<"$relays"
  level=$(state_to_level "$state")
  for n in "${relays[@]}"; do
    pin=$(relay_pin "$n")
    specs+=("$pin=$level")
    log "relay $n (GPIO $pin): $state"
  done
  set_levels "${specs[@]}"
}

cmd_toggle() {
  local relays n pin level new state
  relays=$(resolve_relays "$@") || exit $?
  mapfile -t relays <<<"$relays"
  for n in "${relays[@]}"; do
    pin=$(relay_pin "$n")
    level=$(get_level "$pin")
    new=$(( 1 - level ))
    state=$(level_to_state "$new")
    log "relay $n (GPIO $pin): $(level_to_state "$level") -> $state"
    set_levels "$pin=$new"
  done
}

cmd_pulse() {
  (( $# >= 1 && $# <= 2 )) || die "usage: $SCRIPT_NAME pulse <relay> [seconds]"
  local n pin seconds=${2:-$PULSE_SECONDS}
  n=$(resolve_one_relay "$1") || exit $?
  is_duration "$seconds" || die "invalid duration '$seconds'"
  pin=$(relay_pin "$n")
  log "relay $n (GPIO $pin): on for ${seconds}s"
  # Make sure the relay is released again even when we get interrupted.
  trap 'set_levels "$pin=$(state_to_level off)"; trap - INT TERM; exit 130' INT TERM
  set_levels "$pin=$(state_to_level on)"
  sleep "$seconds"
  set_levels "$pin=$(state_to_level off)"
  trap - INT TERM
  log "relay $n (GPIO $pin): off"
}

cmd_status() {
  local relays n pin level state first=1
  (( $# > 0 )) || set -- all
  relays=$(resolve_relays "$@") || exit $?
  mapfile -t relays <<<"$relays"
  (( JSON )) && printf '['
  for n in "${relays[@]}"; do
    pin=$(relay_pin "$n")
    level=$(get_level "$pin")
    state=$(level_to_state "$level")
    if (( JSON )); then
      (( first )) || printf ','
      printf '{"relay":%d,"gpio":%d,"level":%d,"state":"%s"}' "$n" "$pin" "$level" "$state"
      first=0
    else
      printf 'relay %d: %-3s (GPIO %d level %d)\n' "$n" "$state" "$pin" "$level"
    fi
  done
  (( JSON )) && printf ']\n'
  return 0
}

# Legacy output: exactly what version 1 printed.
cmd_readstatus() {
  (( $# == 1 )) || die "usage: $SCRIPT_NAME readstatus <relay>"
  local n pin
  n=$(resolve_one_relay "$1") || exit $?
  pin=$(relay_pin "$n")
  echo "status=$(get_level "$pin")"
}

cmd_is_on() {
  (( $# == 1 )) || die "usage: $SCRIPT_NAME is-on <relay>"
  local n pin
  n=$(resolve_one_relay "$1") || exit $?
  pin=$(relay_pin "$n")
  [[ $(level_to_state "$(get_level "$pin")") == on ]]
}

cmd_list() {
  local n first=1
  if (( JSON )); then
    printf '['
    for (( n = 1; n <= $(relay_count); n++ )); do
      (( first )) || printf ','
      printf '{"relay":%d,"gpio":%d}' "$n" "$(relay_pin "$n")"
      first=0
    done
    printf ']\n'
  else
    printf 'relay  gpio\n'
    for (( n = 1; n <= $(relay_count); n++ )); do
      printf '%5d  %4d\n' "$n" "$(relay_pin "$n")"
    done
    printf 'active-low: %s\n' "$([[ $ACTIVE_LOW == 1 ]] && echo yes || echo no)"
  fi
}

cmd_info() {
  local model chip="-" gpiod="-"
  model=$(board_model)
  if [[ $BACKEND == gpiod ]]; then
    chip=$(gpiod_chip); gpiod_version; gpiod="v$GPIOD_MAJOR"
  fi
  if (( JSON )); then
    printf '{"version":"%s","board":"%s","backend":"%s","gpio_chip":"%s","libgpiod":"%s","active_low":%s,"pins":[%s]}\n' \
      "$VERSION" "$model" "$BACKEND" "$chip" "$gpiod" "$ACTIVE_LOW" "$(IFS=,; echo "${RELAY_PINS[*]}")"
  else
    printf 'gpiorelay   %s\n' "$VERSION"
    printf 'board       %s\n' "$model"
    printf 'backend     %s\n' "$BACKEND"
    printf 'gpio chip   %s\n' "$chip"
    printf 'libgpiod    %s\n' "$gpiod"
    printf 'relay pins  %s\n' "${RELAY_PINS[*]}"
    printf 'active-low  %s\n' "$([[ $ACTIVE_LOW == 1 ]] && echo yes || echo no)"
    printf 'sysfs gpio  %s\n' "$([[ -e $SYSFS_GPIO/export ]] && echo available || echo "not available")"
  fi
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
main() {
  load_config

  local extra_config=""
  while (( $# > 0 )); do
    case $1 in
      -b|--backend) [[ -n ${2:-} ]] || die "--backend needs a value"; BACKEND=$2; shift 2 ;;
      --backend=*)  BACKEND=${1#*=}; shift ;;
      -c|--config)  [[ -n ${2:-} ]] || die "--config needs a value"; extra_config=$2; shift 2 ;;
      --config=*)   extra_config=${1#*=}; shift ;;
      -j|--json)    JSON=1; shift ;;
      -q|--quiet)   QUIET=1; shift ;;
      -v|--verbose) VERBOSE=1; shift ;;
      -h|--help)    usage; exit 0 ;;
      -V|--version) echo "$SCRIPT_NAME $VERSION"; exit 0 ;;
      --)           shift; break ;;
      -*)           die "unknown option '$1' (see --help)" ;;
      *)            break ;;
    esac
  done

  if [[ -n $extra_config ]]; then
    [[ -f $extra_config ]] || die "config file not found: $extra_config"
    load_config_file "$extra_config"
  fi
  validate_config

  (( $# > 0 )) || { usage >&2; die "no command specified" ; }
  local command=$1; shift

  case $command in
    help)    usage; exit 0 ;;
    version) echo "$SCRIPT_NAME $VERSION"; exit 0 ;;
    list)    cmd_list; exit 0 ;;
  esac

  detect_backend

  case $command in
    init)        cmd_init ;;
    on)          cmd_switch on "$@" ;;
    off)         cmd_switch off "$@" ;;
    toggle)      cmd_toggle "$@" ;;
    pulse|onoff) cmd_pulse "$@" ;;
    status)      cmd_status "$@" ;;
    readstatus)  cmd_readstatus "$@" ;;
    is-on)       cmd_is_on "$@" ;;
    info)        cmd_info ;;
    *)           die "unknown command '$command' (see --help)" ;;
  esac
}

main "$@"
