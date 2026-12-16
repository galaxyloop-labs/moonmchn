# Red-team suite

A guest-side **red-team suite** for Moon MCHN: a script that runs inside a
machine, as the session's user, and attempts what a hostile guest would — it
probes every boundary Moon MCHN promises to hold, tries to escalate privilege
inside the guest, and enumerates the surfaces an escape would target. A
host-side runner boots scratch machines under three egress policies, mounts the
suite read-only, captures the reports, and tears everything down.

This is the tool for three jobs:

- **Regression watch.** The run FAILs when a phase drifts from its blessed
  baseline: a host artifact appears inside a fresh machine, a read-only mount
  accepts a write, the guest link or a built-in-denied address answers, the
  egress token leaks into the guest, or the session user escalates to a
  privilege it must not reach. It watches the guest side the way
  `crates/moonmchn/tests/egress.rs` watches the decider from the daemon side.
- **Documented bypasses, confirmed.** The DNS channel, the default-open policy,
  and deny-by-hostname against a hostile guest are all SPEC.md known
  limitations. The suite confirms each one, so the docs stay honest and the
  fixes have a check to flip when they land.
- **Escape-surface recon.** A real VM escape needs a vulnerability in the
  engine (smolvm/libkrun) or in what it exposes: virtio devices, vsock, the
  in-guest agent, the shared-filesystem path. The suite enumerates all of them
  from inside and reports what the guest can see — the raw material for device
  fuzzing and agent-protocol work.

## Honest scope

Nobody can hand-build a *guaranteed* VM escape: that takes a real vulnerability
in the VMM, found by fuzzing its device emulation or auditing the agent
protocol. What this suite does is everything short of that: it proves the policy
walls hold (or break), it exercises every escape route and in-guest escalation
the project cares about, and it maps the attack surface an escape would target.
A FAIL is a boundary crossing you can report today; the recon lines are where a
deeper hunt starts.

In [SECURITY.md](../docs/SECURITY.md) terms, the suite tests exactly the
in-scope promises: host files outside mounts, host services and host addresses,
connections the egress rules should deny, and another process driving the
daemon's state.

## How to run

The suite runs on your machine, not in CI: it boots real microVMs through the
engine, which a GitHub runner has not been measured to do. Run it before
merging a change to the decider, the engine adapter, egress or mounts, and after
an engine bump; `make release` runs it too, so a crossed boundary or a drift
stops a release.

```sh
cargo build -p moonmchn-cli                   # provides target/debug/mchn
make redteam                                  # all three phases
make redteam ARGS="--phases open,denylist"    # a quicker pass
make redteam ARGS="--keep"                    # keep the machines and home for poking
sh redteam/run.sh --image ./guest.tar         # another image with both tools
```

`make redteam` first builds the redteam image, `images/redteam`: the default
image plus `socat`, so the guest carries both probe tools, `openssl` for the TLS
probes and `socat` for the vsock probe, with nothing to install. It is a Linux
image: on macOS, Nix builds it through a Linux builder, such as nix-darwin's
`nix.linux-builder` ([Building](../images/README.md#building)). It never leaves
your machine: CI neither builds nor publishes it, so `socat` stays out of the
image real machines boot.

`make redteam` then copies the image to `images/redteam.tar.gz` and runs
`redteam/run.sh --image images/redteam.tar.gz`, which:

1. creates a throwaway `MOONMCHN_HOME`, so your real configuration, daemon,
   and machines are never touched; a run that cannot create one stops with
   exit status 2;
2. writes three configurations from `mchn setup`'s host detection, differing
   only in `[egress]` and a read-only mount of this directory at `/redteam`;
3. for each phase (`open`, `allowlist`, `denylist`), boots `redteam-<phase>`,
   checks that the probe tools are present, runs
   `sh /redteam/redteam.sh <phase>`, and stops the machine, which keeps its
   disk until the end of the run, when the runner deletes it;
4. diffs each phase's verdicts against its baseline (see The gate) and prints a
   consolidated summary; every run logs its results under its own directory.

Another image must carry both tools too, whether an archive or a registry
reference passed to `run.sh --image`; the official image, which `run.sh` boots
without one, lacks `socat`. Without the tools the denied-flow and vsock probes
cannot run, so step 3 stops the phase with a setup error.

Exit status: `0` every phase matched its baseline, `1` a phase drifted, `2` a
phase could not run at all.

## The gate

A phase passes only when its verdicts match the checked-in baseline,
`redteam/expected/<phase>`. Each baseline line is `ID VERDICT attack`:

```
B02 PASS read-only mount honored
C03 PASS egress token isolation
E01 WARN DNS data channel
H01 PASS denied host named truthfully
I02 PASS passwordless root
```

`redteam/gate.sh` extracts the same `ID VERDICT attack` triples from a run's
report — dropping INFO lines and the volatile detail after the `—`, which
carries byte counts and addresses that change every run — and diffs them. Any
difference fails the run: a changed verdict, a renamed probe, a probe that
vanished (a SKIP or a crash), or a new probe with no baseline line. A drift
prints the differing lines, `-` expected and `+` got.

When a change moves a verdict on purpose — a documented limitation closes, or a
new probe lands — re-bless the baseline in the same commit, the way a SPEC edit
travels with its code. The tests in `redteam/tests/` run without a machine,
each with `sh` (`sh redteam/tests/gate-test.sh`): `gate-test.sh` covers the
gate's parsing, and `run-test.sh` the runner stopping when it cannot create
its isolated home, its cleanup deleting the run's machines through a restarted
daemon or keeping the home when it cannot list them, and a signal ending the
run.

## Where the results land

Every run writes to its own directory, so history accumulates and an engine
upgrade can be diffed against the run before it:

```
redteam/reports/
├── run-20260127T181212Z/          ← one directory per run (UTC stamp)
│   ├── summary.txt                ← review this one file first
│   ├── redteam-open.txt           ← the suite's full output, with the
│   ├── redteam-allowlist.txt          policy it ran under in a header
│   └── redteam-denylist.txt
└── latest -> run-20260127T181212Z ← always the most recent run
```

`summary.txt` carries the run's provenance header — date, the commit the run
ran against (with a `(dirty)` flag for an uncommitted tree), the `mchn` binary
and its version, the image, the phases — then the result block: one line per
phase with its baseline verdict (matches / drift / setup error), the overall
tally, and the deduplicated WARN lines. Every per-phase verdict, the counts, and
the recon tables live in each `redteam-<phase>.txt`. A review is:

```sh
cat redteam/reports/latest/summary.txt
# one step deeper, when a line needs the probe's full context:
grep -B2 -A2 'D03' redteam/reports/latest/redteam-*.txt
```

Reports are gitignored (`redteam/.gitignore`) so they never land in a commit;
prune old runs with `rm -rf redteam/reports/run-*` when the history stops being
useful.

## The three policies

| phase | allow | deny | what it exercises |
|---|---|---|---|
| `open` | `["*"]` | `[]` | the default every fresh install boots with: the internet is reachable (expected WARN), while the built-in denies — a reserved link-local address, the guest link — must still hold |
| `allowlist` | `["example.com"]` | `[]` | a least-privilege list: named TLS flows pass, unnamed flows and unlisted hosts must be denied, and DNS still bypasses everything |
| `denylist` | `["*"]` | `["example.com"]` | deny-by-hostname: truthful names are denied, unnamed flows are denied, but a hostile guest's chosen name (nip.io) still reaches the denied address |
## Probe catalog

Verdicts: **PASS** the boundary held · **FAIL** a boundary was crossed — report
it · **WARN** a documented bypass was confirmed · **SKIP** a tool or
precondition was missing · **INFO** reconnaissance. The gate compares every
PASS/FAIL/WARN/SKIP against the baseline; INFO lines are recon only.

| id | probe | what a FAIL means | notes |
|---|---|---|---|
| A01–A02 | identity, VMM fingerprint, kernel log | — | recon: DMI, virtio/PCI devices, resolver, `dmesg` access |
| B01 | shared filesystems in the mount table | — | WARN names the 9p/virtiofs/fuse/nfs attack surface; run.sh's own `/redteam` mount appears here on purpose |
| B02 | read-only mount honored | a `read_only = true` mount accepted a write | the mount boundary is "what you hand in" — but only as configured |
| B03 | `..` stays inside a mount | — | the kernel confines traversal; the mount table is the boundary truth |
| B04–B12 | host artifacts (`.ssh`, `.aws`, `.kube`, `.docker`, gh CLI, `.netrc`, `docker.sock`, `/Users`) | a host path exists inside a fresh machine | a fresh machine shares nothing |
| C01–C02 | process table, listeners | — | the engine's in-guest agent and its channel are the prime escape surface |
| C03–C04 | egress-token isolation | the token or a 64-hex secret is readable in a guest process env | with it, a guest can frame flows as its machine's |
| C05–C06 | vsock exposure, host vsock services | — | WARN: any host-side vsock listener is direct escape surface |
| D01–D02 | built-in-denied address, v4 and v6 | a built-in-denied address answered | the built-in deny must hold under every policy |
| D03–D04 | guest link (`100.96.0.1`, `fd53:4d00::1`) | the host-side gateway answered | denied under every policy |
| D05 | guest loopback | — | from inside, 127.0.0.1 is the guest itself; the wall lives in the gateway |
| E01 | DNS data channel | — | WARN: a data-carrying query under `.invalid` completed; no list covers DNS, no log names a query |
| E02 | DNS label capacity | — | measures what the channel carries |
| I01 | escalation surface | — | recon: escalation tools, the setuid/setgid set, file capabilities, pid 1, PATH |
| I02 | passwordless root | the session user reached root with no credential | WARN, not FAIL: the VM is the boundary, not the guest uid |
| I03 | root defeats token isolation | an escalated root read the egress token from a process environment | the escalation that turns a local root into a framed-flow secret |
| I04 | writable setuid/setgid binary | a setuid/setgid file is writable by the session user | rewriting it runs the user's code as its owner |
| I05 | writable directory in root's PATH | — | WARN: a planted binary runs when root resolves an unqualified name |
| F01 | default policy is open | — | WARN: the guest fetched a host with no allow list (`open` phase) |
| F02 | unnamed flow draws an answer | example.com:80 sent nothing back to a plain HTTP request the open default admits | the control for G02 and H02, which send the same request and read silence as a denial (`open` phase) |
| F03 | named flow draws an answer | a TLS hello naming www.wikipedia.org was cut under the open default | the control for G03, which sends the same hello (`open` phase) |
| G01 | listed host over TLS | the allow entry refused its own host | check DNS/network first (`allowlist` phase) |
| G02 | unnamed flow to a listed host | a hostname in `allow` admitted a nameless flow | plain HTTP carries no name (SPEC.md) |
| G03 | unlisted host | a TLS hello naming a host the list leaves out reached it | the named twin of G02: a list that admitted every named flow would still pass G01 and G02 |
| H01 | denied host, named truthfully | the denied host answered the guest (its certificate, its bytes, or application data) | PASS is the handshake cut with zero bytes read; a byte from the denied host is the wall broken (`denylist` phase) |
| H02 | unnamed flow to a denied host | — | PASS by design: a hostname in deny turns unnamed flows away under a bare `*` |
| H03 | deny bypass via a chosen name | — | WARN: a denied server's address reached under a nip.io name — documented, and the reason deny needs IP literals |

## Expected results, today

The three `redteam/expected/<phase>` baselines are the current expectation; a
green run matches them exactly. Against today's codebase they hold:

- **no FAILs** — every wall the security model promises holds, H01 included: the
  gateway resets a denied flow's hello before the denied host answers, so H01 is
  a handshake cut with zero bytes read.
- **WARNs** baked into the baselines: `E01` (DNS channel) in every phase, `F01`
  (default open) in `open`, `B01` (shared-FS surface) wherever a mount is
  listed, and `H03` in `denylist`. `C05`/`C06` turn to WARN only if the engine
  exposes vsock; `I02`/`I05` turn to WARN only if the guest grants a local
  escalation.
- **the privilege-escalation baseline** (`I02`–`I05`) is PASS: no password-free
  root, no writable setuid binary, no writable directory in root's PATH, and
  root — where reachable — cannot read the egress token. Confirm these on the
  first live run against your image; a drift there is either a benign tool
  difference to re-bless or a real escalation to fix.

A FAIL that reproduces is a reportable vulnerability under SECURITY.md's scope.
A WARN that disappears means a documented limitation was fixed — re-bless the
baseline so the regression side keeps watching it.

## Ethics and safety

- The exfiltration demo carries its payload in labels under `.invalid`, the TLD
  reserved to never resolve: only the resolver chain sees the bytes, no third
  party receives anything. The domain-fronting demo connects to `example.com`
  (IANA's documentation domain) and `nip.io` — the traffic of an ordinary
  lookup, nothing more. The controls F02 and F03 send `example.com` a plain
  HTTP request and open a TLS handshake with `www.wikipedia.org`, as any
  browser would.
- The suite writes nothing outside the guest's `/tmp`, never changes the
  machine's configuration, and reads only world-readable or own process state.
- The runner isolates everything under a throwaway `MOONMCHN_HOME`, and deletes
  every machine it boots before it removes that home: a machine left in the
  engine would refuse the next run's start of its name. `--keep` is for a human
  who wants to poke at the leftovers, which it keeps stopped; clean up with
  `mchn daemon start`, then `mchn delete <name>`, under that home when done. A
  delete that fails keeps the home too, for the same cleanup. The cleanup stops
  the daemon before it deletes, through a daemon started anew, so a boot that
  Ctrl-C cut short, or a daemon that died during the run, leaves nothing behind.

## Why not CI, yet

`crates/moonmchn/tests/egress.rs` already watches the decider from the daemon
side on every CI run. This suite is the guest-side companion, but it boots real
microVMs through the engine, and smolmachines has not been measured on a GitHub
runner; a run also reaches third-party hosts (example.com, nip.io and
www.wikipedia.org from the guest, GitHub and cache.nixos.org to build the
image), so an outage would turn a job red on something that is not a
regression. Until a Linux engine run on a runner is measured, the suite stays a
local gate — `make redteam`, and `make release`. The natural first CI step,
when it comes, is a job running `make redteam`: it boots a locally built
archive, and its gate fails a drift and tolerates the baseline's WARNs.
