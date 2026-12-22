#!/usr/bin/env bash
# Checks that a base image archive keeps the guest contract (docs/SPEC.md, Guest contract) and
# that its Nix works, by running it in Docker, and that every layer unpacks under the engine.
#
# Usage: images-smoke-test.sh <docker-archive>
set -euo pipefail

archive=$1

image=$(docker load --input "$archive" | sed -n 's/^Loaded image: //p')
if [[ -z $image ]]; then
  echo "FAIL docker load named no image for $archive" >&2
  exit 1
fi
echo "Checking $image"

failures=0

# Runs a command and compares its output, stderr included, with what is expected.
expect() {
  local name=$1 expected=$2
  shift 2
  local actual
  actual=$("$@" 2>&1) || true
  if [[ $actual == "$expected" ]]; then
    echo "ok   $name"
  else
    echo "FAIL $name"
    echo "     expected: $expected"
    echo "     got:      $actual"
    failures=$((failures + 1))
  fi
}

as_user() { docker run --rm "$image" "$@"; }
as_root() { docker run --rm --user 0 "$image" "$@"; }
config() { docker image inspect --format "$1" "$image"; }

# Root's PATH, `/bin` alone, holds no grep, sed or find, and neither does moonmchn's outside a
# login shell: a check that needs one runs it here, on what the image prints.

# moonmchn's password field in the shadow file.
shadow_password() { as_root cat /etc/shadow | grep '^moonmchn:' | cut -d: -f2; }

# Prints every path outside moonmchn's own directories that ends at a file of moonmchn's, each
# link followed to its target. Whoever owns a directory replaces what it holds, so a system
# path that leads into the store hands what a root process runs or trusts to moonmchn. The
# walk stays on the root filesystem, so it leaves out what the runtime mounts, /proc among it.
# shellcheck disable=SC2016 # the walk runs in the image's shell.
paths_ending_at_moonmchn() {
  as_root sh -c '
    root=$(stat -c %d /)
    walk() {
      for path in "$1"/* "$1"/.[!.]* "$1"/..?*; do
        [ -e "$path" ] || continue
        case $path in /nix | /home/moonmchn | /tmp) continue ;; esac
        [ "$(stat -L -c %u "$path")" = 1000 ] && echo "$path"
        [ -d "$path" ] && [ ! -L "$path" ] && [ "$(stat -c %d "$path")" = "$root" ] && walk "$path"
      done
    }
    walk ""'
}

# Writes out root's programs, the files of /bin that are no links, one after the other.
# shellcheck disable=SC2016 # the loop runs in the image's shell.
programs() { as_user sh -c 'for file in /bin/*; do [ -L "$file" ] || cat "$file"; done'; }

# Counts the lines of root's programs that name a store path. A path a program names is one it
# may read or run, and moonmchn can create any path in the store.
store_paths_named() { programs | grep -c /nix/store; }

# Prints the ELF type of root's programs: 3 is position independent, which lets the kernel load
# a program at a different address in each process, and 2 is a fixed address. A statically
# linked program is fixed unless it is linked as a static PIE.
# shellcheck disable=SC2016 # the loop runs in the image's shell.
program_types() {
  as_user sh -c 'for file in /bin/*; do [ -L "$file" ] || od -An -tu2 -j16 -N2 "$file"; done' |
    tr -d ' ' | sort -u
}

# Counts the entries, across every layer of the archive, whose path starts with `/`. smolvm
# unpacks a registry image layer by layer and skips each such entry with a warning; Docker strips
# the `/` and keeps it, so no check run in Docker sees the loss.
absolute_entries() {
  tar -xOf "$archive" manifest.json | jq -r '.[0].Layers[]' | while read -r layer; do
    tar -xOf "$archive" "$layer" | tar -tP
  done | grep -c '^/'
}

expect "the contract user" "uid=1000(moonmchn) gid=1000(moonmchn) groups=1000(moonmchn)" as_user id moonmchn
expect "the default user is moonmchn" "moonmchn" as_user id -un
expect "sessions start in the home" "/home/moonmchn" as_user pwd
expect "moonmchn has no password" "!" shadow_password
expect "the shadow file is root's alone" "0 600" as_user stat -c "%u %a" /etc/shadow
# The engine reads the account files from outside the guest's root, where a symlink into
# /nix/store resolves to nothing; Docker resolves it inside, so check the file type itself.
expect "the account files are regular files" $'regular file\nregular file\nregular file\nregular file' \
  as_user stat -c %F /etc/passwd /etc/group /etc/shadow /etc/nsswitch.conf
expect "no sudo, no doas" "none" as_user sh -c "command -v sudo || command -v doas || echo none"
expect "sh, printf and tee for the announcement" "announced" as_user sh -c "printf announced | tee /dev/null"
# The daemon ends the sessions with `kill -s HUP -1`, run by the image's `sh`, whose kill has to
# take a signal by name and the process -1; dash's refuses the latter. Signal 0 delivers nothing
# and reports whether a process was there to take it, which the sleep makes sure of.
# shellcheck disable=SC2016 # $! expands inside the image.
expect "sh's kill reaches the user's processes" "reached" \
  as_user sh -c 'sleep 5 & kill -s 0 -1 && echo reached; kill $!'
# `mchn shell` runs `sh -l`: its line editing comes from readline, which bash has only when built
# with it, and readline reads how to drive the terminal from root's terminfo database.
expect "sh edits lines" "editing" as_user sh -c "set -o emacs && echo editing"
expect "terminfo holds the terminals a session names" $'0 0\n0 0\n0 0' \
  as_user stat -L -c "%u %g" /usr/share/terminfo/x/xterm-256color /usr/share/terminfo/v/vt100 \
  /usr/share/terminfo/d/dumb
expect "/usr/bin/env runs" "ok" as_user /usr/bin/env sh -c "echo ok"
expect "the store and the home belong to moonmchn" $'1000\n1000\n1000' \
  as_user stat -c %u /nix/store /nix/var/nix/db /home/moonmchn
expect "the system is root's, with no link into the store" "" paths_ending_at_moonmchn
expect "root's programs name no store path" "0" store_paths_named
expect "root's programs are position independent" "3" program_types
expect "a shared /tmp" "1777" as_user stat -c %a /tmp
expect "no entrypoint and no cmd" "null null" config "{{json .Config.Entrypoint}} {{json .Config.Cmd}}"
expect "every layer names its files relatively" "0" absolute_entries
# The config gives every process one PATH, root's included: `/bin` alone, so no root process
# resolves a name in a directory moonmchn holds. /etc/profile, which a login shell reads, puts
# moonmchn's own programs first, for moonmchn alone; `mchn exec` and `mchn shell` both start one.
# shellcheck disable=SC2016 # $PATH expands inside the image.
expect "the config's PATH is /bin alone, for every process" \
  "/bin" as_user sh -c 'echo "$PATH"'
# shellcheck disable=SC2016 # $PATH expands inside the image.
expect "a login shell puts moonmchn's own programs first" \
  "/home/moonmchn/.local/bin:/home/moonmchn/.nix-profile/bin:/nix/var/nix/profiles/default/bin:/bin" \
  as_user sh -l -c 'echo "$PATH"'
# shellcheck disable=SC2016 # $PATH expands inside the image.
expect "a login shell leaves root's PATH at /bin alone" \
  "/bin" as_root sh -l -c 'echo "$PATH"'
expect "a one-off install works, as mchn exec runs it" "Hello, world!" \
  as_user sh -l -c 'exec "$@"' sh sh -c "nix profile add nixpkgs#hello >/dev/null 2>&1 && hello"
# PKG_CONFIG_PATH names directories moonmchn holds, so the config gives it to no process, root's
# included, and /etc/profile sets it for moonmchn alone: its own profile's two pkg-config
# directories, then the default profile's. pkg-config is the image's own, and so is openssl,
# in the default profile; zlib, once installed, keeps its file under share, and libyaml under
# lib.
# shellcheck disable=SC2016 # the variable expands inside the image.
expect "the config gives no process a PKG_CONFIG_PATH" \
  "unset" as_user sh -c 'echo "${PKG_CONFIG_PATH-unset}"'
# shellcheck disable=SC2016 # the variable expands inside the image.
expect "a login shell leaves root without a PKG_CONFIG_PATH" \
  "unset" as_root sh -l -c 'echo "${PKG_CONFIG_PATH-unset}"'
expect "the image's pkg-config finds its openssl and the libraries moonmchn installs" "found" \
  as_user sh -l -c 'exec "$@"' sh sh -c \
  "nix profile add nixpkgs#zlib.dev nixpkgs#libyaml.dev >/dev/null 2>&1 && pkg-config --print-errors --exists openssl zlib yaml-0.1 && echo found"
# The commands the default profile adds, resolved by name in a login shell, as a session finds
# them. The loop prints the names it misses.
# shellcheck disable=SC2016 # the loop runs in the image's shell.
expect "a login shell finds the default profile's tools" "" \
  as_user sh -l -c 'for tool in grep sed awk find xargs diff cmp tar gzip xz bzip2 curl less which; do command -v "$tool" >/dev/null || echo "$tool"; done'
expect "curl verifies TLS with the image's certificates" "200" \
  as_user sh -l -c 'exec "$@"' sh curl -sS -o /dev/null -w '%{http_code}' https://cache.nixos.org/nix-cache-info
# The config's LANG makes the tools Nix builds against glibc read text as UTF-8: gawk counts `è`,
# two bytes, as one character.
expect "the tools from Nix read UTF-8" "1" \
  as_user sh -l -c 'exec "$@"' sh awk 'BEGIN { print length("è") }'
# No login program runs before a session, so the config says what one would, to every process.
# printenv reads the environment itself: the shell fills in a SHELL of its own when it has none.
expect "the config names the shell, the temporary directory and the time zone" $'/bin/sh\n/tmp\nUTC' \
  as_root printenv SHELL TMPDIR TZ
expect "a login shell names its user" $'moonmchn\nmoonmchn' as_user sh -l -c 'printenv USER LOGNAME'
expect "root's login shell names root" $'root\nroot' as_root sh -l -c 'printenv USER LOGNAME'
# The compiler's search paths name directories moonmchn holds, as PKG_CONFIG_PATH does, so
# /etc/profile sets them for moonmchn alone.
expect "a login shell gives moonmchn the compiler's search paths" \
  $'/home/moonmchn/.nix-profile/include:/nix/var/nix/profiles/default/include\n/home/moonmchn/.nix-profile/include:/nix/var/nix/profiles/default/include\n/home/moonmchn/.nix-profile/lib' \
  as_user sh -l -c 'printenv C_INCLUDE_PATH CPLUS_INCLUDE_PATH LIBRARY_PATH'
expect "a login shell leaves root without them" "" \
  as_root sh -l -c 'printenv C_INCLUDE_PATH CPLUS_INCLUDE_PATH LIBRARY_PATH'
# /etc/profile sets the prompt of an interactive shell. `-i` makes one with no terminal, and
# says so on stderr.
# shellcheck disable=SC2016 # $PS1 expands inside the image.
expect "an interactive login shell's prompt names the user, the machine and the directory" '\u@\h:\w\$ ' \
  as_user sh -c 'sh -l -i -c "echo \"\$PS1\"" 2>/dev/null'

if ((failures > 0)); then
  echo "$failures check(s) failed for $image" >&2
  exit 1
fi
