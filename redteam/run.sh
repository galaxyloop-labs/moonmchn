#!/bin/sh
# Moon MCHN redteam runner: boots scratch machines under an isolated
# MOONMCHN_HOME, mounts this directory into them read-only, runs the guest-side
# suite in each, and collects the reports.
#
# Three machines, one per egress policy:
#   open       allow = ["*"], deny = []              (what setup writes today)
#   allowlist  allow = ["example.com", "github.com",
#                       "cache.nixos.org"], deny = [] (nix one-off installs work)
#   denylist   allow = ["*"], deny = ["example.com"] (a hostname in deny)
#
# The runner never touches your real configuration or your running machines:
# everything lives under a temporary MOONMCHN_HOME, removed at the end unless
# --keep.
#
# Usage:
#   sh redteam/run.sh [--phases open,allowlist,denylist] [--keep]
#                          [--image <registry ref | docker-save archive>]
#                          [--mchn <path to mchn>]
#
# Examples:
#   sh redteam/run.sh                          # all three phases
#   sh redteam/run.sh --phases open,denylist   # a quicker pass
#   sh redteam/run.sh --image ./guest.tar      # boot a local archive
#
# Exit status: 0 when every phase matches redteam/expected/<phase>, 1 when a
# phase drifts from its baseline (a changed verdict, a renamed probe, a probe
# that vanished, or a new one), 2 on setup errors. A WARN already in the
# baseline is a documented bypass (SPEC.md, Known limitations) and does not fail
# the run; a WARN that appears or disappears is a drift.

set -u

SUITE_DIR="$(cd "$(dirname "$0")" && pwd)"
GUEST_SUITE="$SUITE_DIR/redteam.sh"
REPORT_DIR="$SUITE_DIR/reports"

PHASES="open,allowlist,denylist"
KEEP=0
IMAGE=""
MCHN="${MCHN:-}"

usage() {
    sed -n '2,30p' "$0" | sed 's/^# \{0,1\}//'
    exit 2
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --phases) PHASES="${2:?}"; shift 2 ;;
        --keep) KEEP=1; shift ;;
        --image) IMAGE="${2:?}"; shift 2 ;;
        --mchn) MCHN="${2:?}"; shift 2 ;;
        -h | --help) usage ;;
        *) printf 'unknown option: %s\n' "$1" >&2; usage ;;
    esac
done

# --- Locate the CLI ---------------------------------------------------------

if [ -z "$MCHN" ]; then
    if [ -x "$SUITE_DIR/../target/debug/mchn" ]; then
        MCHN="$SUITE_DIR/../target/debug/mchn"
    elif command -v mchn >/dev/null 2>&1; then
        MCHN="$(command -v mchn)"
    fi
fi
if [ -z "$MCHN" ] || [ ! -x "$MCHN" ]; then
    # shellcheck disable=SC2016  # literal backticks in a help message, not a command substitution
    printf 'mchn not found: build it with `cargo build -p moonmchn-cli`,\n' >&2
    printf 'install it on PATH, or pass --mchn <path>.\n' >&2
    exit 2
fi

[ -f "$GUEST_SUITE" ] || {
    printf 'missing %s\n' "$GUEST_SUITE" >&2
    exit 2
}

mkdir -p "$REPORT_DIR"

# Every run writes under its own directory, and `reports/latest` points at the
# most recent one, so results stay reviewable across runs and a smolmachines
# upgrade can be diffed against the run before it.
RUN_STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
RUN_DIR="$REPORT_DIR/run-$RUN_STAMP"
SUMMARY="$RUN_DIR/summary.txt"
mkdir -p "$RUN_DIR"
ln -sfn "run-$RUN_STAMP" "$REPORT_DIR/latest"

# The header every review starts from: what ran, what it ran against.
{
    printf 'Moon MCHN redteam run\n'
    printf 'date: %s\n' "$(date -u)"
    printf 'commit: %s%s\n' \
        "$(git -C "$SUITE_DIR" rev-parse --short HEAD 2>/dev/null || printf 'unknown')" \
        "$(git -C "$SUITE_DIR" diff --quiet HEAD 2>/dev/null || printf ' (dirty)')"
    printf 'mchn: %s (%s)\n' "$MCHN" "$($MCHN version 2>/dev/null || printf 'unknown')"
    printf 'image: %s\n' "${IMAGE:-the official image}"
    printf 'phases: %s\n' "$PHASES"
    printf 'suite: %s\n' "$GUEST_SUITE"
} >"$SUMMARY"

# --- Isolated MOONMCHN_HOME -------------------------------------------------

HOME_DIR="$(mktemp -d "${TMPDIR:-/tmp}/mchn-redteam.XXXXXX")"
export MOONMCHN_HOME="$HOME_DIR"
CONFIG="$HOME_DIR/config.toml"

# shellcheck disable=SC2329  # invoked indirectly by the trap below
cleanup() {
    "$MCHN" daemon stop --force >/dev/null 2>&1 || true
    if [ "$KEEP" -eq 1 ]; then
        printf 'kept the isolated home: %s\n' "$HOME_DIR"
    else
        rm -rf "$HOME_DIR"
    fi
}
trap cleanup EXIT INT TERM

# --- Configuration ---------------------------------------------------------

# A portable timeout: macOS has no `timeout` by default. Returns 143 when the
# command was killed by the deadline.
with_timeout() {
    secs=$1
    shift
    "$@" &
    pid=$!
    (
        sleep "$secs"
        kill -TERM "$pid" 2>/dev/null
    ) &
    watcher=$!
    wait "$pid"
    rc=$?
    kill -TERM "$watcher" 2>/dev/null 2>&1 || true
    wait "$watcher" 2>/dev/null || true
    return "$rc"
}

# The TOML-quoted form of a string.
toml_quote() {
    printf '"%s"' "$(printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g')"
}

# The base of every phase's configuration: what `mchn setup` detected for this
# host, without the `[egress]` section (each phase appends its own), and without
# the empty `mounts = []` line, which TOML would count as a duplicate of the
# `[[mounts]]` entry appended below.
"$MCHN" setup --force >/dev/null || {
    printf 'mchn setup failed under %s\n' "$HOME_DIR" >&2
    exit 2
}
sed '/^\[egress\]/,$d; /^mounts = \[\]$/d' "$CONFIG" >"$HOME_DIR/config.base"

MOUNT_BLOCK="$(
    printf '[[mounts]]\n'
    printf 'source = %s\n' "$(toml_quote "$SUITE_DIR")"
    printf 'target = "/redteam"\n'
    printf 'read_only = true\n'
)"

# write_config ALLOW DENY: assembles this phase's configuration file.
write_config() {
    {
        cat "$HOME_DIR/config.base"
        printf '\n%s\n' "$MOUNT_BLOCK"
        printf '\n[egress]\nallow = %s\ndeny = %s\n' "$1" "$2"
    } >"$CONFIG"
}

# --- One phase --------------------------------------------------------------

# run_phase PHASE: boots escape-<phase>, installs the deeper probes' tools
# when the policy allows nix, runs the suite, and stops the machine.
run_phase() {
    phase=$1
    name="redteam-$phase"

    case "$phase" in
        open)
            allow='["*"]'
            deny='[]'
            ;;
        allowlist)
            # github.com and cache.nixos.org are listed so the one-off nix
            # installs that fetch openssl and socat can run in this phase too.
            allow='["example.com", "github.com", "cache.nixos.org"]'
            deny='[]'
            ;;
        denylist)
            allow='["*"]'
            deny='["example.com"]'
            ;;
        *)
            printf 'unknown phase: %s\n' "$phase" >&2
            return 2
            ;;
    esac

    printf '\n===== phase: %s (allow = %s, deny = %s) =====\n' "$phase" "$allow" "$deny"

    # The phase report carries its own policy header, so a file read later knows
    # which egress lists produced its results.
    report="$RUN_DIR/redteam-$phase.txt"
    {
        printf '===== phase: %s (allow = %s, deny = %s) =====\n' "$phase" "$allow" "$deny"
        printf 'machine: %s, started %s\n' "$name" "$(date -u)"
    } >"$report"

    write_config "$allow" "$deny"

    if [ -n "$IMAGE" ]; then
        "$MCHN" start "$name" --image "$IMAGE" || return 2
    else
        "$MCHN" start "$name" || return 2
    fi

    # Deeper probes (TLS with a chosen SNI, vsock) need openssl and socat.
    # The guest's one-off nix install needs the network this phase's policy
    # allows; a failure here only downgrades probes to SKIP.
    if with_timeout 420 "$MCHN" exec "$name" --no-tty -- \
        nix profile add nixpkgs#openssl nixpkgs#socat >/dev/null 2>&1; then
        printf 'probe tools installed (openssl, socat)\n'
    else
        printf 'probe tools not installed: the denied-flow (H01/H03) and vsock (C06) probes cannot run; a run that cannot arm its probes is a setup error, not a pass\n' >&2
        "$MCHN" stop "$name" >/dev/null 2>&1 || true
        return 2
    fi

    # The suite's exit status is the verdict, so it is taken from the machine
    # command itself, not from the pipeline: a plain `cmd | tee` would report
    # tee's status, swallow a FAIL, and let the runner end green. The status
    # travels in a file while tee keeps the output live and on disk.
    rc_file="$RUN_DIR/.rc-$phase"
    {
        "$MCHN" exec "$name" --no-tty -- sh /redteam/redteam.sh "$phase"
        printf '%s\n' "$?" >"$rc_file"
    } 2>&1 | tee -a "$report"
    suite_rc="$(cat "$rc_file" 2>/dev/null || printf '1')"
    rm -f "$rc_file"
    printf 'suite exit status: %s\n' "$suite_rc" >>"$report"

    "$MCHN" stop "$name" >/dev/null 2>&1 || true

    return "$suite_rc"
}

# --- Main -------------------------------------------------------------------

printf 'Moon MCHN redteam runner\n'
printf 'mchn: %s\n' "$MCHN"
printf 'suite: %s\n' "$GUEST_SUITE"
printf 'isolated home: %s\n' "$HOME_DIR"
printf 'reports: %s (reports/latest after the run)\n' "$RUN_DIR"

"$MCHN" daemon start || exit 2

fails=0
setup_errors=0
rc_total=0

oldIFS="$IFS"
IFS=,
for phase in $PHASES; do
    IFS="$oldIFS"
    run_phase "$phase"
    phase_rc=$?
    if [ "$phase_rc" -eq 2 ]; then
        setup_errors=$((setup_errors + 1))
    else
        # The baseline is the authority: whatever verdicts the suite printed,
        # the phase passes only if they match redteam/expected/<phase>. The
        # gate's status is captured before the print, so tee cannot swallow a
        # drift into a green run.
        gate_out="$(sh "$SUITE_DIR/gate.sh" "$phase" \
            "$RUN_DIR/redteam-$phase.txt" "$SUITE_DIR/expected/$phase" 2>&1)"
        gate_rc=$?
        [ -n "$gate_out" ] && printf '%s\n' "$gate_out" | tee -a "$SUMMARY"
        case "$gate_rc" in
            0) ;;
            2) setup_errors=$((setup_errors + 1)) ;;
            *) fails=$((fails + 1)) ;;
        esac
    fi
    rc_total=$((rc_total + 1))
done
IFS="$oldIFS"

# --- Consolidated summary ----------------------------------------------------

# Every line of the consolidated summary goes to the console and to the run's
# summary.txt, so reviewing a run means reading one file.
note() {
    printf '%s\n' "$1" | tee -a "$SUMMARY"
}

note ''
note '===== consolidated summary ====='
for phase_report in "$RUN_DIR"/redteam-*.txt; do
    [ -f "$phase_report" ] || continue
    phase="$(basename "$phase_report" .txt)"
    summary="$(grep '^pass=' "$phase_report" | tail -n 1)"
    crossed="$(grep '^boundaries crossed' "$phase_report" | tail -n 1)"
    note "$(printf '%-28s %s; %s' "$phase" "${summary:-<no summary>}" "${crossed:-<no verdict>}")"
    grep '\[.*\] FAIL' "$phase_report" | tee -a "$SUMMARY" || true
done
note '--- documented bypasses (WARN) ---'
grep -h '\[.*\] WARN' "$RUN_DIR"/redteam-*.txt 2>/dev/null |
    sort -u | tee -a "$SUMMARY" || true

if [ "$setup_errors" -gt 0 ]; then
    note "phases with setup errors: $setup_errors"
    exit 2
fi
if [ "$fails" -gt 0 ]; then
    note "phases with crossed boundaries: $fails"
    exit 1
fi
note "no boundaries crossed in $rc_total phase(s); reports: $RUN_DIR"
exit 0
