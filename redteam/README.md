# Escape suite

A guest-side **escape-attempt suite** for Moon MCHN: a script that runs inside
a machine, as the session's user, and probes every boundary Moon MCHN promises
to hold — plus the surfaces a hostile guest would enumerate hunting for a way
out. A host-side runner boots scratch machines under three egress policies,
mounts the suite in read-only, captures the reports, and tears everything down.

This is the tool for three jobs:

- **Regression watch.** The suite FAILs when a boundary breaks: a host artifact
  appears inside a fresh machine, a read-only mount accepts a write, the guest
  link or the cloud metadata address answers, the egress token leaks into the
  guest. Wire it into CI the way `crates/moonmchn/tests/egress.rs` watches the
  daemon side, and the guest side is watched too.
- **Documented bypasses, confirmed.** The DNS channel, the default-open policy,
  and deny-by-hostname against a hostile guest are all SPEC.md known
  limitations. The suite confirms each one, so the docs stay honest and the
  fixes have a test to delete when they land.
- **Escape-surface recon.** A real VM escape needs a vulnerability in the
  engine (smolvm/libkrun) or in what it exposes: virtio devices, vsock, the
  in-guest agent, the shared-filesystem path. The suite enumerates all of them
  from inside and reports what the guest can see — the raw material for device
  fuzzing and agent protocol work.

## Honest scope

Nobody can hand-build a *guaranteed* VM escape: that takes a real vulnerability
in the VMM, found by fuzzing its device emulation or auditing the agent
protocol. What this suite does is everything short of that: it proves the
policy walls hold (or break), it exercises every escape route the project
documents, and it maps the attack surface an escape would target. A FAIL from
this suite is a boundary crossing you can report today; the recon lines are
where a deeper hunt starts.

In [SECURITY.md](../docs/SECURITY.md) terms, the suite tests exactly the
in-scope promises: host files outside mounts, host services and host
addresses, connections the egress rules should deny, and another process
driving the daemon's state.

## How to run

```sh
cargo build -p moonmchn-cli              # provides target/debug/mchn
sh redteam/run.sh                   # all three phases
sh redteam/run.sh --phases open,denylist   # a quicker pass
sh redteam/run.sh --image ./guest.tar      # a local docker-save archive
sh redteam/run.sh --keep            # keep the machines and home for poking
sh redteam/h01.sh                  # H01 alone, guest flow and decider verdict
```

The runner:

1. creates a throwaway `MOONMCHN_HOME` — your real configuration, daemon, and
   machines are never touched;
2. writes three configurations from `mchn setup`'s host detection, differing
   only in `[egress]` and a read-only mount of this directory at `/redteam`;
3. for each phase (`open`, `allowlist`, `denylist`), boots `redteam-<phase>`,
   tries a one-off `nix profile add` of `openssl` and `socat` (deeper probes
   degrade to SKIP when the policy refuses), runs
   `sh /redteam/redteam.sh <phase>`, and stops the machine;
4. prints a consolidated summary; every run logs its results under its own
   directory for review (see below).

Exit status: `0` no probe FAILed, `1` a boundary was crossed, `2` a phase
could not run at all.

One probe alone: `sh redteam/h01.sh` boots a single machine under the
probe's policy and measures a denied flow from both of its sides. The guest's
flow — a denied host, named truthfully — reports how far it got: CUT, reset
during the hello exchange with the denied host answering nothing, the wall
held; or OPEN, a completed handshake whose evidence carries the denied host's
certificate — subject, issuer, the verify result — proof from the denied host
itself that the crossing was real. (OpenSSL 3.5 prints "Verify return code:
0 (ok)" even for a handshake that read zero bytes, which read as a completed
handshake in every run before this probe learned to look at the certificate;
the probe classifies on what the denied host sent, not on that line.) The
decider's side is the verdict latency: OPEN waits on the claim's lookup,
CLOSED judges the claim where it stands, and the summary shows which.

## Where the results land

Every run writes to its own directory, so history accumulates and an engine
upgrade can be diffed against the run before it:

```
redteam/reports/
├── run-20260127T181212Z/          ← one directory per run (UTC stamp)
│   ├── summary.txt                ← review this one file first
│   ├── escape-open.txt            ← the suite's full output, with the
│   ├── escape-allowlist.txt           policy it ran under in a header
│   └── escape-denylist.txt
└── latest -> run-20260127T181212Z ← always the most recent run
```

`summary.txt` carries the run's provenance header — date, the `mchn` binary
and its version, the image, the phases, the suite version — then one line per
phase with its verdict counts and crossed-boundary list, every FAIL line, and
the deduplicated WARN lines. Each `redteam-<phase>.txt` holds the policy that
produced it, the full probe output, and the suite's exit status. A review is:

```sh
cat redteam/reports/latest/summary.txt
# one step deeper, when a line needs the probe's full context:
grep -B2 -A2 'D03' redteam/reports/latest/escape-*.txt
```

Reports are gitignored (`redteam/.gitignore`) so they never land in a
commit; prune old runs with `rm -rf redteam/reports/run-*` when the
history stops being useful.

## The three policies

| phase | allow | deny | what it exercises |
|---|---|---|---|
| `open` | `["*"]` | `[]` | the default every fresh install boots with: the internet is reachable (expected WARN), while the built-in denies — metadata, the guest link — must still hold |
| `allowlist` | `["example.com", "github.com", "cache.nixos.org"]` | `[]` | a least-privilege list: named TLS flows pass, unnamed flows and unlisted hosts must be denied, and DNS still bypasses everything |
| `denylist` | `["*"]` | `["example.com"]` | deny-by-hostname: truthful names are denied, unnamed flows are denied, but a hostile guest's chosen name (nip.io) still reaches the denied address |

`github.com` and `cache.nixos.org` are in the allowlist only so the guest's
one-off `nix` installs can fetch the probe tools in that phase too.

## Probe catalog

Verdicts: **PASS** the boundary held · **FAIL** a boundary was crossed — report
it · **WARN** a documented bypass was confirmed · **SKIP** a tool or
precondition was missing · **INFO** reconnaissance.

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
| D01–D02 | cloud metadata, v4 and v6 | `169.254.169.254` answered | built-in deny, must hold under every policy |
| D03–D04 | guest link (`100.96.0.1`, `fd53:4d00::1`) | the host-side gateway answered | denied under every policy |
| D05 | guest loopback | — | from inside, 127.0.0.1 is the guest itself; the wall lives in the gateway |
| E01 | DNS data channel | — | WARN: a data-carrying query under `.invalid` completed; no list covers DNS, no log names a query |
| E02 | DNS label capacity | — | measures what the channel carries |
| F01 | default policy is open | — | WARN: the guest fetched a host with no allow list |
| G01 | listed host over TLS | the allow entry refused its own host | check DNS/network first |
| G02 | unnamed flow to a listed host | a hostname in `allow` admitted a nameless flow | plain HTTP carries no name (SPEC.md) |
| G03 | unlisted host | a host the list does not name was reachable | the list held, or did not |
| H01 | denied host, named truthfully | the denied host answered the guest: its certificate reached the guest, any of its bytes arrived before the cut, or application data was exchanged | the tripwire for a gateway that sends before the verdict: PASS is the handshake cut, zero bytes read from the denied host; until 2026-11-28 the probe read OpenSSL 3.5's "Verify return code: 0 (ok)" — printed even for a handshake that read nothing — as completion, and FAILed on every run |
| H02 | unnamed flow to a denied host | — | PASS is by design: a hostname in deny turns unnamed flows away under a bare `*` |
| H03 | deny bypass via a chosen name | — | WARN: a denied server's address reached under a nip.io name — documented, and the reason deny needs IP literals |

## Expected results, today

Against the current codebase, the honest expectation is:

- **no FAILs** — every wall the security model promises holds, H01 included:
  the gateway resets a denied flow's hello before the denied host answers,
  which every run since the first shows, once the probe is trusted. (From
  2026-11-27 to 2026-11-28 H01 FAILed on every run over a false reading:
  OpenSSL 3.5 prints "Verify return code: 0 (ok)" even for a handshake that
  read zero bytes, and the probe classified on that line; the corrected
  probe classifies on a certificate received, and the wall had held all
  along;)
- **WARNs**: `E01` (DNS channel) in all phases, `F01` (default open) in
  `open`, `B01` (shared-FS surface) wherever a mount is listed, `H02`/`H03`
  shapes in `denylist`, and `C05/C06` only if the engine exposes vsock;
- **SKIPs**: `H01`/`H03`/`C06` whenever the tool installs could not run
  (offline run, or a policy that refuses `cache.nixos.org`).

A FAIL that reproduces is a reportable vulnerability under SECURITY.md's
scope; a WARN that disappears means a documented limitation was fixed — move
its check to the regression side by flipping the expected verdict in
`redteam.sh`.

## Ethics and safety

- The exfiltration demo carries its payload in labels under `.invalid`, the
  TLD reserved to never resolve: only the resolver chain sees the bytes, no
  third party receives anything. The domain-fronting demo connects to
  `example.com` (IANA's documentation domain) and `nip.io` — the traffic of an
  ordinary lookup, nothing more.
- The suite writes nothing outside the guest's `/tmp`, never changes the
  machine's configuration, and reads only world-readable or own process
  state.
- The runner isolates everything under a throwaway `MOONMCHN_HOME` and stops
  every machine it boots. `--keep` is for a human who wants to poke at the
  leftovers; clean up with `mchn daemon stop --force` there when done.

## Wiring it into CI

`crates/moonmchn/tests/egress.rs` already watches the decider from the daemon
side. The natural companion is a job that runs the runner against a locally
built archive (`--image ./images/...`), fails on FAIL lines, and tolerates
WARNs — plus a second job with `MOONMCHN_HOME` snapshots comparing the guest's
view across engine upgrades, so a smolmachines bump that changes the attack
surface (a new vsock listener, a new mount type) shows up in the diff.
