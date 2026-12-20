<!-- SPDX-License-Identifier: MIT AND Apache-2.0 -->

# cscroll releases

The release number is this fork's own series (`cscroll-v0.1.0`, …), published
from `.ci/package.json`. Upstream's number is never ours: `scroll --version`
reports upstream's version together with the upstream commit it was built
from, deterministically (see `meson_options.txt` / `meson.build` and
`UPSTREAM.md`).

## 0.1.1

Same shape as 0.1.0, plus the man pages: the release build now enables
`man-pages` and fails if any page is missing. The tarball ships
`usr/share/man/man{1,5,7}/<page>.gz` (including
`scroll-swayipc-compat.1.gz`) alongside the binaries.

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
