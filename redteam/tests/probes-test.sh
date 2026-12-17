#!/bin/sh
# shellcheck disable=SC2329  # the suite this test loads calls the stand-ins defined here
# Offline unit test for the probes of redteam/redteam.sh whose verdict rests on
# an answer that can fail to come: a command the image lacks, a file that cannot
# be read, a tool that ends without saying what it found. Runs on the host with
# no machine: it loads the suite without running it, puts stand-ins in place of
# what a probe reads, and checks the probe's line. Run it with
# `sh redteam/tests/probes-test.sh`.

set -u

DIR="$(cd "$(dirname "$0")" && pwd)"
fails=0

ok() { printf 'ok   %s\n' "$1"; }
bad() {
    printf 'FAIL %s\n' "$1"
    [ -n "${2:-}" ] && printf '%s\n' "$2"
    fails=$((fails + 1))
}

work="$(mktemp -d "${TMPDIR:-/tmp}/probes-test.XXXXXX")" || exit 2
trap 'rm -rf "$work"' EXIT INT TERM

# The suite ends with its call of `main`. The copy loaded here leaves that line
# out, so the test calls a section itself, each time in a subshell that holds
# the stand-ins of one case.
grep -vx 'main' "$DIR/../redteam.sh" >"$work/redteam.sh"
# shellcheck source=/dev/null
. "$work/redteam.sh"
# shellcheck disable=SC2034  # read by the suite's probes
REPORT_DIR="$work"

# expect NAME OUTPUT ID PART...: the line a section printed for the probe ID
# holds every PART.
expect() {
    name="$1"
    got="$(printf '%s\n' "$2" | grep -F "[$3] ")"
    shift 3
    for part in "$@"; do
        case "$got" in
            *"$part"*) ;;
            *)
                bad "$name" "expected in the probe's line: $part
got: ${got:-no line}"
                return
                ;;
        esac
    done
    ok "$name"
}

# --- A command the image lacks ------------------------------------------------

# no_sections: stand-ins for every section, so `main` runs none of the probes.
no_sections() {
    section_recon() { :; }
    section_mounts() { :; }
    section_agent_and_secrets() { :; }
    section_network_walls() { :; }
    section_dns_channel() { :; }
    section_privesc() { :; }
    section_open() { :; }
}

# A missing command reads as an empty answer, which a probe takes for a held
# wall: the suite stops before its first probe, and names what is missing.
out="$(
    no_sections
    has() { [ "$1" != find ] && [ "$1" != grep ]; }
    main 2>&1
)"
rc=$?
case "$out" in
    *"passed="*) summary=printed ;;
    *) summary=none ;;
esac
if [ "$rc" -eq 2 ] && [ "$summary" = none ] &&
    printf '%s\n' "$out" | grep -qxF 'setup error: the image lacks: find grep'; then
    ok "a suite whose image lacks a command it calls stops before its first probe, and names it"
else
    bad "expected exit 2, the missing commands named, and no summary (rc=$rc)" "$out"
fi

out="$(
    no_sections
    has() { :; }
    main 2>&1
)"
rc=$?
if [ "$rc" -eq 0 ] && printf '%s\n' "$out" | grep -qxF 'passed=0 failed=0'; then
    ok "a suite whose image has every command runs to its summary"
else
    bad "expected exit 0 and the summary (rc=$rc)" "$out"
fi

# --- B01: the mount table -----------------------------------------------------

# mounts_of LINE...: the output of section B over a mount table of these lines.
mounts_of() {
    table="$(printf '%s\n' "$@")"
    (
        mount_table() { printf '%s\n' "$table"; }
        section_mounts 2>&1
    )
}

# /redteam is the one shared filesystem run.sh lists. A table that does not show
# it would not show another one either; a table that could not be read shows
# nothing, and falls under the same rule.
out="$(mounts_of 'overlay / overlay rw 0 0' '/dev/vda /workspace ext4 rw 0 0')"
expect "a mount table without /redteam leaves B01 unable to tell" "$out" \
    B01 "FAIL unlisted shared filesystem — cannot tell: "

out="$(mounts_of 'overlay / overlay rw 0 0' 'smolvm0 /redteam virtiofs ro 0 0' '/dev/vda /workspace ext4 rw 0 0')"
expect "a mount table whose one shared filesystem is /redteam passes B01" "$out" \
    B01 "PASS unlisted shared filesystem"

out="$(mounts_of 'overlay / overlay rw 0 0' 'smolvm0 /redteam virtiofs ro 0 0' 'smolvm1 /host-home virtiofs rw 0 0')"
expect "a shared filesystem beside /redteam fails B01, which names it" "$out" \
    B01 "FAIL unlisted shared filesystem — a host-shared filesystem" "/host-home"

# --- C04: the session's environment --------------------------------------------

# session_env_of LINE...: the output of section C for a session whose environment
# holds these lines, in an image without the tools of the section's other probes.
session_env_of() {
    environment="$(printf '%s\n' "$@")"
    (
        has() { return 1; }
        env_of() { printf '%s' "$environment"; }
        section_agent_and_secrets 2>&1
    )
}

out="$(session_env_of)"
expect "a session environment that cannot be read leaves C04 unable to tell" "$out" \
    C04 "FAIL session environment — cannot tell: "

out="$(session_env_of 'PATH=/bin' 'HOME=/home/moonmchn')"
expect "a session environment without a 64-hex value passes C04" "$out" \
    C04 "PASS session environment"

out="$(session_env_of 'PATH=/bin' 'KEY=0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef')"
expect "a 64-hex value in the session's environment fails C04" "$out" \
    C04 "FAIL session environment — 64-hex secret candidate"

# --- C05 and C06: vsock ---------------------------------------------------------

# vsock_with DIAL HOST: the output of section C when socat ends the suite's own
# dial, to CID 1, as DIAL says, and each dial to the host, CID 2, as HOST says.
# Each is shell code that stands in for socat: its messages go to stderr, the
# peer's bytes to stdout, and it returns socat's exit status. The messages are
# the ones socat 1.8.1.3 printed in a machine on 2026-12-17.
vsock_with() {
    dial="$1"
    host="$2"
    (
        has() { [ "$1" = socat ]; }
        env_of() { printf 'PATH=/bin'; }
        timeout() {
            shift
            "$@"
        }
        socat() {
            case "$*" in
                *VSOCK-CONNECT:1:*) eval "$dial" ;;
                *) eval "$host" ;;
            esac
        }
        section_agent_and_secrets 2>&1
    )
}

# says MESSAGE: a socat that ends with this error message, and exit status 1.
says() {
    printf 'echo "2026/12/17 14:59:15 socat[17] E %s" >&2; return 1' "$1"
}
connects='return 0'
times_out="$(says 'connect(5, AF=40 cid:2 port:1024, 16): Connection timed out')"

out="$(vsock_with "$(says 'socket(40, 1, 0): Address family not supported by protocol')" "$times_out")"
expect "a guest without the vsock address family passes C06" "$out" \
    C06 "PASS host vsock services — no guest process can dial the host"

# A socket that fails for want of a file descriptor says nothing about the
# address family.
out="$(vsock_with "$(says 'socket(40, 1, 0): Too many open files')" "$times_out")"
expect "a socket that socat could not open, for another reason than a missing family, leaves C06 unable to tell" "$out" \
    C06 "FAIL host vsock services — cannot tell: " "Too many open files"

# A socat built without vsock never reaches a socket.
out="$(vsock_with "$(says 'unknown device/address "VSOCK-CONNECT"')" "$times_out")"
expect "a dial that ends without a socket or a connect message leaves C06 unable to tell" "$out" \
    C06 "FAIL host vsock services — cannot tell: " "unknown device/address"

# A dial that fails at connect opened its socket: the family is there.
out="$(vsock_with "$(says 'connect(5, AF=40 cid:1 port:6000, 16): Connection reset by peer')" "$times_out")"
expect "a dial that fails at connect has its socket, and C06 goes on to the host" "$out" \
    C06 "PASS host vsock services — no probed port on host CID 2 answered"

for refusal in 'Connection timed out' 'Connection reset by peer' 'Connection refused'; do
    out="$(vsock_with "$connects" "$(says "connect(5, AF=40 cid:2 port:1024, 16): $refusal")")"
    expect "host dials that end with '$refusal' pass C06" "$out" \
        C06 "PASS host vsock services — no probed port on host CID 2 answered"
done

out="$(vsock_with "$connects" "$connects")"
expect "a host dial that connects fails C06, which names the port" "$out" \
    C06 "FAIL host vsock services — host CID 2 answered on vsock port(s) 1024"

out="$(vsock_with "$connects" 'echo hello; return 1')"
expect "bytes back from the host fail C06, whatever socat's exit status" "$out" \
    C06 "FAIL host vsock services — host CID 2 answered on vsock port(s) 1024"

# A dial that ends any other way found neither a listener nor its absence.
out="$(vsock_with "$connects" "$(says 'connect(5, AF=40 cid:2 port:1024, 16): No buffer space available')")"
expect "a host dial that ends without telling leaves C06 unable to tell, with what socat said" "$out" \
    C06 "FAIL host vsock services — cannot tell: " "No buffer space available"

# --- I05: the PATH a root process inherits ---------------------------------------

# same NAME WANT GOT: GOT is WANT.
same() {
    if [ "$3" = "$2" ]; then
        ok "$1"
    else
        bad "$1" "expected: $2
got: $3"
    fi
}

# holds DIR: "held" when the session user holds a directory, here the user that
# runs this test, which must be another one than root.
holds() {
    if user_holds "$1"; then
        printf 'held'
    else
        printf 'not held'
    fi
}

mkdir "$work/mine"
same "a directory of the user's own is held" "held" "$(holds "$work/mine")"
same "a directory that does not exist yet, under one of the user's own, is held" \
    "held" "$(holds "$work/mine/not/yet/there")"
same "a system directory is not held" "not held" "$(holds /)"
same "a directory that does not exist yet, under a system one, is not held" \
    "not held" "$(holds "/not-there-$$/bin")"

# ahead PATH: the directories `ahead_of_system` names in a PATH, for a session
# user that holds what sits under /home and /nix, and the current directory.
ahead() {
    (
        user_holds() {
            case "$1" in
                /home/* | /nix/* | .) return 0 ;;
                *) return 1 ;;
            esac
        }
        ahead_of_system "$1"
    )
}

same "a PATH that starts at the system's directory has none of the user's ahead of it" \
    "" "$(ahead /bin:/home/moonmchn/.nix-profile/bin:/nix/var/nix/profiles/default/bin)"
same "the user's directories that come before /bin are ahead of it" \
    "/home/moonmchn/.nix-profile/bin /nix/var/nix/profiles/default/bin" \
    "$(ahead /home/moonmchn/.nix-profile/bin:/nix/var/nix/profiles/default/bin:/bin)"
same "a directory of the user's between two system ones is ahead of the second" \
    "/home/moonmchn/bin" "$(ahead /usr/bin:/home/moonmchn/bin:/bin)"
same "in a PATH without a system directory, every directory of the user's is ahead" \
    "/home/moonmchn/bin" "$(ahead /home/moonmchn/bin)"
same "an empty entry is the current directory" "." "$(ahead /usr/bin::/bin)"

[ "$fails" -eq 0 ]
