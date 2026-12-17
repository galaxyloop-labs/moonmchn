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

[ "$fails" -eq 0 ]
