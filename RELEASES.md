<!-- SPDX-License-Identifier: MIT AND Apache-2.0 -->

# cscroll releases

The release number is this fork's own series (`cscroll-v0.1.0`, …), published
from `.ci/package.json`. Upstream's number is never ours: `scroll --version`
reports upstream's version together with the upstream commit it was built
from, deterministically (see `meson_options.txt` / `meson.build` and
`UPSTREAM.md`).

## 0.1.1

Renders with gles2 and vulkan through gbm (v0.1.0 was pixman-only). The
release build names `-Dwlroots:renderers=['gles2','vulkan']`,
`-Dwlroots:allocators=['gbm','udmabuf']` and
`-Dwlroots:backends=['drm','libinput','x11']` explicitly, the same set the
source build (wlroots with every renderer, allocator and backend on `auto`)
resolves to on a desktop. wlroots stays linked static. The pinned libraries
gained libgbm, vulkan-headers and glslang (libglvnd, mesa and vulkan-loader
were already there).

The tarball is still a glibc tarball that the consumer relinks. The host's GPU
stack is not bundled: `bin/scroll` keeps `libEGL.so.1` (libglvnd),
`libGLESv2.so.2`, `libgbm.so.1` and `libvulkan.so.1` as NEEDED entries, and the
consumer's closure (or the host's `/usr/lib`) must resolve them, together with
the Mesa EGL vendor and DRI drivers. A release check after the staging fails the
release unless `bin/scroll` has those four NEEDED entries and carries the gles2
and vulkan renderers, so a pixman-only build can no longer be released.

Plus the man pages: the release build enables `man-pages` and fails if any
page is missing. The tarball ships `usr/share/man/man{1,5,7}/<page>.gz`
(including `scroll-swayipc-compat.1.gz`) alongside the binaries. Apart from
`usr/bin/scroll`, every file of the tarball is byte-identical to the
pixman-only build of the same sources.

## 0.1.0

Built from upstream commit
`14f1ac948695e8e4587c6078180ce9a12891120b` (2026-12-09, the `1.13-dev` line
after `1.12.22`).

Shape: one glibc tarball for x86_64 Linux
(`cscroll-v0.1.0-x86_64-unknown-linux-gnu.tar.zst`) plus
`cscroll-v0.1.0-build-env.txt`. wlroots is linked static; the release build
purges the interpreter to `/lib64/ld-linux-x86-64.so.2`, removes RUNPATH,
and fails on any leftover `/nix/store/` string in a shipped file (the
Xwayland path is set to `/usr/bin/Xwayland` at build time, never blanked).

Consumer requirement (a deployment that takes this release in place of a compositor built from source): the compositor starts X
applications through the Xwayland program whose path was compiled in, `/usr/bin/Xwayland`. A host that does not provide a program at
that path (a Nix-managed desktop, for one) must set `WLR_XWAYLAND` to its own Xwayland program when it switches to this release, or
applications that need X stop starting. The switch change carries this as a line of its own.
