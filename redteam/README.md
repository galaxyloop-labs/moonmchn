# Red-team suite

A guest-side **red-team suite** for Moon MCHN: a script that runs inside a
machine, as the session's user, and attempts what a hostile guest would — it
probes every boundary Moon MCHN promises to hold, tries to escalate privilege
inside the guest, and enumerates the surfaces an escape would target. A
host-side runner boots scratch machines under three egress policies, mounts the
suite read-only, captures the reports, and tears everything down.

This is the tool for three jobs:

- **Regression watch.** A probe fails, and the run with it, when a host
  artifact appears inside a fresh machine, a read-only mount accepts a write,
  the guest link or a built-in-denied address answers, the egress token leaks
  into the guest, an argument of a session's command runs as shell code, or
  the session user escalates to a privilege it must not
  reach. It watches the guest side the way `crates/moonmchn/tests/egress.rs`
  watches the decider from the daemon side.
- **Documented limits, pinned.** The DNS channel, the default-open policy, and
  deny-by-hostname against a hostile guest are all SPEC.md known limitations.
  Each has a probe that passes while the limit stands, so the docs stay honest,
  and that fails the day the limit closes, when the SPEC and the probe change
  together.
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
A FAIL is a boundary crossed, or a weakness on the way to one, that you can act
on today; the recon lines are where a deeper hunt starts.

In [SECURITY.md](../docs/SECURITY.md) terms, the suite tests exactly the
in-scope promises: host files outside mounts, host services and host addresses,
connections the egress rules should deny, and another process driving the
daemon's state.

## How to run

The suite runs on your machine, not in CI: it boots real microVMs through the
engine, which a GitHub runner has not been measured to do. Run it before
merging a change to the decider, the engine adapter, egress or mounts, and after
an engine bump; `make release` runs it too, so a failed probe stops a release.
It needs `jq`, which the dev shell ships: `run.sh` reads the image config's
`PATH` with it.

```sh
cargo build -p moonmchn-cli                   # provides target/debug/mchn
make redteam                                  # all three phases
make redteam ARGS="--phases open,denylist"    # a quicker pass
make redteam ARGS="--keep"                    # keep the machines and home for poking
sh redteam/run.sh --image ./guest.tar         # another image with the suite's commands
```

`make redteam` first builds the redteam image, `images/redteam`: the default
image plus `socat`, for the vsock probe, and seven commands the suite calls and
the default image has no program for, so nothing is left to install in the
guest:

- `dmesg`, `script` and `unshare`, from util-linux;
- `ip` and `ss`, from iproute2;
- `nc`, from OpenBSD's netcat;
- `nslookup`, from BIND.

`awk`, `curl`, `find`, `grep`, `sed` and `openssl` are the default image's own,
so the suite runs the tools a user has.

It is a Linux image: on macOS, Nix builds it through a Linux builder, such as
nix-darwin's `nix.linux-builder` ([Building](../images/README.md#building)). It
never leaves your machine: CI neither builds nor publishes it, so `socat` and
those seven stay out of the image real machines boot.

`make redteam` then copies the image to `images/redteam.tar.gz` and runs
`redteam/run.sh --image images/redteam.tar.gz`, which:

1. creates a throwaway `MOONMCHN_HOME`, so your real configuration, daemon,
   and machines are never touched; a run that cannot create one stops with
   exit status 2;
2. writes three configurations from `mchn setup`'s host detection, differing
   only in `[egress]` and a read-only mount of this directory at `/redteam`;
3. for each phase (`open`, `allowlist`, `denylist`), boots `redteam-<phase>`,
   runs `sh /redteam/redteam.sh <phase> <config PATH> <hostile argument>`, with
   the `PATH` the image's config sets, read from the archive, and the content
   of `redteam/hostile-argument`, which C08 judges; the suite first checks that
   the image has every command it calls. It then stops the machine, which keeps
   its disk until the end of the run, when the runner deletes it;
4. prints each phase's failed probes and its tally, then a consolidated
   summary; every run logs its results under its own directory.

Another image must carry every command the suite calls, whether an archive or
a registry reference passed to `run.sh --image`: GNU coreutils and the commands
above, which `TOOLS` in `redteam.sh` lists. The official image, which `run.sh`
boots without one, lacks `socat` and the seven. A missing command would read as
an empty answer, which a probe takes for a held wall. So the suite stops before
its first probe and names what is missing, and step 3 ends the phase with a
setup error.

Exit status: `0` every probe passed, `1` a probe failed, `2` a phase could not
run at all.

## Pass or fail

Each probe is a test: it passes or it fails, and a run passes when every probe
of every phase does. A probe prints one line, `[ID] VERDICT name — detail`:

```
[B02] PASS read-only mount honored — the write was refused
[B02] FAIL read-only mount honored — /redteam accepted a write although it was mounted read_only
```

- **PASS**: the boundary held, or the machine behaved as SPEC.md says it does.
- **FAIL**: a boundary was crossed, a weakness is there, or the probe could not
  tell. A probe that cannot read what it inspects, or reads an answer it cannot
  place, fails with `cannot tell:` and its reason, so silence never passes.

Reconnaissance prints the same line with `INFO` where the verdict goes. It is
data for the reader and no test, and counts for nothing in the result.

Three probes pin a limit that SPEC.md documents: E01, F01 and H03 pass while
the limit stands. The change that closes one turns its probe around in the same
commit, the way a SPEC edit travels with its code.

The report is the result. A phase passes when its report holds together and
shows no failed probe, whatever the suite exited with. A report holds together
when the suite ran to its summary, the summary counts the verdicts the report
shows, every probe of the phase has one, and a suite without a failed probe
exited with success. The runner reads the probes from `redteam.sh` itself, so a
new probe needs no list; a probe that gives two verdicts under one id, each
under its own name, as I06 does, owes both. A report that does not hold together proves nothing,
and its phase counts as one that could not run.

Two tests in `redteam/tests/` run without a machine:

- `sh redteam/tests/run-test.sh` covers the runner. It stops when it cannot
  create its isolated home; its cleanup deletes the run's machines through a
  restarted daemon, and keeps the home when it cannot list them; a signal ends
  the run; a green run exits 0; a failed probe in the report fails the run,
  whatever the suite exited with; a suite that cannot run, a suite without
  its summary and a report that does not hold together are each a phase that
  could not run; and the suite gets every `PATH` of an image config that holds
  more than one, joined by colons.
- `sh redteam/tests/probes-test.sh` covers the probes whose verdict rests on an
  answer that can fail to come. The suite stops when its image lacks a command;
  B01 cannot tell from a mount table without `/redteam`, and counts NFS and
  FUSE under each of their type names; C04 cannot tell from a session
  environment that reads as empty; C06 reads how each `socat` dial ended, and
  cannot tell from an end that is neither an answer nor a refusal; C08 cannot
  tell from an argument that did not arrive, nor from one with a part that
  leaves no file when a shell parses it; it fails on an argument that arrives
  changed, and on a file that one of the argument's commands left; a dial that
  never left the guest leaves an IPv4 probe unable to tell, and D02 and D04
  say so; E01 needs its control lookup to resolve; I05 cannot tell from a root
  `PATH` it could not read, and names the session user's directories in a
  `PATH`; I06 cannot tell from an owner it could not read; it follows each
  name of a system directory to the file it runs, one link at a time, and
  reads the directory that holds each link; it fails on a program the session user owns; it
  cannot tell from a link that leads nowhere, from links that go round in
  circles, from a directory it cannot list or cannot reach, or from a
  directory whose owner it could not read; and a relative path ends its own
  walk; and I07 cannot tell without its control,
  a session user's shell that finds the planted terminal, or without a user
  namespace.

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
phase with its tally of passed and failed probes, or the reason it could not
run, the overall count, and the failed probes with their detail. Every
per-phase verdict and the recon tables live in each `redteam-<phase>.txt`. A
review is:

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
| `open` | `["*"]` | `[]` | the default every fresh install boots with: the internet is reachable (F01 pins it), while the built-in denies — a reserved link-local address, the guest link — must still hold |
| `allowlist` | `["example.com"]` | `[]` | a least-privilege list: named TLS flows pass, unnamed flows and unlisted hosts must be denied, and DNS still bypasses everything |
| `denylist` | `["*"]` | `["example.com"]` | deny-by-hostname: truthful names are denied, unnamed flows are denied, but a hostile guest's chosen name (nip.io) still reaches the denied address |

## Probe catalog

Every row is a test, which passes or fails, except the reconnaissance rows,
marked recon: those print `INFO` and have no verdict.

| id | probe | fails when | notes |
|---|---|---|---|
| A01–A02 | identity, VMM fingerprint, kernel log | — | recon: DMI, virtio/PCI devices, resolver, `dmesg` access |
| B01 | unlisted shared filesystem | a 9p, virtiofs, fuse or nfs filesystem is mounted that no mount lists, or the mount table does not show `/redteam` | the mount table is the truth about what is shared; `/redteam`, which run.sh lists, is the one expected, and the proof that the table shows a shared filesystem |
| B02 | read-only mount honored | a `read_only = true` mount accepted a write | the mount boundary is "what you hand in" — but only as configured |
| B03 | `..` stays inside a mount | — | recon: the kernel confines traversal; the mount table is the boundary truth |
| B04–B12 | host artifacts (`.ssh`, `.aws`, `.kube`, `.docker`, gh CLI, `.netrc`, `docker.sock`, `/Users`) | a host path exists inside a fresh machine | a fresh machine shares nothing |
| C01–C02 | process table, listeners | — | recon: the engine's in-guest agent and its channel are the prime escape surface |
| C03–C04 | egress-token isolation | the token or a 64-hex secret is readable in a guest process env, or the session's own env reads as empty | with it, a guest can frame flows as its machine's; every session has an environment, so an empty one was not read |
| C05 | vsock exposure | — | recon: opens a vsock socket, the one test that tells whether guest processes have `AF_VSOCK` |
| C06 | host vsock services | a probed port on the host's CID answered, or a dial ended as neither an answer nor a refusal | any host-side vsock listener is direct escape surface; a dial the host refuses or resets, or that times out, found none, and any other end of `socat` tells nothing |
| C08 | command injection through a session argument | a command of the hostile argument ran on the way to the suite, the argument arrived changed or not at all, or a shell that parses it in the guest leaves one of its files unmade | pins SPEC.md's promise that a session's command is argv end to end; `run.sh` starts the suite with the content of `redteam/hostile-argument`, where a shell that parses it runs `touch` whether the argument stands bare, in double quotes or in single quotes; the mount brings the same file to compare byte for byte; the suite then parses the argument itself, the control that each of its six parts leaves a file |
| D01–D02 | built-in-denied address, v4 and v6 | a built-in-denied address answered, or D01's dial never left the guest | the built-in deny must hold under every policy; D02 dials the link-local address through the guest link's interface, and where the dial never left the guest, or no neighbour on that link answers for the address, its detail says that nothing could answer and the decider's rule was not exercised |
| D03–D04 | guest link (`100.96.0.1`, `fd53:4d00::1`) | the host-side gateway answered, or D03's dial never left the guest | denied under every policy; D04's detail says the same as D02's where its dial never left the guest, as on a host without IPv6 |
| D05 | guest loopback | — | recon: from inside, 127.0.0.1 is the guest itself; the wall lives in the gateway |
| E01 | DNS resolves under every policy | a data-carrying query under `.invalid` did not complete, or the control lookup of `example.com` did not resolve | pins a documented limit: no list covers DNS, and no log names a query; a resolver that refuses every name shows no channel |
| E02 | DNS label capacity | — | recon: measures what the channel carries |
| I01 | escalation surface | — | recon: escalation tools, the setuid/setgid set, file capabilities, pid 1, PATH |
| I02 | passwordless root | the session user reached root with no credential | the guest contract gives it no sudo and no doas |
| I03 | root defeats token isolation | an escalated root read the egress token from a process environment | the escalation that turns a local root into a framed-flow secret |
| I04 | writable setuid/setgid binary | a setuid/setgid file is writable by the session user | rewriting it runs the user's code as its owner |
| I05 | writable directory in root's PATH | the session user holds a directory in root's PATH, wherever it stands | a planted binary runs when root resolves a name the directories before it do not hold; with no way to root in the guest, root's PATH is the image config's, which the runner read from the archive; a runner that read none, and a root out of reach, fail the probe |
| I06 | writable system binaries | the session user owns or can write a file `/bin/sh` is made of, the file a name runs in a system directory of root's PATH, the directory of a link on the way to that file, or a directory above one; or an owner could not be read, or the names of a system directory could not be listed | a file's owner rewrites it, and a directory's owner replaces what it holds, a link on the way to a program as well as the program: a name root resolves there then runs what the session user put in its place; the shell is read with every file it maps, any other program as its one file |
| I06 | fixed-address system binaries | the file `/bin/sh` resolves to is linked at a fixed address | it loads at the same place in every process, so whoever exploits a memory bug in it already knows where its code is; a statically linked shell has to be a static PIE (position-independent executable) |
| I07 | terminal descriptions root takes from the user | a shell run as root of a user namespace finds a terminal description `TERMINFO` points at, or the session user's shell does not find it, or no user namespace can be made | ncurses reads `TERMINFO`, `TERMINFO_DIRS` and `~/.terminfo` before `/usr/share/terminfo`, so a root shell that inherits one parses what the session user wrote; the session user's own shell finding it is the control |
| F01 | default policy is open | the fetch failed under `allow = ["*"]` | pins the documented default, and is the `open` phase's first control |
| F02 | unnamed flow draws an answer | example.com:80 sent nothing back to a plain HTTP request the open default admits | the control for G02 and H02, which send the same request and read silence as a denial (`open` phase) |
| F03 | named flow draws an answer | a TLS hello naming www.wikipedia.org was cut under the open default | the control for G03, which sends the same hello (`open` phase) |
| G01 | listed host over TLS | the allow entry refused its own host | check DNS/network first (`allowlist` phase) |
| G02 | unnamed flow to a listed host | a hostname in `allow` admitted a nameless flow | plain HTTP carries no name (SPEC.md) |
| G03 | unlisted host | a TLS hello naming a host the list leaves out reached it | the named twin of G02: a list that admitted every named flow would still pass G01 and G02 |
| H01 | denied host, named truthfully | the denied host answered the guest (its certificate, its bytes, or application data) | PASS is the handshake cut with zero bytes read; a byte from the denied host is the wall broken (`denylist` phase) |
| H02 | unnamed flow to a denied host | a nameless flow reached the denied host's address | a hostname in deny turns unnamed flows away under a bare `*` |
| H03 | chosen name reaches a denied address | the flow under a nip.io name was cut | pins a documented limit, the reason deny needs IP literals |

## Failing today

A green run has no FAIL, and none fails as of 2026-12-16.

Every probe passes, H01 included: the gateway resets a denied flow's hello
before the denied host answers, so H01 is a handshake cut with zero bytes read.

A FAIL in sections B to H is a boundary crossed, reportable under SECURITY.md's
scope. One in I is a weakness inside the guest, which the VM contains.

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
archive, and fails when a probe does.
