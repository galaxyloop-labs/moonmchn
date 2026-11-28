//! End-to-end tests for the daemon's egress decider: a gateway's question over TCP, answered from
//! the lists of the machine whose token it carries.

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

use moonmchn::config::{Egress, Pattern};
use moonmchn::daemon::client::Client;
use moonmchn::machine::Spec;
use std::fs;
use std::io::{Read, Write};
use std::net::{Ipv4Addr, SocketAddr, SocketAddrV4, TcpListener, TcpStream};
use std::path::Path;
use std::time::Duration;

mod common;
use common::{DaemonThread, daemon, daemon_in, daemon_with_thread};

/// A marker as an earlier daemon left it: the token `0123456789abcdef` four times in its
/// `[egress]` table, above a spec whose image is pinned and whose `allow` is `["*"]`.
const MARKER: &str = r#"[egress]
token = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

[spec.image]
name = "ghcr.io/org/name:latest"
digest = "sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"

[spec.resources]
cpus = 1

[spec.egress]
allow = ["*"]
"#;

#[test]
fn an_unlisted_host_is_denied() {
    let (dir, client) = daemon();
    client
        .machine_start("alpha", spec_with(&["localhost", "127.0.0.1"], &[]))
        .unwrap();
    let token = common::token_in(dir.path(), "alpha");
    let decider = decider(dir.path());

    let unlisted = request(&token, "192.0.2.1:443", &hello("other.invalid"));
    assert_eq!(ask(decider, &unlisted), b'n');
    // A forged claim: `localhost` is allowed, and resolves to another address.
    let forged = request(&token, "192.0.2.1:443", &hello("localhost"));
    assert_eq!(ask(decider, &forged), b'n');
}

#[test]
fn a_loopback_destination_is_denied() {
    let (dir, client) = daemon();
    client
        .machine_start("beta", spec_with(&["localhost"], &[]))
        .unwrap();
    let token = common::token_in(dir.path(), "beta");

    let flow = request(&token, "127.0.0.1:443", &hello("localhost"));
    assert_eq!(ask(decider(dir.path()), &flow), b'n');
}

#[test]
fn an_empty_list_denies_and_logs() {
    let (dir, client, daemon) = daemon_with_thread();
    client.machine_start("gamma", spec_with(&[], &[])).unwrap();
    let token = common::token_in(dir.path(), "gamma");
    let decider = decider(dir.path());

    let loopback = request(&token, "127.0.0.1:443", &hello("localhost"));
    assert_eq!(ask(decider, &loopback), b'n');
    // A flow that sends nothing first.
    let silent = request(&token, "192.0.2.1:443", &[]);
    assert_eq!(ask(decider, &silent), b'n');

    let out = shut_down(&client, daemon);
    // Step 1 turns loopback away before any list is asked.
    assert_denied(&out, "gamma", "127.0.0.1:443", "loopback");
    assert_denied(&out, "gamma", "192.0.2.1:443", "no list allows it");
}

#[test]
fn the_guest_link_is_denied() {
    let (dir, client, daemon) = daemon_with_thread();
    client
        .machine_start("alpha", spec_with(&["*"], &[]))
        .unwrap();
    let token = common::token_in(dir.path(), "alpha");

    // The fake gateway's link, under a bare `*`.
    let flow = request(&token, "198.51.100.1:8000", &[]);
    assert_eq!(ask(decider(dir.path()), &flow), b'n');

    let out = shut_down(&client, daemon);
    assert_denied(&out, "alpha", "198.51.100.1:8000", "guest link");
}

#[test]
fn a_listed_address_is_denied_under_a_wildcard() {
    let (dir, client, daemon) = daemon_with_thread();
    client
        .machine_start("delta", spec_with(&["*"], &["192.0.2.1"]))
        .unwrap();
    let token = common::token_in(dir.path(), "delta");
    let decider = decider(dir.path());

    let listed = request(&token, "192.0.2.1:443", &hello("other.invalid"));
    assert_eq!(ask(decider, &listed), b'n');
    // A deny of addresses alone turns away no other flow without a name.
    let elsewhere = request(&token, "203.0.113.9:443", &hello("other.invalid"));
    assert_eq!(ask(decider, &elsewhere), b'y');

    let out = shut_down(&client, daemon);
    assert_denied(&out, "delta", "192.0.2.1:443", "listed in deny");
}

#[test]
fn a_wrong_token_is_denied() {
    let (dir, client) = daemon();
    // Lists that let the flow through, so the token alone can turn it away.
    client
        .machine_start("alpha", spec_with(&["*"], &[]))
        .unwrap();

    let flow = request(&"0".repeat(64), "192.0.2.1:443", &hello("other.invalid"));
    assert_eq!(ask(decider(dir.path()), &flow), b'n');
}

#[test]
fn a_stopped_machine_no_longer_answers() {
    let (dir, client) = daemon();
    client
        .machine_start("alpha", spec_with(&["*"], &[]))
        .unwrap();
    let token = common::token_in(dir.path(), "alpha");
    let flow = request(&token, "192.0.2.1:443", &hello("other.invalid"));
    let decider = decider(dir.path());
    assert_eq!(ask(decider, &flow), b'y');

    client.machine_stop("alpha").unwrap();
    assert_eq!(ask(decider, &flow), b'n');

    // Nor does a machine whose boot failed: the fake engine fails `boom`'s.
    assert!(
        client
            .machine_start("boom", spec_with(&["*"], &[]))
            .is_err()
    );
    let flow = request(
        &common::bindings("boom")[0].token,
        "192.0.2.1:443",
        &hello("other.invalid"),
    );
    assert_eq!(ask(decider, &flow), b'n');
}

#[test]
fn a_daemon_restart_answers_for_a_machine_started_before() {
    let dir = common::state_dir();
    let port = earlier_daemon(dir.path(), MARKER);

    let (dir, _client) = daemon_in(dir);

    // The port the earlier daemon persisted, which the machine's gateway still dials.
    assert_eq!(decider(dir.path()).port(), port);
    // The marker's token, and its `allow = ["*"]`.
    let flow = request(
        &"0123456789abcdef".repeat(4),
        "192.0.2.1:443",
        &hello("other.invalid"),
    );
    assert_eq!(ask(decider(dir.path()), &flow), b'y');
}

#[test]
fn an_unreadable_marker_denies_its_token() {
    let dir = common::state_dir();
    let token = "0123456789abcdef".repeat(4);
    earlier_daemon(dir.path(), &MARKER.replace(&token, "short"));

    let (dir, _client) = daemon_in(dir);

    let flow = request(&token, "192.0.2.1:443", &hello("other.invalid"));
    assert_eq!(ask(decider(dir.path()), &flow), b'n');
    assert!(common::marker(dir.path(), "alpha").exists());
}

#[test]
fn a_guest_cannot_grow_the_log_past_its_budget() {
    let (dir, client, daemon) = daemon_with_thread();
    client.machine_start("theta", spec_with(&[], &[])).unwrap();
    let token = common::token_in(dir.path(), "theta");
    let decider = decider(dir.path());

    // Each flow goes to an address of its own: a budget kept per destination would log every
    // one of them.
    for i in 1..=100 {
        let destination = format!("192.0.2.{i}:443");
        let flow = request(&token, &destination, &[]);

        assert_eq!(ask(decider, &flow), b'n');
    }

    let out = shut_down(&client, daemon);
    assert_denied(&out, "theta", "192.0.2.1:443", "no list allows it");

    // The budget's size is the decider's unit tests' to pin; here, the flood only has to log
    // fewer lines than it sent flows.
    let count = out
        .lines()
        .filter(|line| line.contains("theta") && line.contains("no list allows it"))
        .count();

    assert!(count < 100, "{count} lines deny theta's flows\n{out}");
}

/// A flow whose address alone denies it — an IP literal in `deny` — must be denied without
/// looking up the name its opening bytes claim: no verdict may wait on a lookup its own lists
/// never needed.
///
/// Until 2026-11-28 `handle_flow` resolved the claimed name before it judged, so a verdict
/// the lists settled alone still waited out the lookup, up to `LOOKUP_TIMEOUT`, the flow
/// pending at the gateway the whole while. (The escape suite's H01 probe, which prompted
/// the change, first read that wait as a boundary crossing — it mistook OpenSSL 3.5's verify
/// line, printed even for a handshake that read zero bytes, for a completed handshake; the
/// wall held, and the latency was the cost.) The lookup leaves a trace — the unbound-name
/// line — so the assertion needs no clock: an address-settled verdict leaves none. Fails
/// while the verdict waits on the lookup; passes when the decider judges the address first.
#[test]
fn an_ip_literal_deny_ignores_the_claimed_name() {
    let (dir, client, daemon) = daemon_with_thread();
    client
        .machine_start("omega", spec_with(&["*"], &["203.0.113.7"]))
        .unwrap();
    let token = common::token_in(dir.path(), "omega");
    let decider = decider(dir.path());

    let flow = request(&token, "203.0.113.7:443", &hello("window.invalid"));
    assert_eq!(ask(decider, &flow), b'n');

    let out = shut_down(&client, daemon);
    assert_denied(&out, "omega", "203.0.113.7:443", "listed in deny");
    assert!(
        !out.contains("window.invalid"),
        "the verdict waited on the claimed name's lookup:
{out}"
    );
}

/// The built-in deny — the cloud metadata address among them — holds under every list, so its
/// verdict depends on the address alone and must never wait for the claimed name. A slow or
/// hostile name in the SNI would otherwise hold the verdict open for `LOOKUP_TIMEOUT`, the
/// flow pending at the gateway the whole while.
#[test]
fn a_built_in_deny_ignores_the_claimed_name() {
    let (dir, client, daemon) = daemon_with_thread();
    client
        .machine_start("sigma", spec_with(&["*"], &[]))
        .unwrap();
    let token = common::token_in(dir.path(), "sigma");
    let decider = decider(dir.path());

    let flow = request(&token, "169.254.169.254:80", &hello("window.invalid"));
    assert_eq!(ask(decider, &flow), b'n');

    let out = shut_down(&client, daemon);
    assert_denied(&out, "sigma", "169.254.169.254:80", "built-in deny");
    assert!(
        !out.contains("window.invalid"),
        "the verdict waited on the claimed name's lookup:
{out}"
    );
}

/// A loopback destination is denied in the decider's first step, whatever the lists say, so
/// its verdict needs no name: the claimed name must not hold it up.
#[test]
fn a_loopback_deny_ignores_the_claimed_name() {
    let (dir, client, daemon) = daemon_with_thread();
    client
        .machine_start("upsilon", spec_with(&["localhost", "127.0.0.1"], &[]))
        .unwrap();
    let token = common::token_in(dir.path(), "upsilon");
    let decider = decider(dir.path());

    let flow = request(&token, "127.0.0.1:443", &hello("window.invalid"));
    assert_eq!(ask(decider, &flow), b'n');

    let out = shut_down(&client, daemon);
    assert_denied(&out, "upsilon", "127.0.0.1:443", "loopback");
    assert!(
        !out.contains("window.invalid"),
        "the verdict waited on the claimed name's lookup:
{out}"
    );
}

/// An address that `allow` lists as an IP literal admits its flow without a name, so that
/// verdict waits for no lookup either: an honest connection should not spend its first
/// round trip waiting on a name it never needed.
#[test]
fn an_address_allowed_flow_ignores_the_claimed_name() {
    let (dir, client, daemon) = daemon_with_thread();
    client
        .machine_start("tau", spec_with(&["203.0.113.9"], &[]))
        .unwrap();
    let token = common::token_in(dir.path(), "tau");
    let decider = decider(dir.path());

    let flow = request(&token, "203.0.113.9:443", &hello("window.invalid"));
    assert_eq!(ask(decider, &flow), b'y');

    let out = shut_down(&client, daemon);
    assert!(
        !out.contains("window.invalid"),
        "the verdict waited on the claimed name's lookup:
{out}"
    );
}

/// A flow whose opening bytes claim a name that an entry of `deny` matches must be denied
/// without binding the claim: the deny holds on the claim alone, fail-closed, wherever the
/// name resolves.
///
/// A hostname in `deny` waited for the claim's lookup before it judged — the one deny whose
/// verdict its own entry settles without a lookup, for a claim the entry matches is denied
/// wherever it resolves, and the binding decided nothing. A deny may trust the claim, for a
/// lie costs the guest its own flow alone; an allow may not, as
/// `an_allow_admits_no_claim_before_it_binds` pins. The claim never resolves —
/// `window.invalid`, the TLD reserved to never answer — so the deny holds before the binding
/// or never: the lookup's trace, the unbound-name line, must stay absent. Fails while the
/// deny waits for the binding; passes when the decider judges the claim.
#[test]
fn a_hostname_deny_holds_before_the_claim_binds() {
    let (dir, client, daemon) = daemon_with_thread();
    client
        .machine_start("chi", spec_with(&["*"], &["window.invalid"]))
        .unwrap();
    let token = common::token_in(dir.path(), "chi");
    let decider = decider(dir.path());

    let flow = request(&token, "203.0.113.7:443", &hello("window.invalid"));
    assert_eq!(ask(decider, &flow), b'n');

    let out = shut_down(&client, daemon);
    // The deny names the URL the guest asked for, bound or not.
    assert_denied(
        &out,
        "chi",
        "https://window.invalid (203.0.113.7:443)",
        "listed in deny",
    );
    assert!(
        !out.contains("does not resolve to"),
        "the verdict waited on the claimed name's lookup:
{out}"
    );
}

/// The fail-closed edge: a claim that names a denied host denies the flow before `allow` is
/// read, as a bound name would — every deny holds before any allow. The address is listed in
/// `allow` as an IP literal, which alone would admit the flow once no hostname in `deny`
/// could turn it away; under a deny that judges the claim, the flow never gets that far. The
/// flow is allowed today; fails while the deny waits for the binding, passes when the
/// decider judges the claim.
#[test]
fn a_denied_claim_precedes_an_allow_on_the_address() {
    let (dir, client, daemon) = daemon_with_thread();
    client
        .machine_start("psi", spec_with(&["203.0.113.9"], &["window.invalid"]))
        .unwrap();
    let token = common::token_in(dir.path(), "psi");
    let decider = decider(dir.path());

    let flow = request(&token, "203.0.113.9:443", &hello("window.invalid"));
    assert_eq!(ask(decider, &flow), b'n');

    let out = shut_down(&client, daemon);
    assert_denied(
        &out,
        "psi",
        "https://window.invalid (203.0.113.9:443)",
        "listed in deny",
    );
}

/// The other side of the asymmetry: an allow admits only a bound name, never the claim alone
/// — a deny may trust the claim, fail-closed; an allow may not, or a lying one would open the
/// wall. `allowed.invalid` never resolves, so the lookup runs and logs its unbound-name line,
/// and the flow is judged by its address, which no list admits. Passes today, and must keep
/// passing under a deny that judges the claim.
#[test]
fn an_allow_admits_no_claim_before_it_binds() {
    let (dir, client, daemon) = daemon_with_thread();
    client
        .machine_start("phi", spec_with(&["allowed.invalid"], &[]))
        .unwrap();
    let token = common::token_in(dir.path(), "phi");
    let decider = decider(dir.path());

    let flow = request(&token, "203.0.113.9:443", &hello("allowed.invalid"));
    assert_eq!(ask(decider, &flow), b'n');

    let out = shut_down(&client, daemon);
    assert_denied(&out, "phi", "203.0.113.9:443", "no list allows it");
    assert!(
        out.contains("allowed.invalid does not resolve to 203.0.113.9"),
        "the allow skipped the claimed name's binding:
{out}"
    );
}

/// The decider's address for the daemon in `dir`: the loopback, at the port in `egress/port`.
fn decider(dir: &Path) -> SocketAddr {
    SocketAddr::from((Ipv4Addr::LOCALHOST, common::egress_port(dir)))
}

/// Asks the decider at `address` about one flow, as a gateway does: sends `bytes`, then reads
/// the byte of the answer, within 5 seconds.
fn ask(address: SocketAddr, bytes: &[u8]) -> u8 {
    let mut stream = TcpStream::connect(address).unwrap();
    stream.write_all(bytes).unwrap();
    stream
        .set_read_timeout(Some(Duration::from_secs(5)))
        .unwrap();

    let mut answer = [0];
    stream.read_exact(&mut answer).unwrap();
    answer[0]
}

/// A flow's request as `common::FakeGateway` reads one: `token`, its 64 hex digits decoded,
/// the address and port of `destination`, then the length of `opening` and `opening` itself.
fn request(token: &str, destination: &str, opening: &[u8]) -> Vec<u8> {
    let destination: SocketAddrV4 = destination.parse().unwrap();
    let mut bytes: Vec<u8> = (0..token.len())
        .step_by(2)
        .map(|at| u8::from_str_radix(&token[at..at + 2], 16).unwrap())
        .collect();
    bytes.extend(destination.ip().octets());
    bytes.extend(destination.port().to_be_bytes());
    bytes.push(u8::try_from(opening.len()).unwrap());
    bytes.extend(opening);
    bytes
}

/// A TLS `ClientHello` whose SNI is `name`, in one record, with no more than rustls asks of a
/// hello: one cipher suite, null compression, and a `signature_algorithms` extension.
fn hello(name: &str) -> Vec<u8> {
    let name = name.as_bytes();
    let name_len = u16::try_from(name.len()).unwrap();

    // TLS 1.2, a zero random, no session id, TLS_AES_128_GCM_SHA256, null compression.
    let mut body = vec![0x03, 0x03];
    body.extend([0; 32]);
    body.extend([0x00, 0x00, 0x02, 0x13, 0x01, 0x01, 0x00]);
    // The extensions: `server_name` holding one host name, then `signature_algorithms` holding
    // ed25519.
    body.extend((name_len + 17).to_be_bytes());
    body.extend([0x00, 0x00]);
    body.extend((name_len + 5).to_be_bytes());
    body.extend((name_len + 3).to_be_bytes());
    body.push(0x00);
    body.extend(name_len.to_be_bytes());
    body.extend(name);
    body.extend([0x00, 0x0d, 0x00, 0x04, 0x00, 0x02, 0x08, 0x07]);

    // A handshake record holding the hello, whose length takes 3 bytes.
    let body_len = u16::try_from(body.len()).unwrap();
    let mut record = vec![0x16, 0x03, 0x01];
    record.extend((body_len + 4).to_be_bytes());
    record.extend([0x01, 0x00]);
    record.extend(body_len.to_be_bytes());
    record.extend(body);
    record
}

/// A spec from `Spec::default()` whose `[egress]` lists are `allow` and `deny`.
fn spec_with(allow: &[&str], deny: &[&str]) -> Spec {
    let parse = |entries: &[&str]| -> Vec<Pattern> {
        entries
            .iter()
            .map(|entry| Pattern::parse(entry).unwrap())
            .collect()
    };

    Spec {
        egress: Egress {
            allow: parse(allow),
            deny: parse(deny),
        },
        ..Spec::default()
    }
}

/// Shuts the daemon down, waits for its thread, and returns everything it wrote.
fn shut_down(client: &Client, daemon: DaemonThread) -> String {
    client.shutdown(true).unwrap();
    let (result, out) = daemon.join().unwrap();
    result.unwrap();
    String::from_utf8(out).unwrap()
}

/// Asserts that the daemon's output names the deny of a flow from `machine` to `destination`,
/// and its reason. The line's wording is the decider's unit tests' to pin.
fn assert_denied(out: &str, machine: &str, destination: &str, reason: &str) {
    assert!(
        out.lines().any(|line| [machine, destination, reason]
            .iter()
            .all(|word| line.contains(word))),
        "{out}"
    );
}

/// Leaves `dir` as an earlier daemon would have: `marker` as the marker of `alpha`, and in
/// `egress/port` a port no listener holds now. Returns that port.
fn earlier_daemon(dir: &Path, marker: &str) -> u16 {
    fs::create_dir_all(dir.join("machines")).unwrap();
    fs::write(common::marker(dir, "alpha"), marker).unwrap();

    // A port the system handed out a moment ago, free again once its listener drops.
    let port = TcpListener::bind((Ipv4Addr::LOCALHOST, 0))
        .unwrap()
        .local_addr()
        .unwrap()
        .port();
    fs::create_dir_all(dir.join("egress")).unwrap();
    fs::write(dir.join("egress").join("port"), format!("{port}\n")).unwrap();
    port
}
