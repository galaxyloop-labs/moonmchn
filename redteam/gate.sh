#!/bin/sh
# redteam/gate.sh PHASE REPORT EXPECTED
#
# The verdict-drift gate. Extracts the `ID VERDICT name` triples from a phase
# REPORT (dropping INFO lines and the volatile `— detail` tail) and diffs them
# against the checked-in EXPECTED baseline. Any difference fails the gate: a
# changed verdict, a renamed probe, a probe that vanished from the report (a
# SKIP or a crash), or a new probe with no baseline line.
#
# The name is kept so the baseline reads as a checklist of attacks and a drift
# names the attack; the detail is dropped because it carries byte counts,
# resolved addresses and PIDs that change every run and could never be a stable
# baseline.
#
# Exit: 0 the phase matches its baseline; 1 drift (the differing lines print,
# `-` expected, `+` got); 2 a setup error (the report or the baseline is
# missing or unreadable).

set -u

phase=${1:?usage: gate.sh PHASE REPORT EXPECTED}
report=${2:?usage: gate.sh PHASE REPORT EXPECTED}
expected=${3:?usage: gate.sh PHASE REPORT EXPECTED}

[ -r "$report" ] || {
    printf 'redteam: gate: no report at %s\n' "$report" >&2
    exit 2
}
[ -r "$expected" ] || {
    printf 'redteam: gate: no baseline at %s — capture one from a known-good run\n' "$expected" >&2
    exit 2
}

# The separator `report()` writes between a probe's name and its detail.
SEP=' — '

# report_triples: for each `[ID] VERDICT name — detail` line, emit `ID VERDICT
# name`, dropping INFO and the detail after the first separator.
report_triples() {
    while IFS= read -r line; do
        case "$line" in
            \[*\]\ *) ;;
            *) continue ;;
        esac
        id=${line#[}
        id=${id%%]*}
        rest=${line#*] }
        verdict=${rest%% *}
        case "$verdict" in
            PASS | FAIL | WARN | SKIP) ;;
            *) continue ;;
        esac
        namedetail=${rest#* }
        name=${namedetail%%"$SEP"*}
        printf '%s %s %s\n' "$id" "$verdict" "$name"
    done <"$report" | sort -u
}

# baseline_triples: drop `#` comments and blank lines, and collapse the
# column-alignment whitespace to single spaces so the baseline may be aligned.
baseline_triples() {
    while IFS= read -r line; do
        case "$line" in
            '#'* | '') continue ;;
        esac
        # shellcheck disable=SC2086  # deliberate word-split to collapse columns
        set -- $line
        [ "$#" -ge 2 ] || continue
        bid=$1
        bverdict=$2
        shift 2
        printf '%s %s %s\n' "$bid" "$bverdict" "$*"
    done <"$expected" | sort -u
}

want="$(mktemp "${TMPDIR:-/tmp}/redteam-gate.XXXXXX")"
got="$(mktemp "${TMPDIR:-/tmp}/redteam-gate.XXXXXX")"
trap 'rm -f "$want" "$got"' EXIT INT TERM

baseline_triples >"$want"
report_triples >"$got"

if cmp -s "$want" "$got"; then
    exit 0
fi

printf 'redteam: %s drifted from expected (- expected, + got):\n' "$phase"
diff "$want" "$got" | sed -n 's/^< /- /p; s/^> /+ /p'
exit 1
