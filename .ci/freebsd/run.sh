#!/usr/bin/env bash
# FreeBSD build and headless run check for scroll. Runs inside a disposable FreeBSD
# build machine as an unprivileged user with passwordless sudo (packages only).
#
#   SRC  the scroll checkout (required)
#   OUT  where logs and screenshots go (default: $PWD/freebsd-out)
#
# Steps: packages, scroll build (bundled wlroots), optional cbar build, a headless
# run (wlroots headless backend + pixman renderer, a created virtual output, foot
# clients, grim screenshots, wayvnc, a window open/close loop under gdb), the same
# desktop configuration under scroll and under sway from packages, and a niri start.
# Every step records a result line; the screenshots are printed base64-encoded
# between markers at the end so that the log alone carries them.
set -u
SRC=${SRC:?SRC must name the scroll checkout}
OUT=${OUT:-$PWD/freebsd-out}
CACHE=${CI_CACHE_ROOT:-/cache/ci-cache}
HERE=$SRC/.ci/freebsd
LOOP_SECONDS=${LOOP_SECONDS:-180}
CBAR_URL=${CBAR_URL:-}
CBAR_REV=${CBAR_REV:-}
mkdir -p "$OUT" "$CACHE"
export LANG=C.UTF-8 LC_ALL=C.UTF-8
fresh_rt() { RT=$(mktemp -d /tmp/rt.XXXXXX); chmod 700 "$RT"; export XDG_RUNTIME_DIR=$RT; }
RESULTS=()
FAILED=0
res() { RESULTS+=("$1 | $2 | $3"); printf '::result:: %s | %s | %s\n' "$1" "$2" "$3"; }
section() { printf '\n===== %s =====\n' "$1"; }
b64() { base64 < "$1" 2> /dev/null || openssl base64 < "$1"; }

section environment
uname -a
freebsd-version -ku
sysctl -n hw.model hw.ncpu hw.physmem
id
df -h / /tmp "$CACHE" 2> /dev/null
ls -l /dev/dri 2>&1 | head -5
res environment "$(freebsd-version -u), $(sysctl -n hw.ncpu) vCPU" "uname: $(uname -r)"

section packages
# The ports tree's "latest" branch: scroll needs wayland-protocols >= 1.48.
sudo mkdir -p /usr/local/etc/pkg/repos /cache/pkg
sed 's/quarterly/latest/g' /etc/pkg/FreeBSD.conf | sudo tee /usr/local/etc/pkg/repos/FreeBSD.conf > /dev/null
PK=(sudo env ASSUME_ALWAYS_YES=yes PKG_CACHEDIR=/cache/pkg pkg)
"${PK[@]}" update -f > "$OUT/pkg-update.log" 2>&1 || tail -20 "$OUT/pkg-update.log"
BUILD_PKGS=(meson ninja pkgconf scdoc basu json-c libevdev pcre2 cairo pango gdk-pixbuf2 lcms2 wayland
  wayland-protocols libxkbcommon libxcb evdev-proto libepoll-shim libudev-devd libdrm mesa-libs
  libdisplay-info libliftoff seatd libinput libX11 pixman xcb-util-wm xcb-util-errors
  xcb-util-renderutil xwayland hwdata lua54 readline)
RUN_PKGS=(foot grim wayvnc sway niri xkeyboard-config dejavu gdb jq)
CBAR_PKGS=(rust gtk4 gtk4-layer-shell pulseaudio luajit-openresty dbus cmake)
ALL=("${BUILD_PKGS[@]}" "${RUN_PKGS[@]}")
[ -n "$CBAR_URL" ] && ALL+=("${CBAR_PKGS[@]}")
missing=()
if ! "${PK[@]}" install -y "${ALL[@]}" > "$OUT/pkg-install.log" 2>&1; then
  tail -20 "$OUT/pkg-install.log"
  for p in "${ALL[@]}"; do
    "${PK[@]}" install -y "$p" >> "$OUT/pkg-install.log" 2>&1 || missing+=("$p")
  done
fi
for p in "${ALL[@]}"; do printf '%-22s %s\n' "$p" "$(pkg query '%v' "$p" 2> /dev/null || echo MISSING)"; done | tee "$OUT/pkg-versions.txt"
res packages "${#ALL[@]} requested, missing: ${missing[*]:-none}" "pkg-versions.txt"

section "scroll: configure"
B=/tmp/scroll-build
MESON_OPTS=(-Dbuildtype=debugoptimized -Dsd-bus-provider=basu -Dtray=enabled -Dman-pages=disabled)
cd "$SRC" || exit 2
git log -1 --format='%H %s'
setup() { rm -rf "$B"; meson setup "$B" "${MESON_OPTS[@]}" "$@" > "$OUT/meson-setup.log" 2>&1; }
workarounds=()
if setup; then
  res "scroll configure" ok "meson setup, no workaround"
else
  grep -E 'ERROR|not found|Run-time dependency .* found: NO' "$OUT/meson-setup.log" | head -20
  res "scroll configure (plain)" FAIL "$(grep -m1 ERROR "$OUT/meson-setup.log")"
  # Workarounds only to see further in this run; the real fixes are patches.
  if ! pkg-config --exists lua; then
    mkdir -p "$OUT/pc"
    lpc=$(pkg-config --variable=pcfiledir lua-5.4 2> /dev/null)/lua-5.4.pc
    [ -f "$lpc" ] && ln -sf "$lpc" "$OUT/pc/lua.pc" && export PKG_CONFIG_PATH=$OUT/pc && workarounds+=(lua.pc-alias)
  fi
  if ! setup; then
    grep -m1 ERROR "$OUT/meson-setup.log"
    export CFLAGS="${CFLAGS:-} -I/usr/local/include" LDFLAGS="${LDFLAGS:-} -L/usr/local/lib"
    workarounds+=(local-include-and-lib-paths)
    setup || true
  fi
  if [ -f "$B/build.ninja" ]; then
    res "scroll configure (workarounds)" ok "${workarounds[*]}"
  else
    grep -E 'ERROR' "$OUT/meson-setup.log" | head
    res "scroll configure (workarounds)" FAIL "$(grep -m1 ERROR "$OUT/meson-setup.log")"
  fi
fi
grep -E '^ *(Backends|Renderers|Allocators|Features|  [a-z_-]+ *:)|wlroots|Subproject' "$OUT/meson-setup.log" | head -40

section "scroll: build"
build_errors() { grep -E 'error:|error\(s\)|undefined (symbol|reference)|ld(\.lld)?: error' "$1" | sed 's/^.*\.\.\/\.\.\///' | sort -u | head -80; }
SCROLL=$B/sway/scroll
SCROLLMSG=$B/swaymsg/scrollmsg
if [ -f "$B/build.ninja" ]; then
  start=$SECONDS
  if ninja -C "$B" -k 0 > "$OUT/build.log" 2>&1; then
    res "scroll build" ok "$((SECONDS - start)) s, werror on"
  else
    build_errors "$OUT/build.log"
    res "scroll build (werror on)" FAIL "$(build_errors "$OUT/build.log" | wc -l | tr -d ' ') distinct error lines"
    meson configure "$B" -Dwerror=false > /dev/null 2>&1
    if ninja -C "$B" -k 0 > "$OUT/build-nowerror.log" 2>&1; then
      res "scroll build (werror off)" ok "warnings only: $(grep -c 'warning:' "$OUT/build.log") warning lines"
      grep -E 'warning:' "$OUT/build.log" | sed 's/^.*\.\.\/\.\.\///' | sort -u | head -40
    else
      build_errors "$OUT/build-nowerror.log"
      res "scroll build (werror off)" FAIL "$(build_errors "$OUT/build-nowerror.log" | head -1)"
    fi
  fi
fi
if [ -x "$SCROLL" ] && [ -x "$SCROLLMSG" ]; then
  "$SCROLL" --version
  ldd "$SCROLL" | grep -E 'wlroots|wayland-server|input|seat|drm|pixman' || true
else
  res "scroll binaries" FAIL "scroll or scrollmsg missing"
  FAILED=1
fi

CBAR_BIN=
if [ -n "$CBAR_URL" ]; then
  section "cbar: build"
  C=${CI_SOURCE_ROOT:-/tmp}/cbar
  mkdir -p "$C"
  (cd "$C" && { [ -d .git ] || git init -q .; } && git fetch -q --depth 1 "$CBAR_URL" "$CBAR_REV" && git checkout -q --force --detach FETCH_HEAD) || res "cbar fetch" FAIL "$CBAR_URL $CBAR_REV"
  export CARGO_HOME=$CACHE/cargo-home CARGO_TARGET_DIR=$CACHE/cbar-target
  # C build scripts (cc crate) do not add pkg-config include paths; FreeBSD's packages live under /usr/local, outside clang's default paths
  export CFLAGS="${CFLAGS:-} -I/usr/local/include" LDFLAGS="${LDFLAGS:-} -L/usr/local/lib"
  cargo -V; rustc -V
  start=$SECONDS
  if (cd "$C" && cargo build --locked --keep-going --bin cbard > "$OUT/cbar-build.log" 2>&1); then
    res "cbar build (default features)" ok "$((SECONDS - start)) s"
    CBAR_BIN=$CARGO_TARGET_DIR/debug/cbard
  else
    grep -E '^error|failed to run custom build command|could not compile' "$OUT/cbar-build.log" | sort -u | head -40
    res "cbar build (default features)" FAIL "$(grep -E 'could not compile|failed to run custom build' "$OUT/cbar-build.log" | sort -u | tr '\n' ' ' | head -c 400)"
    feats=battery,bindmode+all,brightness,cli,cairo,clipboard,clock,config+all,custom,focused,http,inhibit,ipc,keyboard+all,launcher,matrix_launcher,label,menu,music+all,network_manager,notifications,power_profiles,script,sys_info,system_graph,tray,volume,workspaces+all,extras
    start=$SECONDS
    if (cd "$C" && cargo build --locked --keep-going --bin cbard --no-default-features --features "$feats" > "$OUT/cbar-build2.log" 2>&1); then
      res "cbar build (default minus bluetooth)" ok "$((SECONDS - start)) s"
      CBAR_BIN=$CARGO_TARGET_DIR/debug/cbard
    else
      grep -E '^error|failed to run custom build command|could not compile' "$OUT/cbar-build2.log" | sort -u | head -40
      grep -A40 'failed to run custom build command' "$OUT/cbar-build2.log" | grep -iE 'error|not found|unsupported|panicked|fatal|missing' | head -20
      res "cbar build (default minus bluetooth)" FAIL "$(grep -E 'could not compile|failed to run custom build' "$OUT/cbar-build2.log" | sort -u | tr '\n' ' ' | head -c 400)"
    fi
  fi
fi

# ---- headless session helpers ----
RT=
COMP_PID=
start_session() { # $1 = compositor binary, $2 = config, $3 = log name, $4 = number of outputs
  RT=$(mktemp -d /tmp/rt.XXXXXX)
  chmod 700 "$RT"
  export XDG_RUNTIME_DIR=$RT WLR_BACKENDS=headless WLR_RENDERER=pixman WLR_HEADLESS_OUTPUTS=${4:-1} WLR_LIBINPUT_NO_DEVICES=1
  export SCROLLSOCK=$RT/ipc.sock SWAYSOCK=$RT/ipc.sock
  unset WAYLAND_DISPLAY DISPLAY
  gdb -q -batch -ex 'set pagination off' -ex 'handle SIGPIPE nostop noprint pass' -ex 'handle SIGUSR1 nostop noprint pass' \
    -ex 'handle SIGUSR2 nostop noprint pass' -ex run -ex 'bt full' -ex 'thread apply all bt' \
    --args "$1" -c "$2" -d > "$OUT/$3.log" 2>&1 &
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
stop_session() { # $1 = msg binary
  "$1" exit > /dev/null 2>&1
  local i=0
  while kill -0 "$COMP_PID" 2> /dev/null && [ $i -lt 40 ]; do sleep 0.5; i=$((i + 1)); done
  kill -0 "$COMP_PID" 2> /dev/null && { kill "$COMP_PID"; sleep 1; }
  wait "$COMP_PID" 2> /dev/null
}
crashed() { grep -qE 'received signal SIG(SEGV|ABRT|BUS|FPE|ILL)' "$1"; }
show_crash() { sed -n '/received signal SIG/,$p' "$1" | head -120; }
spawn_foot() { foot -T "$1" -e sh -c "echo $1; sleep ${2:-600}" > /dev/null 2>&1 & echo $!; }

if [ -x "$SCROLL" ]; then
  section "scroll: headless run (minimal config)"
  M() { "$SCROLLMSG" "$@"; }
  if start_session "$SCROLL" "$HERE/minimal.conf" scroll-run 1; then
    res "scroll start headless+pixman" ok "WAYLAND_DISPLAY=$WAYLAND_DISPLAY"
    M -t get_version | head -3
    M create_output; sleep 1
    M -t get_outputs | jq -c '.[] | {name, active, current_mode, rect}'
    res "virtual output" "$(M -t get_outputs | jq -r '[.[].name] | join(",")')" "create_output"
    pids=()
    for t in one two three; do pids+=("$(spawn_foot "$t")"); sleep 1; done
    M workspace 2 > /dev/null; pids+=("$(spawn_foot four)"); pids+=("$(spawn_foot five)"); sleep 2
    M workspace 1 > /dev/null; sleep 1
    M -t get_tree > "$OUT/tree.json"
    jq -c '[.. | objects | select(.type? == "workspace") | {name, output, layout, nodes: (.nodes | length)}]' "$OUT/tree.json"
    nviews=$(jq '[.. | objects | select(.app_id? == "foot")] | length' "$OUT/tree.json")
    res "scrollmsg -t get_tree" "$nviews foot views" "tree.json"
    grim "$OUT/shot-minimal.png" && res "grim screenshot" ok "shot-minimal.png $(wc -c < "$OUT/shot-minimal.png") bytes" || res "grim screenshot" FAIL "see log"
    wayvnc -o HEADLESS-1 127.0.0.1 5900 > "$OUT/wayvnc.log" 2>&1 &
    vnc=$!
    sleep 3
    banner=$(timeout 3 nc 127.0.0.1 5900 < /dev/null 2> /dev/null | head -c 12)
    wayvncctl output-list > "$OUT/wayvncctl.txt" 2>&1
    res "wayvnc" "banner '${banner}'" "$(tr '\n' ' ' < "$OUT/wayvncctl.txt" | head -c 200)"
    kill "$vnc" 2> /dev/null; wait "$vnc" 2> /dev/null
    for p in "${pids[@]}"; do kill "$p" 2> /dev/null; done
    sleep 1
    section "scroll: open/close loop (${LOOP_SECONDS}s)"
    opened=0; closed=0; cmds=0; cmd_fail=0; outputs_added=0
    end=$((SECONDS + LOOP_SECONDS))
    while [ $SECONDS -lt $end ] && kill -0 "$COMP_PID" 2> /dev/null; do
      lp=()
      for t in a b c; do lp+=("$(spawn_foot "loop-$t" 30)"); opened=$((opened + 1)); done
      sleep 1
      for c in "focus left" "move right" "focus right" "workspace 2" "move container to workspace 1" "workspace 1" "fullscreen toggle" "fullscreen toggle" "layout_transpose"; do
        if ! r=$(M "$c" 2>&1); then cmd_fail=$((cmd_fail + 1)); echo "$c: $(echo "$r" | jq -r '.[0].error? // empty' 2> /dev/null | head -c 80)" >> "$OUT/refused.txt"; fi
        cmds=$((cmds + 1))
      done
      M kill > /dev/null 2>&1 && closed=$((closed + 1))
      if [ $((opened % 30)) -eq 0 ]; then
        M create_output > /dev/null 2>&1 && outputs_added=$((outputs_added + 1))
        sleep 0.5
        last=$(M -t get_outputs | jq -r '.[-1].name')
        [ "$last" != HEADLESS-1 ] && [ "$last" != HEADLESS-2 ] && M output "$last" unplug > /dev/null 2>&1
      fi
      M -t get_tree > /dev/null || break
      sleep 0.5
      for p in "${lp[@]}"; do kill "$p" 2> /dev/null && closed=$((closed + 1)); done
      sleep 0.5
    done
    if kill -0 "$COMP_PID" 2> /dev/null && M -t get_version > /dev/null; then
      res "open/close loop" "alive after ${LOOP_SECONDS}s" "$opened windows opened, $closed closed, $cmds commands ($cmd_fail refused), $outputs_added outputs added and unplugged"
    else
      res "open/close loop" "DIED" "$opened opened, $closed closed"
      FAILED=1
    fi
    [ -f "$OUT/refused.txt" ] && sort "$OUT/refused.txt" | uniq -c | sort -rn | head -10
    M -t get_tree > "$OUT/tree-end.json"
    stop_session "$SCROLLMSG"
  else
    res "scroll start headless+pixman" FAIL "no socket; log tail: $(tail -3 "$OUT/scroll-run.log" | tr '\n' ' ')"
    FAILED=1
    stop_session "$SCROLLMSG"
  fi
  tail -15 "$OUT/scroll-run.log"
  if crashed "$OUT/scroll-run.log"; then show_crash "$OUT/scroll-run.log"; res "crash" YES "backtrace above"; FAILED=1; else res "crash" none "gdb saw no fatal signal"; fi
  grep -cE '\[ERROR\]' "$OUT/scroll-run.log" | sed 's/^/ERROR lines in the compositor log: /'
  grep -E '\[ERROR\]' "$OUT/scroll-run.log" | sed 's/^[0-9:. ]*//' | sort | uniq -c | sort -rn | head -15

  section "scroll: desktop configuration (two outputs)"
  fresh_rt
  "$SCROLL" -C -c "$HERE/desktop.conf" > "$OUT/scroll-check.log" 2>&1
  res "scroll -C desktop.conf" "rc=$?" "$(grep -c 'Error' "$OUT/scroll-check.log") errors"
  if start_session "$SCROLL" "$HERE/desktop.conf" scroll-desktop 2; then
    "$SCROLLMSG" -t get_outputs | jq -c '.[] | {name, scale, transform, rect}'
    d1=$(spawn_foot desk-one); d2=$(spawn_foot desk-two); "$SCROLLMSG" workspace 7 > /dev/null; d3=$(spawn_foot desk-three); d4=$(spawn_foot desk-four); sleep 2
    grim "$OUT/shot-desktop.png" && res "desktop config screenshot" ok "shot-desktop.png"
    if [ -n "$CBAR_BIN" ] && [ -x "$CBAR_BIN" ]; then
      GSK_RENDERER=cairo GDK_BACKEND=wayland "$CBAR_BIN" > "$OUT/cbar-run.log" 2>&1 &
      cb=$!
      sleep 8
      if kill -0 "$cb" 2> /dev/null; then res "cbar run" "running after 8 s" "cbar-run.log"; else res "cbar run" "exited" "$(tail -3 "$OUT/cbar-run.log" | tr '\n' ' ' | head -c 300)"; fi
      grim "$OUT/shot-cbar.png"
      kill "$cb" 2> /dev/null; wait "$cb" 2> /dev/null
      grep -iE 'error|warn|panic' "$OUT/cbar-run.log" | sort | uniq -c | sort -rn | head -25
    fi
    kill "$d1" "$d2" "$d3" "$d4" 2> /dev/null
    stop_session "$SCROLLMSG"
    crashed "$OUT/scroll-desktop.log" && { show_crash "$OUT/scroll-desktop.log"; FAILED=1; }
    grep -E '\[ERROR\]' "$OUT/scroll-desktop.log" | sed 's/^[0-9:. ]*//' | sort | uniq -c | sort -rn | head -10
  else
    res "scroll desktop config start" FAIL "$(tail -3 "$OUT/scroll-desktop.log" | tr '\n' ' ')"
    stop_session "$SCROLLMSG"
  fi
fi

section "sway (package) with the desktop configuration"
sway --version
fresh_rt
# Which lines does sway refuse at load time?
sway -C -c "$HERE/desktop.conf" > "$OUT/sway-check.log" 2>&1
grep -E 'Error on line' "$OUT/sway-check.log" | head -40
bad=$(grep -oE 'Error on line [0-9]+' "$OUT/sway-check.log" | awk '{print $4}' | sort -un | tr '\n' ' ')
cp "$HERE/desktop.conf" "$OUT/desktop-sway.conf"
for n in $bad; do sed -i '' "${n}s/^/# scroll-only: /" "$OUT/desktop-sway.conf"; done
res "sway -C desktop.conf" "$(echo "$bad" | wc -w | tr -d ' ') lines refused at load" "lines: $bad"
if start_session /usr/local/bin/sway "$OUT/desktop-sway.conf" sway-run 2; then
  S() { swaymsg "$@"; }
  s1=$(spawn_foot sway-one); sleep 2
  # Commands that only run later (bindings, for_window): ask sway for each one.
  runtime_bad=0; runtime_lines=""
  n=0
  while IFS= read -r line; do
    n=$((n + 1))
    cmd=
    case "$line" in
      bindsym*|"    bindsym"*) cmd=$(echo "$line" | sed -E 's/^ *bindsym( --[a-z-]+)* [^ ]+ //') ;;
      for_window*) cmd=$(echo "$line" | sed -E 's/^for_window \[[^]]*\] //') ;;
    esac
    [ -n "$cmd" ] || continue
    case "$cmd" in exec*|kill|exit|reload|mode*|workspace*|"move container to workspace"*|fullscreen*|floating*) continue ;; esac
    out=$(S "[app_id=foot] $cmd" 2>&1)
    case "$out" in *rror*|*nknown*|*nvalid*) runtime_bad=$((runtime_bad + 1)); runtime_lines="$runtime_lines $n"; echo "line $n: $cmd -> $out" ;; esac
  done < "$HERE/desktop.conf"
  res "sway runtime commands" "$runtime_bad more lines refused" "lines:$runtime_lines"
  S -t get_tree > "$OUT/sway-tree.json" && res "sway start headless+pixman" ok "swaymsg -t get_tree: $(jq '[.. | objects | select(.app_id? == "foot")] | length' "$OUT/sway-tree.json") foot views"
  grim "$OUT/shot-sway.png" && res "sway screenshot" ok "shot-sway.png"
  kill "$s1" 2> /dev/null
  stop_session swaymsg
else
  res "sway start headless+pixman" FAIL "$(tail -3 "$OUT/sway-run.log" | tr '\n' ' ')"
  stop_session swaymsg
fi
crashed "$OUT/sway-run.log" && show_crash "$OUT/sway-run.log"

section "niri (package)"
niri --version
RT=$(mktemp -d /tmp/rt.XXXXXX); chmod 700 "$RT"
env -u WAYLAND_DISPLAY -u DISPLAY -u WLR_BACKENDS XDG_RUNTIME_DIR="$RT" timeout 20 niri > "$OUT/niri.log" 2>&1
rc=$?
grep -vE '^\s*$' "$OUT/niri.log" | tail -8
res "niri start (no seat daemon)" "rc=$rc" "$(grep -iE 'error|fail' "$OUT/niri.log" | tail -2 | tr '\n' ' ' | head -c 300)"
sudo sh -c "seatd -u $(id -un) -g $(id -gn) > /tmp/seatd.log 2>&1 & echo \$! > /tmp/seatd.pid"
sleep 1
env -u WAYLAND_DISPLAY -u DISPLAY -u WLR_BACKENDS XDG_RUNTIME_DIR="$RT" LIBSEAT_BACKEND=seatd timeout 20 niri > "$OUT/niri-seatd.log" 2>&1
rc=$?
grep -vE '^\s*$' "$OUT/niri-seatd.log" | tail -8
res "niri start (seatd running)" "rc=$rc" "$(grep -iE 'error|fail' "$OUT/niri-seatd.log" | tail -2 | tr '\n' ' ' | head -c 300)"
sudo sh -c 'kill $(cat /tmp/seatd.pid)' 2> /dev/null

section summary
printf '%s\n' "${RESULTS[@]}"
for f in "$OUT"/shot-*.png; do
  [ -f "$f" ] || continue
  echo "----- BEGIN $(basename "$f") -----"
  b64 "$f"
  echo "----- END $(basename "$f") -----"
done
exit "$FAILED"
