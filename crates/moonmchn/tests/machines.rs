//! End-to-end tests for the machines the Moon MCHN daemon starts, stops and reports.

#![allow(
    clippy::unwrap_used,
    clippy::expect_used,
    clippy::panic,
    clippy::print_stdout,
    clippy::print_stderr,
    clippy::indexing_slicing,
    clippy::string_slice,
    clippy::arithmetic_side_effects,
    reason = "Tests may panic and print diagnostics"
)]

use moonmchn::config::{Egress, EgressEndpoint, Mount, Pattern, Resources};
use moonmchn::daemon::api::{
    MachineDelete, MachineStart, MachineStatus, MachineStop, Reply, Request,
};
use moonmchn::daemon::client::Client;
use moonmchn::image::{Digest, Image};
use moonmchn::machine::{ImageSpec, Spec, State, Status};
use moonmchn::{Error, Result};
use std::fmt::Debug;
use std::fs;
use std::io::{BufRead, BufReader, Write};
use std::net::SocketAddr;
use std::os::unix::net::UnixStream;
use std::path::Path;
use std::sync::atomic::Ordering;
use std::thread;
use std::time::{Duration, Instant, SystemTime};

mod common;
use common::{daemon, daemon_with_teardown, daemon_with_thread};

/// What a marker written by hand holds: `power = "on"`, a token in its `[egress]` table, then
/// any valid spec, its image pinned, under `[spec]`.
const MARKER: &str = r#"power = "on"

[egress]
token = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

[spec.image]
name = "ghcr.io/org/name:latest"
digest = "sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"

[spec.resources]
cpus = 1
"#;

/// What a stopped machine's marker holds, written by hand: `MARKER`'s token and spec, below
/// `power = "off"`.
const STOPPED_MARKER: &str = r#"power = "off"

[egress]
token = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

[spec.image]
name = "ghcr.io/org/name:latest"
digest = "sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"

[spec.resources]
cpus = 1
"#;

/// A stopped one-off machine's marker, written by hand: `STOPPED_MARKER` with `ephemeral = true`
/// under `[spec]`. The daemon writes none: an ephemeral machine's stop deletes it.
const STOPPED_EPHEMERAL_MARKER: &str = r#"power = "off"

[egress]
token = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

[spec]
ephemeral = true

[spec.image]
name = "ghcr.io/org/name:latest"
digest = "sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"

[spec.resources]
cpus = 1
"#;

#[test]
fn starts_and_reports_a_machine() {
    let (dir, client) = daemon();

    let started = client.machine_start("alpha", spec()).unwrap();

    assert_eq!(started, MachineStart::Started(running("alpha")));
    assert_eq!(
        client.machine_status("alpha").unwrap(),
        MachineStatus {
            status: running("alpha"),
            marker: Some(pinned()),
        }
    );
    assert_eq!(spec_in(dir.path(), "alpha"), pinned());
}

#[test]
fn start_is_idempotent() {
    let (dir, client) = daemon();
    client.machine_start("alpha", spec()).unwrap();

    let again = client.machine_start("alpha", spec()).unwrap();

    assert_eq!(again, MachineStart::AlreadyRunning(running("alpha")));
    assert_eq!(
        fs::read_dir(dir.path().join("machines")).unwrap().count(),
        1
    );
}

#[test]
fn start_refuses_a_different_configuration() {
    let (dir, client) = daemon();
    client.machine_start("alpha", spec()).unwrap();
    let marker = read_marker(dir.path(), "alpha");

    // Other resources or another egress list make other settings. The last never re-lists the
    // running machine's flows: the marker, its token included, stays as is.
    let others = [
        Spec {
            resources: Resources {
                cpus: Some(1),
                ..Resources::default()
            },
            ..spec()
        },
        Spec {
            egress: Egress {
                allow: vec![Pattern::parse("api.github.com").unwrap()],
                deny: vec![],
            },
            ..spec()
        },
    ];
    for other in others {
        let message = error_message(client.machine_start("alpha", other));

        assert_eq!(
            message,
            "machine alpha is running with a different configuration; run `mchn stop alpha`, then start it again"
        );
        assert_eq!(read_marker(dir.path(), "alpha"), marker);
    }
}

#[test]
fn start_resolves_only_a_new_machine() {
    let (dir, client) = daemon();
    // The fake fails to resolve this image, so a start that resolved it would fail.
    let unresolvable = Spec {
        image: Image::parse("ghcr.io/org/unresolvable:latest")
            .unwrap()
            .into(),
        ..spec()
    };
    let pinned = pin(unresolvable.clone(), &format!("sha256:{}", "f".repeat(64)));
    let marker = common::marker(dir.path(), "beta");
    fs::write(marker, marker_text(&pinned)).unwrap();

    // A kept machine is compared with its pinned spec, and the engine is asked nothing.
    assert_eq!(
        client.machine_start("beta", unresolvable).unwrap(),
        MachineStart::AlreadyRunning(running("beta"))
    );
}

#[test]
fn a_failed_resolution_leaves_no_machine() {
    let (dir, client) = daemon();
    // The fake fails to resolve this one image.
    let unresolvable = Spec {
        image: Image::parse("ghcr.io/org/unresolvable:latest")
            .unwrap()
            .into(),
        ..spec()
    };
    let expected = "failed to resolve image ghcr.io/org/unresolvable:latest: the fake registry has no such image";

    assert_eq!(
        error_message(client.machine_start("gamma", unresolvable.clone())),
        expected
    );
    assert!(!common::marker(dir.path(), "gamma").exists());
    // The claim dropped with the failure, so the second start resolves again, and fails the
    // same way.
    assert_eq!(
        error_message(client.machine_start("gamma", unresolvable)),
        expected
    );
}

#[test]
fn start_refuses_an_invalid_image_over_the_socket() {
    let (dir, _client) = daemon();
    let mut stream = UnixStream::connect(dir.path().join("daemon.sock")).unwrap();

    // The daemon parses the image as it reads the request, so `start` never sees an invalid
    // one.
    writeln!(
        stream,
        r#"{{"machine_start":{{"name":"alpha","spec":{{"image":{{"name":"alpine"}}}}}}}}"#
    )
    .unwrap();
    let mut reply = String::new();
    BufReader::new(&stream).read_line(&mut reply).unwrap();

    assert!(
        reply.starts_with(r#"{"error":{"message":"invalid request: invalid image \"alpine\": "#),
        "{reply}"
    );
    assert!(!common::marker(dir.path(), "alpha").exists());
}

#[test]
fn a_pinned_registry_image_boots_its_digest_without_resolving() {
    let (_dir, client) = daemon();
    // The fake fails to resolve this image, so a start that resolved it would fail.
    let unresolvable = pin(
        Spec {
            image: Image::parse("ghcr.io/org/unresolvable:latest")
                .unwrap()
                .into(),
            ..spec()
        },
        &format!("sha256:{}", "a".repeat(64)),
    );

    let started = client.machine_start("alpha", unresolvable.clone());

    assert_eq!(started.unwrap(), MachineStart::Started(running("alpha")));
    assert_eq!(
        client.machine_status("alpha").unwrap().marker,
        Some(unresolvable)
    );
}

#[test]
fn an_image_that_contradicts_its_pin_is_refused() {
    let (dir, client) = daemon();
    // The fake reads `sha256:` and `f` 64 times from any image it resolves, an archive included.
    let archive = pin(
        Spec {
            image: Image::parse("/abs/guest.tar").unwrap().into(),
            ..spec()
        },
        &format!("sha256:{}", "a".repeat(64)),
    );
    // A reference that names its own digest contradicts its pin with no resolving at all.
    let reference = pin(
        Spec {
            image: Image::parse(&format!("ghcr.io/org/name@sha256:{}", "b".repeat(64)))
                .unwrap()
                .into(),
            ..spec()
        },
        &format!("sha256:{}", "a".repeat(64)),
    );

    assert_eq!(
        error_message(client.machine_start("alpha", archive)),
        format!(
            "image /abs/guest.tar holds sha256:{}, but the spec pins sha256:{}",
            "f".repeat(64),
            "a".repeat(64)
        )
    );
    assert_eq!(
        error_message(client.machine_start("alpha", reference)),
        format!(
            "image ghcr.io/org/name@sha256:{} holds sha256:{}, but the spec pins sha256:{}",
            "b".repeat(64),
            "b".repeat(64),
            "a".repeat(64)
        )
    );
    assert!(!common::marker(dir.path(), "alpha").exists());
}

#[test]
fn start_refuses_a_request_pinning_another_digest() {
    let (dir, client) = daemon();
    client.machine_start("alpha", spec()).unwrap();

    let other = chosen(pin(spec(), &format!("sha256:{}", "a".repeat(64))));

    // Another digest is another image. The text is `start_refuses_another_image`'s to pin.
    let message = error_message(client.machine_start("alpha", other));
    assert!(
        message.starts_with("machine \"alpha\" was created from image "),
        "{message}"
    );
    assert_eq!(spec_in(dir.path(), "alpha"), pinned());
    // The digest the machine is pinned to asks for the same machine.
    assert_eq!(
        client.machine_start("alpha", pinned()).unwrap(),
        MachineStart::AlreadyRunning(running("alpha"))
    );
}

#[test]
fn start_writes_an_egress_token_into_the_marker() {
    let (dir, client) = daemon();

    client.machine_start("alpha", spec()).unwrap();

    let token = common::token_in(dir.path(), "alpha");
    assert_eq!(token.len(), 64, "{token}");
    assert!(token.chars().all(|c| c.is_ascii_hexdigit()), "{token}");
}

#[test]
fn start_binds_the_machine_to_the_daemon_listener() {
    let (dir, client) = daemon();

    // The fake records the bindings of every test in this binary, so `zeta` is this test's
    // alone.
    client.machine_start("zeta", spec()).unwrap();

    assert_eq!(
        common::bindings("zeta"),
        [EgressEndpoint {
            address: SocketAddr::from(([127, 0, 0, 1], common::egress_port(dir.path()))),
            token: common::token_in(dir.path(), "zeta"),
        }]
    );
}

#[test]
fn machine_status_shows_the_spec_without_the_token() {
    let (dir, client) = daemon();
    client.machine_start("alpha", spec()).unwrap();
    let token = common::token_in(dir.path(), "alpha");

    // Asked over the socket, so the check covers every byte of the reply, a field that
    // `Client` would drop included.
    let mut stream = UnixStream::connect(dir.path().join("daemon.sock")).unwrap();
    let request = Request::MachineStatus {
        name: "alpha".to_string(),
    };
    writeln!(stream, "{}", serde_json::to_string(&request).unwrap()).unwrap();
    let mut reply = String::new();
    BufReader::new(&stream).read_line(&mut reply).unwrap();

    assert!(
        matches!(
            serde_json::from_str::<Reply<MachineStatus>>(&reply).unwrap(),
            Reply::Done(MachineStatus {
                marker: Some(_),
                ..
            })
        ),
        "{reply}"
    );
    assert!(!reply.contains(&token), "{reply}");
}

#[test]
fn the_token_never_reaches_the_daemon_output() {
    let (dir, client, daemon) = daemon_with_thread();
    client.machine_start("kappa", spec()).unwrap();
    let token = common::token_in(dir.path(), "kappa");

    // The stop that follows removes the marker, so its token is read first. The output then
    // covers the machine's whole life: the boot, the stop, and the teardown.
    client.shutdown(true).unwrap();

    let (result, out) = daemon.join().unwrap();
    result.unwrap();
    let out = String::from_utf8(out).unwrap();
    assert!(!out.contains(&token), "{out}");
}

#[test]
fn status_of_an_unknown_machine_fails() {
    let (_dir, client) = daemon();

    let message = error_message(client.machine_status("nope"));

    assert_eq!(message, "machine nope not found");
}

#[test]
fn a_boot_failure_leaves_nothing_behind() {
    let (dir, client) = daemon();

    let message = error_message(client.machine_start("boom", spec()));

    assert_eq!(message, "the engine failed: boom");
    assert!(!common::marker(dir.path(), "boom").exists());
    assert_eq!(
        error_message(client.machine_status("boom")),
        "machine boom not found"
    );
}

#[test]
fn concurrent_operations_on_one_name_are_refused() {
    let (dir, client) = daemon();
    let boot = SlowBoot::start(dir.path(), &client);

    let report = client.machine_status("slow").unwrap();
    assert_eq!(report.status.state, State::Starting);
    assert_eq!(report.status.pid, None);
    assert_eq!(report.marker, Some(pinned()));
    assert_eq!(
        error_message(client.machine_start("slow", spec())),
        "machine slow is starting"
    );

    let started = boot.finish().unwrap();
    assert_eq!(started, MachineStart::Started(running("slow")));
}

#[test]
fn start_boots_a_stopped_machine_with_its_disk() {
    let (dir, client) = daemon();
    // `MARKER` says `on`, with the token of its last boot, as a host reboot leaves a record.
    write_marker(dir.path(), "dormant-boot");

    let started = client.machine_start("dormant-boot", spec()).unwrap();

    // The fake reports a `dormant` machine stopped even after a boot, so only the variant
    // counts.
    assert!(matches!(started, MachineStart::Started(_)), "{started:?}");
    // A boot through `start` would create a new machine, and a `delete` would take its disk.
    assert_eq!(common::calls("dormant-boot"), ["update", "power_on"]);
    // The request's 2 CPUs, and the record's digest: a new pin would give `f` 64 times.
    assert_eq!(
        spec_in(dir.path(), "dormant-boot"),
        pin(spec(), &format!("sha256:{}", "a".repeat(64)))
    );
    // A new token, and the one binding the boot was given carries it.
    let token = common::token_in(dir.path(), "dormant-boot");
    assert_ne!(token, "0123456789abcdef".repeat(4));
    let bindings = common::bindings("dormant-boot");
    assert_eq!(bindings.len(), 1, "{bindings:?}");
    assert_eq!(bindings[0].token, token);
}

#[test]
fn a_start_turns_an_off_record_on() {
    let (dir, client) = daemon();
    fs::write(common::marker(dir.path(), "dormant-off"), STOPPED_MARKER).unwrap();

    let started = client.machine_start("dormant-off", spec()).unwrap();

    assert!(matches!(started, MachineStart::Started(_)), "{started:?}");
    // Every other restart test begins from a record that is `on`.
    assert_eq!(power_in(dir.path(), "dormant-off"), "on");
}

#[test]
fn a_restart_never_reads_the_image_again() {
    let (dir, client) = daemon();
    let archive = Spec {
        image: Image::parse("/abs/guest.tar").unwrap().into(),
        ..spec()
    };
    let pinned = pin(archive.clone(), &format!("sha256:{}", "a".repeat(64)));
    fs::write(
        common::marker(dir.path(), "dormant-archive"),
        marker_text(&pinned),
    )
    .unwrap();

    // The fake reads `sha256:` and `f` 64 times from any archive, so a restart that read it
    // again would be refused: the archive no longer holds what the record pins.
    let started = client.machine_start("dormant-archive", archive).unwrap();

    assert!(matches!(started, MachineStart::Started(_)), "{started:?}");
    assert_eq!(spec_in(dir.path(), "dormant-archive"), pinned);
}

#[test]
fn start_boots_a_failed_machine_as_it_is() {
    let (dir, client) = daemon();
    write_marker(dir.path(), "dead-boot");

    let started = client.machine_start("dead-boot", spec()).unwrap();

    // The fake reports `dead-boot` as failed even after a boot, so only the variant counts.
    assert!(matches!(started, MachineStart::Started(_)), "{started:?}");
    assert_eq!(common::calls("dead-boot"), ["update", "power_on"]);
}

#[test]
fn a_refused_update_leaves_the_record_untouched() {
    let (dir, client) = daemon();
    // The fake's engine refuses `picky`'s new settings.
    write_marker(dir.path(), "picky");

    assert_eq!(
        error_message(client.machine_start("picky", spec())),
        "the engine failed: picky"
    );
    assert_eq!(read_marker(dir.path(), "picky"), MARKER);
    assert_eq!(common::calls("picky"), ["update"]);
    let bindings = common::bindings("picky");
    assert!(bindings.is_empty(), "{bindings:?}");
}

#[test]
fn a_refused_restart_leaves_the_machine_stopped() {
    let (dir, client) = daemon();
    // The fake's engine takes `stuck`'s new settings and refuses to boot it.
    write_marker(dir.path(), "stuck");

    assert_eq!(
        error_message(client.machine_start("stuck", spec())),
        "the engine failed: stuck"
    );
    assert_eq!(common::calls("stuck"), ["update", "power_on", "stop"]);
    // The engine holds the request's settings now, and so does the record.
    assert_eq!(power_in(dir.path(), "stuck"), "off");
    assert_eq!(spec_in(dir.path(), "stuck").resources.cpus, Some(2));
}

#[test]
fn a_restart_that_cannot_be_stopped_keeps_its_token() {
    let (dir, client) = daemon();
    // The fake's engine refuses to boot `jammed`, then to stop it.
    write_marker(dir.path(), "jammed");

    // The restart's error, not the stop's.
    assert_eq!(
        error_message(client.machine_start("jammed", spec())),
        "the engine failed: jammed"
    );
    // The machine may be running, so the record stays `on` with the new boot's token.
    assert_eq!(power_in(dir.path(), "jammed"), "on");
    assert_eq!(spec_in(dir.path(), "jammed").resources.cpus, Some(2));
    assert_ne!(
        common::token_in(dir.path(), "jammed"),
        "0123456789abcdef".repeat(4)
    );
}

#[test]
fn a_failed_machine_that_will_not_boot_names_delete() {
    let (dir, client) = daemon();
    // The fake reports `broken` failed, and refuses to boot it.
    write_marker(dir.path(), "broken");

    assert_eq!(
        error_message(client.machine_start("broken", spec())),
        "machine broken failed to start: the engine failed: broken; run `mchn delete broken` to remove it"
    );

    // The engine no longer holds `lost`: the start fails in `update`, ahead of the boot.
    write_marker(dir.path(), "lost");

    let message = error_message(client.machine_start("lost", spec()));

    assert!(message.contains("`mchn delete lost`"), "{message}");
    assert_eq!(read_marker(dir.path(), "lost"), MARKER);
    assert_eq!(common::calls("lost"), ["update"]);
}

#[test]
fn start_refuses_another_image() {
    let (dir, client) = daemon();
    client.machine_start("alpha", spec()).unwrap();
    let other = chosen(Spec {
        image: Image::parse("ghcr.io/org/other:latest").unwrap().into(),
        ..spec()
    });

    assert_eq!(
        error_message(client.machine_start("alpha", other.clone())),
        "machine \"alpha\" was created from image \"ghcr.io/org/name:latest\"; run `mchn delete alpha && mchn start alpha --image ghcr.io/org/other:latest` to delete it and start it from the other image"
    );

    // A stopped machine is refused too, from its record alone: the engine is never asked.
    write_marker(dir.path(), "dormant-image");

    let message = error_message(client.machine_start("dormant-image", other));

    assert!(
        message.starts_with("machine \"dormant-image\" was created from image "),
        "{message}"
    );
    assert_eq!(read_marker(dir.path(), "dormant-image"), MARKER);
    let calls = common::calls("dormant-image");
    assert!(calls.is_empty(), "{calls:?}");
}

#[test]
fn a_bare_start_keeps_the_machines_own_image() {
    let (dir, client) = daemon();
    let own = pin(
        Spec {
            image: Image::parse("ghcr.io/org/custom:1").unwrap().into(),
            ..spec()
        },
        &format!("sha256:{}", "a".repeat(64)),
    );
    fs::write(common::marker(dir.path(), "dormant-own"), marker_text(&own)).unwrap();

    // `spec()` names another image, not chosen, as the CLI fills in the default one without
    // `--image`.
    let started = client.machine_start("dormant-own", spec());

    assert!(
        matches!(started, Ok(MachineStart::Started(_))),
        "{started:?}"
    );
    assert_eq!(spec_in(dir.path(), "dormant-own"), own);
}

#[test]
fn the_kind_of_a_machine_is_fixed() {
    let (dir, client) = daemon();
    client.machine_start("plain", spec()).unwrap();
    let durable = read_marker(dir.path(), "plain");

    assert_eq!(
        error_message(client.machine_start("plain", ephemeral(spec()))),
        "machine plain is not ephemeral; run `mchn delete plain && mchn start plain --ephemeral` to delete it and start it again as ephemeral, or pick another name"
    );
    assert_eq!(read_marker(dir.path(), "plain"), durable);

    client
        .machine_start("scratch-kind", ephemeral(spec()))
        .unwrap();
    let one_off = read_marker(dir.path(), "scratch-kind");

    assert_eq!(
        error_message(client.machine_start("scratch-kind", spec())),
        "machine scratch-kind is ephemeral; pass `--ephemeral`, or run `mchn stop scratch-kind` to discard it"
    );
    assert_eq!(read_marker(dir.path(), "scratch-kind"), one_off);
}

#[test]
fn a_dead_ephemeral_machine_is_replaced() {
    let (dir, client) = daemon();
    // The fake reports every name that starts with `dead` failed.
    let record = ephemeral(pin(spec(), &format!("sha256:{}", "a".repeat(64))));
    fs::create_dir_all(dir.path().join("machines")).unwrap();
    fs::write(
        common::marker(dir.path(), "dead-scratch"),
        marker_text(&record),
    )
    .unwrap();

    let started = client.machine_start("dead-scratch", ephemeral(spec()));

    assert!(
        matches!(started, Ok(MachineStart::Started(_))),
        "{started:?}"
    );
    // Deleted, then booted new: a boot with `update` and `power_on` would reuse its disk.
    assert_eq!(common::calls("dead-scratch"), ["delete", "start"]);
    // The new machine's image is pinned again: the fake gives `f` 64 times.
    assert_eq!(spec_in(dir.path(), "dead-scratch"), ephemeral(pinned()));
}

#[test]
fn a_record_that_cannot_be_read_refuses_start() {
    let (dir, client) = daemon();

    // A record that does not parse, then an empty one.
    for text in ["cpus = [", ""] {
        fs::write(common::marker(dir.path(), "dormant-blank"), text).unwrap();

        assert_eq!(
            error_message(client.machine_start("dormant-blank", spec())),
            "the record of machine dormant-blank cannot be read; run `mchn delete dormant-blank` to remove the machine",
            "{text:?}"
        );
    }
}

#[test]
fn start_refuses_a_machine_the_engine_cannot_report() {
    let (dir, client) = daemon();
    write_marker(dir.path(), "ghost");

    let report = client.machine_status("ghost").unwrap();
    assert_eq!(report.status.state, State::Unknown);
    assert_eq!(report.status.pid, None);

    assert_eq!(
        error_message(client.machine_start("ghost", spec())),
        "the engine cannot report machine ghost; retry, or run `mchn delete ghost --force` to discard it"
    );
    assert_eq!(read_marker(dir.path(), "ghost"), MARKER);
}

#[test]
fn start_resumes_a_paused_machine() {
    let (dir, client) = daemon();
    // The marker holds `pinned()`, so the specs match. Its modification time moves
    // into the past, so a marker written anew would show. `set_modified` works on an open file;
    // opening it for writing without `truncate` keeps its content.
    let marker = common::marker(dir.path(), "frozen");
    fs::write(&marker, marker_text(&pinned())).unwrap();
    let long_ago = SystemTime::UNIX_EPOCH + Duration::from_secs(1_000_000_000);
    fs::File::options()
        .write(true)
        .open(&marker)
        .unwrap()
        .set_modified(long_ago)
        .unwrap();

    let started = client.machine_start("frozen", spec());

    // The fake has no memory, so it reports `frozen` paused even after the resume: only the
    // variant and the name count.
    assert!(
        matches!(&started, Ok(MachineStart::Started(status)) if status.name == "frozen"),
        "{started:?}"
    );
    // The `Failed` path would have deleted the machine and written a new marker, with a new
    // token and a new modification time. An untouched marker plus `Started` shows that
    // `start` resumed the machine.
    assert_eq!(read_marker(dir.path(), "frozen"), marker_text(&pinned()));
    assert_eq!(fs::metadata(&marker).unwrap().modified().unwrap(), long_ago);
}

#[test]
fn start_refuses_a_paused_machine_with_a_different_configuration() {
    let (dir, client) = daemon();
    // `MARKER` sets `cpus = 1`, and `spec()` sets `cpus = 2`.
    write_marker(dir.path(), "frozen");

    // The text is `start_refuses_a_different_configuration`'s to pin.
    let message = error_message(client.machine_start("frozen", spec()));
    assert!(
        message.starts_with("machine frozen is running with a different configuration;"),
        "{message}"
    );
    assert_eq!(read_marker(dir.path(), "frozen"), MARKER);
}

#[test]
fn an_inspection_failure_destroys_nothing() {
    let (dir, client) = daemon();
    write_marker(dir.path(), "flaky");

    assert_eq!(
        error_message(client.machine_status("flaky")),
        "the engine failed: flaky"
    );
    assert_eq!(
        error_message(client.machine_start("flaky", spec())),
        "the engine failed: flaky"
    );
    assert_eq!(read_marker(dir.path(), "flaky"), MARKER);
}

#[test]
fn a_failed_rollback_keeps_the_record() {
    let (dir, client) = daemon();

    assert_eq!(
        error_message(client.machine_start("wreck", spec())),
        "the engine failed to boot wreck: boom; deleting it failed too: stuck; run `mchn delete wreck`"
    );
    assert_eq!(spec_in(dir.path(), "wreck"), pinned());
    assert_eq!(
        client.machine_status("wreck").unwrap().status.state,
        State::Failed
    );

    // `stop` reaches the machine through the marker the failed rollback kept.
    assert_eq!(client.machine_stop("wreck").unwrap(), MachineStop::Stopped);
    assert_eq!(power_in(dir.path(), "wreck"), "off");
}

#[test]
fn rejects_invalid_names() {
    let (dir, client) = daemon();

    assert_eq!(
        error_message(client.machine_start("a/b", spec())),
        r#"invalid machine name "a/b": use lowercase letters, digits, '_', '.' and '-', starting with a letter or digit"#
    );
    assert_eq!(
        fs::read_dir(dir.path().join("machines")).unwrap().count(),
        0
    );
}

#[test]
fn rejects_case_aliases() {
    let (dir, client) = daemon();
    client.machine_start("alpha", spec()).unwrap();

    // A different spec, so an overwritten marker would show.
    let other = Spec {
        image: Image::parse("ghcr.io/org/other:latest").unwrap().into(),
        ..spec()
    };
    assert_eq!(
        error_message(client.machine_start("Alpha", other)),
        r#"invalid machine name "Alpha": use lowercase letters, digits, '_', '.' and '-', starting with a letter or digit"#
    );
    assert_eq!(spec_in(dir.path(), "alpha"), pinned());
    assert_eq!(
        client.machine_status("alpha").unwrap().status,
        running("alpha")
    );
}

#[test]
fn start_rejects_a_relative_mount_source() {
    let (dir, client) = daemon();
    let relative = Spec {
        mounts: vec![mount("./data", "/data")],
        ..spec()
    };

    let message = error_message(client.machine_start("alpha", relative));

    assert_eq!(
        message,
        r#"invalid mount source "./data": a host directory must be an absolute path"#
    );
    assert!(!common::marker(dir.path(), "alpha").exists());
    let list = client.machine_list().unwrap();
    assert!(list.is_empty(), "{list:?}");

    // Moon MCHN mounts no remote source, and a URL is no absolute path.
    let remote = Spec {
        mounts: vec![mount("s3://bucket/prefix", "/models")],
        ..spec()
    };
    assert_eq!(
        error_message(client.machine_start("alpha", remote)),
        r#"invalid mount source "s3://bucket/prefix": a host directory must be an absolute path"#
    );

    // The rule's boundary: an absolute host directory passes. It must exist, since the daemon
    // resolves it; the fake engine ignores the spec, so the start succeeds.
    let host = tempfile::tempdir().unwrap();
    let valid = Spec {
        mounts: vec![mount(host.path().to_str().unwrap(), "/data")],
        ..spec()
    };
    assert_eq!(
        client.machine_start("alpha", valid).unwrap(),
        MachineStart::Started(running("alpha"))
    );
}

#[test]
fn an_unwritable_marker_leaves_nothing_in_flight() {
    let (_dir, client) = daemon();
    // Longer than any file name the filesystem accepts.
    let name = "a".repeat(300);

    let message = error_message(client.machine_start(&name, spec()));

    assert!(message.contains("failed to access"));
    assert_eq!(
        error_message(client.machine_status(&name)),
        format!("machine {name} not found")
    );
}

#[test]
fn accepts_a_large_spec() {
    let (_dir, client) = daemon();
    // One host directory that exists, since the daemon resolves every source, named by its real
    // path, so the record holds the request as it is.
    let host = tempfile::tempdir().unwrap();
    let source = fs::canonicalize(host.path()).unwrap();
    // 30 mounts with 120-character targets make a request over 4 KiB.
    let large = Spec {
        mounts: (0..30)
            .map(|i| Mount {
                source: source.to_str().unwrap().to_string(),
                target: format!("/guest/{i:0113}"),
                read_only: false,
            })
            .collect(),
        ..spec()
    };

    let started = client.machine_start("large", large.clone()).unwrap();

    assert_eq!(started, MachineStart::Started(running("large")));
    assert_eq!(
        client.machine_status("large").unwrap().marker,
        Some(pin(large, &format!("sha256:{}", "f".repeat(64))))
    );
}

#[test]
fn a_host_mount_is_recorded_by_its_real_path() {
    let (dir, client) = daemon();
    let host = tempfile::tempdir().unwrap();
    fs::create_dir(host.path().join("real")).unwrap();
    std::os::unix::fs::symlink(host.path().join("real"), host.path().join("link")).unwrap();
    let linked = Spec {
        mounts: vec![mount(
            host.path().join("link").to_str().unwrap(),
            "/workspace",
        )],
        ..spec()
    };

    client.machine_start("alpha", linked).unwrap();

    // The record holds the real path, as the engine stores it.
    let real = fs::canonicalize(host.path()).unwrap().join("real");
    assert_eq!(
        spec_in(dir.path(), "alpha").mounts,
        [mount(real.to_str().unwrap(), "/workspace")]
    );
}

#[test]
fn a_mount_source_that_is_gone_is_refused() {
    let (dir, client) = daemon();
    let gone = Spec {
        mounts: vec![mount("/host/gone", "/workspace")],
        ..spec()
    };

    assert_eq!(
        error_message(client.machine_start("alpha", gone)),
        "failed to access /host/gone"
    );
    assert!(!common::marker(dir.path(), "alpha").exists());
}

#[test]
fn a_departed_client_does_not_corrupt_the_record() {
    let (dir, client) = daemon();
    let request = Request::MachineStart {
        name: "slow".to_string(),
        spec: spec(),
    };

    // Hang up once the boot is in flight, and let it end after that.
    let mut stream = UnixStream::connect(dir.path().join("daemon.sock")).unwrap();
    writeln!(stream, "{}", serde_json::to_string(&request).unwrap()).unwrap();
    let boot = SlowBoot::seen(dir.path(), &client);
    drop(stream);
    boot.release();

    let deadline = Instant::now() + Duration::from_secs(5);
    let status = loop {
        let status = client.machine_status("slow").unwrap();
        if status.status.state != State::Starting || Instant::now() > deadline {
            break status;
        }
        thread::sleep(Duration::from_millis(10));
    };
    assert_eq!(
        status,
        MachineStatus {
            status: running("slow"),
            marker: Some(pinned()),
        }
    );
}

#[test]
fn stop_keeps_the_machine_and_its_record() {
    let (dir, client) = daemon();
    client.machine_start("kept", spec()).unwrap();

    let stopped = client.machine_stop("kept").unwrap();

    assert_eq!(stopped, MachineStop::Stopped);
    assert_eq!(power_in(dir.path(), "kept"), "off");
    assert_eq!(spec_in(dir.path(), "kept"), pinned());
    // A `stop` that deleted the machine would compile too, and keep a record of nothing.
    assert_eq!(common::calls("kept"), ["start", "stop"]);
    // A record that says `off` answers at once: the engine is not asked again.
    assert_eq!(
        client.machine_stop("kept").unwrap(),
        MachineStop::NotRunning
    );
    assert_eq!(common::calls("kept"), ["start", "stop"]);
    // Nor is anyone told: the first stop's announcement is the only one.
    common::assert_announced("kept", "mchn stop kept");
}

#[test]
fn an_ephemeral_stop_deletes_the_machine() {
    let (dir, client) = daemon();
    client.machine_start("scratch", ephemeral(spec())).unwrap();

    let stopped = client.machine_stop("scratch").unwrap();

    assert_eq!(stopped, MachineStop::Deleted);
    assert!(!common::marker(dir.path(), "scratch").exists());
    // A stop that only powered it off would keep the disk of a one-off machine.
    assert_eq!(common::calls("scratch"), ["start", "delete"]);
}

#[test]
fn stop_deletes_an_ephemeral_machine_already_off() {
    let (dir, client) = daemon();
    fs::write(
        common::marker(dir.path(), "scratch-off"),
        STOPPED_EPHEMERAL_MARKER,
    )
    .unwrap();

    let stopped = client.machine_stop("scratch-off").unwrap();

    // `stop` is how a one-off machine is discarded, whatever its record's power: a stop that
    // skipped every record that says `off`, as the teardown does, would keep its disk.
    assert_eq!(stopped, MachineStop::Deleted);
    assert!(!common::marker(dir.path(), "scratch-off").exists());
    assert_eq!(common::calls("scratch-off"), ["delete"]);
}

#[test]
fn stop_rejects_invalid_names() {
    let (_dir, client) = daemon();

    assert_eq!(
        error_message(client.machine_stop("../x")),
        r#"invalid machine name "../x": use lowercase letters, digits, '_', '.' and '-', starting with a letter or digit"#
    );
}

#[test]
fn a_failed_stop_keeps_the_record() {
    let (dir, client) = daemon();
    client.machine_start("stubborn", spec()).unwrap();
    let record = read_marker(dir.path(), "stubborn");

    assert_eq!(
        error_message(client.machine_stop("stubborn")),
        "the engine failed: stubborn"
    );
    // The machine may still run, so its record stays as it was, `on` with its token, and
    // `status` still reaches it.
    assert_eq!(read_marker(dir.path(), "stubborn"), record);
    assert_eq!(
        client.machine_status("stubborn").unwrap().status,
        running("stubborn")
    );
}

#[test]
fn stopping_a_machine_the_engine_lost_cleans_up() {
    let (dir, client) = daemon();
    // The fake's engine has lost `ghost`: its `stop` fails with `MachineNotFound`.
    write_marker(dir.path(), "ghost");

    let stopped = client.machine_stop("ghost").unwrap();

    assert_eq!(stopped, MachineStop::NotRunning);
    assert!(!common::marker(dir.path(), "ghost").exists());
}

#[test]
fn stop_announces_before_powering_off() {
    let (_dir, client) = daemon();
    client.machine_start("announced", spec()).unwrap();

    let stopped = client.machine_stop("announced").unwrap();

    assert_eq!(stopped, MachineStop::Stopped);
    common::assert_announced("announced", "mchn stop announced");
}

#[test]
fn a_failed_announcement_does_not_block_the_stop() {
    let (dir, client) = daemon();
    // The fake's `exec` fails for `mute`.
    client.machine_start("mute", spec()).unwrap();

    let stopped = client.machine_stop("mute").unwrap();

    assert_eq!(stopped, MachineStop::Stopped);
    assert_eq!(power_in(dir.path(), "mute"), "off");
}

#[test]
fn stop_during_a_boot_is_refused() {
    let (dir, client) = daemon();
    let boot = SlowBoot::start(dir.path(), &client);

    assert_eq!(
        error_message(client.machine_stop("slow")),
        "machine slow is starting"
    );

    let started = boot.finish().unwrap();
    assert_eq!(started, MachineStart::Started(running("slow")));
    assert_eq!(client.machine_stop("slow").unwrap(), MachineStop::Stopped);
}

#[test]
fn a_corrupt_record_survives_stop() {
    let (dir, client) = daemon();
    client.machine_start("alpha", spec()).unwrap();
    fs::write(common::marker(dir.path(), "alpha"), "cpus = [").unwrap();

    let message = error_message(client.machine_status("alpha"));
    assert!(message.starts_with("failed to parse "), "{message}");
    assert!(message.contains("machines/alpha"), "{message}");

    // The machine may be running, so `stop` powers it off; with no spec to write back, the
    // record stays as it is, for `mchn delete` to clear.
    assert_eq!(client.machine_stop("alpha").unwrap(), MachineStop::Stopped);
    assert_eq!(read_marker(dir.path(), "alpha"), "cpus = [");
}

#[test]
fn delete_removes_a_stopped_machine() {
    let (dir, client) = daemon();
    write_marker(dir.path(), "dormant-delete");

    let deleted = client.machine_delete("dormant-delete", false).unwrap();

    assert_eq!(deleted, MachineDelete::Deleted);
    assert!(!common::marker(dir.path(), "dormant-delete").exists());
    assert_eq!(common::calls("dormant-delete"), ["delete"]);
    // A second delete finds no marker: there is nothing left to delete.
    assert_eq!(
        client.machine_delete("dormant-delete", false).unwrap(),
        MachineDelete::NotFound
    );
}

#[test]
fn delete_refuses_a_running_or_paused_machine() {
    let (dir, client) = daemon();
    client.machine_start("busy", spec()).unwrap();

    assert_eq!(
        error_message(client.machine_delete("busy", false)),
        "machine busy is running; run `mchn stop busy` first, or pass `--force`"
    );
    assert_eq!(spec_in(dir.path(), "busy"), pinned());
    assert!(!common::calls("busy").contains(&"delete"));

    // The fake reports `frozen` paused: its saved execution is someone's work, as a running
    // machine is.
    write_marker(dir.path(), "frozen");
    assert!(client.machine_delete("frozen", false).is_err());
    assert_eq!(read_marker(dir.path(), "frozen"), MARKER);
    assert!(!common::calls("frozen").contains(&"delete"));
}

#[test]
fn a_forced_delete_announces_then_deletes() {
    let (dir, client) = daemon();
    client.machine_start("doomed", spec()).unwrap();

    let deleted = client.machine_delete("doomed", true).unwrap();

    assert_eq!(deleted, MachineDelete::Deleted);
    common::assert_announced("doomed", "mchn delete doomed");
    assert!(!common::marker(dir.path(), "doomed").exists());
}

#[test]
fn a_forced_delete_never_asks_the_engine() {
    let (dir, client) = daemon();
    // The fake fails to report `flaky`, so a delete that asked for its state would fail.
    write_marker(dir.path(), "flaky");

    assert_eq!(
        client.machine_delete("flaky", true).unwrap(),
        MachineDelete::Deleted
    );
    assert!(!common::marker(dir.path(), "flaky").exists());
}

#[test]
fn delete_clears_a_record_that_does_not_parse() {
    let (dir, client) = daemon();
    write_marker(dir.path(), "dormant-odd");
    fs::write(common::marker(dir.path(), "dormant-odd"), "cpus = [").unwrap();

    // `delete` never reads the record, so one that nothing can read cannot block it.
    assert_eq!(
        client.machine_delete("dormant-odd", false).unwrap(),
        MachineDelete::Deleted
    );
    assert!(!common::marker(dir.path(), "dormant-odd").exists());
}

#[test]
fn deleting_a_machine_the_engine_lost_clears_the_record() {
    let (dir, client) = daemon();
    // The fake's engine has lost `lost`: it reports it failed, and its `delete` fails with
    // `MachineNotFound`.
    write_marker(dir.path(), "lost");

    let deleted = client.machine_delete("lost", false).unwrap();

    assert_eq!(deleted, MachineDelete::Deleted);
    assert!(!common::marker(dir.path(), "lost").exists());
}

#[test]
fn delete_refuses_a_machine_not_known_to_be_off() {
    let (dir, client) = daemon();
    // The fake cannot report `ghost`, and reports `halting` stopping: either may still run.
    for name in ["ghost", "halting"] {
        write_marker(dir.path(), name);

        assert!(client.machine_delete(name, false).is_err(), "{name}");
        assert_eq!(read_marker(dir.path(), name), MARKER, "{name}");
        assert!(!common::calls(name).contains(&"delete"), "{name}");
    }
}

#[test]
fn a_failed_delete_keeps_the_record() {
    let (dir, client) = daemon();
    client.machine_start("stubborn", spec()).unwrap();

    assert_eq!(
        error_message(client.machine_delete("stubborn", true)),
        "the engine failed: stubborn"
    );
    // The machine may still exist, so its marker stays for a later delete to find.
    assert_eq!(spec_in(dir.path(), "stubborn"), pinned());
}

#[test]
fn delete_during_a_boot_is_refused() {
    let (dir, client) = daemon();
    let boot = SlowBoot::start(dir.path(), &client);

    // Forced, so the engine is never asked: only the claim can refuse it.
    assert_eq!(
        error_message(client.machine_delete("slow", true)),
        "machine slow is starting"
    );

    let started = boot.finish().unwrap();
    assert_eq!(started, MachineStart::Started(running("slow")));
}

#[test]
fn delete_rejects_invalid_names() {
    let (_dir, client) = daemon();

    let message = error_message(client.machine_delete("../x", false));

    // The text is `stop_rejects_invalid_names`'s to pin; a delete that joined the path before
    // validating the name would answer `not_found`.
    assert!(
        message.starts_with(r#"invalid machine name "../x""#),
        "{message}"
    );
}

#[test]
fn list_is_empty_without_machines() {
    let (_dir, client) = daemon();

    let list = client.machine_list().unwrap();

    assert!(list.is_empty(), "{list:?}");
}

#[test]
fn lists_machines_sorted_by_name() {
    let (_dir, client) = daemon();
    client.machine_start("beta", spec()).unwrap();
    client.machine_start("alpha", spec()).unwrap();

    let list = client.machine_list().unwrap();

    // Each row carries its record's spec, its image pinned.
    let row = |name: &str| MachineStatus {
        status: running(name),
        marker: Some(pinned()),
    };
    assert_eq!(list, vec![row("alpha"), row("beta")]);
}

#[test]
fn list_reports_in_flight_dead_and_unknown_machines() {
    let (dir, client) = daemon();
    // The fake reports `dead` as failed, `frozen` as paused and `ghost` as unknown, and fails to
    // report `flaky`.
    for name in ["dead", "flaky", "frozen", "ghost"] {
        write_marker(dir.path(), name);
    }
    let boot = SlowBoot::start(dir.path(), &client);

    let list = client.machine_list().unwrap();

    let row = |name: &str, state, spec| MachineStatus {
        status: Status {
            name: name.to_string(),
            state,
            pid: None,
        },
        marker: Some(spec),
    };
    // `flaky`'s engine error becomes an `unknown` row, so the other rows still show. Every row
    // carries its record's spec: `slow`'s boot wrote its record before the engine call.
    assert_eq!(
        list,
        vec![
            row("dead", State::Failed, marker_spec()),
            row("flaky", State::Unknown, marker_spec()),
            row("frozen", State::Paused, marker_spec()),
            row("ghost", State::Unknown, marker_spec()),
            row("slow", State::Starting, pinned()),
        ]
    );

    let started = boot.finish().unwrap();
    assert_eq!(started, MachineStart::Started(running("slow")));
}

#[test]
fn list_reports_a_boot_with_no_record_yet() {
    let (dir, client) = daemon();
    let other = Client::new(dir.path().to_path_buf());
    let slow = Spec {
        image: Image::parse("ghcr.io/org/slow:latest").unwrap().into(),
        ..spec()
    };
    let boot = thread::spawn(move || other.machine_start("pinning", slow));
    // The fake holds the image's resolution until the gate opens, and a new machine's record
    // waits for its pin: once `status` finds the boot, it holds its claim with no record.
    let deadline = Instant::now() + Duration::from_secs(5);
    while client.machine_status("pinning").is_err() {
        assert!(Instant::now() < deadline, "the boot never claimed its name");
        thread::sleep(Duration::from_millis(10));
    }

    let list = client.machine_list().unwrap();
    // Opened before the assertions, so a failure leaves no boot held.
    common::SLOW_IMAGE_OPEN.store(true, Ordering::SeqCst);

    assert_eq!(
        list,
        vec![MachineStatus {
            status: Status {
                name: "pinning".to_string(),
                state: State::Starting,
                pid: None,
            },
            marker: None,
        }]
    );

    let started = boot.join().unwrap().unwrap();
    assert_eq!(started, MachineStart::Started(running("pinning")));
}

#[test]
fn a_record_that_does_not_parse_is_still_listed() {
    let (dir, client) = daemon();
    write_marker(dir.path(), "garbled-list");
    fs::write(common::marker(dir.path(), "garbled-list"), "not a record\n").unwrap();

    let list = client.machine_list().unwrap();

    // The engine's status, and no spec: the record has none to give.
    assert_eq!(
        list,
        vec![MachineStatus {
            status: running("garbled-list"),
            marker: None,
        }]
    );
}

#[test]
fn list_skips_foreign_entries() {
    let (dir, client) = daemon();
    // `start` refuses these names, so no machine owns these files.
    let foreign = [".hidden", "bad name", "Alpha"];
    for name in foreign {
        write_marker(dir.path(), name);
    }

    let list = client.machine_list().unwrap();

    assert!(list.is_empty(), "{list:?}");
    for name in foreign {
        assert!(common::marker(dir.path(), name).exists(), "{name}");
    }
}

#[test]
fn resolve_of_an_unknown_machine_fails() {
    let (_dir, client) = daemon();

    assert_eq!(
        error_message(client.machine_resolve("nope")),
        "machine nope not found"
    );
    assert_eq!(
        error_message(client.machine_resolve("a/b")),
        r#"invalid machine name "a/b": use lowercase letters, digits, '_', '.' and '-', starting with a letter or digit"#
    );
}

#[test]
fn resolve_during_a_boot_is_refused() {
    let (dir, client) = daemon();
    let boot = SlowBoot::start(dir.path(), &client);

    assert_eq!(
        error_message(client.machine_resolve("slow")),
        "machine slow is starting"
    );

    let started = boot.finish().unwrap();
    assert_eq!(started, MachineStart::Started(running("slow")));
    client.machine_resolve("slow").unwrap();
}

#[test]
fn resolve_during_a_stop_is_refused() {
    // The stop below never ends, so the teardown gives up on it after 200 ms.
    let (dir, client, daemon) = daemon_with_teardown(Duration::from_millis(200));
    // The fake never answers about `hung`, so the engine hangs on its stop.
    write_marker(dir.path(), "hung");
    let other = Client::new(dir.path().to_path_buf());
    // The stop hangs in the engine. The thread is never joined: it ends when the daemon closes
    // the connection.
    thread::spawn(move || other.machine_stop("hung"));
    // 50 ms in, the stop holds the name.
    thread::sleep(Duration::from_millis(50));

    assert_eq!(
        error_message(client.machine_resolve("hung")),
        "machine hung is stopping"
    );

    // The hung stop keeps the daemon's lock, so `Client::shutdown` would wait 5 minutes for
    // it. The test shuts the daemon down by hand instead, and joins it.
    force_shutdown(dir.path());
    let (result, _) = daemon.join().unwrap();
    result.unwrap();
}

#[test]
fn resolve_during_a_delete_is_refused() {
    // The delete below never ends, so the teardown gives up on it after 200 ms.
    let (dir, client, daemon) = daemon_with_teardown(Duration::from_millis(200));
    write_marker(dir.path(), "hung");
    let other = Client::new(dir.path().to_path_buf());
    // Unforced, so the delete asks the engine for the machine's state, and the fake never
    // answers about `hung`. The thread is never joined: it ends when the daemon closes the
    // connection.
    thread::spawn(move || other.machine_delete("hung", false));
    // 50 ms in, the delete holds the name.
    thread::sleep(Duration::from_millis(50));

    // A delete reads as `deleting` to every other operation; a claim as `stopping` would hide
    // what is happening to the machine.
    assert_eq!(
        error_message(client.machine_resolve("hung")),
        "machine hung is deleting"
    );

    // The hung delete keeps the daemon's lock, as the hung stop above does.
    force_shutdown(dir.path());
    let (result, _) = daemon.join().unwrap();
    result.unwrap();
}

#[test]
fn resolve_needs_no_engine() {
    let (dir, client) = daemon();
    // The fake fails to report `flaky`, so a resolve that asked the engine would fail.
    write_marker(dir.path(), "flaky");

    client.machine_resolve("flaky").unwrap();
}

#[test]
fn a_stopped_machine_refuses_a_session() {
    let (dir, client) = daemon();
    fs::write(common::marker(dir.path(), "alpha"), STOPPED_MARKER).unwrap();

    assert_eq!(
        error_message(client.machine_resolve("alpha")),
        "machine alpha is stopped; run `mchn start alpha`"
    );
}

#[test]
fn records_survive_a_restart() {
    let dir = common::state_dir();
    // Written before the daemon starts: the new daemon learns of `alpha` from the disk alone.
    write_marker(dir.path(), "alpha");
    common::start_daemon(dir.path().to_path_buf());
    let client = Client::new(dir.path().to_path_buf());
    common::wait_for_status(&client).unwrap();

    let list = client.machine_list().unwrap();

    // The row is what counts here; the list tests check its spec.
    let statuses: Vec<Status> = list.into_iter().map(|row| row.status).collect();
    assert_eq!(statuses, vec![running("alpha")]);
    assert_eq!(client.machine_stop("alpha").unwrap(), MachineStop::Stopped);
    assert_eq!(power_in(dir.path(), "alpha"), "off");
}

#[test]
fn shutdown_is_refused_while_machines_run() {
    let (_dir, client) = daemon();
    client.machine_start("alpha", spec()).unwrap();

    let message = error_message(client.shutdown(false));

    assert_eq!(message, "1 running machine(s); pass `--force` to stop them");
    // The daemon stays up, and keeps admitting operations.
    assert!(client.status().is_ok());
    assert_eq!(
        client.machine_status("alpha").unwrap().status,
        running("alpha")
    );
    assert_eq!(
        client.machine_start("beta", spec()).unwrap(),
        MachineStart::Started(running("beta"))
    );
}

#[test]
fn shutdown_is_refused_while_a_boot_is_in_flight() {
    let (dir, client) = daemon();
    let boot = SlowBoot::start(dir.path(), &client);

    assert_eq!(
        error_message(client.shutdown(false)),
        "1 running machine(s); pass `--force` to stop them"
    );

    let started = boot.finish().unwrap();
    assert_eq!(started, MachineStart::Started(running("slow")));
}

#[test]
fn forced_shutdown_tears_machines_down() {
    let (dir, client, daemon) = daemon_with_thread();
    client.machine_start("alpha", spec()).unwrap();
    client.machine_start("beta", spec()).unwrap();

    client.shutdown(true).unwrap();

    let (result, out) = daemon.join().unwrap();
    result.unwrap();
    let out = String::from_utf8(out).unwrap();
    assert!(out.contains("\nstopped machine alpha\n"), "{out}");
    assert!(out.contains("\nstopped machine beta\n"), "{out}");
    assert!(out.ends_with("\nstopped\n"), "{out}");
    assert_eq!(power_in(dir.path(), "alpha"), "off");
    assert_eq!(power_in(dir.path(), "beta"), "off");
}

#[test]
fn forced_shutdown_deletes_an_ephemeral_machine() {
    let (dir, client, daemon) = daemon_with_thread();
    client
        .machine_start("scratch-down", ephemeral(spec()))
        .unwrap();
    client.machine_start("kept-down", spec()).unwrap();

    client.shutdown(true).unwrap();

    let (result, out) = daemon.join().unwrap();
    result.unwrap();
    let out = String::from_utf8(out).unwrap();
    assert!(out.contains("\ndeleted machine scratch-down\n"), "{out}");
    assert!(out.contains("\nstopped machine kept-down\n"), "{out}");
    assert!(!common::marker(dir.path(), "scratch-down").exists());
    assert_eq!(power_in(dir.path(), "kept-down"), "off");
}

#[test]
fn forced_shutdown_skips_a_stopped_machine() {
    let (dir, client, daemon) = daemon_with_thread();
    // Names no other test uses: every test in this binary records into the fake's one log.
    fs::write(common::marker(dir.path(), "idle"), STOPPED_MARKER).unwrap();
    client.machine_start("awake", spec()).unwrap();

    client.shutdown(true).unwrap();

    let (result, out) = daemon.join().unwrap();
    result.unwrap();
    let out = String::from_utf8(out).unwrap();
    assert!(out.contains("\nstopped machine awake\n"), "{out}");
    // A stopped machine runs nothing: the teardown neither asks the engine nor reports it.
    assert!(!out.contains("machine idle"), "{out}");
    assert_eq!(common::calls("idle"), [] as [&str; 0]);
}

#[test]
fn forced_shutdown_reports_a_stubborn_machine() {
    let (dir, client, daemon) = daemon_with_thread();
    client.machine_start("stubborn", spec()).unwrap();

    client.shutdown(true).unwrap();

    // Joining proves the daemon exited, even though one machine refused to stop.
    let (result, out) = daemon.join().unwrap();
    result.unwrap();
    let out = String::from_utf8(out).unwrap();
    assert!(
        out.contains("\nfailed to stop machine stubborn: the engine failed: stubborn\n"),
        "{out}"
    );
    // The machine may still exist, so its marker stays for a later `stop`.
    assert_eq!(spec_in(dir.path(), "stubborn"), pinned());
}

#[test]
fn forced_shutdown_announces_the_daemon_stop() {
    let (dir, client, daemon) = daemon_with_thread();
    // Names no other test uses: every test in this binary records into the fake's one log.
    client.machine_start("delta", spec()).unwrap();
    client.machine_start("epsilon", spec()).unwrap();

    client.shutdown(true).unwrap();

    let (result, _out) = daemon.join().unwrap();
    result.unwrap();
    for name in ["delta", "epsilon"] {
        common::assert_announced(name, "the Moon MCHN daemon is stopping");
        assert_eq!(power_in(dir.path(), name), "off");
    }
}

#[test]
fn forced_shutdown_waits_for_a_boot_in_flight() {
    let (dir, client, daemon) = daemon_with_thread();
    // In flight, the boot holds its claim before the shutdown closes admission.
    let boot = SlowBoot::start(dir.path(), &client);

    // The daemon replies once admission is closed, and then waits for the boot, which stays held
    // until `finish` lets it go.
    force_shutdown(dir.path());

    // The daemon let the boot finish and reply before tearing the machine down.
    let started = boot.finish().unwrap();
    assert_eq!(started, MachineStart::Started(running("slow")));
    let (result, out) = daemon.join().unwrap();
    result.unwrap();
    let out = String::from_utf8(out).unwrap();
    assert!(out.contains("\nstopped machine slow\n"), "{out}");
    assert_eq!(power_in(dir.path(), "slow"), "off");
}

#[test]
fn a_mutation_after_shutdown_is_refused() {
    let (dir, _client, daemon) = daemon_with_thread();
    let socket = dir.path().join("daemon.sock");
    // `a` connects first, so the daemon accepts it before the shutdown ends the accept loop.
    let mut a = UnixStream::connect(&socket).unwrap();
    let mut b = UnixStream::connect(&socket).unwrap();

    let shutdown = Request::Shutdown { force: true };
    writeln!(b, "{}", serde_json::to_string(&shutdown).unwrap()).unwrap();
    let mut reply = String::new();
    BufReader::new(&b).read_line(&mut reply).unwrap();
    assert_eq!(reply, "{\"done\":null}\n");

    // The daemon waits for `a`'s request before tearing down, and refuses it.
    let start = Request::MachineStart {
        name: "alpha".to_string(),
        spec: spec(),
    };
    writeln!(a, "{}", serde_json::to_string(&start).unwrap()).unwrap();
    let mut reply = String::new();
    BufReader::new(&a).read_line(&mut reply).unwrap();
    assert_eq!(
        reply,
        "{\"error\":{\"message\":\"the daemon is stopping\"}}\n"
    );

    let (result, _) = daemon.join().unwrap();
    result.unwrap();
    assert!(!common::marker(dir.path(), "alpha").exists());
}

#[test]
fn an_unforced_shutdown_reads_no_record_again() {
    let (dir, _client, daemon) = daemon_with_thread();
    let socket = dir.path().join("daemon.sock");
    // `held` connects first, so the daemon accepts it before the shutdown ends the accept loop,
    // and waits for its request before tearing down.
    let mut held = UnixStream::connect(&socket).unwrap();
    let mut asking = UnixStream::connect(&socket).unwrap();

    // Accepted: the request counted the records, and found no machine.
    let shutdown = Request::Shutdown { force: false };
    writeln!(asking, "{}", serde_json::to_string(&shutdown).unwrap()).unwrap();
    let mut reply = String::new();
    BufReader::new(&asking).read_line(&mut reply).unwrap();
    assert_eq!(reply, "{\"done\":null}\n");

    // With their directory gone, a teardown that looked for the records again would log
    // `failed to list machines`.
    fs::remove_dir(dir.path().join("machines")).unwrap();

    // `held` sends its request, and the teardown goes on.
    let status = Request::Status {};
    writeln!(held, "{}", serde_json::to_string(&status).unwrap()).unwrap();
    let mut reply = String::new();
    BufReader::new(&held).read_line(&mut reply).unwrap();

    let (result, out) = daemon.join().unwrap();
    result.unwrap();
    let out = String::from_utf8(out).unwrap();
    assert!(!out.contains("failed to list machines"), "{out}");
    assert!(out.ends_with("\nstopped\n"), "{out}");
}

#[test]
fn a_client_that_never_reads_its_reply_does_not_block_shutdown() {
    let (dir, client, daemon) = daemon_with_thread();
    // The name is invalid, and the error message echoes it, so the reply is about 60 KB. A
    // reply larger than the socket's send buffer stalls the daemon's write until the client
    // reads, and this client never does. The buffer is 8 KiB for unix sockets on macOS. On
    // Linux it is larger, so the reply fits and the test passes without exercising the stall.
    let request = Request::MachineStart {
        name: "A".repeat(60_000),
        spec: spec(),
    };

    // `stream` stays open until the test returns, and nothing ever reads from it.
    let mut stream = UnixStream::connect(dir.path().join("daemon.sock")).unwrap();
    writeln!(stream, "{}", serde_json::to_string(&request).unwrap()).unwrap();

    // A forced shutdown waits up to 5 minutes for the daemon to exit, well past the daemon's
    // 5-second reply deadline.
    client.shutdown(true).unwrap();

    // Joining proves the daemon exited: the teardown got past the stalled reply.
    let (result, out) = daemon.join().unwrap();
    result.unwrap();
    let out = String::from_utf8(out).unwrap();
    assert!(out.ends_with("\nstopped\n"), "{out}");
    assert!(matches!(client.status(), Err(Error::DaemonNotRunning)));
}

#[test]
fn a_hung_engine_call_does_not_block_shutdown() {
    let (dir, client, daemon) = daemon_with_teardown(Duration::from_millis(200));
    client.machine_start("alpha", spec()).unwrap();
    // The fake never answers about `hung`, so the engine hangs on any call for this machine.
    write_marker(dir.path(), "hung");
    let other = Client::new(dir.path().to_path_buf());
    // The request hangs in the engine. The thread is never joined: it ends when the daemon
    // closes the connection.
    thread::spawn(move || other.machine_status("hung"));
    // 50 ms in, the request is in flight before the shutdown closes admission.
    thread::sleep(Duration::from_millis(50));

    force_shutdown(dir.path());

    // Joining proves the daemon exited, although two threads are still stuck in the engine: the
    // request's and the stop's.
    let (result, out) = daemon.join().unwrap();
    result.unwrap();
    let out = String::from_utf8(out).unwrap();
    assert!(
        out.contains("\ngave up waiting for 1 request(s) after 200ms\n"),
        "{out}"
    );
    assert!(out.contains("\nstopped machine alpha\n"), "{out}");
    assert!(
        out.contains("\nfailed to stop machine hung: machine hung is stopping\n"),
        "{out}"
    );
    assert!(out.ends_with("\nstopped\n"), "{out}");
    assert_eq!(power_in(dir.path(), "alpha"), "off");
    // The stop is still running, so the marker stays for the next daemon.
    assert_eq!(read_marker(dir.path(), "hung"), MARKER);
    assert!(matches!(client.status(), Err(Error::DaemonNotRunning)));
}

#[test]
fn a_hung_boot_keeps_its_record_at_shutdown() {
    let (dir, _client, daemon) = daemon_with_teardown(Duration::from_millis(200));
    let other = Client::new(dir.path().to_path_buf());
    // The fake's boot of `hung` hangs after the daemon has claimed the name and written the
    // marker. The thread is never joined, as above.
    thread::spawn(move || other.machine_start("hung", spec()));
    // 50 ms in, the boot is claimed before the shutdown closes admission.
    thread::sleep(Duration::from_millis(50));

    force_shutdown(dir.path());

    let (result, out) = daemon.join().unwrap();
    result.unwrap();
    let out = String::from_utf8(out).unwrap();
    assert!(
        out.contains("\ngave up waiting for 1 request(s) after 200ms\n"),
        "{out}"
    );
    assert!(
        out.contains("\nfailed to stop machine hung: machine hung is starting\n"),
        "{out}"
    );
    assert!(out.ends_with("\nstopped\n"), "{out}");
    // The boot may still finish, so the marker stays for the next daemon.
    assert_eq!(spec_in(dir.path(), "hung"), pinned());
}

#[test]
fn a_restart_stuck_at_shutdown_is_reported() {
    let (dir, _client, daemon) = daemon_with_teardown(Duration::from_millis(200));
    // The fake's `update` never returns for `dormant-stalled`, so its restart holds the name
    // while the record still says `off`. The thread is never joined, as above.
    fs::write(
        common::marker(dir.path(), "dormant-stalled"),
        STOPPED_MARKER,
    )
    .unwrap();
    let other = Client::new(dir.path().to_path_buf());
    thread::spawn(move || other.machine_start("dormant-stalled", spec()));
    // 50 ms in, the restart is claimed before the shutdown closes admission.
    thread::sleep(Duration::from_millis(50));

    force_shutdown(dir.path());

    let (result, out) = daemon.join().unwrap();
    result.unwrap();
    let out = String::from_utf8(out).unwrap();
    // The restart may still boot the machine, so the teardown names it.
    assert!(
        out.contains(
            "\nfailed to stop machine dormant-stalled: machine dormant-stalled is starting\n"
        ),
        "{out}"
    );
}

#[test]
fn an_abandoned_stop_keeps_the_daemon_lock() {
    let (dir, _client, daemon) = daemon_with_teardown(Duration::from_millis(200));
    // The fake never answers about `hung`, so the teardown's stop of it hangs, and the daemon
    // gives up on it after 200 ms.
    write_marker(dir.path(), "hung");

    force_shutdown(dir.path());

    let (result, out) = daemon.join().unwrap();
    result.unwrap();
    let out = String::from_utf8(out).unwrap();
    assert!(
        out.contains("\nfailed to stop machine hung: machine hung is stopping\n"),
        "{out}"
    );
    // The stop still runs, and may yet remove the marker, so the directory must stay locked:
    // a second daemon fails at once, before it writes anything. Were the lock free, that
    // daemon would serve, and this join would never return.
    let (result, out) = common::start_daemon(dir.path().to_path_buf())
        .join()
        .unwrap();
    assert!(
        matches!(result, Err(Error::DaemonAlreadyRunning)),
        "{result:?}"
    );
    assert_eq!(String::from_utf8(out).unwrap(), "");
}

#[test]
fn an_abandoned_boot_keeps_the_daemon_lock() {
    let (dir, _client, daemon) = daemon_with_teardown(Duration::from_millis(200));
    let other = Client::new(dir.path().to_path_buf());
    // The fake's boot of `hung` never returns. The thread is never joined, as in
    // `a_hung_boot_keeps_its_record_at_shutdown`.
    thread::spawn(move || other.machine_start("hung", spec()));
    // 50 ms in, the boot is claimed before the shutdown closes admission.
    thread::sleep(Duration::from_millis(50));

    force_shutdown(dir.path());

    let (result, out) = daemon.join().unwrap();
    result.unwrap();
    let out = String::from_utf8(out).unwrap();
    assert!(
        out.contains("\nfailed to stop machine hung: machine hung is starting\n"),
        "{out}"
    );
    // The boot still runs, and may yet remove the marker, so the directory must stay locked,
    // as in `an_abandoned_stop_keeps_the_daemon_lock`.
    let (result, out) = common::start_daemon(dir.path().to_path_buf())
        .join()
        .unwrap();
    assert!(
        matches!(result, Err(Error::DaemonAlreadyRunning)),
        "{result:?}"
    );
    assert_eq!(String::from_utf8(out).unwrap(), "");
}

#[test]
fn a_teardown_bound_too_large_to_add_still_stops_the_machines() {
    // `Duration::MAX` past the current time does not fit an `Instant`, so the teardown must
    // saturate its deadline to get through.
    let (dir, client, daemon) = daemon_with_teardown(Duration::MAX);
    client.machine_start("alpha", spec()).unwrap();

    client.shutdown(true).unwrap();

    // Joining fails if the daemon's thread panicked.
    let (result, out) = daemon.join().unwrap();
    result.unwrap();
    let out = String::from_utf8(out).unwrap();
    assert!(out.contains("\nstopped machine alpha\n"), "{out}");
    assert!(out.ends_with("\nstopped\n"), "{out}");
    assert_eq!(power_in(dir.path(), "alpha"), "off");
}

/// Sends a forced shutdown request by hand, and returns once the daemon has acknowledged it.
///
/// `Client::shutdown` would go on to wait for the daemon's lock, for up to 5 minutes. A start
/// or a stop the daemon abandoned at the teardown keeps that lock while it runs, an hour for
/// the fake's `hung`, so the client would wait out its timeout and fail.
fn force_shutdown(dir: &Path) {
    let mut stream = UnixStream::connect(dir.join("daemon.sock")).unwrap();
    let shutdown = Request::Shutdown { force: true };
    writeln!(stream, "{}", serde_json::to_string(&shutdown).unwrap()).unwrap();
    let mut reply = String::new();
    BufReader::new(&stream).read_line(&mut reply).unwrap();
    assert_eq!(reply, "{\"done\":null}\n");
}

/// The spec the tests start machines with.
fn spec() -> Spec {
    Spec {
        image: Image::parse("ghcr.io/org/name:latest").unwrap().into(),
        resources: Resources {
            cpus: Some(2),
            ..Resources::default()
        },
        ..Spec::default()
    }
}

/// What the marker of a machine started with `spec()` holds: `spec()`, its image pinned to the
/// fake engine's digest.
fn pinned() -> Spec {
    pin(spec(), &format!("sha256:{}", "f".repeat(64)))
}

/// `spec` for an ephemeral machine, as `mchn start --ephemeral` sends it.
fn ephemeral(spec: Spec) -> Spec {
    Spec {
        ephemeral: true,
        ..spec
    }
}

/// The spec `MARKER` holds under `[spec]`.
fn marker_spec() -> Spec {
    let mut marker: toml::Table = MARKER.parse().unwrap();
    marker.remove("spec").unwrap().try_into().unwrap()
}

/// `spec` with its image chosen, as `mchn start --image` sends it.
fn chosen(spec: Spec) -> Spec {
    Spec {
        image: ImageSpec {
            chosen: true,
            ..spec.image
        },
        ..spec
    }
}

/// `spec` with its image pinned to `digest`.
fn pin(spec: Spec, digest: &str) -> Spec {
    Spec {
        image: ImageSpec {
            digest: Some(Digest::parse(digest).unwrap()),
            ..spec.image
        },
        ..spec
    }
}

/// A writable mount of `source` at `target`.
fn mount(source: &str, target: &str) -> Mount {
    Mount {
        source: source.to_string(),
        target: target.to_string(),
        read_only: false,
    }
}

/// The status the fake engine reports for a machine it booted.
fn running(name: &str) -> Status {
    Status {
        name: name.to_string(),
        state: State::Running,
        pid: Some(1),
    }
}

/// A boot of `slow` that the fake holds in flight until the test lets it go: its token is the
/// one in the boot's record, which the daemon writes under its claim, right before the engine
/// call. Dropping the boot lets it go too, so a failed assertion leaves no boot held, and the
/// daemon's shutdown does not wait for it.
struct SlowBoot {
    token: String,
    /// The client's thread, when the test started the boot itself.
    thread: Option<thread::JoinHandle<Result<MachineStart>>>,
}

impl SlowBoot {
    /// Starts `slow` on a thread of its own, and returns once its boot is in flight.
    fn start(dir: &Path, client: &Client) -> Self {
        let other = Client::new(dir.to_path_buf());
        let thread = thread::spawn(move || other.machine_start("slow", spec()));
        let mut boot = Self::seen(dir, client);
        boot.thread = Some(thread);
        boot
    }

    /// Returns once a boot of `slow`, which another client started, is in flight: the daemon
    /// holds its name and has written its record. A `status` that finds the record proves it.
    fn seen(dir: &Path, client: &Client) -> Self {
        let deadline = Instant::now() + Duration::from_secs(5);
        while !matches!(client.machine_status("slow"), Ok(report) if report.marker.is_some()) {
            assert!(Instant::now() < deadline, "the boot never wrote its record");
            thread::sleep(Duration::from_millis(10));
        }
        Self {
            token: common::token_in(dir, "slow"),
            thread: None,
        }
    }

    /// Lets the boot go.
    fn release(&self) {
        common::release_boot(&self.token);
    }

    /// Lets the boot go, and returns what the client that started it received.
    fn finish(mut self) -> Result<MachineStart> {
        self.release();
        self.thread.take().unwrap().join().unwrap()
    }
}

impl Drop for SlowBoot {
    fn drop(&mut self) {
        self.release();
    }
}

/// Writes the marker of `name` by hand, as an earlier daemon would have left it.
fn write_marker(dir: &Path, name: &str) {
    fs::create_dir_all(dir.join("machines")).unwrap();
    fs::write(common::marker(dir, name), MARKER).unwrap();
}

/// What the marker of a machine booted with `spec` holds, written by hand: `power = "on"`, a
/// fixed token in `[egress]`, then `spec` under `[spec]`.
fn marker_text(spec: &Spec) -> String {
    let mut egress = toml::Table::new();
    egress.insert("token".to_string(), "0123456789abcdef".repeat(4).into());
    let mut marker = toml::Table::new();
    marker.insert("power".to_string(), "on".into());
    marker.insert("egress".to_string(), egress.into());
    marker.insert(
        "spec".to_string(),
        toml::Table::try_from(spec).unwrap().into(),
    );
    toml::to_string_pretty(&marker).unwrap()
}

/// Reads the marker of `name`, which must exist.
fn read_marker(dir: &Path, name: &str) -> String {
    let marker = common::marker(dir, name);
    assert!(marker.exists(), "machine {name} has no record");
    fs::read_to_string(marker).unwrap()
}

/// The `power` of the marker of `name`, as written: `on` or `off`.
fn power_in(dir: &Path, name: &str) -> String {
    let marker: toml::Table = read_marker(dir, name).parse().unwrap();
    marker["power"].as_str().unwrap().to_string()
}

/// The spec in the marker of `name`: its `[spec]` table, read as a `Spec`.
fn spec_in(dir: &Path, name: &str) -> Spec {
    let mut marker: toml::Table = read_marker(dir, name).parse().unwrap();
    marker.remove("spec").unwrap().try_into().unwrap()
}

/// Returns the message of the error the daemon replied with.
fn error_message<T: Debug>(result: Result<T>) -> String {
    match result {
        Err(Error::DaemonRequest { message }) => message,
        other => panic!("expected an error reply, got {other:?}"),
    }
}
