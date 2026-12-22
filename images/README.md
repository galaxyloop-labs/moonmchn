# Moon MCHN images

The official images Moon MCHN machines boot, built with Nix `dockerTools` from nixpkgs
unstable. Each one keeps the guest contract in [SPEC.md](../docs/SPEC.md#guest-contract).

## Kinds and names

| Directory | Kind | Published as |
|---|---|---|
| `images/<base>/` | A base image a machine boots | `ghcr.io/galaxyloop-labs/moonmchn:<base>` |
| `images/packs/<name>/` | A pack stacked onto `default` (not built yet) | `ghcr.io/galaxyloop-labs/moonmchn/packs/<name>:latest` |
| `images/services/<name>/` | A service sidekick (not built yet) | `ghcr.io/galaxyloop-labs/moonmchn/services/<name>:latest` |

- A directory directly under `images/` is a base. `lib`, `packs`, `services` and `latest` are
  reserved and never name one.
- `moonmchn:latest` points at `moonmchn:default`, so a reference without a tag boots the
  default image.
- Every published tag is an index holding `linux/arm64` and `linux/amd64`. Each build also
  gets an immutable tag, `<base>-<date>-<commit>` for a base and `<date>-<commit>` otherwise,
  so a digest a machine's spec pins keeps a name when the moving tag moves.

## Layout

```
images/
  flake.nix        # one output per image, per platform
  flake.lock       # the newest nixpkgs revision tried
  lib/             # the guest contract and the per-directory revision
  default/
    default.nix
    nixpkgs.json   # the nixpkgs revision this image last built with
```

## Revisions

- Every image directory builds from the nixpkgs revision in its own `nixpkgs.json`: the `rev`
  it last built and passed its checks with, and that revision's `narHash`.
- `flake.lock` holds the newest revision tried. A bump moves each directory's
  `nixpkgs.json` to it once the image builds and passes its checks there. A directory that
  fails stays on its own revision, so one broken build never holds back another image.
- A held directory keeps its old revision's vulnerabilities, so it is listed below until it
  builds again.

### Held directories

None.

## `default`

- The guest contract: the `moonmchn` user (uid 1000, no password), its home as `WORKDIR`,
  `/tmp`.
- A system that is root's: GNU coreutils and bash, which is also `sh`, in `/bin`,
  `/usr/bin/env`, and Nix's configuration and the CA bundle in `/etc`. Each is a file of the
  image's own, with no link into the store, so the session user replaces none of them.
- The two programs in `/bin`, `coreutils` and `bash`, are statically linked and position
  independent: each is one file that loads nothing from the store, at a different address in
  each process.
- Line editing in the shell: bash carries readline, linked with an ncurses that reads terminal
  descriptions from `/usr/share/terminfo`, a directory of root's. For root it reads nowhere
  else; the session user may add terminals of its own through `TERMINFO`, `TERMINFO_DIRS` or
  `~/.terminfo`, which ncurses reads first. `/usr/share/terminfo` holds `xterm`,
  `xterm-256color`, `screen`, `screen-256color`, `tmux`, `tmux-256color`, `vt100`, `vt220`,
  `linux` and `dumb`; under a `TERM` it lacks, lines still edit, redrawn as on a dumb terminal.
- The tools scripts and installers assume: `grep`, `sed`, `awk`, `find`, `xargs`, `diff`, `cmp`,
  `tar`, `gzip`, `xz`, `bzip2`, `curl`, `less` and `which`. They are the session user's, in
  Nix's default profile beside Nix, OpenSSL and `pkg-config`, so root's `PATH` has none of
  them. Anything else, such as git, an editor or a compiler, is one `nix profile add` away.
- A `PATH` of `/bin` alone for every process, root's included, so no root process resolves a
  name in a directory the session user holds. A login shell reads `/etc/profile`, which puts
  the session user's two directories first for any user but root: its own profile, and Nix's
  default profile, `/nix/var/nix/profiles/default`, where Nix, OpenSSL and `pkg-config` live.
  `mchn exec` and `mchn shell` both start a login shell, so a package `moonmchn` installs wins
  by name there, even over a command of `/bin`. A root process names `nix`, `openssl` and
  `pkg-config` by their full path.
- A `PKG_CONFIG_PATH` for the session user alone, which `/etc/profile` sets beside `PATH`: its
  own profile's `lib/pkgconfig` and `share/pkgconfig`, then the default profile's
  `lib/pkgconfig`, where OpenSSL keeps its files. The image's `pkg-config` then finds OpenSSL
  and any library `moonmchn` installs with its development files, such as
  `nixpkgs#libyaml.dev`. The config sets none, so root has none.
- Single-user Nix owned by `moonmchn`, with `nix-command` and `flakes` on, and `nixpkgs`
  pinned to the image's own revision. A one-off install inside a machine:

  ```sh
  nix profile add nixpkgs#ripgrep
  ```

  It needs `github.com`, `codeload.github.com` and `cache.nixos.org` in `[egress] allow`,
  which `mchn setup`'s `allow = ["*"]` covers. An install lives on the machine's disk: it
  survives `mchn stop`, and goes with `mchn delete`, or with the stop of a machine started
  with `--ephemeral`.

## Building

Building needs Nix 2.34 or later with flakes. Images are Linux images:
on macOS, Nix needs a Linux builder, such as nix-darwin's `nix.linux-builder`.

`nix fmt`, from the repository's root, formats the Nix code here with the root flake's
`nixfmt`; `make nix-fmt-check` fails on a file that needs it.

```sh
nix build ./images#packages.aarch64-linux.default   # or x86_64-linux
```

`result` is a gzipped `docker save` archive. `mchn start` takes an archive whose name ends in
`.tar.gz`, so copy it first:

```sh
cp -L result default.tar.gz
mchn start try --image "$PWD/default.tar.gz"
```

`docker load -i result` loads it into Docker for a look inside.

## Publishing

CI publishes every image, and nothing is pushed from a laptop. The checks below certify an
image; no person does.

| Workflow | Runs | Does |
|---|---|---|
| `images-check` | on pull requests touching images | `nix fmt -- --ci`; builds every image on both platforms and smoke-tests it |
| `images-publish` | on pushes to `main` touching images, or by hand | builds and smoke-tests, then signs and publishes each image on its own |
| `images-bump` | Mondays at 05:17 UTC, or by hand for a CVE | moves `flake.lock` to the newest nixpkgs-unstable, tries each image behind it, commits to `main` the revisions that passed and the held list |

- **One image at a time:** every image builds, and publishes, in jobs of its own, so one failure
  stops no other.
- **Smoke test** (`.github/scripts/images-smoke-test.sh`): the guest contract, the account
  files as regular files (the engine reads them from outside the guest's root), the store's
  owner, a system that is root's with no link into the store, whose programs name no store
  path and are position independent, the `PATH` of the config and of a login shell, the default
  profile's tools, a `curl` that verifies TLS, a one-off `nix profile add nixpkgs#hello`, a
  `PKG_CONFIG_PATH` that the config and root's login shell lack and through which the image's
  `pkg-config` finds OpenSSL and two installed libraries, and no layer entry whose path starts
  with `/` (the engine skips those when it pulls from a registry).
- **Unchanged images stay put:** an image whose platforms' configs equal those the moving tag
  holds is not republished, so the bump republishes only what moved.
- **Order:** each platform's manifest is pushed under `<tag>-<arch>`, a manifest list joins them
  under the immutable tag, cosign signs it keyless with the workflow's identity, then the moving
  tag and its aliases move to it. A provenance attestation goes with it.
- **Verify** a published image:

  ```sh
  cosign verify ghcr.io/galaxyloop-labs/moonmchn:default \
    --certificate-identity-regexp '^https://github.com/galaxyloop-labs/moonmchn/' \
    --certificate-oidc-issuer https://token.actions.githubusercontent.com
  gh attestation verify oci://ghcr.io/galaxyloop-labs/moonmchn:default --owner galaxyloop-labs
  ```

### Setup, once

- **The bump's GitHub App:** a push made with `GITHUB_TOKEN` runs no workflow, so the bump
  commits through an App, and its push runs `images-publish`.
  - Create an App with the repository permission Contents: read and write, and install it on
    this repository.
  - Store its id in the repository variable `IMAGES_BUMP_APP_ID`, its private key in the secret
    `IMAGES_BUMP_APP_PRIVATE_KEY`.
  - If `main` is protected, let the App bypass the rule, so it can push.
- **Public packages:** a new package starts private on ghcr.io. Once its first publish lands,
  make it public in its package settings (Package settings, Danger Zone, Change visibility),
  since the Moon MCHN daemon resolves images anonymously.
