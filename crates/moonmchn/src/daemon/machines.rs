//! The daemon's registry of machines: it starts, stops, deletes and reports on machines.
//!
//! # Four sources of state
//!
//! - **Markers, on disk.** One file per machine at `<state dir>/machines/<name>`, holding its
//!   spec as TOML: what the machine was booted with, its image pinned to the digest it
//!   resolved to. Above the spec, `power` says whether the machine is on, and an `[egress]`
//!   table holds the token minted for the machine's last boot. A marker records that Moon MCHN
//!   owns a machine under that name. It outlives the daemon, so a restarted daemon finds the
//!   machines an earlier one booted.
//! - **The egress token map, in memory.** Loaded from the markers that are `on` when the daemon
//!   starts, filled by `register` after a marker is written `on`, and emptied by `retire` once
//!   the engine confirms a machine stopped or gone. Each boot receives its token and the
//!   daemon's bound loopback port.
//! - **In-flight claims, in memory.** A map from a name to what an operation is doing to that
//!   machine right now (`Starting`, `Stopping` or `Deleting`). It dies with the daemon, so a
//!   crash can never leave a name stuck as busy.
//! - **The engine.** Whether a machine is running, booting or dead comes from the engine
//!   (`Machine::attach`, then `Machine::status`). Markers and claims record what Moon MCHN
//!   did; the engine has the final word on what exists.
//!
//! # Concurrency
//!
//! - The server runs each request as its own task on a single-threaded tokio runtime.
//!   Blocking work (file I/O and engine calls; a boot may take minutes) runs on tokio's
//!   blocking thread pool through `spawn_blocking`, so a slow boot never stalls other requests.
//! - One `Mutex` guards the in-flight map, and the flag that closes admission, for the whole
//!   daemon. It is held for a single `get`, `insert` or `remove` at a time, never across an
//!   `.await`. The only I/O under it is in an unforced `close`, which reads the directory and
//!   each record in it.
//! - The claim, an entry in that map, is what serializes operations on one name. Operations on
//!   different names run in parallel. `start`, `stop`, `delete` and `resolve` on a claimed name
//!   fail at once with `MachineBusy`, and `status` and `list` report the claim's state.
//! - `close` decides whether the daemon may shut down. An unforced close with machines running
//!   changes nothing. Otherwise it closes admission: every later `start`, `stop` or `delete`
//!   fails with `DaemonStopping`.
//! - The lock on `daemon.pid`, taken by `instance::claim`, keeps every other daemon out of the
//!   state directory. The registry owns it, and the blocking closures of `start`, `stop`,
//!   `delete` and `stop_all`, the ones that write and remove markers, each hold a clone until
//!   they end. The teardown may give up on such a closure, and the daemon then returns while it
//!   still runs, so the lock stays held until the last of them ends: no other daemon can claim
//!   the directory while a marker in it may still change.
//!
//! # Who may remove a marker
//!
//! Only an operation that knows no machine stands behind it:
//!
//! - `boot`, rolling back the marker `start` just wrote, when the boot failed and the engine
//!   left no machine behind (any boot error except `MachineLeftover`).
//! - `stop`, through `power_off`, once the engine reported `MachineNotFound`. A machine the
//!   engine powered off keeps its marker, rewritten `off`, for the next `start`.
//! - `stop`, through `destroy`, for an ephemeral machine: its stop deletes it, on the same
//!   outcomes as `delete`.
//! - `start`, through `destroy`, for an ephemeral machine the engine reports `Stopped` or
//!   `Failed`: a one-off machine is never booted again, so a new one takes its place.
//! - `delete`, through `destroy`, once the engine deleted the machine or reported
//!   `MachineNotFound`. It never reads the marker's content, so it clears a record nothing else
//!   can read.
//! - `stop_all`, at the daemon's teardown, on the same outcomes as `stop`. A machine still in
//!   flight gets no stop and keeps its marker, and so does a machine whose stop has not
//!   returned by the deadline.
//!
//! Every other error keeps the marker as it is: failing to inspect a machine is no evidence
//! that it is gone, and the marker is how a later `stop` finds it.
//!
//! # Announcements
//!
//! `stop`, `stop_all` and a forced `delete` tell everyone in a machine that it is stopping now,
//! and why, before the engine stops or deletes it. The reason names what asked:
//! `mchn stop <name>`, the daemon stopping, or `mchn delete <name>`. `broadcast` writes the
//! message to every terminal in the guest through `Machine::exec`, then hangs up every session,
//! so each one ends with an exit status before the machine disappears. It is best effort:
//! `Machine::exec` gives up on it after `ANNOUNCE_TIMEOUT`, its result is dropped, and a
//! machine that cannot hear it stops all the same. A daemon killed outright announces nothing,
//! so silence means a malfunction.

use serde::{Deserialize, Serialize};
use std::collections::{HashMap, HashSet};
use std::fs::{self, File};
use std::io::{ErrorKind, Write};
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::Duration;
use tokio::task;

use crate::config::EgressEndpoint;
use crate::daemon::api::{MachineDelete, MachineStart, MachineStatus, MachineStop};
use crate::daemon::egress;
use crate::image::Image;
use crate::machine::{self, Engine, GUEST_SHELL, Machine, State};
use crate::{Error, Result};

/// The name of the directory where machine data is stored.
pub(super) const MACHINE_DIR_NAME: &str = "machines";

/// The mode in which machine record files are created.
const MACHINE_RECORD_FILE_MODE: u32 = 0o600;

/// How long a stop waits for its announcement: `Machine::exec` gives up after this long,
/// whether the engine answered or not.
const ANNOUNCE_TIMEOUT: Duration = Duration::from_secs(5);

/// The script that writes `$1` to every terminal in the guest, as the image's user.
///
/// `wall` would read utmp, and musl, Alpine's libc, implements utmp as stubs, so `wall` there
/// finds nobody; every session Moon MCHN opens is a `/dev/pts/N` that `moonmchn` owns, and
/// `tee` writes to all of them at once. The message travels as `$1`, so nothing is quoted.
const BROADCAST: &str = r#"printf '%s' "$1" | tee /dev/pts/[0-9]* >/dev/null 2>&1"#;

/// The shell's flag that runs its next argument as a script.
const SCRIPT_FLAG: &str = "-c";

/// The command that ends every session in the guest before the stop. Run as `moonmchn`, it
/// sends `SIGHUP` to every process that user owns except the calling shell and init, so each
/// session's shell exits as if its terminal had closed, and the engine client returns an
/// ordinary exit status before the machine disappears.
const HANG_UP: &str = "kill -s HUP -1";

/// The daemon's in-flight claims, and whether it still admits new ones.
///
/// One `Mutex` guards both fields together, so `close` can count the claims and close
/// admission in one step that no `claim` can interleave with.
#[derive(Default)]
struct Claims {
    /// Set by `close` when the daemon is about to shut down. From then on, `claim` refuses
    /// every name with `DaemonStopping`. Nothing ever clears it.
    closed: bool,
    /// Machines that are currently being started, stopped or deleted, and which of the three.
    names: HashMap<String, State>,
}

/// Locks the claims, poisoned or not.
///
/// A poisoned lock means a thread panicked while holding it. `into_inner` takes the guard
/// anyway, which is safe here: every change under this lock is a single `insert`, `remove` or
/// flag write, so a panic cannot leave the claims half-updated. `InFlight::drop` relies on this
/// never panicking, because a panic in `drop` while another panic unwinds aborts the whole
/// daemon.
fn claims(inflight: &Mutex<Claims>) -> MutexGuard<'_, Claims> {
    inflight.lock().unwrap_or_else(PoisonError::into_inner)
}

/// A claim on a machine that is currently being started, stopped or deleted: while it lives,
/// the machine's name is in flight.
///
/// An RAII guard: `Machines::claim` creates it, and dropping it releases the name on every way
/// out of the owning scope, a panic included. So an operation that fails or panics can never
/// leave its name claimed.
///
/// The guard keeps a reference to the map and takes the lock only briefly, in `claim` and in
/// `drop`. Holding the `MutexGuard` for the whole operation would block every other request in
/// the daemon until the boot ended.
struct InFlight<'a> {
    /// The daemon-wide claims, which hold this one.
    inflight: &'a Mutex<Claims>,
    /// The claimed name: the key `drop` removes.
    name: String,
}

impl Drop for InFlight<'_> {
    fn drop(&mut self) {
        claims(self.inflight).names.remove(&self.name);
    }
}

/// Whether a machine is on, as the daemon records it in the marker: `On` from a boot until the
/// engine confirms the stop, `Off` after. `daemon stop`, the decider's port and tokens, and
/// sessions read it without asking the engine, whose own report is a [`machine::State`].
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub(super) enum Power {
    /// Booted, with no stop confirmed since: the machine may be running.
    On,
    /// Stopped, as the engine confirmed: the machine does not run until its next start.
    Off,
}

/// The content of a machine's marker: whether the machine is on, what the daemon keeps for its
/// flows, and the spec it was booted with, its image pinned.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Marker {
    /// Whether the machine is on. The token in `egress` is the last boot's: the decider answers
    /// for it only while this says `on`, since a confirmed stop retires it.
    pub(super) power: Power,
    pub(super) egress: MarkerEgress,
    pub(super) spec: machine::Spec,
}

/// The marker's `[egress]` table: the token minted for the machine's last boot.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct MarkerEgress {
    pub(super) token: egress::Token,
}

impl Marker {
    /// A record that says `on`, holding `spec` and a token minted for the boot it records.
    ///
    /// Fails with `TokenMint` when the operating system's random source fails.
    fn mint(spec: machine::Spec) -> Result<Self> {
        Ok(Self {
            power: Power::On,
            egress: MarkerEgress {
                token: egress::Token::mint()?,
            },
            spec,
        })
    }
}

/// A registry for machines.
///
/// The daemon opens one at startup and shares it with every request handler through an
/// `Arc`, so every method takes `&self`; the in-flight map's `Mutex` provides the mutability.
pub(super) struct Machines {
    /// The directory where machine data is stored: `<state dir>/machines`, holding one marker
    /// file per machine, named after the machine.
    dir: PathBuf,

    /// Machines that are currently being started, stopped or deleted, and which of the three,
    /// with the flag that closes admission when the daemon shuts down.
    ///
    /// One lock covers every name. Almost every use is a single hash operation (measured at 9
    /// to 40 ns) against about 20 µs for a whole request under load, so requests do not queue
    /// on this lock. The exception is an unforced `close`, which reads the directory and each
    /// record in it under the lock, once per shutdown request. Shard it by name if profiling
    /// ever shows contention.
    inflight: Mutex<Claims>,

    /// The lock on `daemon.pid` that `instance::claim` took, which keeps every other daemon out
    /// of the state directory.
    ///
    /// The registry owns it so it can hand a clone to each worker it spawns. Every worker that
    /// may write or remove a marker, the blocking closures of `start`, `stop`, `delete` and
    /// `stop_all`, holds one until it ends, so the lock outlives the daemon for as long as such
    /// a worker runs: the teardown may give up on one, and the daemon then returns while it
    /// still runs.
    /// `Arc` shares ownership of the one `File` among its clones: the file closes, and the lock
    /// with it, when the last clone drops.
    lock: Arc<File>,

    /// The shared listener and token map, kept alive by every worker that changes a marker.
    egress: Arc<egress::State>,
}

impl Machines {
    /// Creates the registry under the daemon's state directory, with its lock and egress state.
    ///
    /// Creates nothing on disk: `serve_in` laid out the state directory, `machines/` included,
    /// before it claimed the lock. The in-flight map starts empty: no claim outlives the daemon
    /// that took it. The egress state has already bound its port and loaded the markers' tokens.
    ///
    /// `lock` is the `File` that `instance::claim` returned. The registry keeps it, and hands a
    /// clone to each worker that may change a marker, so the lock stays held until the registry
    /// and the last of those workers are gone.
    pub(super) fn new(state_dir: &Path, lock: File, egress: Arc<egress::State>) -> Self {
        Self {
            dir: state_dir.join(MACHINE_DIR_NAME),
            inflight: Mutex::default(),
            lock: Arc::new(lock),
            egress,
        }
    }

    /// Reports a machine's live state and the spec it was started with. The reply carries the
    /// marker's spec alone, so the machine's token never leaves the daemon.
    ///
    /// An in-flight claim wins over the engine: during a boot, `status` reports `Starting` with
    /// no pid, whatever the engine says in the meantime. Otherwise the marker decides whether
    /// the machine exists, and the engine reports its state.
    ///
    /// `status` takes no claim. It only reads, so it may observe another operation between two
    /// of its steps, for example while the marker of a failed machine is being replaced.
    pub(super) async fn status<E: Engine>(&self, name: String) -> Result<MachineStatus> {
        // Validate the name and build the marker path. An invalid name stops here, before it
        // touches the map or the filesystem.
        let marker = machine_marker(&self.dir, &name)?;

        // Copy the claim's state out of the map in a statement of its own, so the lock is free
        // again before any I/O below.
        let inflight = claims(&self.inflight).names.get(&name).copied();

        if let Some(state) = inflight {
            // An operation holds the name. A booting machine has no pid to report yet. The
            // spec comes from the marker, which `start` writes once it has pinned the image, so
            // a request arriving in between sees `marker: None`.
            //
            // This `read_marker` blocks the runtime thread for one small file read; all other
            // file I/O runs on the blocking pool.
            return Ok(MachineStatus {
                status: status_without_pid(name, state),
                marker: read_marker(&marker)?.map(|stored| stored.spec),
            });
        }

        // Everything from here on blocks, on the filesystem and on the engine, so it runs on
        // tokio's blocking thread pool.
        blocking(move || {
            if !marker_exists(&marker)? {
                return Err(Error::MachineNotFound { name });
            }

            // Both reads must succeed, and their errors propagate unchanged. `attach` only
            // reopens a handle by name, and may succeed for a machine the engine no longer has;
            // the engine's answer to `status` is what counts.
            let spec = read_marker(&marker)?.map(|stored| stored.spec);
            let status = E::Machine::attach(&name)?.status()?;
            Ok(MachineStatus {
                status,
                marker: spec,
            })
        })
        .await
    }

    /// Starts a machine, or reports it already running.
    ///
    /// Every mount source is resolved to its real path first, through `resolve_mounts`, so a
    /// new machine's record and the comparison with an existing one both hold the paths the
    /// engine stores.
    ///
    /// Only a new machine pins its image, through `pin`, before its marker is written, so a
    /// failed resolution, or an image that contradicts its pin, leaves nothing behind. A machine
    /// that exists keeps the image its record pins, and the request is compared with it without
    /// resolving: a moved tag, or an archive rebuilt or removed, names the same image, unless
    /// the request pins another digest. So its next start reads no archive and asks no
    /// registry. An invalid image never reaches `start`: the request fails to deserialize
    /// first.
    ///
    /// - `Started`: a new machine booted; a durable machine the engine reports `Stopped` or
    ///   `Failed` booted with its disk and the request's settings; an ephemeral one deleted, and
    ///   a new one booted in its place; or a paused machine resumed, when its record holds the
    ///   request's settings.
    /// - `AlreadyRunning`: running or starting with the request's settings, so nothing
    ///   changes. This makes `start` idempotent.
    /// - Errors: `InvalidMachineName`; `InvalidMountSource` when a mount source is not an
    ///   absolute path; `Io`, naming the source as written, when a mount source does not
    ///   resolve, such as a directory that does not exist; `MachineBusy` when another operation
    ///   holds the name or the engine reports the machine stopping; `MachineRecordUnreadable`
    ///   when the machine's record is empty or does not parse; `MachineIsDurable` when an
    ///   ephemeral request names a durable machine, and `MachineIsEphemeral` the other way
    ///   round; `MachineImageMismatch` when the
    ///   request names another image than the record; `MachineConfigMismatch` when the machine
    ///   runs, or is paused, with other settings; `MachineUnknown` when the engine cannot report
    ///   it; `MachineFailed` when the engine reports it failed and refuses to boot it;
    ///   `ImageResolve` when the engine cannot resolve a new machine's image;
    ///   `ImageDigestMismatch` when that image holds other content than the request pins;
    ///   `TokenMint` when the operating system's random source fails; `MachineLeftover` when a
    ///   new machine's boot and the engine's cleanup both failed; filesystem and engine errors
    ///   otherwise.
    pub(super) async fn start<E: Engine>(
        &self,
        name: String,
        spec: machine::Spec,
    ) -> Result<MachineStart> {
        // Validate before claiming, so a request with an invalid name or mount source never
        // enters the in-flight map.
        let marker = machine_marker(&self.dir, &name)?;
        // Apart from `resolve_mounts`: this check reads no file, so it runs here, ahead of the
        // claim, where no blocking call may run.
        validate_mounts(&spec)?;

        self.with_claim(
            name,
            marker,
            State::Starting,
            move |name, marker, egress| {
                // Real paths first, so a new record and a comparison with an existing one both hold
                // what the engine stores. Apart from `validate_mounts`: `canonicalize` reads the
                // filesystem, so it runs here, on the blocking pool, behind the claim.
                let spec = resolve_mounts(spec)?;

                // A marker exists, so Moon MCHN already owns a machine with this name.
                if marker_exists(marker)? {
                    return start_existing::<E>(name, marker, spec, egress);
                }

                // A new machine.
                create::<E>(name, marker, spec, egress)
            },
        )
        .await
    }

    /// Powers a durable machine off and keeps its disk and its marker, deletes an ephemeral
    /// one, or reports it not running.
    ///
    /// - `Stopped`: the engine powered the durable machine off. Its token is retired, and its
    ///   marker is rewritten `off` with the spec it ran with, for the next `start`.
    /// - `Deleted`: the machine was ephemeral. `destroy` deleted it with its disk, or the
    ///   engine reported it gone, and its marker is removed with its token. An ephemeral
    ///   marker that says `off` is deleted the same way: `stop` is how a one-off machine is
    ///   discarded, whatever its state.
    /// - `NotRunning`: no machine of Moon MCHN's runs under this name. There is no marker, a
    ///   durable machine's marker says `off` and the engine is not asked, or the engine reported the machine gone
    ///   (`MachineNotFound`) and the stale marker is removed with its token.
    /// - Errors: `InvalidMachineName`; `MachineBusy` when another operation holds the name;
    ///   filesystem and engine errors otherwise. An engine error keeps the marker as it is, `on`
    ///   with its token, because the machine may still run, so a later `stop` can find it again.
    ///
    /// Everyone in the machine is told first, with `mchn stop <name>` as the reason. A marker
    /// that is empty or does not parse may belong to a running machine, so its machine is
    /// stopped the same way, and the marker stays as it is: it holds no spec to write back, and
    /// `mchn delete` clears it. `stop` never asks the engine for the machine's state:
    /// `MachineBusy` comes from the claim alone.
    ///
    /// The marker is read once. The claim keeps every other operation off it, so the kind, the
    /// power and the record written back `off` all come from that read.
    pub(super) async fn stop<E: Engine>(&self, name: String) -> Result<MachineStop> {
        // Validate before claiming, so an invalid name never enters the in-flight map.
        let marker = machine_marker(&self.dir, &name)?;

        // While the claim lives, no other operation can create or remove this marker.
        self.with_claim(name, marker, State::Stopping, |name, marker, egress| {
            // Checked under the claim: `start` claims a name before it writes the marker, so a
            // check made before claiming could miss a machine that is about to boot.
            if !marker_exists(marker)? {
                return Ok(MachineStop::NotRunning);
            }

            // The one read of the marker: the kind, the power, and the record `power_off`
            // writes back all come from it.
            let record = read_marker(marker);

            // The engine is not asked about a durable machine whose record says `off`.
            if is_durable_and_off(&record) {
                return Ok(MachineStop::NotRunning);
            }

            take_down::<E>(name, marker, record, egress, &format!("mchn stop {name}"))
        })
        .await
    }

    /// Deletes a machine with its disk and removes its marker, or reports it not found.
    ///
    /// - `Deleted`: the engine deleted the machine, or reported it already gone
    ///   (`MachineNotFound`), and its marker is removed with its token.
    /// - `NotFound`: Moon MCHN owns no machine under this name: there is no marker.
    /// - Errors: `InvalidMachineName`; `MachineBusy` when another operation holds the name;
    ///   without `force`, `MachineRunning` when the engine reports the machine running,
    ///   starting or paused, `MachineBusy` when it reports it stopping, and `MachineUnknown`
    ///   when it cannot report it: only `Stopped` and `Failed` confirm a machine off;
    ///   filesystem and engine errors otherwise. An engine error keeps the
    ///   marker, because the machine may still exist, so a later `delete` can find it again.
    ///
    /// Without `force` the engine is asked for the machine's state under the name's claim, so
    /// no `start` slips in between. With `force` it is not asked, and everyone in the machine
    /// is told before it goes, with `mchn delete <name>` as the reason; an unforced delete has
    /// no one to tell. `delete` never reads the marker's content, so it clears a record nothing
    /// else can read.
    pub(super) async fn delete<E: Engine>(
        &self,
        name: String,
        force: bool,
    ) -> Result<MachineDelete> {
        // Validate before claiming, so an invalid name never enters the in-flight map.
        let marker = machine_marker(&self.dir, &name)?;

        // Meanwhile `status` and `list` show the machine `deleting`, and every other operation
        // on it fails with that state.
        self.with_claim(
            name,
            marker,
            State::Deleting,
            move |name, marker, egress| {
                // Checked under the claim: `start` claims a name before it writes the marker, so a
                // check made before claiming could miss a machine that is about to boot.
                if !marker_exists(marker)? {
                    return Ok(MachineDelete::NotFound);
                }

                let machine = E::Machine::attach(name)?;

                // A forced delete never asks the engine, so a machine it cannot report can still be
                // deleted, and it tells everyone inside first, as `stop` does. An unforced one asks
                // under the claim, so no `start` slips in between, and has no one to tell once the
                // engine confirmed the machine off.
                if force {
                    announce(&machine, name, &format!("mchn delete {name}"));
                } else {
                    let status = machine.status()?;
                    let name = name.to_string();
                    match status.state {
                        State::Stopped | State::Failed => {}
                        State::Running | State::Starting | State::Paused => {
                            return Err(Error::MachineRunning { name });
                        }
                        // The engine is stopping the machine, which may still run: refuse, as
                        // `start` does. The engine never reports `Deleting`, a claim's state.
                        State::Stopping | State::Deleting => {
                            return Err(Error::MachineBusy {
                                name,
                                state: status.state,
                            });
                        }
                        // No usable answer is no evidence that the machine is off.
                        State::Unknown => return Err(Error::MachineUnknown { name }),
                    }
                }

                destroy(machine, marker, egress, name)?;

                Ok(MachineDelete::Deleted)
            },
        )
        .await
    }

    /// Lists every machine Moon MCHN owns, sorted by name, each with the spec its record holds.
    ///
    /// - A name in flight reports its claim's state with no pid, as in `status`.
    /// - Every other marker gets the engine's answer, through `attach` then `status`.
    /// - A machine the engine fails to report becomes an `Unknown` row, so one broken machine
    ///   hides none of the others; `status <name>` shows its error.
    /// - Each row's `marker` is its record's spec, or `None` for a record that is empty, does
    ///   not parse or cannot be read: the row still shows, so a corrupt record cannot hide a
    ///   machine.
    ///
    /// `list` takes no claim. Like `status`, it may observe other operations midway.
    pub(super) async fn list<E: Engine>(&self) -> Result<Vec<MachineStatus>> {
        // Copy the whole map in a statement of its own, so the lock is free again before any
        // I/O, as in `status`.
        let inflight = claims(&self.inflight).names.clone();

        // Every name with a marker or a claim, once: a boot claims its name before it writes
        // its marker.
        let mut names: HashSet<String> = self.names()?.into_iter().collect();
        names.extend(inflight.keys().cloned());

        let mut rows = self.rows::<E>(names, &inflight).await;

        // The rows come from the map and the directory, in no particular order.
        rows.sort_by(|a, b| a.status.name.cmp(&b.status.name));

        Ok(rows)
    }

    /// Closes admission when the shutdown may go ahead, and returns how many machines stand in
    /// its way.
    ///
    /// With `force`, none does: the shutdown goes ahead whatever runs, so nothing is counted
    /// and no record is read. Without it, the count is the union of the names in flight and the
    /// names whose record does not say that the machine is stopped (`is_stopped_record`): a
    /// boot that has not written its marker yet counts, a name with both counts once, and an
    /// empty or unreadable record counts, since its machine may be running. A stopped machine
    /// runs nothing, so it does not count.
    ///
    /// - `force`, or nothing to count: sets `closed`, so every later `claim` fails with
    ///   `DaemonStopping`. The caller shuts the daemon down.
    /// - Otherwise: changes nothing. The caller refuses the shutdown, and the daemon keeps
    ///   admitting operations.
    ///
    /// Counting and deciding happen under the lock `claim` takes, so no claim can slip in
    /// between them: a shutdown that counted no machines never closes on a boot that started
    /// after the count. An unforced close that returns zero therefore leaves no machine on and
    /// none able to start, so the teardown that follows has none to stop. `closed` is never
    /// cleared, so calling `close` again is harmless.
    pub(super) fn close(&self, force: bool) -> Result<usize> {
        let mut inflight = claims(&self.inflight);

        // A forced shutdown goes ahead whatever runs: nothing to count, and no record to read.
        if force {
            inflight.closed = true;
            return Ok(0);
        }

        // The directory and its records are read under the lock, so the count sees the same
        // claims as the decision below. A `HashSet` counts a name with both a record and a claim
        // once.
        let mut machines: HashSet<String> = self
            .names()?
            .into_iter()
            .filter(|name| !is_stopped_record(&read_marker(&self.dir.join(name))))
            .collect();
        machines.extend(inflight.names.keys().cloned());
        let count = machines.len();

        if count == 0 {
            inflight.closed = true;
            drop(inflight); // unlock before the log, so it does not block other requests
        }

        Ok(count)
    }

    /// Stops every machine whose marker does not say `off`, and deletes every ephemeral one: the
    /// daemon's teardown.
    ///
    /// The daemon calls it after `close` has closed admission, so no new operation can start,
    /// and after waiting a bounded time (`TEARDOWN_TIMEOUT`) for the request handlers. An
    /// operation the daemon gave up waiting for may therefore still hold a name. Such a machine
    /// gets no stop: a stop on top of a boot could race it, and its claim is reported even when
    /// its record says `off`, as a restart's does until it boots. Any other marker that says
    /// `off` is skipped: its machine runs nothing, so it gets no engine call and no outcome.
    /// Every other machine is announced and powered off, or deleted when it is ephemeral, as
    /// `stop` does, all in parallel, and one deadline, `timeout` from the start of the wait,
    /// bounds them all.
    ///
    /// Each marker is read once: the skip, the kind, and the record `power_off` writes back all
    /// come from that read.
    ///
    /// Returns each name with its outcome, in no particular order:
    ///
    /// - `Ok(MachineStop::Stopped)`: the engine powered the durable machine off, and its marker
    ///   turned `off`, or stayed as it is when it does not read.
    /// - `Ok(MachineStop::NotRunning)`: the engine reported the durable machine gone
    ///   (`MachineNotFound`), and its marker is removed.
    /// - `Ok(MachineStop::Deleted)`: the machine was ephemeral, and `destroy` deleted it, or
    ///   the engine reported it gone; its marker is removed either way.
    /// - `Err(MachineBusy)` with the claim's state: an operation still runs on the machine, so
    ///   no stop started, and the marker stays for that operation or for the next daemon.
    /// - `Err(MachineBusy)` with `Stopping`: the deadline passed with the stop still running.
    ///   The stop goes on in the background, and only its own success can change the marker.
    /// - Any other `Err(e)`: the machine may still run, so its marker stays as it is, `on` with
    ///   its token, for a later `stop`.
    ///
    /// # Errors
    ///
    /// Fails as a whole only when the markers cannot be listed.
    pub(super) async fn stop_all<E: Engine>(
        &self,
        timeout: Duration,
    ) -> Result<Vec<(String, Result<MachineStop>)>> {
        // Copy the claims in a statement of its own, as in `list`, so the lock is free again
        // before any I/O. Admission is closed, so no claim can appear after this copy. One may
        // still vanish when its operation ends, which costs that machine its stop.
        let inflight = claims(&self.inflight).names.clone();

        // Start every stop before awaiting any, each handle next to its name, as in `rows`.
        // `names` returns valid names only, so joining one to the directory stays inside it.
        let mut outcomes = Vec::new();
        let mut stops = Vec::new();
        for name in self.names()? {
            // An operation the server gave up waiting for still runs on this machine, such as a
            // boot stuck in the engine. Report the claim's state, and start no stop. Checked
            // first: a restart still in `update` holds its claim while its record says `off`.
            if let Some(&state) = inflight.get(&name) {
                let busy = Error::MachineBusy {
                    name: name.clone(),
                    state,
                };
                outcomes.push((name, Err(busy)));
                continue;
            }

            let marker = self.dir.join(&name);
            // The one read of the marker, on the runtime thread, as `close` reads every record:
            // the skip below, the kind, and the record `power_off` writes back all come from it.
            let record = read_marker(&marker);
            // A stopped machine runs nothing: no engine call, and no outcome to report.
            if is_stopped_record(&record) {
                continue;
            }

            // Keep the daemon's lock and its egress state alive, as in `with_claim`. A stop the
            // deadline below gives up on keeps running, and keeps the lock held until it ends.
            let lock = Arc::clone(&self.lock);
            let egress = Arc::clone(&self.egress);
            let handle = task::spawn_blocking({
                let name = name.clone();
                // The same outcomes as in `stop`, through `take_down`: a stopped machine keeps
                // its marker, turned `off`, a vanished one loses it, and any other error keeps
                // it as it is.
                move || -> Result<MachineStop> {
                    // Named so the clone lives until the closure ends, as in `with_claim`.
                    let _lock = lock;
                    let reason = "the Moon MCHN daemon is stopping";
                    take_down::<E>(&name, &marker, record, &egress, reason)
                }
            });
            stops.push((name, handle));
        }

        // The stops run in parallel, so one deadline bounds the whole wait; a timeout per stop
        // would add up. `timeout_at` takes tokio's `Instant`, the runtime's clock.
        //
        // `Instant + Duration` panics when the sum does not fit an `Instant`, as with
        // `Duration::MAX`, while `sleep` saturates at a far-future deadline for the same input.
        // The `Sleep` is never polled, so it never reaches the timer; it drops at the end of
        // this statement, once `deadline` has copied its instant out.
        let deadline = tokio::time::sleep(timeout).deadline();
        for (name, handle) in stops {
            let outcome = match tokio::time::timeout_at(deadline, handle).await {
                // A stop that panicked or was cancelled becomes its machine's error.
                Ok(joined) => joined.unwrap_or_else(|error| Err(join_error(&error))),
                // The deadline passed first. `timeout_at` drops the handle, which cancels
                // nothing: the stop keeps running on its blocking thread.
                Err(_) => Err(Error::MachineBusy {
                    name: name.clone(),
                    state: State::Stopping,
                }),
            };
            outcomes.push((name, outcome));
        }

        Ok(outcomes)
    }

    /// Resolves a machine's name: succeeds once a marker shows that Moon MCHN owns the machine,
    /// its record does not say that it is stopped, and no operation holds the name.
    ///
    /// `resolve` consults claims and markers only, so a machine the engine cannot report still
    /// resolves, and the session that follows meets the engine's error.
    ///
    /// # Errors
    ///
    /// Returns [`Error::InvalidMachineName`] when the name is invalid; [`Error::MachineBusy`]
    /// with the claim's state while a start, a stop or a delete holds the name;
    /// [`Error::MachineNotFound`] when no marker exists; [`Error::MachineStopped`] when the
    /// record says `off`; [`Error::Io`] when the marker cannot be checked.
    pub(super) fn resolve(&self, name: String) -> Result<()> {
        // Validate the name and build the marker path. An invalid name stops here, before it
        // touches the map or the filesystem.
        let marker = machine_marker(&self.dir, &name)?;

        // Copy the claim's state out of the map in a statement of its own, so the lock is free
        // again before any I/O below.
        let inflight = claims(&self.inflight).names.get(&name).copied();

        if let Some(state) = inflight {
            return Err(Error::MachineBusy { name, state });
        }

        // One `try_exists` and one small read on the runtime thread, like `status`'s read of a
        // marker in flight. Nothing awaits since the claim check, so no other request can claim
        // the name in between.
        if !marker_exists(&marker)? {
            return Err(Error::MachineNotFound { name });
        }
        if is_stopped_record(&read_marker(&marker)) {
            return Err(Error::MachineStopped { name });
        }

        Ok(())
    }

    /// Returns the names that have a marker, in no particular order.
    ///
    /// Skips every entry `start` could not have created: a name that is not UTF-8 or fails
    /// `validate_name`, such as a hidden file or a name with uppercase letters. Skipped files
    /// stay where they are.
    ///
    /// The directory read runs on the caller's thread; `list` and `close` call it from the
    /// runtime thread.
    fn names(&self) -> Result<Vec<String>> {
        let mut names = Vec::new();

        for entry in fs::read_dir(&self.dir).map_err(|e| Error::io(&self.dir, e))? {
            let entry = entry.map_err(|e| Error::io(&self.dir, e))?;
            let name = entry.file_name().into_string();
            if let Ok(marker) = name {
                if validate_name(marker.as_ref()).is_err() {
                    continue;
                }

                names.push(marker);
            }
        }

        Ok(names)
    }

    /// The rows of `list` for `names`, in no particular order: one task per name on the
    /// blocking pool, which builds the row with `row`, a name in flight with its claim's state
    /// from `inflight`.
    ///
    /// `collect` starts every task before the first `.await` below, so the reads and the
    /// engine queries run in parallel, and the list takes about as long as the slowest machine.
    ///
    /// Each handle stays next to its name and claim, because a task that panics still needs a
    /// row and its `JoinError` carries no name. That is also why this is a `Vec` of tuples: a
    /// `JoinSet` would hand back the same nameless error. Such a row keeps the claim's state,
    /// or `Unknown` for a name out of flight, with no pid and no spec.
    async fn rows<E: Engine>(
        &self,
        names: HashSet<String>,
        inflight: &HashMap<String, State>,
    ) -> Vec<MachineStatus> {
        // ponytail: one blocking task per machine, and one engine query per machine not in
        // flight; the ceiling is fleets of hundreds. Past that, add an engine call that reports
        // every machine at once.
        let tasks: Vec<_> = names
            .into_iter()
            .map(|name| {
                let claim = inflight.get(&name).copied();
                let handle = task::spawn_blocking({
                    let name = name.clone();
                    let marker = self.dir.join(&name);
                    move || row::<E>(name, claim, &marker)
                });
                (name, claim, handle)
            })
            .collect();

        // Await the tasks in turn. The order costs nothing: they are all running already.
        let mut rows = Vec::new();
        for (name, claim, handle) in tasks {
            rows.push(handle.await.unwrap_or_else(|_| MachineStatus {
                status: status_without_pid(name, claim.unwrap_or(State::Unknown)),
                marker: None,
            }));
        }

        rows
    }

    /// Marks `name` in flight with `state` until the returned guard drops.
    ///
    /// The check and the insert happen under one lock, so two concurrent claims on one name can
    /// never both succeed. A claimed name fails fast with `MachineBusy`, reporting what its
    /// holder is doing; the caller never waits for the holder to finish.
    ///
    /// Once `close` has closed admission, every claim fails with `DaemonStopping`.
    ///
    /// The returned guard borrows `self`, so it can never outlive the map.
    fn claim(&self, name: &str, state: State) -> Result<InFlight<'_>> {
        // Lock once for the checks and the insert.
        let mut inflight = claims(&self.inflight);

        // Checked first, so a stopping daemon refuses even a name that is busy.
        if inflight.closed {
            return Err(Error::DaemonStopping);
        }

        // Report the holder's state, which can differ from `state`: for example, a start
        // meeting a stop.
        if let Some(&present) = inflight.names.get(name) {
            return Err(Error::MachineBusy {
                name: name.to_string(),
                state: present,
            });
        }

        inflight.names.insert(name.to_string(), state);
        drop(inflight); // unlock before the log, so it does not block other requests

        Ok(InFlight {
            inflight: &self.inflight,
            name: name.to_string(),
        })
    }

    /// Runs `operation` on the blocking pool under a claim on `name` with `state`: the skeleton
    /// `start`, `stop` and `delete` share. `operation` receives the name, `marker`, the path of
    /// its marker, and the daemon's egress state.
    ///
    /// The caller validates the request first, `machine_marker` included, so an invalid one
    /// never enters the in-flight map; `marker` is the path `machine_marker` returned.
    ///
    /// The claim lives until this future ends, whichever way it ends. So the future must run to
    /// completion. Dropping it midway, for example by wrapping the call in a timeout, would
    /// release the claim while `operation` keeps running: `spawn_blocking` work cannot be
    /// cancelled once it has started. The server's deadlines apply to reading the request and
    /// writing the reply only; the operation in between runs unbounded. At the teardown, the
    /// server waits for the operation up to `TEARDOWN_TIMEOUT` and then goes on without it. The
    /// future keeps running, so the claim stays and `stop_all` skips the name; the future drops
    /// only as the daemon exits.
    async fn with_claim<T: Send + 'static>(
        &self,
        name: String,
        marker: PathBuf,
        state: State,
        operation: impl FnOnce(&str, &Path, &egress::State) -> Result<T> + Send + 'static,
    ) -> Result<T> {
        let _claim = self.claim(&name, state)?;

        // Keep the daemon's lock and its egress state alive until the worker ends.
        let lock = Arc::clone(&self.lock);
        let egress = Arc::clone(&self.egress);

        // Engine calls and file I/O block, so the operation runs on the blocking pool.
        blocking(move || {
            // Named, so the closure captures the clone and holds the daemon's lock until it
            // ends: this closure may still change the directory after the daemon gave up on it
            // at the teardown.
            let _lock = lock;
            operation(&name, &marker, &egress)
        })
        .await
    }
}

/// Pins `spec`'s image to the content a fresh boot runs, or checks the pin the request carries.
///
/// - No digest: the engine resolves the image, and its digest goes into the spec.
/// - A digest: an archive must hold it, and a registry reference that names a digest of its
///   own must name the same one, or the start fails with `ImageDigestMismatch`. A tag stays
///   unresolved: the engine pulls the pinned digest, whatever the tag points at now.
///
/// The engine reads an archive or asks a registry, so the call blocks; `start` makes it on the
/// blocking pool.
fn pin<E: Engine>(mut spec: machine::Spec) -> Result<machine::Spec> {
    let image = &spec.image;
    let Some(pinned) = &image.digest else {
        spec.image.digest = Some(E::image_digest(&spec.image.name)?);
        return Ok(spec);
    };

    let found = match &image.name {
        Image::Archive(_) => Some(E::image_digest(&image.name)?),
        Image::Registry(reference) => reference.digest().cloned(),
    };
    match found {
        Some(found) if found != *pinned => Err(Error::ImageDigestMismatch {
            image: image.name.to_string(),
            pinned: pinned.clone(),
            found,
        }),
        _ => Ok(spec),
    }
}

/// Boots `name` from `spec`, its image pinned, under a marker that `start` wrote for this boot.
///
/// A failed boot rolls that marker back and retires its token. By the contract of
/// `Machine::start`, any boot error means the engine left no machine behind, except
/// `MachineLeftover`: deleting the partly created machine failed too. A machine may then still
/// exist under this name, so its marker stays as the way to reach it, and its token stays
/// registered. The removal's own error is ignored, because the boot error is the one the user
/// needs to see; a failed removal leaves a marker with no machine behind it.
///
/// Once the machine is up, a failure to ask for its status returns with the marker kept: the
/// machine exists, so its marker must stay.
fn boot<E: Engine>(
    name: &str,
    marker: &Path,
    spec: machine::Spec,
    egress: &egress::State,
    binding: &EgressEndpoint,
) -> Result<MachineStart> {
    let machine = E::Machine::start(name, spec, binding).inspect_err(|e| {
        if !matches!(e, Error::MachineLeftover { .. }) {
            drop(remove_marker(marker));
            egress.retire(name);
        }
    })?;
    Ok(MachineStart::Started(machine.status()?))
}

/// Creates `name`, a machine with no marker: pins its image, mints its token, writes its
/// marker, and boots it.
///
/// The image is pinned and the token minted before the marker is written, so a failed
/// resolution, an image that contradicts its pin, or a failed mint leaves no marker and no
/// machine behind. The caller's claim keeps every other operation off the name, so no marker
/// appears in between; `write_marker` still refuses to replace one, as a guard. A failed write
/// (permissions, a name too long for the filesystem) creates no marker, so there is nothing to
/// undo.
fn create<E: Engine>(
    name: &str,
    marker: &Path,
    spec: machine::Spec,
    egress: &egress::State,
) -> Result<MachineStart> {
    let spec = pin::<E>(spec)?;
    let minted = Marker::mint(spec)?;
    write_marker(marker, &minted)?;
    let binding = egress.register(name, &minted);
    boot::<E>(name, marker, minted.spec, egress, &binding)
}

/// Starts `name` when a marker exists: Moon MCHN already owns a machine under that name.
///
/// The record decides first, then the image, then the engine, so a refusal the record alone
/// decides never asks the engine: `read_record`, `check_kind` and `check_image` run ahead of
/// `attach`. Then the engine's state decides:
///
/// - `Running`, `Starting` and `Paused` go to `reuse`, which compares the settings alone.
/// - `Stopping` refuses with `MachineBusy`, and `Unknown` with `MachineUnknown`.
/// - `Stopped` and `Failed`, for an ephemeral machine: `destroy` deletes it, then `create`
///   pins its image and writes a new marker, as for a new machine, and boots one in its place.
///   A one-off machine's disk is never booted twice. A failed delete returns with the marker
///   kept, as in `delete`.
/// - `Stopped` and `Failed`, for a durable machine: `restart` boots it with its disk.
///
/// For a durable machine, no way out removes the marker or deletes the machine: `mchn delete`
/// alone does. Errors from the engine return at once with the marker kept: failing to inspect
/// a machine is no evidence that it is gone.
fn start_existing<E: Engine>(
    name: &str,
    marker: &Path,
    spec: machine::Spec,
    egress: &egress::State,
) -> Result<MachineStart> {
    let record = read_record(name, marker)?;
    check_kind(name, &record.spec, &spec)?;
    check_image(name, &record.spec, &spec)?;

    let machine = E::Machine::attach(name)?;
    let status = machine.status()?;

    match status.state {
        // The machine is alive, the engine is still bringing it up, or the engine holds its
        // saved execution for a later resume.
        State::Running | State::Starting | State::Paused => {
            reuse(&machine, status, name, &record.spec, &spec)
        }
        // The engine is stopping the machine: it is neither usable nor gone yet. Refuse, and
        // let the caller retry once the stop has finished. The engine never reports
        // `Deleting`, a claim's state, so that arm only keeps the match whole.
        State::Stopping | State::Deleting => Err(Error::MachineBusy {
            name: name.to_string(),
            state: status.state,
        }),
        // A one-off machine's disk is never booted twice: delete it, and create a new one in
        // its place, its image pinned again. A failed delete returns with the marker kept, as
        // in `delete`.
        State::Failed | State::Stopped if record.spec.ephemeral => {
            destroy(machine, marker, egress, name)?;
            create::<E>(name, marker, spec, egress)
        }
        // The machine is down: it boots again with its disk.
        State::Failed | State::Stopped => restart(
            &machine,
            status.state,
            name,
            marker,
            &record.spec,
            spec,
            egress,
        ),
        // The engine gave no usable answer. Acting on it could destroy a healthy machine, so
        // refuse and leave the choice to the user: retry, or `delete` to discard the machine.
        State::Unknown => Err(Error::MachineUnknown {
            name: name.to_string(),
        }),
    }
}

/// Reads the record of `name`, a machine whose marker exists, for `start_existing`.
///
/// A record that is empty or does not parse refuses the start with `MachineRecordUnreadable`,
/// which names `mchn delete`: it holds no spec to compare the request with, nor one to boot.
/// Any other error, such as a file that cannot be read, returns as it is.
fn read_record(name: &str, marker: &Path) -> Result<Marker> {
    match read_marker(marker) {
        Ok(Some(record)) => Ok(record),
        Ok(None) | Err(Error::ConfigDeserialization { .. }) => {
            Err(Error::MachineRecordUnreadable {
                name: name.to_string(),
            })
        }
        Err(e) => Err(e),
    }
}

/// Refuses a request of the other kind than `stored`, the record of `name`, whatever the
/// machine's state: `MachineIsDurable` for an ephemeral request on a durable machine, and
/// `MachineIsEphemeral` the other way round.
///
/// The kind is fixed at the first start: a request of the other kind is a mistake, and
/// honoring it would either delete a machine the user keeps or keep one they meant to drop.
fn check_kind(name: &str, stored: &machine::Spec, spec: &machine::Spec) -> Result<()> {
    match (stored.ephemeral, spec.ephemeral) {
        (false, true) => Err(Error::MachineIsDurable {
            name: name.to_string(),
        }),
        (true, false) => Err(Error::MachineIsEphemeral {
            name: name.to_string(),
        }),
        _ => Ok(()),
    }
}

/// Refuses a request that does not name the image `stored`, the record of `name`, holds, with
/// `MachineImageMismatch`, whatever the machine's state. `Spec::names_the_image_of` compares
/// the two without resolving anything.
fn check_image(name: &str, stored: &machine::Spec, spec: &machine::Spec) -> Result<()> {
    if !stored.names_the_image_of(spec) {
        return Err(Error::MachineImageMismatch {
            name: name.to_string(),
            image: stored.image.name.to_string(),
            requested: spec.image.pinned(),
        });
    }

    Ok(())
}

/// Boots `machine`, a durable machine the engine reports `Stopped` or `Failed` (`state`), with
/// its disk, the image of `stored`, its record, and the settings of `spec`, the request.
///
/// The next spec takes the record's image, its digest included, and the request's settings;
/// nothing pins the image again. `Machine::update` moves the engine to those settings first,
/// so its error returns with the engine and the record as they were. Then a new token is
/// minted, the record is rewritten `on` with that token and the next spec, and the token is
/// registered, so it answers only once the record holds it. `Machine::power_on` boots the
/// machine. When `power_on` fails, `Machine::stop` follows: once it succeeds, the token is
/// retired and the record rewritten `off`; when it fails too, the machine may be running, so
/// the token and the record stay `on`. The error is `power_on`'s either way.
///
/// A machine the engine reported `Failed` wraps the error of `update` or `power_on` in
/// `MachineFailed`, which names `mchn delete`: a machine the engine no longer holds fails in
/// `update`, ahead of the boot. Every other error returns as it is.
fn restart<M: Machine>(
    machine: &M,
    state: State,
    name: &str,
    marker: &Path,
    stored: &machine::Spec,
    spec: machine::Spec,
    egress: &egress::State,
) -> Result<MachineStart> {
    let failed = state == State::Failed;
    let next = machine::Spec {
        image: stored.image.clone(),
        ..spec
    };

    machine
        .update(stored, &next)
        .map_err(|e| wrap_failed(failed, name, e))?;

    let minted = Marker::mint(next)?;
    rewrite_marker(marker, &minted)?;
    let binding = egress.register(name, &minted);
    power_on_or_stop(machine, name, marker, minted, &binding, egress)
        .map_err(|e| wrap_failed(failed, name, e))?;

    Ok(MachineStart::Started(machine.status()?))
}

/// Wraps `error` in `MachineFailed` when the engine reported `name` as `Failed`, so the
/// message names `mchn delete`; any other error returns as it is.
fn wrap_failed(failed: bool, name: &str, error: Error) -> Error {
    if failed {
        Error::MachineFailed {
            name: name.to_string(),
            message: error.to_string(),
        }
    } else {
        error
    }
}

/// Boots `machine` under `minted`, the record `restart` just rewrote `on`, its token
/// registered as `binding`.
///
/// When `power_on` fails, `Machine::stop` follows. A machine that stopped is off: its token
/// stops answering and its record turns `off`. One that would not stop may be running, so both
/// stay. The error is `power_on`'s either way.
fn power_on_or_stop<M: Machine>(
    machine: &M,
    name: &str,
    marker: &Path,
    minted: Marker,
    binding: &EgressEndpoint,
    egress: &egress::State,
) -> Result<()> {
    machine.power_on(binding).inspect_err(|_| {
        if machine.stop().is_ok() {
            egress.retire(name);
            // The boot's error is the one to report; a record left `on` only makes
            // `daemon stop` count a stopped machine as running.
            drop(rewrite_marker(
                marker,
                &Marker {
                    power: Power::Off,
                    ..minted
                },
            ));
        }
    })
}

/// Keeps a machine that is running, starting or paused, when its record holds the settings of
/// `spec`: the mounts, the resources and the egress lists, as `Spec::has_the_settings_of`
/// compares them. `start_existing` checked the image before it asked the engine.
///
/// A running machine takes other settings only at its next boot, so other settings refuse the
/// start with `MachineConfigMismatch`. A paused machine follows the same rule as a running
/// one: applying them would discard its saved execution. The user resolves a mismatch with
/// `mchn stop`, then `mchn start`, which boots the machine with the new settings.
///
/// With the same spec, a paused machine is resumed, which keeps the work the engine
/// saved: the SDK documents resume as the way out of `Paused`. If the resume fails, or the
/// status after it does, the error returns with the marker kept: the machine still exists. A
/// running or starting machine is left alone, which is what makes `start` idempotent.
fn reuse<M: Machine>(
    machine: &M,
    status: machine::Status,
    name: &str,
    stored: &machine::Spec,
    spec: &machine::Spec,
) -> Result<MachineStart> {
    if !stored.has_the_settings_of(spec) {
        return Err(Error::MachineConfigMismatch {
            name: name.to_string(),
        });
    }
    if status.state == State::Paused {
        machine.resume()?;
        return Ok(MachineStart::Started(machine.status()?));
    }
    Ok(MachineStart::AlreadyRunning(status))
}

/// Deletes `machine` with its disk, removes its marker, and retires its token. Returns `true`
/// when the engine deleted it, and `false` when the engine reported `MachineNotFound`: the one
/// confirmation that a machine is gone, which makes the marker stale.
///
/// Any other error returns before the marker is touched: the machine may still exist, and the
/// marker is how a later `stop` or `delete` finds it.
fn destroy<M: Machine>(
    machine: M,
    marker: &Path,
    egress: &egress::State,
    name: &str,
) -> Result<bool> {
    let deleted = match machine.delete() {
        Ok(()) => true,
        Err(Error::MachineNotFound { .. }) => false,
        Err(e) => return Err(e),
    };
    remove_marker(marker)?;
    egress.retire(name);
    Ok(deleted)
}

/// Powers `machine` off with its disk kept, retires its token, and rewrites its marker `off`,
/// the spec and the token kept. Returns `true` when the engine powered it off, and `false` when
/// the engine reported `MachineNotFound`: the one confirmation that a machine is gone, which
/// makes the marker stale, so it is removed with its token, as in `destroy`.
///
/// `record` is what the caller read from the marker before the stop, as `read_marker` returned
/// it. The caller's claim, or the closed admission at the teardown, keeps every other operation
/// off the marker meanwhile, so it is never read again here.
///
/// - A record that is empty or does not parse leaves its marker as it is once the machine is
///   off: it holds no spec to write back.
/// - Any other engine error returns before the token or the marker is touched: the machine may
///   still run, and the marker, still `on`, is how a later `stop` finds it.
/// - A record that could not be read, or a marker that cannot be rewritten, returns that error,
///   with the machine off and its token retired. The marker still says `on`, so a later `stop`
///   asks the engine again, which answers `Ok` for a machine already stopped, and rewrites it.
fn power_off<M: Machine>(
    machine: &M,
    marker: &Path,
    record: Result<Option<Marker>>,
    egress: &egress::State,
    name: &str,
) -> Result<bool> {
    let powered_off = match machine.stop() {
        Ok(()) => true,
        Err(Error::MachineNotFound { .. }) => false,
        Err(e) => return Err(e),
    };

    egress.retire(name);

    if powered_off {
        let record = match record {
            Ok(Some(record)) => record,
            // The machine is off; the marker holds no spec to write back, so it stays.
            Ok(None) | Err(Error::ConfigDeserialization { .. }) => return Ok(true),
            Err(e) => return Err(e),
        };

        rewrite_marker(
            marker,
            &Marker {
                power: Power::Off,
                ..record
            },
        )?;
    } else {
        remove_marker(marker)?;
    }

    Ok(powered_off)
}

/// Tells everyone in `machine`, named `name`, that it is stopping now, with `reason`, through
/// `broadcast`.
///
/// Best effort: the result is dropped, `exec` gives up after `ANNOUNCE_TIMEOUT`, and a failed
/// announcement never blocks or fails the stop or the delete that follows.
// ponytail: silent, so add a daemon log line when a failed announcement bites.
fn announce<M: Machine>(machine: &M, name: &str, reason: &str) {
    drop(machine.exec(&broadcast(name, reason), ANNOUNCE_TIMEOUT));
}

/// Takes `name` down for a stop: tells everyone inside, with `reason`, then deletes the machine
/// with its disk when `record` says it is ephemeral, or powers it off with its disk kept.
///
/// `record` is what the caller read from the marker, as `read_marker` returned it; its kind
/// comes from `is_ephemeral_record`, so a record that cannot be read keeps its machine's disk.
///
/// - `Deleted`: the machine was ephemeral, and `destroy` deleted it, or the engine reported it
///   gone; its marker is removed with its token either way.
/// - `Stopped`: the engine powered the durable machine off, and `power_off` retired its token
///   and rewrote its marker `off`, or left as it is a marker that does not read.
/// - `NotRunning`: the engine reported the durable machine gone (`MachineNotFound`), and its
///   stale marker is removed with its token.
/// - Errors: those of `attach`, `destroy` and `power_off`, as each documents.
fn take_down<E: Engine>(
    name: &str,
    marker: &Path,
    record: Result<Option<Marker>>,
    egress: &egress::State,
    reason: &str,
) -> Result<MachineStop> {
    let machine = E::Machine::attach(name)?;
    announce(&machine, name, reason);

    // A one-off machine's disk is never kept: its stop is its end.
    if is_ephemeral_record(&record) {
        destroy(machine, marker, egress, name)?;
        return Ok(MachineStop::Deleted);
    }

    if power_off(&machine, marker, record, egress, name)? {
        Ok(MachineStop::Stopped)
    } else {
        Ok(MachineStop::NotRunning)
    }
}

/// A row for a machine with no process to report: one in flight, whose claim says what is
/// happening to it, or one the engine failed to report.
fn status_without_pid(name: String, state: State) -> machine::Status {
    machine::Status {
        name,
        state,
        pid: None,
    }
}

/// One row of `list`: the state of `name`, and the spec its record at `marker` holds.
///
/// A name in flight takes its claim's state, `claim`, and the engine is not asked: the claim
/// says what is happening to the machine. Any other name takes the engine's answer, through
/// `attach` then `status`, and `Unknown` when the engine fails to report it. Either way the
/// record is read for its spec, through `stored_spec`.
///
/// It reads a file and may ask the engine, so `rows` runs it on the blocking pool.
fn row<E: Engine>(name: String, claim: Option<State>, marker: &Path) -> MachineStatus {
    let spec = stored_spec(marker);
    let status = match claim {
        Some(state) => status_without_pid(name, state),
        None => E::Machine::attach(&name)
            .and_then(|machine| machine.status())
            .unwrap_or_else(|_| status_without_pid(name, State::Unknown)),
    };

    MachineStatus {
        status,
        marker: spec,
    }
}

/// Writes `marker` to a machine record file.
///
/// - Serializes first, so a marker that cannot be serialized creates no file.
/// - Writes a temporary file next to `path`, then moves it into place without replacing
///   anything: the move fails with `AlreadyExists` when `path` exists, even as a symbolic
///   link. `start` checks for a marker under its claim before it writes one, so this refusal
///   is a guard, and its error is like any other. A write that fails partway leaves nothing
///   behind, because the temporary file is removed when it is dropped.
/// - Creates the file with mode `0o600` (`MACHINE_RECORD_FILE_MODE`): readable and writable by
///   its owner only, like the private directory it sits in.
/// - Flushes the temporary file with `sync_all` before the move, so the marker's name appears
///   only over content already on disk, and a power loss cannot leave it empty. The directory
///   is not flushed, so a power loss shortly after a write can still lose the marker. A crash
///   of the daemon alone cannot, because the kernel already holds the data.
fn write_marker(path: &Path, marker: &Marker) -> Result<()> {
    prepare_marker(path, marker)?
        .persist_noclobber(path)
        .map_err(|e| Error::io(path, e.error))?;

    Ok(())
}

/// Replaces the machine record file at `path` with `marker`, atomically.
///
/// - Serializes first, so a marker that cannot be serialized leaves the record as it is.
/// - Writes a temporary file next to `path`, flushes it with `sync_all`, then moves it over
///   `path`: a reader finds the old record or the new one, never a part of either. A write that
///   fails partway leaves the old record and no temporary file, which is removed when dropped.
/// - Creates the file with mode `0o600` (`MACHINE_RECORD_FILE_MODE`), as `write_marker` does.
///   The directory is not flushed, as there.
///
/// `restart`, `power_on_or_stop` and `power_off` call it under the name's claim, so no other
/// operation writes or removes the record meanwhile.
fn rewrite_marker(path: &Path, marker: &Marker) -> Result<()> {
    prepare_marker(path, marker)?
        .persist(path)
        .map_err(|e| Error::io(path, e.error))?;

    Ok(())
}

/// Serializes `marker` into an owner-only temporary file next to `path` and flushes it to disk.
/// The caller persists the file; dropping it without persisting removes it.
fn prepare_marker(path: &Path, marker: &Marker) -> Result<tempfile::NamedTempFile> {
    let contents = toml::to_string_pretty(marker).map_err(Error::ConfigSerialization)?;

    // `path` is `<dir>/<name>`, so the temporary file lands in the markers directory, on the
    // same filesystem as its final name.
    let dir = path
        .parent()
        .ok_or_else(|| Error::io(path, ErrorKind::InvalidInput.into()))?;

    let mut file = tempfile::Builder::new()
        .permissions(fs::Permissions::from_mode(MACHINE_RECORD_FILE_MODE))
        .tempfile_in(dir)
        .map_err(|e| Error::io(path, e))?;
    file.write_all(contents.as_bytes())
        .map_err(|e| Error::io(path, e))?;
    file.as_file().sync_all().map_err(|e| Error::io(path, e))?;

    Ok(file)
}

/// The spec a machine's record holds, for `list`: `None` when the record is missing, empty,
/// does not parse or cannot be read, so the machine still gets its row.
///
/// Only the spec leaves the daemon; the egress token stays in the marker.
fn stored_spec(path: &Path) -> Option<machine::Spec> {
    read_marker(path).ok().flatten().map(|stored| stored.spec)
}

/// Reads a machine record file and returns the marker it holds.
/// Otherwise returns `Ok(None)` if the file does not exist or is empty.
///
/// - A missing file reads as `None`, so a marker removed between a caller's existence check
///   and this read causes no error.
/// - An empty file reads as `None` too, checked before parsing, which would fail on the
///   missing fields. `write_marker` flushes a marker before its name appears, so an empty one
///   comes from elsewhere, such as a write by an earlier version cut short by a power loss, or
///   a hand edit; its machine then still reports its state, with no spec.
/// - A file that does not parse is an error (`ConfigDeserialization`), so a corrupt record is
///   never mistaken for a missing one. `Marker` denies unknown fields at every level, its
///   `[egress]` table and its spec's tables included, so a marker written by a Moon MCHN
///   version with more fields fails to parse here as well. So does a marker without `power`,
///   as v0.2.1 wrote it: the field is required.
///
/// # Errors
///
/// Returns `Io` when the file cannot be read, or `ConfigDeserialization` when it is malformed.
pub(super) fn read_marker(path: &Path) -> Result<Option<Marker>> {
    let contents = match fs::read_to_string(path) {
        Ok(c) => c,
        Err(e) if e.kind() == ErrorKind::NotFound => return Ok(None),
        Err(e) => return Err(Error::io(path, e)),
    };

    // Whitespace only counts as empty.
    if contents.trim().is_empty() {
        return Ok(None);
    }

    let marker: Marker = toml::from_str(&contents).map_err(|e| Error::ConfigDeserialization {
        path: path.to_path_buf(),
        source: e,
    })?;

    Ok(Some(marker))
}

/// Whether `record`, as `read_marker` returned it, says that its machine is stopped: `true`
/// only for a record that was read and holds `power = "off"`.
///
/// Every other record answers `false`, since its machine may be running: an empty one, one that
/// does not parse, a record without `power` among them, and one that cannot be read. A missing
/// record answers `false` too.
///
/// It judges a record its caller holds, so an operation that needs more of the record than its
/// power still reads the marker once.
pub(super) fn is_stopped_record(record: &Result<Option<Marker>>) -> bool {
    matches!(
        record,
        Ok(Some(Marker {
            power: Power::Off,
            ..
        }))
    )
}

/// Whether `record`, as `read_marker` returned it, belongs to an ephemeral machine: `true` only
/// for a record that was read and says `ephemeral`.
///
/// A record that cannot be read gives no kind, so it answers `false`: its machine is powered off
/// with its disk kept, the choice that loses nothing.
fn is_ephemeral_record(record: &Result<Option<Marker>>) -> bool {
    matches!(record, Ok(Some(stored)) if stored.spec.ephemeral)
}

/// Whether `stop` has nothing to do for `record`, as `read_marker` returned it: `true` only for
/// a durable machine's record that says `off`. The engine confirmed that machine stopped, so
/// there is nothing to stop and no one to tell.
///
/// An ephemeral machine's record answers `false` whatever its power, since `stop` is how a
/// one-off machine is discarded; so does a record that cannot be read, since its machine may be
/// running.
fn is_durable_and_off(record: &Result<Option<Marker>>) -> bool {
    !is_ephemeral_record(record) && is_stopped_record(record)
}

/// Removes a machine record file.
/// A missing file counts as removed (idempotency).
///
/// `start` calls it to roll back the failed boot of a new machine; `delete` calls it once the
/// engine has deleted the machine or reported it gone, and `stop` once the engine reported it
/// gone.
fn remove_marker(path: &Path) -> Result<()> {
    match fs::remove_file(path) {
        Ok(()) => Ok(()),
        Err(e) if e.kind() == ErrorKind::NotFound => Ok(()),
        Err(e) => Err(Error::io(path, e)),
    }
}

/// Returns `true` if a machine record file exists, `false` if it does not.
///
/// A name too long for the filesystem cannot have a marker, so it counts as absent: the OS
/// reports `ENAMETOOLONG`, which Rust maps to `InvalidFilename`. `start` with such a name fails
/// to create the marker and reports "failed to access".
///
/// `try_exists` returns every other error, so a permission problem surfaces as an error.
/// `Path::exists` would turn it into `false`, and `status` and `stop` would report the machine
/// absent while it may still run.
fn marker_exists(path: &Path) -> Result<bool> {
    match path.try_exists() {
        Ok(exists) => Ok(exists),
        Err(err) if err.kind() == ErrorKind::InvalidFilename => Ok(false),
        Err(e) => Err(Error::io(path, e)),
    }
}

/// Returns the path to a machine record file.
///
/// Validates the name first, so every path built here stays inside `dir`: a valid name
/// contains no `/` and cannot be `.` or `..`. Lowercase-only names also keep a case-insensitive
/// filesystem, the macOS default, from mapping two names to one file.
///
/// # Errors
///
/// Returns `InvalidMachineName` when the name does not pass validation.
pub(super) fn machine_marker(dir: &Path, name: &str) -> Result<PathBuf> {
    validate_name(name)?;
    Ok(dir.join(name))
}

/// The command that tells everyone in machine `name` that it is stopping now, and why, then
/// ends their sessions. Lines end in CR LF, so a terminal in raw mode renders them.
fn broadcast(name: &str, reason: &str) -> Vec<String> {
    let message = format!(
        "\r\nBroadcast message from moonmchn:\r\n\r\n\
             Machine {name} is stopping now: {reason}.\r\n\r\n"
    );

    vec![
        GUEST_SHELL.into(),
        SCRIPT_FLAG.into(),
        format!("{BROADCAST}; {HANG_UP}"),
        // The script's name, `$0`, then the message, `$1`.
        GUEST_SHELL.into(),
        message,
    ]
}

/// Validates a machine name.
///
/// Valid machine names must start with a lowercase letter or digit, and may contain lowercase
/// letters, digits, underscores, dots, and dashes.
///
/// The rule is ASCII-only: the character ranges never match accented or full-width letters.
/// It sets no length limit, so a name too long for the filesystem passes here and fails when
/// the marker is created.
///
/// # Errors
///
/// - [`Error::InvalidMachineName`] if the name is invalid.
fn validate_name(name: &str) -> Result<()> {
    // An empty name fails `starts_with`, so it needs no check of its own.
    if !(name.starts_with(is_name_start) && name.chars().all(is_name_char)) {
        return Err(Error::InvalidMachineName {
            name: name.to_string(),
        });
    }

    Ok(())
}

/// Matches `[a-z0-9]`, the first character of a name.
fn is_name_start(c: char) -> bool {
    matches!(c, 'a'..='z' | '0'..='9')
}

/// Matches `[a-z0-9_.-]`, every character of a name.
fn is_name_char(c: char) -> bool {
    is_name_start(c) || matches!(c, '_' | '.' | '-')
}

/// Validates the mount sources of a machine spec.
///
/// Every source is a host directory and must be an absolute path. Moon MCHN mounts no remote
/// source, and a URL such as `s3://bucket/prefix` is no absolute path, so it is refused too.
/// The engine resolves a relative path against the daemon's working directory: wherever
/// `daemon start` ran, a directory the user starting the machine never chose. A relative
/// source could then fail for no visible reason, or expose an unrelated directory to the
/// guest, writable by default.
///
/// # Errors
///
/// - [`Error::InvalidMountSource`] for the first source that is not an absolute path.
fn validate_mounts(spec: &machine::Spec) -> Result<()> {
    for mount in &spec.mounts {
        // On Unix, a path is absolute when it starts with `/`.
        if !Path::new(&mount.source).is_absolute() {
            return Err(Error::InvalidMountSource {
                path: mount.source.clone(),
            });
        }
    }

    Ok(())
}

/// Replaces each mount source of `spec` with its real path, from `fs::canonicalize`: every
/// symbolic link followed, and every `.` and `..` resolved.
///
/// The engine stores a mount by its real path, so the record holds that path too, and `start`
/// resolves the request before it compares it with a record or writes one:
///
/// - A running machine mounts the directory a symbolic link named at its boot. Once the link
///   points elsewhere, the real paths differ, and `start` refuses with `MachineConfigMismatch`
///   where the text as written would read as the same settings.
/// - A source that does not exist is refused here, naming it as written, before any record is
///   written or the engine is asked.
///
/// `Machine::update` needs none of it: it removes the mounts the engine lists.
///
/// It reads the filesystem, so `start` calls it on the blocking pool.
///
/// # Errors
///
/// - [`Error::Io`], naming the source as written, for the first source that does not resolve,
///   such as a directory that does not exist, or whose real path is not UTF-8.
// shortcut: the daemon resolves sources because smolvm stores a mount by its real path; move
// this step behind the `Engine` trait when a second engine arrives.
fn resolve_mounts(mut spec: machine::Spec) -> Result<machine::Spec> {
    for mount in &mut spec.mounts {
        let real =
            fs::canonicalize(&mount.source).map_err(|e| Error::io(Path::new(&mount.source), e))?;

        mount.source = real
            .into_os_string()
            .into_string()
            .map_err(|_| Error::io(Path::new(&mount.source), ErrorKind::InvalidData.into()))?;
    }

    Ok(spec)
}

/// Runs `f` on tokio's blocking thread pool and returns what it returned.
///
/// `spawn_blocking` yields `Result<Result<T>, JoinError>`: the outer error means the closure
/// panicked or was cancelled, and `join_error` converts it; the inner `Result` is the
/// closure's own, returned as is.
async fn blocking<T: Send + 'static>(f: impl FnOnce() -> Result<T> + Send + 'static) -> Result<T> {
    task::spawn_blocking(f)
        .await
        .map_err(|error| join_error(&error))?
}

/// Converts a `tokio::task::JoinError` into an `Error`.
///
/// A blocking task fails to join when its closure panicked or the task was cancelled. Both
/// reach the client as an `Engine` error carrying the join error's message.
fn join_error(error: &tokio::task::JoinError) -> Error {
    Error::Engine {
        message: error.to_string(),
    }
}

#[cfg(test)]
mod tests {
    use std::os::unix::fs::MetadataExt;

    use super::*;
    use crate::config::Resources;
    use crate::daemon::{instance, state};
    use crate::image::Digest;

    /// A stopped machine's marker, as `tests/machines.rs` writes one by hand: `power = "off"`
    /// above the token `a` 64 times in `[egress]` and a spec with its image pinned.
    const STOPPED_MARKER: &str = r#"power = "off"

[egress]
token = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"

[spec.image]
name = "ghcr.io/org/name:latest"
digest = "sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"

[spec.resources]
cpus = 1
"#;

    #[test]
    fn a_marker_writes_its_egress_table_above_the_spec() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("alpha");
        let marker = Marker {
            power: Power::On,
            egress: MarkerEgress {
                token: egress::Token([0xaa; 32]),
            },
            spec: machine::Spec {
                image: machine::ImageSpec {
                    name: Image::parse("ghcr.io/org/name:latest").unwrap(),
                    digest: Some(Digest::parse(&format!("sha256:{}", "a".repeat(64))).unwrap()),
                    chosen: false,
                },
                ..machine::Spec::default()
            },
        };

        write_marker(&path, &marker).unwrap();
        let text = fs::read_to_string(&path).unwrap();

        // `power` comes first, then the token's table, then the spec's, its image a table of its
        // own.
        assert!(
            text.starts_with(&format!(
                "power = \"on\"\n\n[egress]\ntoken = \"{}\"\n\n[spec]\n",
                "a".repeat(64)
            )),
            "{text}"
        );
        assert!(
            text.contains(&format!(
                "[spec.image]\nname = \"ghcr.io/org/name:latest\"\ndigest = \"sha256:{}\"\n",
                "a".repeat(64)
            )),
            "{text}"
        );
        assert_eq!(read_marker(&path).unwrap(), Some(marker));

        // A key the marker does not know fails to parse, at the top as in `[egress]`.
        let unknown = [
            format!("extra = 1\n{text}"),
            text.replacen("[egress]\n", "[egress]\nextra = 1\n", 1),
        ];
        for text in unknown {
            fs::write(&path, &text).unwrap();
            assert!(
                matches!(read_marker(&path), Err(Error::ConfigDeserialization { .. })),
                "{text}"
            );
        }
    }

    #[test]
    fn write_marker_refuses_to_clobber_and_leaves_no_temporary_file() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("alpha");
        let marker = Marker {
            power: Power::On,
            egress: MarkerEgress {
                token: egress::Token([0xaa; 32]),
            },
            spec: machine::Spec::default(),
        };
        write_marker(&path, &marker).unwrap();

        let again = write_marker(&path, &marker);

        assert!(matches!(
            again,
            Err(Error::Io { source, .. }) if source.kind() == ErrorKind::AlreadyExists
        ));
        assert_eq!(read_marker(&path).unwrap(), Some(marker));
        assert_eq!(fs::metadata(&path).unwrap().mode() & 0o7777, 0o600);
        // The refused write's temporary file is gone: the marker is the directory's one entry.
        assert_eq!(fs::read_dir(dir.path()).unwrap().count(), 1);
    }

    #[test]
    fn rewrite_marker_replaces_the_record_and_leaves_no_temporary_file() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("alpha");
        let first = Marker {
            power: Power::On,
            egress: MarkerEgress {
                token: egress::Token([0xaa; 32]),
            },
            spec: machine::Spec::default(),
        };
        write_marker(&path, &first).unwrap();
        let second = Marker {
            power: Power::Off,
            spec: machine::Spec {
                resources: Resources {
                    cpus: Some(2),
                    ..Resources::default()
                },
                ..machine::Spec::default()
            },
            ..first
        };

        rewrite_marker(&path, &second).unwrap();

        assert_eq!(read_marker(&path).unwrap(), Some(second));
        assert_eq!(fs::metadata(&path).unwrap().mode() & 0o7777, 0o600);
        // The temporary file is gone: the record is the directory's one entry.
        assert_eq!(fs::read_dir(dir.path()).unwrap().count(), 1);
    }

    #[test]
    fn validates_names() {
        // The edges of each range (`a`, `z`, `0`, `9`), a digit first, and `-`, `_` and `.`
        // in the middle and at the end.
        let valid_names = [
            "a", "z", "0", "9", "alpha", "a-b_c.d", "0x", "a_", "a.", "a-",
        ];
        for name in valid_names {
            assert!(validate_name(name).is_ok(), "valid name: {name}");
        }

        // Each name breaks one rule: emptiness; a leading `-`, `.`, `_` or space; path
        // separators and traversal (`a/b`, `a\b`, `..`); whitespace and control characters;
        // other punctuation (`@`); non-ASCII (`é`, the full-width `１`); and uppercase, which
        // a case-insensitive filesystem would alias to the lowercase name.
        let invalid_names = [
            "", "-a", ".a", "_a", "a/b", "a b", "..", "é", "Alpha", "ALPHA", "aB", "aé", "a１",
            "a\\b", "a\n", "a\t", "a\0", "a@", " a",
        ];
        for name in invalid_names {
            // The error must carry the offending name back.
            assert!(
                matches!(
                    validate_name(name),
                    Err(Error::InvalidMachineName { name: invalid }) if invalid == name
                ),
                "invalid name: {name:?}"
            );
        }
    }

    #[test]
    fn a_forced_close_refuses_later_claims() {
        let dir = tempfile::tempdir().unwrap();
        let machines = registry(dir.path());

        // Nothing runs, yet a forced close still shuts admission.
        assert_eq!(machines.close(true).unwrap(), 0);
        // `matches!` because the claim guard is not `Debug`, which `unwrap_err` needs.
        assert!(matches!(
            machines.claim("a", State::Starting),
            Err(Error::DaemonStopping)
        ));
    }

    #[test]
    fn a_forced_close_counts_no_machine() {
        let dir = tempfile::tempdir().unwrap();
        let machines = registry(dir.path());
        // An empty record: its machine may be running, so an unforced close counts it.
        fs::write(machines.dir.join("a"), "").unwrap();

        // A forced shutdown goes ahead whatever runs, so it reads no record and counts nothing.
        assert_eq!(machines.close(true).unwrap(), 0);
    }

    #[test]
    fn close_counts_records_and_claims_once_and_keeps_admitting() {
        let dir = tempfile::tempdir().unwrap();
        let machines = registry(dir.path());
        fs::write(machines.dir.join("a"), "").unwrap();
        let _a = machines.claim("a", State::Starting).unwrap();
        let _b = machines.claim("b", State::Starting).unwrap();

        // `a` has a marker and a claim, and counts once; `b` has only a claim.
        assert_eq!(machines.close(false).unwrap(), 2);
        // A refused shutdown leaves admission open.
        assert!(machines.claim("c", State::Starting).is_ok());
    }

    #[test]
    fn close_counts_a_stopped_record_out() {
        let dir = tempfile::tempdir().unwrap();
        let machines = registry(dir.path());
        fs::write(machines.dir.join("a"), STOPPED_MARKER).unwrap();

        // A stopped machine does not count, so the unforced close shuts admission.
        assert_eq!(machines.close(false).unwrap(), 0);
        assert!(matches!(
            machines.claim("a", State::Starting),
            Err(Error::DaemonStopping)
        ));
    }

    #[test]
    fn close_with_nothing_running_closes() {
        let dir = tempfile::tempdir().unwrap();
        let machines = registry(dir.path());

        assert_eq!(machines.close(false).unwrap(), 0);
        assert!(matches!(
            machines.claim("a", State::Starting),
            Err(Error::DaemonStopping)
        ));
    }

    #[test]
    fn broadcast_is_sh_with_the_message_as_its_argument() {
        let command = broadcast("alpha", "mchn stop alpha");

        // The message is `sh`'s `$1`, so the script needs no quoting of it.
        assert_eq!(
            command,
            [
                "sh",
                "-c",
                r#"printf '%s' "$1" | tee /dev/pts/[0-9]* >/dev/null 2>&1; kill -s HUP -1"#,
                "sh",
                "\r\nBroadcast message from moonmchn:\r\n\r\nMachine alpha is stopping now: mchn stop alpha.\r\n\r\n",
            ]
        );
    }

    /// Opens a registry as `serve_in` does, in a state directory `state` under `dir`: the
    /// directory laid out first, then the lock, then the egress state, then the registry.
    /// `prepare_in` creates `state` private, as the daemon requires, where `dir` keeps
    /// `tempfile`'s default permissions.
    fn registry(dir: &Path) -> Machines {
        let uid = rustix::process::geteuid().as_raw();
        let dir = state::prepare_in(&dir.join("state"), uid).unwrap();
        let lock = instance::claim(&dir).unwrap();
        let egress = Arc::new(egress::State::bind(&dir).unwrap());
        Machines::new(&dir, lock, egress)
    }
}
