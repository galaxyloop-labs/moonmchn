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

[ "$fails" -eq 0 ]
