# Moon MCHN Changelog

## v0.5.0 - 2026-12-22

### Features

- Ship common tools and a login environment in the default image [#25](https://github.com/galaxyloop-labs/moonmchn/pull/25) (@jodosha)

### Bug Fixes

- **BREAKING** Give root a PATH of /bin alone in the default image, and ship pkg-config [#24](https://github.com/galaxyloop-labs/moonmchn/pull/24) (@jodosha)

  `mchn exec` runs its command through a login shell, as `mchn shell` already did:
  `sh -l -c 'exec "$@"' sh <command…>`. The image's `/etc/profile` and the user's `~/.profile` run
  first, and the `PATH` they leave is the command's. On the default image, a package installed with
  Nix runs in place of a `/bin` command of the same name under `mchn exec` too. On an image whose
  `/etc/profile` assigns `PATH`, such as `golang:alpine` or `debian:stable-slim`, a directory the
  image added through `ENV` leaves `PATH`. In the default image, root and pid 1 get `PATH=/bin`
  alone and no `PKG_CONFIG_PATH`, which `/etc/profile` sets for the session user. A machine created
  before keeps its image, and root's old `PATH` and `PKG_CONFIG_PATH`, until `mchn delete`.

  1. Install before starting a machine from the new default image:
     `cargo install moonmchn-cli --locked`. An older `mchn exec` finds neither `nix` nor an
     installed package there, and has no `PKG_CONFIG_PATH`.
  2. Where an image's profile drops a directory, call the program by its full path:
     `mchn exec x -- /usr/local/go/bin/go version`.
  3. To give an existing machine root's new `PATH` and the session user's `PKG_CONFIG_PATH`:
     `mchn delete x`, then `mchn start x`.

## v0.4.0 - 2026-12-21

### Features

- **BREAKING** Durable machines [#12](https://github.com/galaxyloop-labs/moonmchn/pull/12) (@jodosha)

  Machines are durable: `mchn stop` keeps a machine's disk, and a machine
  keeps its image, until `mchn delete`. A script that relied on `mchn stop x && mchn start x`
  for a fresh machine passes `--ephemeral`, or runs `mchn delete x && mchn start x`. Mount
  sources must be host directories. The daemon no longer reads the records of machines that
  v0.3.1 or earlier started.

  1. Before installing, stop the daemon and every machine with the version installed now:
     `mchn daemon stop --force`. That version discards each machine's disk as it stops it.
  2. Install: `cargo install moonmchn-cli --locked`.
  3. In `config.toml` (`$MOONMCHN_HOME/config.toml`, else `$XDG_CONFIG_HOME/moonmchn/config.toml`,
     else `~/.config/moonmchn/config.toml`), delete each `[[mounts]]` entry whose `source` is
     a URL, such as `s3://bucket/prefix`.
  4. Start the daemon: `mchn daemon start`.

### Bug Fixes

- **BREAKING** Root-owned system binaries [#21](https://github.com/galaxyloop-labs/moonmchn/pull/21) (@jodosha)

  The default image ships GNU coreutils and bash in place of BusyBox. 312 commands
  leave `PATH`, among them `grep`, `sed`, `awk`, `find`, `xargs`, `tar`, `gzip`, `ps`, `less`, `vi`,
  `wget` and `ping`. coreutils comes without ACL, extended attributes, GMP and `stdbuf`. `nix` and
  `openssl` moved from `/bin` to `/nix/var/nix/profiles/default/bin`, which is on `PATH`, and
  OpenSSL's headers and libraries from `/include` and `/lib` to `/nix/var/nix/profiles/default`.
  `PATH` now starts at `/bin`: under `mchn exec`, a package installed with Nix no longer runs in
  place of a `/bin` command of the same name. Under `mchn shell` it still does.

  1. Install the commands a machine needs with Nix, inside the machine:
     `nix profile add nixpkgs#gnugrep`.
  2. In scripts, call `nix` and `openssl` by name where they call `/bin/nix` or `/bin/openssl`.
  3. Where `mchn exec` must run an installed package that shares its name with a `/bin` command,
     call it by path: `/home/moonmchn/.nix-profile/bin/<name>`.
- **deps**: Bump `pin-project-lite` because yanked (@jodosha)
- **deps**: Bump `serde`, `serde_core`, `serde_derive` because of yanked version of `serde_derive` (@jodosha)
- **deps**: Bump `serde_json` for RUSTSEC-2026-0659 (@jodosha)

### Documentation

- Reorder ROADMAP, features ahead of the sandbox (@jodosha)

### Chores

- Release v0.4.0 (@jodosha)
- **deps**: Bump the github-actions group with 3 updates [#23](https://github.com/galaxyloop-labs/moonmchn/pull/23) (@dependabot[bot])
- **deps**: Bump the cargo group across 1 directory with 2 updates [#22](https://github.com/galaxyloop-labs/moonmchn/pull/22) (@dependabot[bot])
- **deps**: Bump the cargo group across 1 directory with 4 updates [#20](https://github.com/galaxyloop-labs/moonmchn/pull/20) (@dependabot[bot])
- **deps**: Bump the cargo group across 1 directory with 3 updates [#18](https://github.com/galaxyloop-labs/moonmchn/pull/18) (@dependabot[bot])
- **deps**: Bump the github-actions group with 4 updates [#19](https://github.com/galaxyloop-labs/moonmchn/pull/19) (@dependabot[bot])

## v0.3.1 - 2026-12-03

### Bug Fixes

- Egress enforcement window [#16](https://github.com/galaxyloop-labs/moonmchn/pull/16) (@jodosha)

### Tests

- Redteam suite [#17](https://github.com/galaxyloop-labs/moonmchn/pull/17) (@jodosha)

### Chores

- Release v0.3.1 (@jodosha)
- **deps**: Bump the github-actions group with 6 updates [#14](https://github.com/galaxyloop-labs/moonmchn/pull/14) (@dependabot[bot])
- **deps**: Bump the cargo group across 1 directory with 3 updates [#15](https://github.com/galaxyloop-labs/moonmchn/pull/15) (@dependabot[bot])
- **deps**: Bump cachix/install-nix-action [#11](https://github.com/galaxyloop-labs/moonmchn/pull/11) (@dependabot[bot])
- **deps**: Bump the cargo group across 1 directory with 3 updates [#13](https://github.com/galaxyloop-labs/moonmchn/pull/13) (@dependabot[bot])

## v0.3.0 - 2026-11-27

### Features

- **BREAKING** Mounts are live views of the host; removed `staged` from config [#9](https://github.com/galaxyloop-labs/moonmchn/pull/9) (@jodosha)

  Mounts no longer take `staged`: every host mount is a live view of its directory.

  1. Before installing, stop the daemon and every machine: `mchn daemon stop --force`.
     As before, stopping a machine discards its disks.
  2. Install: `cargo install moonmchn-cli --locked`.
  3. Delete each `staged = …` line under `[[mounts]]` in `config.toml`
     (`$MOONMCHN_HOME/config.toml`, else `$XDG_CONFIG_HOME/moonmchn/config.toml`,
     else `~/.config/moonmchn/config.toml`).
  4. Start the daemon: `mchn daemon start`.

### Bug Fixes

- **deps**: Bump url to 2.5.9 for RUSTSEC-2026-0592 (@jodosha)

### Chores

- Release v0.3.0 (@jodosha)

## v0.2.1 - 2026-11-18

### Bug Fixes

- Cap each machine's log lines and rotate the daemon log at 8 MiB [#8](https://github.com/galaxyloop-labs/moonmchn/pull/8) (@jodosha)

### Documentation

- ROADMAP (@jodosha)

### Chores

- Release v0.2.1 (@jodosha)
- **deps**: Bump toml to 1.2.1+spec-1.1.0 [#7](https://github.com/galaxyloop-labs/moonmchn/pull/7) (@dependabot[bot])

## v0.2.0 - 2026-11-12

### Bug Fixes

- Discard stop announcement output at the engine client [#6](https://github.com/galaxyloop-labs/moonmchn/pull/6) (@jodosha)
- Ignore the host's Docker logins when starting a machine [#5](https://github.com/galaxyloop-labs/moonmchn/pull/5) (@jodosha)
- Refuse plain HTTP when resolving a registry image [#3](https://github.com/galaxyloop-labs/moonmchn/pull/3) (@jodosha)
- Run sessions as uid 1000 on any image [#2](https://github.com/galaxyloop-labs/moonmchn/pull/2) (@jodosha)

### Documentation

- OpenSSF Best Practices badge (@jodosha)
- Code guidelines (@jodosha)

### Tests

- Fuzz the egress preamble and the claimed TLS name (@jodosha)

### Build

- Build release crates in a job without the publishing token [#4](https://github.com/galaxyloop-labs/moonmchn/pull/4) (@jodosha)
- Run `cargo deny` and `cargo audit` on pull requests, `main` and weekly (@jodosha)
- CONTRIBUTING.md (@jodosha)
- CodeQL Rust check (@jodosha)

### Chores

- Release v0.2.0 (@jodosha)
- Release automation (@jodosha)
- Gitignore `docs/` (@jodosha)

## v0.1.0 - 2026-11-09

### Features

- Default image builder (@jodosha)
- **BREAKING** Unnest `mchn machine *` commands at root (@jodosha)
- **BREAKING** Spacecraft -> Moon MCHN (@jodosha)
- Judge every guest flow against the [egress] lists (@jodosha)
- Add machine images, sessions and stop announcements (@jodosha)
- Add `machine start|stop|status|list` commands (@jodosha)
- Add daemon start, stop and status commands (@jodosha)
- Add setup command (@jodosha)
- Scaffold library and CLI (@jodosha)

### Bug Fixes

- Ship the default image's Nix store in one layer with relative paths (@jodosha)
- Start `ghcr.io/galaxyloop-labs/moonmchn:default` by default (@jodosha)

### Documentation

- CHANGELOG (@jodosha)
- Move SPEC, SECURITY, ROADMAP, and a new DEVELOPMENT under `docs/` (@jodosha)
- README splash image (@jodosha)
- README "How it compares" section (@jodosha)

### Tests

- Wait for the shell to exit before the probe's stdout deadline (@jodosha)

### Build

- Release workflows (@jodosha)
- Run `make ci` on Linux and macOS, and audit the workflows (@jodosha)

### Chores

- **deps**: Bump the cargo group with 5 updates [#1](https://github.com/galaxyloop-labs/moonmchn/pull/1) (@dependabot[bot])
- DNS clarifications in `SPEC.md` (@jodosha)
- README, SECURITY policy, and ROADMAP (@jodosha)
- CHANGELOG (@jodosha)
- Enforce strict Rust idioms with deny-level lints (@jodosha)
- Bump smolmachines to 1.32.2 (@jodosha)
- Add Nix dev shell and gitignore (@jodosha)
