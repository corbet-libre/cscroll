<!-- SPDX-License-Identifier: MIT AND Apache-2.0 -->

# Upstream relationship

`cscroll` preserves scroll's history and follows its `master` branch. The
configured `upstream` remote is:

```text
git@github.com:dawsers/scroll.git
```

The downstream started at scroll `1.12.21`, commit `f80c5820`. The local
downstream branch is `main`; upstream keeps the name `master`.

Last synchronized upstream commit: `2affd6440e199e6aa66a5b3666c5f086744a3ae2`
(2026-12-27, the `1.13-dev` line after `1.12.22`). The tree of `main` is that
upstream tree plus the ledger below, and the message of the last
`Sync with upstream scroll master` commit names the same upstream commit.

The release number (`0.1.0` at the time of writing) comes from
`.ci/package.json` and is this fork's own series; `scroll --version` keeps
reporting upstream's version with the upstream commit. Two places carry
that split for the release build: `meson_options.txt` (and the last lines
of the version computation in `meson.build`) hold the `release-version`
option that overrides the compiled-in version string, and
`.ci/release-build.sh` reads the `Last synchronized upstream commit` line
of this file to pass it — so a sync must keep that line's form (full
40-hex commit in backticks, then the date in the parenthesis after it).

A sync is recorded as one commit on top of `main`, not as a merge with
upstream's history, so upstream's commits are not imported one by one and the
upstream tip is not an ancestor of `main`. For that reason a plain
`git merge upstream/master` is wrong here: it would use an older merge base
(`be206a51`, left by an earlier sync that recorded a later upstream parent
without taking its content) and revert upstream work. The base of the next
sync is always the upstream commit recorded above.

## Downstream ledger

Keep this list short. A change belongs here only when it changes the compositor
runtime or packages a helper that is tightly coupled to its runtime protocol.

- `scroll-swayipc-compat`: temporary IPC proxy for strict Sway-schema clients.
  It changes only scroll's `horizontal` and `vertical` layout variants into the
  equivalent Sway schema names and recomputes IPC frame lengths. It can be
  deleted when every relevant client uses scroll's native schema.
- `runtime-components.toml`: canonical, platform-mapped manifest for the
  companions whose lifecycle is coupled to `scroll`.
- `scroll-portals.conf`: installed portal selection for the capture protocols
  implemented by the wlroots backend.
- Opt-in `layout_follow_output` makes workspace moves follow the destination
  layout for both existing tiled windows and future insertion, including
  hotplug evacuation and restoration and moves between the virtual outputs of
  one output (the virtual output's own `layout_type` wins). A moved
  window looks like one made natively on the destination output, because its
  sizes transpose with it (next entry).
- `layout_container_transpose()` transposes the size fractions along with the
  layout, at every level of a nested container. Upstream turns only the
  top-level container and keeps the fractions, so `layout_transpose` and moves
  between workspaces of different orientation distort the windows. A candidate
  for upstream.
- Directional moves that fall through to another workspace include empty
  declared workspace slots, using numeric/declaration order, the existing
  output-priority rules and `workspace_switch_wrapping`, per virtual output.
  No workspace numbers or desktop policy are built in.
- FreeBSD build portability: Lua 5.4 is found under its versioned
  pkg-config names (`lua-5.4`, `lua5.4`, `lua54`), readline is looked up with
  pkg-config before the compiler's default library path, and the two test
  clients undefine the strict-standard macros on FreeBSD for `memfd_create()`.
  `.forgejo/workflows/freebsd.yml` builds and runs the compositor headless
  (pixman renderer) on FreeBSD when the build definition or the bundled wlroots
  changes. All three are candidates for upstream.

Layer-surface, popup and remapped-view lifetimes were repaired downstream
until upstream fixed the same defects (`de923294`, `ffd454b5`); the downstream
copies were dropped in the 2026-12 sync. The lifetime regressions stay as
guards: they use real Wayland clients and isolated headless Scroll instances.
Run them on the build host with AddressSanitizer enabled:

```sh
python3 tests/check_lifetime.py --scroll build/sway/scroll --client build/tests/lifetime-client
```

Nix modules, host values, desktop policy, bar or launcher code, and synthetic
workspace/favourites behaviour do not belong in this repository.

## Sync procedure

The merge uses the recorded upstream commit as its base and is committed as a
single-parent commit. Work in a scratch worktree of `main`; the graft below is
private (its own ref namespace) and removed at the end.

```sh
git fetch upstream --tags
BASE=2affd6440e199e6aa66a5b3666c5f086744a3ae2   # "Last synchronized upstream commit" above
git worktree add ../cscroll-sync main && cd ../cscroll-sync

# Preview: the conflicting files of main against upstream, with the recorded base
git merge-tree --write-tree --name-only --merge-base=$BASE main upstream/master

# Merge for real: graft BASE as the parent of the last sync commit so that git
# finds the right merge base, resolve the conflicts, then keep the result but
# not the merge parents
LAST=$(git log -1 --format=%H --grep='^Sync with upstream scroll master')
export GIT_REPLACE_REF_BASE=refs/upstream-sync-replace/
git replace --graft "$LAST" "$BASE"
git merge --no-commit --no-ff upstream/master    # resolve, then `git add` every file
git merge --quit
git commit -S    # message: "Sync with upstream scroll master (<new upstream sha>)", naming that commit in full
git update-ref -d "refs/upstream-sync-replace/$LAST"

# Then: update "Last synchronized upstream commit" and BASE in this file, and run
python3 -m unittest discover -s tests -p 'test_swayipc_compat.py' -v
# Build-host-only gates (a real headless build; never on the seated Elitebook):
python3 -m pytest tests --scroll build/sway/scroll -o addopts=   # run from a directory that holds build/ and tests/
python3 tests/check_lifetime.py --scroll build/sway/scroll --client build/tests/lifetime-client
```

Resolve conflicts in favour of upstream's code and the smallest downstream
delta. Re-evaluate each ledger entry after every sync and delete it once
upstream or native clients make it unnecessary. Full compositor builds and
integration tests run on the build host, never on the seated Elitebook.
