#!/usr/bin/env bash
#
# Test suite for gpiorelay.sh.
#
# No Raspberry Pi is needed: the GPIO tools (gpiodetect/gpioset/gpioget for
# libgpiod v1 and v2, pinctrl, raspi-gpio) are replaced by small stubs that
# record the commands they receive and keep pin levels in a scratch directory.
# A fake sysfs tree exercises the legacy backend.
#
# shellcheck disable=SC2016,SC2088  # stub bodies are intentionally literal
set -Eeuo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SCRIPT="$HERE/../gpiorelay.sh"
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

PASS=0
FAIL=0

# ---------------------------------------------------------------------------
# Stub tools. Every stub logs "<tool> <args>" to $STUB_LOG and stores pin
# levels as files in $STUB_STATE/<pin>.
# ---------------------------------------------------------------------------
make_stub() {  # make_stub <dir> <name> <body>
  mkdir -p "$1"
  printf '#!/usr/bin/env bash\nset -eu\nprintf "%%s\\n" "%s $*" >>"$STUB_LOG"\n%s\n' "$2" "$3" >"$1/$2"
  chmod +x "$1/$2"
}

# --- libgpiod v2 ----------------------------------------------------------
make_stub "$WORK/gpiod2" gpiodetect '
[[ ${1:-} == --version ]] && { echo "gpiodetect (libgpiod) v2.1.3"; exit 0; }
echo "gpiochip0 [pinctrl-rp1] (54 lines)"
echo "gpiochip10 [gpio-brcmstb@107d508500] (32 lines)"'
make_stub "$WORK/gpiod2" gpioset '
chip=""; toggle=""
while [[ $# -gt 0 ]]; do
  case $1 in
    -c) chip=$2; shift 2 ;;
    -t) toggle=$2; shift 2 ;;
    -*) echo "gpioset: unknown option $1" >&2; exit 1 ;;
    *) break ;;
  esac
done
[[ $chip == gpiochip0 ]] || { echo "gpioset: wrong chip $chip" >&2; exit 1; }
[[ $toggle == 0 ]] || { echo "gpioset: v2 without -t 0 would block forever" >&2; exit 1; }
for spec in "$@"; do echo "${spec##*=}" >"$STUB_STATE/${spec%%=*}"; done'
make_stub "$WORK/gpiod2" gpioget '
chip=""; asis=0; numeric=0
while [[ $# -gt 0 ]]; do
  case $1 in
    -c) chip=$2; shift 2 ;;
    --as-is|-a) asis=1; shift ;;
    --numeric) numeric=1; shift ;;
    -*) echo "gpioget: unknown option $1" >&2; exit 1 ;;
    *) break ;;
  esac
done
[[ $chip == gpiochip0 ]] || { echo "gpioget: wrong chip $chip" >&2; exit 1; }
(( asis )) || { echo "gpioget: reading without --as-is turns the pin into an input!" >&2; exit 1; }
(( numeric )) || { echo "gpioget: expected --numeric" >&2; exit 1; }
cat "$STUB_STATE/$1" 2>/dev/null || echo 1'

# --- libgpiod v1 ----------------------------------------------------------
make_stub "$WORK/gpiod1" gpiodetect '
[[ ${1:-} == --version ]] && { echo "gpiodetect (libgpiod) v1.6.3"; exit 0; }
echo "gpiochip0 [pinctrl-bcm2711] (58 lines)"
echo "gpiochip1 [raspberrypi-exp-gpio] (8 lines)"'
make_stub "$WORK/gpiod1" gpioset '
[[ $1 == gpiochip0 ]] || { echo "gpioset: v1 expects the chip as first argument, got $1" >&2; exit 1; }
shift
for spec in "$@"; do echo "${spec##*=}" >"$STUB_STATE/${spec%%=*}"; done'
make_stub "$WORK/gpiod1" gpioget '
echo "gpioget: v1 gpioget must never be used to read an output" >&2; exit 1'

# --- pinctrl (raspi-utils) -------------------------------------------------
make_stub "$WORK/pinctrl" pinctrl '
case $1 in
  set)
    pin=$2; shift 2
    for a in "$@"; do
      case $a in dh) echo 1 >"$STUB_STATE/$pin" ;; dl) echo 0 >"$STUB_STATE/$pin" ;; op) ;; *) echo "pinctrl: bad arg $a" >&2; exit 1 ;; esac
    done ;;
  get)
    lvl=$(cat "$STUB_STATE/$2" 2>/dev/null || echo 1)
    [[ $lvl == 1 ]] && h=hi || h=lo
    echo "$2: op ${lvl/1/dh} pd | $h // GPIO$2 = output" ;;
  *) echo "pinctrl: bad command" >&2; exit 1 ;;
esac'

# --- raspi-gpio ------------------------------------------------------------
make_stub "$WORK/raspigpio" raspi-gpio '
case $1 in
  set)
    pin=$2; shift 2
    for a in "$@"; do
      case $a in dh) echo 1 >"$STUB_STATE/$pin" ;; dl) echo 0 >"$STUB_STATE/$pin" ;; op) ;; *) echo "raspi-gpio: bad arg $a" >&2; exit 1 ;; esac
    done ;;
  get)
    lvl=$(cat "$STUB_STATE/$2" 2>/dev/null || echo 1)
    echo "GPIO $2: level=$lvl fsel=1 func=OUTPUT" ;;
  *) echo "raspi-gpio: bad command" >&2; exit 1 ;;
esac'

# --- fake sysfs tree -------------------------------------------------------
# Emulates a kernel with a dynamic GPIO base (571) like the Pi 5 on 6.1.
make_sysfs() {
  local root=$1
  rm -rf "$root"; mkdir -p "$root/gpiochip571"
  echo pinctrl-rp1 >"$root/gpiochip571/label"
  echo 571 >"$root/gpiochip571/base"
  : >"$root/export"
  # A tiny "kernel" that creates the gpio directory on export, run in the background.
  (
    while [[ -e $root/export ]]; do
      if [[ -s $root/export ]]; then
        while read -r n; do
          [[ -n $n ]] || continue
          mkdir -p "$root/gpio$n"; echo in >"$root/gpio$n/direction"; echo 0 >"$root/gpio$n/value"
        done <"$root/export"
        : >"$root/export"
      fi
      sleep 0.02
    done
  ) &
  SYSFS_PID=$!
}

# ---------------------------------------------------------------------------
# Test helpers
# ---------------------------------------------------------------------------
setup() {  # setup <stub dirs...>
  export STUB_LOG="$WORK/log" STUB_STATE="$WORK/state"
  : >"$STUB_LOG"; rm -rf "$STUB_STATE"; mkdir -p "$STUB_STATE"
  local p=""
  for d in "$@"; do p="$WORK/$d:$p"; done
  export PATH="$p/usr/bin:/bin"
  export GPIORELAY_STATE_DIR="$WORK/cache" HOME="$WORK/home" GPIORELAY_SYSFS="$WORK/nosysfs"
  rm -rf "$GPIORELAY_STATE_DIR"; mkdir -p "$HOME"
  unset GPIORELAY_CONFIG
}

run() { OUT=$("$SCRIPT" "$@" 2>&1) && RC=0 || RC=$?; }

check() {  # check <description> <condition...>
  local desc=$1; shift
  if "$@"; then PASS=$((PASS + 1)); printf '  ok   %s\n' "$desc"
  else FAIL=$((FAIL + 1)); printf '  FAIL %s\n       output: %s\n' "$desc" "${OUT//$'\n'/ | }"; fi
}
eq()      { [[ $1 == "$2" ]]; }
has()     { [[ $1 == *"$2"* ]]; }
level()   { cat "$STUB_STATE/$1"; }
logged()  { grep -qF -- "$1" "$STUB_LOG"; }

# ---------------------------------------------------------------------------
# Tests
# ---------------------------------------------------------------------------
echo "libgpiod v2 (Pi 5 / Trixie style)"
setup gpiod2
run init;               check "init succeeds"                  eq "$RC" 0
check "init drives all 8 pins high (relays off)" eq "$(level 17)$(level 10)$(level 22)$(level 23)$(level 24)$(level 25)$(level 8)$(level 7)" 11111111
check "init uses one gpioset call with -c gpiochip0 -t 0" logged "gpioset -c gpiochip0 -t 0 17=1 10=1 22=1 23=1 24=1 25=1 8=1 7=1"
run on 1;               check "on 1 drives GPIO17 low"         eq "$(level 17)" 0
run status 1;           check "status 1 reports on"            has "$OUT" "relay 1: on  (GPIO 17 level 0)"
run --json status 1;    check "json status"                    eq "$OUT" '[{"relay":1,"gpio":17,"level":0,"state":"on"}]'
run is-on 1;            check "is-on exits 0 when on"          eq "$RC" 0
run off 1;              check "off 1 drives GPIO17 high"       eq "$(level 17)" 1
run is-on 1;            check "is-on exits 1 when off"         eq "$RC" 1
run toggle 2;           check "toggle 2 switches relay on"     eq "$(level 10)" 0
run toggle 2;           check "toggle 2 again switches off"    eq "$(level 10)" 1
check "reads use gpioget --as-is --numeric" logged "gpioget -c gpiochip0 --as-is --numeric 10"
run readstatus 2;       check "legacy readstatus output"       eq "$OUT" "status=1"
run on all;             check "on all"                         eq "$(level 17)$(level 7)" 00
run off 3 4;            check "off with several relays"        eq "$(level 22)$(level 23)" 11
run status;             check "status lists all relays"        eq "$(grep -c '^relay' <<<"$OUT")" 8
run pulse 5 0.1;        check "pulse ends with relay off"      eq "$(level 24)" 1
check "pulse switched the relay on first" logged "gpioset -c gpiochip0 -t 0 24=0"
run onoff 5;            check "onoff alias works"              eq "$RC" 0
run info;               check "info shows chip"                has "$OUT" "gpio chip   gpiochip0"
run on 9;               check "invalid relay number rejected"  eq "$RC" 1
run on abc;             check "non numeric relay rejected"     eq "$RC" 1
run bogus;              check "unknown command rejected"       eq "$RC" 1
run;                    check "no command -> usage + error"    eq "$RC" 1
run --bogus on 1;       check "unknown option rejected"        eq "$RC" 1
run pulse 1 0;          check "zero pulse duration rejected"   eq "$RC" 1
run pulse all;          check "pulse rejects 'all'"             eq "$RC" 1
run is-on all;          check "is-on rejects 'all'"             eq "$RC" 1

echo "libgpiod v1 (Pi 4 / Bookworm style) with pinctrl for reads"
setup gpiod1 pinctrl
run init;               check "init succeeds (v1 syntax)"      eq "$RC" 0
check "v1 gpioset syntax" logged "gpioset gpiochip0 17=1 10=1 22=1 23=1 24=1 25=1 8=1 7=1"
run toggle 1;           check "toggle reads via pinctrl"       logged "pinctrl get 17"
check "toggle result"   eq "$(level 17)" 0
check "v1 gpioget never called" bash -c '! grep -q "^gpioget" "$STUB_LOG"'
run status 1;           check "status via pinctrl"             has "$OUT" "relay 1: on"

echo "libgpiod v1 without pinctrl: cache fallback"
setup gpiod1
run status 1;           check "no cache yet -> error"          eq "$RC" 2
run init;               check "init writes the cache"          eq "$(cat "$GPIORELAY_STATE_DIR/gpio17")" 1
run toggle 1;           check "toggle works from cache"        eq "$(level 17)" 0
check "cache warning shown" has "$OUT" "read from cache"

echo "pinctrl backend"
setup pinctrl
run init;               check "init via pinctrl"               logged "pinctrl set 17 op dh"
run on 7;               check "on via pinctrl"                 logged "pinctrl set 8 op dl"
run status 7;           check "status via pinctrl"             has "$OUT" "relay 7: on"
run info;               check "backend auto-detected"          has "$OUT" "backend     pinctrl"

echo "raspi-gpio backend"
setup raspigpio
run init;               check "init via raspi-gpio"            logged "raspi-gpio set 7 op dh"
run toggle 8;           check "toggle via raspi-gpio"          eq "$(level 7)" 0
run status 8;           check "status via raspi-gpio"          has "$OUT" "relay 8: on"

echo "backend priority and forcing"
setup gpiod2 pinctrl raspigpio
run info;               check "gpiod preferred when available" has "$OUT" "backend     gpiod"
run -b pinctrl info;    check "--backend pinctrl"              has "$OUT" "backend     pinctrl"
run --backend=raspi-gpio info; check "--backend=raspi-gpio"    has "$OUT" "backend     raspi-gpio"
run -b nope info;       check "unknown backend rejected"       eq "$RC" 1
setup
run init;               check "no backend at all -> exit 2"    eq "$RC" 2

echo "sysfs backend (legacy kernels, dynamic base)"
setup
make_sysfs "$WORK/sysfs"
export GPIORELAY_SYSFS="$WORK/sysfs"
run init;               check "init via sysfs"                 eq "$RC" 0
check "pin exported with base offset (571+17)" test -d "$WORK/sysfs/gpio588"
check "direction set to output"  eq "$(cat "$WORK/sysfs/gpio588/direction")" high
check "value high"               eq "$(cat "$WORK/sysfs/gpio588/value")" 1
run on 1;               check "on via sysfs"                   eq "$(cat "$WORK/sysfs/gpio588/value")" 0
run status 1;           check "status via sysfs"               has "$OUT" "relay 1: on"
run toggle 1;           check "toggle via sysfs"               eq "$(cat "$WORK/sysfs/gpio588/value")" 1
rm -f "$WORK/sysfs/export"; kill "$SYSFS_PID" 2>/dev/null || true; wait "$SYSFS_PID" 2>/dev/null || true

echo "configuration"
setup gpiod2
cat >"$WORK/custom.conf" <<'CONF'
RELAY_PINS=(5 6)
ACTIVE_LOW=0
PULSE_SECONDS=0.05
CONF
run -c "$WORK/custom.conf" list;   check "config changes mapping"  has "$OUT" "    2     6"
check "active-low from config"     has "$OUT" "active-low: no"
run -c "$WORK/custom.conf" init;   check "active-high init drives low" eq "$(level 5)$(level 6)" 00
run -c "$WORK/custom.conf" on 1;   check "active-high on drives high"  eq "$(level 5)" 1
run -c "$WORK/custom.conf" on 3;   check "relay range follows config"  eq "$RC" 1
mkdir -p "$HOME/.config"; cp "$WORK/custom.conf" "$HOME/.config/gpiorelay.conf"
run list;                          check "~/.config/gpiorelay.conf is read" has "$OUT" "active-low: no"
rm "$HOME/.config/gpiorelay.conf"
GPIORELAY_CONFIG="$WORK/custom.conf" run list; check "GPIORELAY_CONFIG is read" has "$OUT" "active-low: no"
run -c "$WORK/missing.conf" list;  check "missing --config file rejected" eq "$RC" 1
printf 'RELAY_PINS=(x)\n' >"$WORK/bad.conf"
run -c "$WORK/bad.conf" list;      check "invalid pin in config rejected" eq "$RC" 1

echo
printf '%d passed, %d failed\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
