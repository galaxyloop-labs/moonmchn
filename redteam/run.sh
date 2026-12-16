#!/bin/sh
# Moon MCHN redteam runner: boots scratch machines under an isolated
# MOONMCHN_HOME, mounts this directory into them read-only, runs the guest-side
# suite in each, and collects the reports.
#
# Three machines, one per egress policy:
#   open       allow = ["*"], deny = []              (what setup writes today)
#   allowlist  allow = ["example.com"], deny = []    (a least-privilege list)
#   denylist   allow = ["*"], deny = ["example.com"] (a hostname in deny)
#
# The runner never touches your real configuration or your running machines:
# everything lives under a temporary MOONMCHN_HOME, removed at the end with the
# machines it booted, unless --keep.
#
# Usage:
#   sh redteam/run.sh [--phases open,allowlist,denylist] [--keep]
#                          [--image <registry ref | docker-save archive>]
#                          [--mchn <path to mchn>]
#
# The image must carry openssl and socat, which the probes need: `make redteam`
# builds one with both and passes it as --image. The official image, booted
# without --image, lacks socat.
#
# Examples, with the image `make redteam` builds:
#   sh redteam/run.sh --image images/redteam.tar.gz
#   sh redteam/run.sh --image images/redteam.tar.gz --phases open,denylist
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
    sed -n '2,/^$/p' "$0" | sed 's/^# \{0,1\}//'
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

# An empty MOONMCHN_HOME reads as unset, so carrying on without the isolated
# home would point `setup --force` and the cleanup's `daemon stop --force` at
# the real configuration and machines.
HOME_DIR="$(mktemp -d "${TMPDIR:-/tmp}/mchn-redteam.XXXXXX")" && [ -d "$HOME_DIR" ] || {
    printf 'cannot create the isolated MOONMCHN_HOME under %s\n' "${TMPDIR:-/tmp}" >&2
    exit 2
}
export MOONMCHN_HOME="$HOME_DIR"
CONFIG="$HOME_DIR/config.toml"

# shellcheck disable=SC2329  # invoked indirectly by the trap below
cleanup() {
    # `mchn stop` keeps a machine's disk, and removing the home drops the records
    # alone: a machine left in the engine would refuse the next run's start of its
    # name. So every machine this home holds is deleted, unless --keep keeps them
    # for poking.
    #
    # A delete refuses a machine an operation still holds, such as a boot an
    # interrupt cut short. Stopping the daemon first waits for that boot and
    # powers every machine off; a daemon started anew then deletes them all. It
    # reads the records, so this also reaches the machines of a daemon that died.
    leftovers=0
    "$MCHN" daemon stop --force >/dev/null 2>&1 || true
    if [ "$KEEP" -eq 0 ] && [ "$DAEMON_STARTED" -eq 1 ]; then
        if "$MCHN" daemon start >/dev/null 2>&1 && machines="$("$MCHN" list 2>/dev/null)"; then
            for machine in $(printf '%s\n' "$machines" | awk '{ print $1 }'); do
                "$MCHN" delete "$machine" --force >/dev/null 2>&1 || leftovers=1
            done
        else
            leftovers=1
        fi
        "$MCHN" daemon stop --force >/dev/null 2>&1 || true
    fi
    if [ "$KEEP" -eq 0 ] && [ "$leftovers" -eq 0 ]; then
        rm -rf "$HOME_DIR"
        return
    fi
    # The records are the way back to the machines left in the engine.
    if [ "$KEEP" -eq 1 ]; then
        printf 'kept the isolated home and its machines: %s\n' "$HOME_DIR"
    else
        printf 'could not delete every machine; kept the isolated home: %s\n' "$HOME_DIR" >&2
    fi
    printf 'delete the machines with: MOONMCHN_HOME=%s mchn daemon start, then mchn delete <name>\n' "$HOME_DIR" >&2
}
# Set once the daemon has started: before that, no machine can exist.
DAEMON_STARTED=0
# A trapped signal resumes the script once its handler returns, so a signal
# exits instead, and the exit runs the cleanup once.
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# --- Configuration ---------------------------------------------------------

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

# --- Console formatting -----------------------------------------------------
#
# The terminal shows a concise view — a headline per phase, only the WARN and
# FAIL verdicts (without their detail), the counts, and the baseline verdict.
# The full probe output, the recon tables, and every PASS/INFO line go to the
# per-phase report file, where a review drills down. These glyphs let the eye
# separate a pass from a failure at a glance.
OK='✓'
NO='✗'

# rule PHASE POLICY: a phase headline with blank space above it.
rule() {
    printf '\n─── %s · %s\n' "$1" "$2"
}

# counts REPORT: the suite's `pass=.. fail=..` tally as "N pass · N warn · ...".
counts() {
    awk -F'[ =]' '/^pass=/ {
        print $2 " pass · " $6 " warn · " $4 " fail · " $8 " skip · " $10 " info"
    }' "$1" | tail -n 1
}

# verdicts REPORT VERDICT: the `[ID] VERDICT name` lines for one verdict, with
# the ` — detail` tail (byte counts, addresses) dropped; the file keeps it.
verdicts() {
    grep -E "^\[[A-Z][0-9]+\] $2 " "$1" 2>/dev/null | sed 's/ — .*//' || true
}

# --- One phase --------------------------------------------------------------

# run_phase PHASE: boots redteam-<phase>, checks for the deeper probes' tools,
# runs the suite into the report file, and stops the machine. All of the engine
# chatter and the full suite output go to the report; the console gets only the
# headline and the booted/armed line. Returns the suite's exit status, or 2 when
# the phase could not run.
run_phase() {
    phase=$1
    name="redteam-$phase"

    case "$phase" in
        open)
            allow='["*"]'
            deny='[]'
            ;;
        allowlist)
            allow='["example.com"]'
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

    rule "$phase" "allow = $allow, deny = $deny"

    # The phase report carries its own policy header, so a file read later knows
    # which egress lists produced its results.
    report="$RUN_DIR/redteam-$phase.txt"
    {
        printf '===== phase: %s (allow = %s, deny = %s) =====\n' "$phase" "$allow" "$deny"
        printf 'machine: %s, started %s\n' "$name" "$(date -u)"
    } >"$report"

    write_config "$allow" "$deny"

    if [ -n "$IMAGE" ]; then
        "$MCHN" start "$name" --image "$IMAGE" >>"$report" 2>&1 ||
            { printf '  %s boot failed — see %s\n' "$NO" "$report"; return 2; }
    else
        "$MCHN" start "$name" >>"$report" 2>&1 ||
            { printf '  %s boot failed — see %s\n' "$NO" "$report"; return 2; }
    fi

    # Deeper probes (TLS with a chosen SNI, vsock) need openssl and socat, which
    # the redteam image (make redteam) bakes in. Without them the denied-flow and
    # vsock probes cannot run, so an image that lacks either is a setup error.
    if "$MCHN" exec "$name" --no-tty -- \
        sh -c 'command -v openssl >/dev/null 2>&1 && command -v socat >/dev/null 2>&1' >>"$report" 2>&1; then
        printf '  booted %s · probe tools present\n' "$name"
    else
        printf '  booted %s\n' "$name"
        printf '  %s SETUP ERROR · the image lacks openssl or socat; make redteam builds one — phase skipped\n' "$NO"
        printf 'setup error: the image lacks openssl or socat; make redteam builds one with both\n' >>"$report"
        "$MCHN" stop "$name" >/dev/null 2>&1 || true
        return 2
    fi

    # The suite's exit status is its own, taken from the command and not the
    # redirection. The full output lands in the report; the console view is
    # printed by the caller from that file.
    rc_file="$RUN_DIR/.rc-$phase"
    {
        "$MCHN" exec "$name" --no-tty -- sh /redteam/redteam.sh "$phase"
        printf '%s\n' "$?" >"$rc_file"
    } >>"$report" 2>&1
    suite_rc="$(cat "$rc_file" 2>/dev/null || printf '1')"
    rm -f "$rc_file"
    printf 'suite exit status: %s\n' "$suite_rc" >>"$report"

    "$MCHN" stop "$name" >/dev/null 2>&1 || true

    return "$suite_rc"
}

# --- Main -------------------------------------------------------------------

printf 'Moon MCHN redteam\n'
printf '  mchn     %s\n' "$MCHN"
printf '  home     %s\n' "$HOME_DIR"
printf '  reports  %s\n' "$RUN_DIR"

"$MCHN" daemon start >>"$SUMMARY" 2>&1 || {
    printf '  %s daemon failed to start — see %s\n' "$NO" "$SUMMARY"
    exit 2
}
DAEMON_STARTED=1

fails=0
setup_errors=0
rc_total=0
RESULTS="$RUN_DIR/.results"
: >"$RESULTS"

oldIFS="$IFS"
IFS=,
for phase in $PHASES; do
    IFS="$oldIFS"
    run_phase "$phase"
    phase_rc=$?
    report="$RUN_DIR/redteam-$phase.txt"

    if [ "$phase_rc" -eq 2 ]; then
        setup_errors=$((setup_errors + 1))
        printf '%s\t%s\tsetup error (could not run)\n' "$phase" "$NO" >>"$RESULTS"
        rc_total=$((rc_total + 1))
        continue
    fi

    # The notable verdicts, failures first, without their detail.
    verdicts "$report" FAIL | sed 's/^/  /'
    verdicts "$report" WARN | sed 's/^/  /'
    printf '  %s\n' "$(counts "$report")"

    # The baseline is the authority: whatever verdicts the suite printed, the
    # phase passes only if they match redteam/expected/<phase>. The gate's status
    # is captured before anything is piped, so nothing can swallow a drift.
    gate_out="$(sh "$SUITE_DIR/gate.sh" "$phase" "$report" "$SUITE_DIR/expected/$phase" 2>&1)"
    gate_rc=$?
    case "$gate_rc" in
        0)
            printf '  %s matches baseline\n' "$OK"
            printf '%s\t%s\tmatches baseline\n' "$phase" "$OK" >>"$RESULTS"
            printf 'gate: matches baseline\n' >>"$report"
            ;;
        2)
            setup_errors=$((setup_errors + 1))
            printf '  %s %s\n' "$NO" "$gate_out"
            printf '%s\t%s\tgate could not run\n' "$phase" "$NO" >>"$RESULTS"
            printf 'gate: %s\n' "$gate_out" >>"$report"
            ;;
        *)
            fails=$((fails + 1))
            printf '  %s DRIFT from baseline\n' "$NO"
            printf '%s\n' "$gate_out" | grep '^[-+]' | sed 's/^/    /'
            printf '%s\t%s\tDRIFT from baseline\n' "$phase" "$NO" >>"$RESULTS"
            printf 'gate: %s\n' "$gate_out" >>"$report"
            ;;
    esac
    rc_total=$((rc_total + 1))
done
IFS="$oldIFS"

# --- Result ------------------------------------------------------------------

matched=$((rc_total - fails - setup_errors))

# The result block goes to the console and to summary.txt, so a review reads one
# file. The per-phase detail stays in each redteam-<phase>.txt.
{
    printf '\n═══ result ═══\n'
    while IFS="$(printf '\t')" read -r p glyph status; do
        printf '  %-11s %s %s\n' "$p" "$glyph" "$status"
    done <"$RESULTS"
    printf '\n'
    printf '  %s of %s phase(s) matched their baseline' "$matched" "$rc_total"
    [ "$fails" -gt 0 ] && printf ' · %s drifted' "$fails"
    [ "$setup_errors" -gt 0 ] && printf ' · %s could not run' "$setup_errors"
    printf '\n'
    printf '  full reports → %s/\n' "$RUN_DIR"
} | tee -a "$SUMMARY"

# The deduplicated WARN lines — documented bypasses — go to summary.txt only;
# the console already showed them per phase.
{
    printf '\n--- documented bypasses (WARN), cross-check SPEC.md ---\n'
    grep -hE '^\[[A-Z][0-9]+\] WARN ' "$RUN_DIR"/redteam-*.txt 2>/dev/null | sort -u || true
} >>"$SUMMARY"

rm -f "$RESULTS"

[ "$setup_errors" -gt 0 ] && exit 2
[ "$fails" -gt 0 ] && exit 1
exit 0
