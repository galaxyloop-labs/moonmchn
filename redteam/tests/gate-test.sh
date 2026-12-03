#!/bin/sh
# Offline unit test for redteam/gate.sh, the verdict-drift gate. Runs on the
# host with no machine: it feeds fixture reports and baselines to the gate and
# checks the exit status and the drift lines. Run it with `sh redteam/tests/gate-test.sh`.

set -u

DIR="$(cd "$(dirname "$0")" && pwd)"
GATE="$DIR/../gate.sh"
FIX="$DIR/fixtures"
fails=0

# run REPORT EXPECTED: runs the gate, capturing its combined output in `out`
# and its exit status in `rc`.
run() {
    out="$(sh "$GATE" testphase "$1" "$2" 2>&1)"
    rc=$?
}

ok() { printf 'ok   %s\n' "$1"; }
bad() {
    printf 'FAIL %s\n' "$1"
    [ -n "${2:-}" ] && printf '%s\n' "$2"
    fails=$((fails + 1))
}

# A matching report and baseline pass silently. report-ok.txt also carries an
# INFO line (which must be excluded) and an E01 detail that itself contains
# ' — ' (so the name must split on the first separator, not the last).
run "$FIX/report-ok.txt" "$FIX/expected-ok"
if [ "$rc" -eq 0 ] && [ -z "$out" ]; then
    ok "a matching report passes, silently, INFO excluded, name split on first ' — '"
else
    bad "match should exit 0 with no output (rc=$rc)" "$out"
fi

# A changed verdict fails and names the attack on both sides.
run "$FIX/report-ok.txt" "$FIX/expected-drift"
if [ "$rc" -eq 1 ] &&
    printf '%s' "$out" | grep -q '^- B02 FAIL read-only mount honored$' &&
    printf '%s' "$out" | grep -q '^+ B02 PASS read-only mount honored$'; then
    ok "a changed verdict fails and names both sides"
else
    bad "verdict drift should exit 1 and name both sides (rc=$rc)" "$out"
fi

# A probe that vanished from the report fails.
run "$FIX/report-missing.txt" "$FIX/expected-ok"
if [ "$rc" -eq 1 ] && printf '%s' "$out" | grep -q '^- I01 PASS sudo without a password$'; then
    ok "a vanished probe fails"
else
    bad "a vanished probe should exit 1 (rc=$rc)" "$out"
fi

# A new probe with no baseline line fails.
run "$FIX/report-extra.txt" "$FIX/expected-ok"
if [ "$rc" -eq 1 ] && printf '%s' "$out" | grep -q '^+ Z99 PASS extra probe$'; then
    ok "a new probe with no baseline line fails"
else
    bad "a new probe should exit 1 (rc=$rc)" "$out"
fi

# A missing baseline is a setup error, never a silent pass.
run "$FIX/report-ok.txt" "$FIX/does-not-exist"
if [ "$rc" -eq 2 ]; then
    ok "a missing baseline is a setup error"
else
    bad "a missing baseline should exit 2 (rc=$rc)" "$out"
fi

if [ "$fails" -eq 0 ]; then
    printf 'all gate tests passed\n'
    exit 0
fi
printf '%s gate test(s) failed\n' "$fails"
exit 1
