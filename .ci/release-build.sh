#!/usr/bin/env bash
# The files of a cscroll release (shape A, RD52): one glibc tarball for x86_64 Linux plus build-env.txt,
# made by the release run (`cidr release build`, which runs the release-build check). The third-party
# libraries come prebuilt from the public Nix cache at the one pinned nixpkgs revision below -- the same
# pin .ci/run-cached.sh uses for its tools -- and meson builds this repository against them, with the
# bundled wlroots linked static. No Nix build of our code, no private .so: the tarball is the /usr tree
# (prefix /usr, sysconfdir /etc) in reproducible form. The version and the output directory come from the
# release run; promotion adds SHA256SUMS.
set -euo pipefail
umask 022
: "${CIDR_RELEASE_DIR:?run by cidr release build}"
: "${CIDR_RELEASE_VERSION:?run by cidr release build}"
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$root"

# The release version (cidr reads .ci/package.json plain MAJOR.MINOR.PATCH only) is this fork's own
# series and need not equal the meson.build (upstream) version. The program's --version keeps reporting
# the upstream version with the upstream commit: UPSTREAM.md names that commit and its date, and the
# release-version meson option (see meson_options.txt / meson.build) pins the compiled-in string to it,
# so the bytes depend on neither the branch name nor the build day.
pkg_version=$(python3 -c 'import json,sys; print(json.load(open(".ci/package.json"))["version"])')
[ "$pkg_version" = "$CIDR_RELEASE_VERSION" ] || {
  echo ".ci/package.json version $pkg_version is not the release version $CIDR_RELEASE_VERSION" >&2; exit 1; }
meson_version=$(sed -n "s/^[[:space:]]*version:[[:space:]]*'\([^']*\)'.*/\1/p" meson.build | head -n 1)
[ -n "$meson_version" ] || { echo "meson.build names no project version" >&2; exit 1; }
upstream_line=$(grep '^Last synchronized upstream commit:' UPSTREAM.md | head -n 1)
[ -n "$upstream_line" ] || { echo "UPSTREAM.md names no 'Last synchronized upstream commit' line" >&2; exit 1; }
upstream_commit=$(printf '%s\n' "$upstream_line" | sed -n 's/.*`\([0-9a-f]\{40\}\)`.*/\1/p')
upstream_date=$(awk '/^Last synchronized upstream commit:/ { found=1; next } found && match($0, /\([0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]/) { print substr($0, RSTART+1, 10); exit }' UPSTREAM.md)
upstream_line="$upstream_line (date: $upstream_date)"
[ -n "$upstream_commit" ] && [ -n "$upstream_date" ] || {
  echo "UPSTREAM.md 'Last synchronized upstream commit' line lost its form (40-hex commit, then date): $upstream_line" >&2; exit 1; }
release_version_str="$meson_version-${upstream_commit:0:8} ($upstream_date, branch 'master')"

# One pinned nixpkgs revision, the one .ci/run-cached.sh already pins for moon/proto/python3. The
# libraries of meson.build's dependency() list (and the bundled wlroots' own) from the public cache;
# the same revision the consumer locks, so sonames and symbol versions match by construction.
nixpkgs=b7c2ada94fe99c15b0dbcf4d11fd7850b957a436
src=github:NixOS/nixpkgs/$nixpkgs
# Two buildEnvs: the tools (compiler, meson, ninja, ...) and the libraries. One combined buildEnv
# over the whole set links nothing ("created 0 symlinks") -- the two split cleanly.
tools=(meson ninja pkg-config patchelf zstd scdoc stdenv.cc python3)
libs=(
  json_c pcre2 wayland wayland-scanner wayland-protocols libxkbcommon
  cairo pango gdk-pixbuf pixman libevdev libinput libdrm
  mesa libglvnd vulkan-loader seatd libdisplay-info libliftoff
  systemdLibs hwdata lua5_4 readline lcms2
  glib fontconfig freetype harfbuzz libcap
  libxcb xcbutilwm xcbutilerrors xcbutilrenderutil xcbutilimage
  xwayland
)
build_env() { # name, attrs...
  local name=$1; shift
  local attrs; attrs=$(printf '%s ' "$@")
  # Each library's dev output carries its headers and .pc files (the out output holds the .so).
  nix build --no-link --print-out-paths --no-write-lock-file \
    --expr "with import (builtins.getFlake \"$src\") { system = \"x86_64-linux\"; }; (buildEnv { name = \"$name\"; paths = builtins.concatMap (p: [p] ++ lib.optional (p ? dev) p.dev) [ $attrs ]; pathsToLink = [ \"/bin\" \"/include\" \"/lib/pkgconfig\" \"/share/pkgconfig\" \"/share/aclocal\" ]; })"
}
tool_path=$(build_env cscroll-tools "${tools[@]}")
lib_path=$(build_env cscroll-libs "${libs[@]}")
[ -n "$tool_path" ] && [ -n "$lib_path" ] || { echo "the pinned nixpkgs environment did not build ($src)" >&2; exit 1; }
[ -x "$tool_path/bin/meson" ] && [ -f "$lib_path/share/pkgconfig/wayland-protocols.pc" ] || {
  echo "the pinned nixpkgs environment is empty ($tool_path, $lib_path)" >&2; exit 1; }
export PATH="$tool_path/bin:$lib_path/bin:$PATH"
export PKG_CONFIG_PATH="$lib_path/lib/pkgconfig:$lib_path/share/pkgconfig${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}"
export PKG_CONFIG_SYSTEM_LIBRARY_PATH="$lib_path/lib"
export NIX_CFLAGS_COMPILE="-I$lib_path/include"
export LDFLAGS="-L$lib_path/lib"
export CC="$tool_path/bin/cc"
export WAYLAND_SCANNER_PATH="$lib_path/bin/wayland-scanner"
command -v meson >/dev/null && command -v ninja >/dev/null && command -v patchelf >/dev/null && command -v zstd >/dev/null || {
  echo "meson, ninja, patchelf and zstd must be on PATH (from the pinned nixpkgs environment)" >&2; exit 1; }

work=$(mktemp -d)
trap '[ -n "${CSCROLL_KEEP_WORK:-}" ] || rm -rf "$work"' EXIT
stage=$work/stage
mkdir -p "$stage/usr" "$stage/etc" "$CIDR_RELEASE_DIR"

# The Xwayland path compiled into wlroots (XWAYLAND_PATH, read at runtime in
# subprojects/wlroots/xwayland/server.c) comes from the 'xwayland' pkg-config variable
# (subprojects/wlroots/xwayland/meson.build: internal_config.set_quoted('XWAYLAND_PATH',
# xwayland.get_variable('xwayland'))). No meson option of wlroots or of scroll names that path, and
# -Dc_args=-DXWAYLAND_PATH=... collides with the generated config.h under werror, so the lever is the
# variable itself: rewrite the pinned xwayland.pc copy to the runtime path /usr/bin/Xwayland and put
# it first on PKG_CONFIG_PATH before meson setup. No store path is compiled in, and the purge below
# fails the release on any /nix/store/ string that still reaches a shipped file.
xwayland_pc=
for cand in "$lib_path/lib/pkgconfig/xwayland.pc" "$lib_path/share/pkgconfig/xwayland.pc"; do
  [ -f "$cand" ] && { xwayland_pc=$cand; break; }
done
[ -n "$xwayland_pc" ] || { echo "the pinned nixpkgs environment holds no xwayland.pc (looked in $lib_path)" >&2; exit 1; }
mkdir -p "$work/pkgconfig"
sed 's|^xwayland=.*|xwayland=/usr/bin/Xwayland|' "$xwayland_pc" > "$work/pkgconfig/xwayland.pc"
grep -q '^xwayland=/usr/bin/Xwayland$' "$work/pkgconfig/xwayland.pc" || {
  echo "rewriting the xwayland.path in $xwayland_pc failed" >&2; exit 1; }
export PKG_CONFIG_PATH="$work/pkgconfig:$PKG_CONFIG_PATH"

# Reproducible compile: no build path, the version string pinned by -Drelease-version above (no
# git branch, no __DATE__), fixed archive timestamps from the commit time.
commit_time=$(git log -1 --format=%ct 2>/dev/null || echo 0)
export SOURCE_DATE_EPOCH=$commit_time
export ZERO_AR_DATE=1
meson setup "$work/build" --prefix=/usr --sysconfdir=/etc --force-fallback-for=wlroots \
  -Dwlroots:default_library=static -Dbuildtype=release \
  -Drelease-version="$release_version_str" \
  -Dc_args="-I$lib_path/include -g0 -ffile-prefix-map=$work=. -ffile-prefix-map=$root=. -Wno-error=date-time -Wno-date-time"
meson compile -C "$work/build"
DESTDIR=$stage meson install -C "$work/build"
# Strip before the purge scan below: debug sections carry build paths that are not shipped content.
"$tool_path/bin/strip" "$stage"/usr/bin/* 2>/dev/null || true

# wlroots is linked static: no private .so of ours, nothing outside bin/. The shipped binaries name the
# public loader at /lib64 and hold no RUNPATH and no /nix/store/ string; any left fails the release --
# a build-shell store path left in a binary is a dangling reference Nix does not see. patchelf first
# rewrites the interpreter and empties the RUNPATH (an empty --set-rpath also scrubs the dynstr slack
# that --remove-rpath alone leaves behind), then removes the RUNPATH entry; after that, any remaining
# /nix/store/ string in any shipped file (for example a compiled-in Xwayland path) fails the release
# with the file name and the string. Nothing is overwritten or blanked.
python3 - "$stage" <<'PY'
import pathlib, re, subprocess, sys
stage = pathlib.Path(sys.argv[1])
interpreter = "/lib64/ld-linux-x86-64.so.2"
files = sorted(p for p in stage.rglob("*") if p.is_file())
for path in files:
    if path.read_bytes()[:4] != b"\x7fELF":
        continue
    subprocess.run(["patchelf", "--set-interpreter", interpreter, "--set-rpath", "", str(path)], check=True)
    subprocess.run(["patchelf", "--remove-rpath", str(path)], check=True)
bad = []
for path in files:
    rel = path.relative_to(stage)
    data = path.read_bytes()
    idx = data.find(b"/nix/store/")
    if idx != -1:
        start = data.rfind(b"\x00", 0, idx) + 1
        end = data.find(b"\x00", idx)
        if end == -1:
            end = len(data)
        shown = data[start:end].decode("utf-8", "replace")
        bad.append(f"{rel}: /nix/store/ string left: {shown}")
    if data[:4] != b"\x7fELF":
        continue
    shown = subprocess.run(["readelf", "-d", "-l", str(path)], capture_output=True, text=True)
    out = shown.stdout + shown.stderr
    for line in out.splitlines():
        m = re.search(r"Library (?:runpath|rpath): \[(.*)\]", line)
        if m and m.group(1).strip():
            bad.append(f"{rel}: RUNPATH left: {m.group(1).strip()}")
    if f"Requesting program interpreter: {interpreter}" not in out and "INTERP" in out:
        bad.append(f"{rel}: interpreter is not {interpreter}")
if bad:
    print("\n".join(bad), file=sys.stderr)
    sys.exit(1)
PY
# Scripts (the IPC helper) keep a generic shebang: no /nix/store/ path either.
if grep -rn --binary-files=without-match "/nix/store/" "$stage" ; then
  echo "/nix/store/ string left in a shipped file" >&2; exit 1; fi

# Reproducible tarball: sorted entries, each member once (--no-recursion: the list already names
# every directory and file), fixed modes from the umask 022 at the top, owner 0:0, mtime from the
# commit time, zstd.
tarball="$CIDR_RELEASE_DIR/cscroll-v${CIDR_RELEASE_VERSION}-x86_64-unknown-linux-gnu.tar.zst"
(cd "$stage" && find . -printf '%P\n' | LC_ALL=C sort | tar --sort=name --no-recursion --owner=0 --group=0 --numeric-owner \
  --mtime="@$commit_time" --format=gnu -cf - -T -) | zstd -q -19 -T0 -o "$tarball.tmp"
mv "$tarball.tmp" "$tarball"

{
  printf 'nixpkgs: %s\n' "$nixpkgs"
  printf 'cscroll: %s\n' "$CIDR_RELEASE_VERSION"
  printf 'upstream-commit: %s\n' "$upstream_commit"
  printf 'upstream-date: %s\n' "$upstream_date"
  printf 'meson: %s\n' "$(meson --version)"
  printf 'ninja: %s\n' "$(ninja --version)"
  printf 'patchelf: %s\n' "$(patchelf --version)"
  printf 'zstd: %s\n' "$(zstd --version)"
  printf 'cc: %s\n' "$(cc --version | head -n 1)"
  printf 'python3: %s\n' "$(python3 --version)"
} > "$CIDR_RELEASE_DIR/cscroll-v${CIDR_RELEASE_VERSION}-build-env.txt"
echo "cscroll-v${CIDR_RELEASE_VERSION}: $tarball" >&2
