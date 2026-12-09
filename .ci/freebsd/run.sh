#!/usr/bin/env bash
# FreeBSD build and headless run check for scroll. Runs inside a disposable FreeBSD
# build machine as an unprivileged user with passwordless sudo (packages only).
#
#   SRC  the scroll checkout (required)
#   OUT  where logs and screenshots go (default: $PWD/freebsd-out)
#
# 1. packages, 2. the build (bundled wlroots, warnings are errors), 3. a headless run
# (wlroots headless backend, pixman renderer): a virtual output created at runtime,
# foot clients, scrollmsg -t get_tree, a grim screenshot, wayvnc, and a window
# open/close loop with output hotplugs under gdb, 4. a multi-output desktop
# configuration (scroll -C, then a start). Any build failure, start failure or
# fatal signal fails the job.
set -u
SRC=${SRC:?SRC must name the scroll checkout}
OUT=${OUT:-$PWD/freebsd-out}
HERE=$SRC/.ci/freebsd
LOOP_SECONDS=${LOOP_SECONDS:-180}
mkdir -p "$OUT"
export LANG=C.UTF-8 LC_ALL=C.UTF-8
FAILED=0
RESULTS=()
res() { RESULTS+=("$1 | $2 | $3"); printf '::result:: %s | %s | %s\n' "$1" "$2" "$3"; }
fail() { res "$1" FAIL "$2"; FAILED=1; }
section() { printf '\n===== %s =====\n' "$1"; }

section environment
uname -a
sysctl -n hw.ncpu hw.physmem
res environment "$(freebsd-version -u), $(sysctl -n hw.ncpu) vCPU" "$(cc --version | head -1)"

section packages
# The ports tree's "latest" branch: scroll needs wayland-protocols >= 1.48. Downloads are kept on the persistent cache disk.
sudo mkdir -p /usr/local/etc/pkg/repos /cache/pkg
sed 's/quarterly/latest/g' /etc/pkg/FreeBSD.conf | sudo tee /usr/local/etc/pkg/repos/FreeBSD.conf > /dev/null
PK=(sudo env ASSUME_ALWAYS_YES=yes PKG_CACHEDIR=/cache/pkg pkg)
PKGS=(meson ninja pkgconf basu json-c libevdev pcre2 cairo pango gdk-pixbuf2 lcms2 wayland wayland-protocols
  libxkbcommon libxcb evdev-proto libepoll-shim libudev-devd libdrm mesa-libs libdisplay-info libliftoff seatd
  libinput libX11 pixman xcb-util-wm xcb-util-errors xcb-util-renderutil xwayland hwdata lua54 readline
  swaybg foot grim wayvnc xkeyboard-config dejavu gdb jq)
if ! "${PK[@]}" install -y "${PKGS[@]}" > "$OUT/pkg-install.log" 2>&1; then
  tail -20 "$OUT/pkg-install.log"
  fail packages "pkg install failed"
  exit 1
fi
for p in wayland wayland-protocols libinput mesa-libs lua54 foot wayvnc; do printf '%-18s %s\n' "$p" "$(pkg query '%v' "$p")"; done
res packages ok "${#PKGS[@]} packages"

section build
B=/tmp/scroll-build
cd "$SRC" || exit 2
git log -1 --format='%H %s'
start=$SECONDS
if ! meson setup "$B" -Dbuildtype=debugoptimized -Dsd-bus-provider=basu -Dtray=enabled -Dman-pages=disabled > "$OUT/meson-setup.log" 2>&1; then
  grep -E 'ERROR' "$OUT/meson-setup.log"
  fail configure "$(grep -m1 ERROR "$OUT/meson-setup.log")"
  exit 1
fi
if ! ninja -C "$B" > "$OUT/build.log" 2>&1; then
  grep -E 'error:|ld(\.lld)?: error' "$OUT/build.log" | sort -u | head -40
  fail build "see the errors above"
  exit 1
fi
res build ok "$((SECONDS - start)) s, warnings are errors"
SCROLL=$B/sway/scroll
SCROLLMSG=$B/swaymsg/scrollmsg
"$SCROLL" --version

# ---- headless sessions
RT=
COMP_PID=
start_session() { # $1 = config, $2 = log name, $3 = number of outputs at start
  RT=$(mktemp -d /tmp/rt.XXXXXX)
  chmod 700 "$RT"
  export XDG_RUNTIME_DIR=$RT WLR_BACKENDS=headless WLR_RENDERER=pixman WLR_HEADLESS_OUTPUTS=${3:-1} WLR_LIBINPUT_NO_DEVICES=1
  export SCROLLSOCK=$RT/ipc.sock
  unset WAYLAND_DISPLAY DISPLAY
  gdb -q -batch -ex 'set pagination off' -ex 'handle SIGPIPE nostop noprint pass' -ex 'handle SIGUSR1 nostop noprint pass' \
    -ex 'handle SIGUSR2 nostop noprint pass' -ex run -ex 'bt full' -ex 'thread apply all bt' \
    --args "$SCROLL" -c "$1" -d > "$OUT/$2.log" 2>&1 &
  COMP_PID=$!
  local i=0
  while [ $i -lt 120 ]; do
    if [ -S "$SCROLLSOCK" ] && ls "$RT"/wayland-[0-9] > /dev/null 2>&1; then
      WAYLAND_DISPLAY=$(basename "$(ls "$RT"/wayland-[0-9] | head -1)")
      export WAYLAND_DISPLAY
      return 0
    fi
    kill -0 "$COMP_PID" 2> /dev/null || break
    sleep 0.5; i=$((i + 1))
  done
  return 1
}
stop_session() {
  "$SCROLLMSG" exit > /dev/null 2>&1
  local i=0
  while kill -0 "$COMP_PID" 2> /dev/null && [ $i -lt 40 ]; do sleep 0.5; i=$((i + 1)); done
  kill -0 "$COMP_PID" 2> /dev/null && { kill "$COMP_PID"; sleep 1; }
  wait "$COMP_PID" 2> /dev/null
}
check_crash() { # $1 = log name
  if grep -qE 'received signal SIG(SEGV|ABRT|BUS|FPE|ILL)' "$OUT/$1.log"; then
    sed -n '/received signal SIG/,$p' "$OUT/$1.log" | head -120
    fail "crash ($1)" "backtrace above"
  else
    res "crash ($1)" none "$(grep -c '\[ERROR\]' "$OUT/$1.log") ERROR lines"
  fi
  grep '\[ERROR\]' "$OUT/$1.log" | cut -c1-200 | head -10
}
spawn_foot() { foot -T "$1" -e sh -c "echo $1; sleep ${2:-600}" > /dev/null 2>&1 & echo $!; }
M() { "$SCROLLMSG" "$@"; }

section "headless run"
if start_session "$HERE/minimal.conf" run 1; then
  res start ok "headless backend, pixman renderer, $WAYLAND_DISPLAY"
  M create_output > /dev/null
  sleep 1
  outs=$(M -t get_outputs | jq -r '[.[].name] | join(",")')
  [ "$outs" = "HEADLESS-1,HEADLESS-2" ] && res "virtual output" ok "$outs" || fail "virtual output" "$outs"
  pids=()
  for t in one two three; do pids+=("$(spawn_foot "$t")"); sleep 1; done
  M workspace 2 > /dev/null; pids+=("$(spawn_foot four)" "$(spawn_foot five)"); sleep 2
  M workspace 1 > /dev/null; sleep 1
  M -t get_tree > "$OUT/tree.json"
  jq -c '[.. | objects | select(.type? == "workspace" and .name != "__i3_scratch") | {name, output, layout, nodes: (.nodes | length)}]' "$OUT/tree.json"
  views=$(jq '[.. | objects | select(.app_id? == "foot")] | length' "$OUT/tree.json")
  [ "$views" = 5 ] && res get_tree ok "5 views" || fail get_tree "$views views"
  grim "$OUT/shot.png" && res grim ok "$(wc -c < "$OUT/shot.png" | tr -d ' ') bytes" || fail grim "no screenshot"
  wayvnc -o HEADLESS-1 127.0.0.1 5900 > "$OUT/wayvnc.log" 2>&1 &
  vnc=$!
  sleep 3
  banner=$(timeout 3 nc 127.0.0.1 5900 < /dev/null 2> /dev/null | head -c 12)
  case "$banner" in RFB*) res wayvnc ok "$banner" ;; *) fail wayvnc "no RFB banner: $(tail -2 "$OUT/wayvnc.log" | tr '\n' ' ')" ;; esac
  kill "$vnc" 2> /dev/null; wait "$vnc" 2> /dev/null
  for p in "${pids[@]}"; do kill "$p" 2> /dev/null; done
  sleep 1
  opened=0; outputs=0
  end=$((SECONDS + LOOP_SECONDS))
  while [ $SECONDS -lt $end ] && kill -0 "$COMP_PID" 2> /dev/null; do
    lp=()
    for t in a b c; do lp+=("$(spawn_foot "loop-$t" 30)"); opened=$((opened + 1)); done
    sleep 1
    for c in "focus left" "move right" "focus right" "workspace 2" "move container to workspace 1" "workspace 1" "fullscreen toggle" "fullscreen toggle" "layout_transpose"; do
      M "$c" > /dev/null 2>&1
    done
    M kill > /dev/null 2>&1
    if [ $((opened % 30)) -eq 0 ]; then
      M create_output > /dev/null 2>&1 && outputs=$((outputs + 1))
      sleep 0.5
      last=$(M -t get_outputs | jq -r '.[-1].name')
      case "$last" in HEADLESS-1 | HEADLESS-2) ;; *) M output "$last" unplug > /dev/null 2>&1 ;; esac
    fi
    M -t get_tree > /dev/null || break
    sleep 0.5
    for p in "${lp[@]}"; do kill "$p" 2> /dev/null; done
    sleep 0.5
  done
  if kill -0 "$COMP_PID" 2> /dev/null && M -t get_version > /dev/null; then
    res loop ok "${LOOP_SECONDS} s, $opened windows, $outputs outputs added and unplugged"
  else
    fail loop "the compositor died after $opened windows"
  fi
  stop_session
else
  fail start "$(tail -3 "$OUT/run.log" | tr '\n' ' ')"
  stop_session
fi
check_crash run

section "desktop configuration"
RT=$(mktemp -d /tmp/rt.XXXXXX); chmod 700 "$RT"; export XDG_RUNTIME_DIR=$RT
if "$SCROLL" -C -c "$HERE/desktop.conf" > "$OUT/check.log" 2>&1; then res "scroll -C" ok "desktop.conf"; else cat "$OUT/check.log"; fail "scroll -C" "desktop.conf"; fi
if start_session "$HERE/desktop.conf" desktop 2; then
  M -t get_outputs | jq -c '.[] | {name, scale, transform}'
  d=("$(spawn_foot desk-one)" "$(spawn_foot desk-two)")
  M workspace 7 > /dev/null; d+=("$(spawn_foot desk-three)" "$(spawn_foot desk-four)"); sleep 2
  layout=$(M -t get_workspaces | jq -r '.[] | select(.name == "7") | .output')
  res "desktop start" ok "workspace 7 on $layout"
  grim "$OUT/shot-desktop.png" || fail "desktop grim" "no screenshot"
  kill "${d[@]}" 2> /dev/null
  stop_session
else
  fail "desktop start" "$(tail -3 "$OUT/desktop.log" | tr '\n' ' ')"
  stop_session
fi
check_crash desktop

section summary
printf '%s\n' "${RESULTS[@]}"
exit "$FAILED"
