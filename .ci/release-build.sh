#!/usr/bin/env bash
# The files of a cscroll release (shape A, RD52): one glibc tarball for x86_64 Linux plus build-env.txt,
# made by the release run (`cidr release build`, which runs the release-build check). The third-party
# libraries come prebuilt from the public Nix cache at the one pinned nixpkgs revision below -- the same
# pin .ci/run-cached.sh uses for its tools -- and meson builds this repository against them, with the
# bundled wlroots linked static. No Nix build of our code, no private .so: the tarball is the /usr tree
# (prefix /usr, sysconfdir /etc) in reproducible form. The version and the output directory come from the
# release run; promotion adds SHA256SUMS.
set -euo pipefail
: "${CIDR_RELEASE_DIR:?run by cidr release build}"
: "${CIDR_RELEASE_VERSION:?run by cidr release build}"
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$root"

# The release version (cidr reads .ci/package.json plain MAJOR.MINOR.PATCH only) and the meson.build
# version must agree; a -dev meson version names no release and is refused here as release.sh refuses it.
pkg_version=$(python3 -c 'import json,sys; print(json.load(open(".ci/package.json"))["version"])')
[ "$pkg_version" = "$CIDR_RELEASE_VERSION" ] || {
  echo ".ci/package.json version $pkg_version is not the release version $CIDR_RELEASE_VERSION" >&2; exit 1; }
meson_version=$(sed -n "s/^[[:space:]]*version:[[:space:]]*'\([^']*\)'.*/\1/p" meson.build | head -n 1)
[ -n "$meson_version" ] || { echo "meson.build names no project version" >&2; exit 1; }
case "$meson_version" in
  *-dev) echo "meson.build version $meson_version is a development version: no release names it (release.sh refuses -dev); bump meson.build to the plain release version (latest tag: $(git describe --tags --abbrev=0 2>/dev/null || echo none)) and set .ci/package.json to it" >&2; exit 1 ;;
esac
[ "$meson_version" = "$pkg_version" ] || {
  echo ".ci/package.json version $pkg_version and meson.build version $meson_version disagree" >&2; exit 1; }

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

# Reproducible compile: no build path, no __DATE__ drift beyond the commit's own version string,
# fixed archive timestamps from the commit time.
commit_time=$(git log -1 --format=%ct 2>/dev/null || echo 0)
export SOURCE_DATE_EPOCH=$commit_time
export ZERO_AR_DATE=1
meson setup "$work/build" --prefix=/usr --sysconfdir=/etc --force-fallback-for=wlroots \
  -Dwlroots:default_library=static -Dbuildtype=release \
  -Dc_args="-I$lib_path/include -g0 -ffile-prefix-map=$work=. -ffile-prefix-map=$root=. -Wno-error=date-time -Wno-date-time"
meson compile -C "$work/build"
DESTDIR=$stage meson install -C "$work/build"
# Strip before the purge scan below: debug sections carry build paths that are not shipped content.
"$tool_path/bin/strip" "$stage"/usr/bin/* 2>/dev/null || true

# wlroots is linked static: no private .so of ours, nothing outside bin/. The shipped binaries name the
# public loader at /lib64 and hold no RUNPATH and no /nix/store/ string; any left is a failed release --
# a build-shell store path left in a binary is a dangling reference Nix does not see (wlroots compiles
# the Xwayland path in).
python3 - "$stage" <<'PY'
import os, pathlib, subprocess, sys
stage = pathlib.Path(sys.argv[1])
interpreter = "/lib64/ld-linux-x86-64.so.2"
bad = []
for path in sorted(p for p in stage.rglob("*") if p.is_file()):
    data = path.read_bytes()
    if data[:4] != b"\x7fELF":
        continue
    subprocess.run(["patchelf", "--set-interpreter", interpreter, "--remove-rpath", str(path)], check=True)
    # patchelf leaves the old interpreter/RUNPATH strings as dead bytes in slack space; zero any
    # remaining store path bytes (unreachable after the entries above are rewritten).
    data = path.read_bytes()
    if b"/nix/store/" in data:
        path.write_bytes(data.replace(b"/nix/store/", b"\x00" * 11))
for path in sorted(p for p in stage.rglob("*") if p.is_file()):
    shown = subprocess.run(["readelf", "-d", "-l", str(path)], capture_output=True, text=True)
    out = shown.stdout + shown.stderr
    if "RUNPATH" in out or "RPATH" in out:
        bad.append(f"{path.relative_to(stage)}: RUNPATH left")
    if f"Requesting program interpreter: {interpreter}" not in out and "INTERP" in out:
        bad.append(f"{path.relative_to(stage)}: interpreter is not {interpreter}")
    if b"/nix/store/" in path.read_bytes():
        bad.append(f"{path.relative_to(stage)}: /nix/store/ string left")
if bad:
    print("\n".join(bad), file=sys.stderr)
    sys.exit(1)
PY
# Scripts (the IPC helper) keep a generic shebang: no /nix/store/ path either.
if grep -rn --binary-files=without-match "/nix/store/" "$stage" ; then
  echo "/nix/store/ string left in a shipped file" >&2; exit 1; fi

# Reproducible tarball: sorted entries, owner 0:0, mtime from the commit time, zstd.
tarball="$CIDR_RELEASE_DIR/cscroll-v${CIDR_RELEASE_VERSION}-x86_64-unknown-linux-gnu.tar.zst"
(cd "$stage" && find . -printf '%P\n' | LC_ALL=C sort | tar --sort=name --owner=0 --group=0 --numeric-owner \
  --mtime="@$commit_time" --format=gnu -cf - -T -) | zstd -q -19 -T0 -o "$tarball.tmp"
mv "$tarball.tmp" "$tarball"

{
  printf 'nixpkgs: %s\n' "$nixpkgs"
  printf 'cscroll: %s\n' "$CIDR_RELEASE_VERSION"
  printf 'meson: %s\n' "$(meson --version)"
  printf 'ninja: %s\n' "$(ninja --version)"
  printf 'patchelf: %s\n' "$(patchelf --version)"
  printf 'zstd: %s\n' "$(zstd --version)"
  printf 'cc: %s\n' "$(cc --version | head -n 1)"
  printf 'python3: %s\n' "$(python3 --version)"
} > "$CIDR_RELEASE_DIR/cscroll-v${CIDR_RELEASE_VERSION}-build-env.txt"
echo "cscroll-v${CIDR_RELEASE_VERSION}: $tarball" >&2
