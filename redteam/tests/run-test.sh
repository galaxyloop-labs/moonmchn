#!/bin/sh
# Offline unit test for redteam/run.sh. Runs on the host with no machine: a
# copy of the runner drives a fake `mchn` that only logs its arguments. Run it
# with `sh redteam/tests/run-test.sh`.

set -u

DIR="$(cd "$(dirname "$0")" && pwd)"
RUNNER="$DIR/../run.sh"
fails=0

ok() { printf 'ok   %s\n' "$1"; }
bad() {
    printf 'FAIL %s\n' "$1"
    [ -n "${2:-}" ] && printf '%s\n' "$2"
    fails=$((fails + 1))
}

work="$(mktemp -d "${TMPDIR:-/tmp}/run-test.XXXXXX")" || exit 2
trap 'rm -rf "$work"' EXIT INT TERM

# The copy keeps its reports under $work; run.sh refuses to start without its
# guest suite beside it.
mkdir "$work/redteam"
cp "$RUNNER" "$work/redteam/run.sh"
: >"$work/redteam/redteam.sh"
: >"$work/calls"
cat >"$work/mchn" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >>"$(dirname "$0")/calls"
# The isolated daemon holds one machine, as a run leaves its phase's machine.
# With `list-fails` beside this script, it cannot list its machines.
if [ "$1" = list ]; then
    [ -e "$(dirname "$0")/list-fails" ] && exit 1
    printf 'redteam-open  stopped\n'
fi
# With `start-slow` beside this script, a boot takes a while, long enough to
# signal the runner during it.
[ "$1" = start ] && [ -e "$(dirname "$0")/start-slow" ] && sleep 1
# With `suite` beside this script, the exec of the guest suite runs that
# stand-in in its place, and exits with its status.
if [ "$1" = exec ] && [ -e "$(dirname "$0")/suite" ]; then
    case "$*" in
        */redteam/redteam.sh*)
            sh "$(dirname "$0")/suite"
            exit
            ;;
    esac
fi
exit 0
EOF
chmod +x "$work/mchn"

# A TMPDIR that does not exist makes mktemp fail. An empty MOONMCHN_HOME reads
# as unset, so a runner that carries on points `setup --force` and the
# cleanup's `daemon stop --force` at the real configuration and machines.
out="$(TMPDIR="$work/missing" sh "$work/redteam/run.sh" --mchn "$work/mchn" --image x --phases open 2>&1)"
rc=$?
others="$(grep -v '^version$' "$work/calls")"
if [ "$rc" -eq 2 ] && [ -z "$others" ]; then
    ok "a run that cannot create its isolated home exits 2 before mchn touches a home"
else
    bad "expected exit 2 and no mchn command past 'version' (rc=$rc)" "$others
$out"
fi

# `mchn stop` keeps a machine's disk, and removing the isolated home drops the
# records alone: a machine left in the engine would refuse the next run's start
# of its name. A delete refuses a machine an operation still holds, such as a
# boot that an interrupt cut short, so the cleanup first stops the daemon, which
# waits for that boot, then deletes every machine a daemon started anew lists.
: >"$work/calls"
out="$(sh "$work/redteam/run.sh" --mchn "$work/mchn" --image x --phases open 2>&1)"
cleanup_calls="$(sed -n '/^start redteam-open/,$p' "$work/calls" | grep -v '^start redteam-open' |
    grep -v '^exec ' | grep -v '^stop redteam-open$')"
expected="daemon stop --force
daemon start
list
delete redteam-open --force
daemon stop --force"
if [ "$cleanup_calls" = "$expected" ]; then
    ok "the cleanup stops the daemon, then deletes the machines a restarted daemon lists"
else
    bad "expected the cleanup's calls in this order:
$expected" "got:
$cleanup_calls
$out"
fi

# A cleanup that cannot list the machines leaves them in the engine: the home,
# whose records lead back to them, stays.
: >"$work/list-fails"
out="$(sh "$work/redteam/run.sh" --mchn "$work/mchn" --image x --phases open 2>&1)"
rm -f "$work/list-fails"
kept="$(printf '%s\n' "$out" | sed -n 's/^could not delete every machine; kept the isolated home: //p')"
if [ -n "$kept" ] && [ -d "$kept" ]; then
    ok "a cleanup that cannot list the machines keeps the isolated home"
else
    bad "expected the isolated home kept, and named" "$out"
fi
[ -n "$kept" ] && rm -rf "$kept"

# A signal ends the run after its cleanup: a runner that carried on would boot
# the next phase against the daemon the cleanup stopped. TERM stands in for
# Ctrl-C, which a shell started in the background ignores.
: >"$work/calls"
: >"$work/start-slow"
sh "$work/redteam/run.sh" --mchn "$work/mchn" --image x --phases open,allowlist >"$work/out" 2>&1 &
runner=$!
tries=0
until grep -q '^start redteam-open' "$work/calls" || [ "$tries" -ge 50 ]; do
    sleep 0.1
    tries=$((tries + 1))
done
kill -TERM "$runner"
wait "$runner"
rc=$?
rm -f "$work/start-slow"
if [ "$rc" -ne 0 ] && ! grep -q '^start redteam-allowlist' "$work/calls"; then
    ok "a signal ends the run after its cleanup"
else
    bad "expected a non-zero exit and no boot of the next phase (rc=$rc)" "$(cat "$work/calls")
$(cat "$work/out")"
fi

# run_guest SUITE: runs the copy's open phase with a stand-in guest suite,
# given as its script, which the fake mchn runs in the machine's place,
# capturing the runner's output in `out` and its exit status in `rc`.
run_guest() {
    printf '%s\n' "$1" >"$work/suite"
    : >"$work/calls"
    out="$(TMPDIR="$work" sh "$work/redteam/run.sh" --mchn "$work/mchn" --image x --phases open 2>&1)"
    rc=$?
    rm -f "$work/suite"
}

# Every probe passed, so the run does, and the console shows the tally.
run_guest 'printf "[B02] PASS stand-in probe — held\\n"; printf "passed=1 failed=0\\n"'
if [ "$rc" -eq 0 ] && printf '%s\n' "$out" | grep -qxF '  ✓ 1 passed · 0 failed'; then
    ok "a run whose every probe passed exits 0, with its tally"
else
    bad "expected exit 0 and the phase's tally (rc=$rc)" "$out"
fi

# One failed probe fails the run, which names it.
run_guest 'printf "[B02] FAIL stand-in probe — broke\\n"; printf "passed=0 failed=1\\n"; exit 1'
if [ "$rc" -eq 1 ] && printf '%s\n' "$out" | grep -qxF '  [B02] FAIL stand-in probe'; then
    ok "a failed probe fails the run, which names it"
else
    bad "expected exit 1 and the failed probe's line (rc=$rc)" "$out"
fi

# A suite that stops before its summary proves nothing, whatever it printed and
# however it exited: the phase could not run.
run_guest 'printf "[B02] PASS stand-in probe — then nothing\\n"'
if [ "$rc" -eq 2 ]; then
    ok "a suite that stops before its summary is a phase that could not run"
else
    bad "expected exit 2 for a suite without its summary (rc=$rc)" "$out"
fi

# A suite that cannot run says why and exits 2. The console shows its reason,
# so a missing command is named where the run is read.
run_guest 'printf "setup error: the image lacks: find grep\\n"; exit 2'
if [ "$rc" -eq 2 ] && printf '%s\n' "$out" | grep -q 'setup error: the image lacks: find grep'; then
    ok "a suite that cannot run is a phase that could not run, and the console says why"
else
    bad "expected exit 2 and the suite's own reason on the console (rc=$rc)" "$out"
fi

# The report is the result: a failed probe in it fails the run, even from a suite
# whose exit status says that all went well.
run_guest 'printf "[B02] FAIL stand-in probe — broke\\n"; printf "passed=0 failed=1\\n"'
if [ "$rc" -eq 1 ]; then
    ok "a report with a failed probe fails the run, whatever the suite exited with"
else
    bad "expected exit 1 for a report that holds a failed probe (rc=$rc)" "$out"
fi

# A summary that counts other verdicts than the report holds proves nothing.
run_guest 'printf "[B02] PASS stand-in probe — held\\n"; printf "passed=2 failed=0\\n"'
if [ "$rc" -eq 2 ]; then
    ok "a summary that disagrees with the report's verdicts is a phase that could not run"
else
    bad "expected exit 2 for a summary of 2 passes over 1 PASS line (rc=$rc)" "$out"
fi

# A summary without its numbers is no summary.
run_guest 'printf "[B02] PASS stand-in probe — held\\n"; printf "passed= failed=\\n"'
if [ "$rc" -eq 2 ]; then
    ok "a summary without its numbers is a phase that could not run"
else
    bad "expected exit 2 for a summary without numbers (rc=$rc)" "$out"
fi

# A suite that exits with an error after a summary without a failed probe did
# not end as its summary says.
run_guest 'printf "[B02] PASS stand-in probe — held\\n"; printf "passed=1 failed=0\\n"; exit 3'
if [ "$rc" -eq 2 ]; then
    ok "a suite that exits with an error after a clean summary is a phase that could not run"
else
    bad "expected exit 2 for exit status 3 after a clean summary (rc=$rc)" "$out"
fi

# Every probe the suite holds has to reach a verdict. The runner reads the probes
# from the suite beside it: each way a probe gives its verdict counts.
cat >"$work/redteam/redteam.sh" <<'EOF'
report PASS B02 "stand-in probe" "held"
cannot_tell C06 "stand-in probe" "no tool"
host_artifact /Users B12
EOF
run_guest 'printf "[B02] PASS stand-in probe — held\\n"; printf "passed=1 failed=0\\n"'
if [ "$rc" -eq 2 ] && printf '%s\n' "$out" | grep -q 'no verdict for: B12; C06 stand-in probe'; then
    ok "a probe the suite holds and the report lacks is a phase that could not run, which names it"
else
    bad "expected exit 2 and 'no verdict for: B12; C06 stand-in probe' (rc=$rc)" "$out"
fi

# A probe that gives two verdicts under one id, each under its own name, owes
# both: a report with one of them, and a summary that counts it, lacks the other.
cat >"$work/redteam/redteam.sh" <<'EOF'
report PASS I06 "first check" "held"
report PASS I06 "second check" "held"
EOF
run_guest 'printf "[I06] PASS first check — held\\n"; printf "passed=1 failed=0\\n"'
if [ "$rc" -eq 2 ] && printf '%s\n' "$out" | grep -q 'no verdict for: I06 second check'; then
    ok "a probe owes each verdict it gives under a name of its own"
else
    bad "expected exit 2 and 'no verdict for: I06 second check' (rc=$rc)" "$out"
fi

# A verdict's name may go on past the probe's own, as one that names a port
# does: it still is that probe's verdict, and its failure fails the run.
cat >"$work/redteam/redteam.sh" <<'EOF'
report FAIL D03 "guest link 100.96.0.1:$port" "answered"
report PASS D03 "guest link 100.96.0.1" "held"
EOF
run_guest 'printf "[D03] FAIL guest link 100.96.0.1:80 — answered\\n"; printf "passed=0 failed=1\\n"; exit 1'
if [ "$rc" -eq 1 ]; then
    ok "a verdict whose name goes on past the probe's own is that probe's verdict"
else
    bad "expected exit 1: D03 failed, and has its verdict (rc=$rc)" "$out"
fi

# Reconnaissance gives no verdict, a comment is no probe, and sections F, G and
# H each belong to one phase: none of them is missed in the open phase's report.
cat >"$work/redteam/redteam.sh" <<'EOF'
report PASS B02 "stand-in probe" "held"
report INFO A01 "stand-in recon" "data"
    # report PASS Z99 "a probe in a comment" "never runs"
report PASS G01 "stand-in allowlist probe" "held"
report PASS H01 "stand-in denylist probe" "held"
EOF
run_guest 'printf "[B02] PASS stand-in probe — held\\n"; printf "passed=1 failed=0\\n"'
if [ "$rc" -eq 0 ]; then
    ok "reconnaissance, comments and another phase's probes are not expected in a report"
else
    bad "expected exit 0: A01, Z99, G01 and H01 owe the open phase no verdict (rc=$rc)" "$out"
fi
: >"$work/redteam/redteam.sh"

# An image config may hold more than one PATH. The suite splits what it is
# handed at colons alone, so the runner joins the values with one: whichever of
# them the engine gives root, I05 judges each of its directories. Handed over a
# line apart, the directories on each side of the line end would read as one
# path that does not exist.
mkdir "$work/image"
printf '[{"Config":"config.json"}]' >"$work/image/manifest.json"
printf '{"config":{"Env":["PATH=/bin","HOME=/root","PATH=/home/moonmchn/bin:/usr/bin"]}}' \
    >"$work/image/config.json"
tar -cf "$work/two-paths.tar" -C "$work/image" manifest.json config.json
: >"$work/calls"
out="$(TMPDIR="$work" sh "$work/redteam/run.sh" --mchn "$work/mchn" --image "$work/two-paths.tar" --phases open 2>&1)"
if grep -q '^exec .*/redteam/redteam\.sh open /bin:/home/moonmchn/bin:/usr/bin ' "$work/calls"; then
    ok "the suite gets every PATH of an image config, joined by colons"
else
    bad "expected /bin:/home/moonmchn/bin:/usr/bin as the suite's second argument" "$(grep -A1 '^exec ' "$work/calls")
$out"
fi

[ "$fails" -eq 0 ]
