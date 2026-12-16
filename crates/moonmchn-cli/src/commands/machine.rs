//! `mchn start`, `stop`, `delete`, `status`, `list`, `exec` and `shell`: manage machines
//! through the daemon.

use std::io::{self, IsTerminal, Stderr, Stdin, Stdout, Write};
use std::os::unix::process::CommandExt;

use anyhow::Context;
use moonmchn::daemon::api::{MachineDelete, MachineStart, MachineStatus, MachineStop};
use moonmchn::image::Image;
use moonmchn::machine;

use super::client;
use crate::cli::MachineCommand;

/// What `mchn list` writes after an ephemeral machine's state, two spaces apart from it.
const EPHEMERAL_MARK: &str = "ephemeral";

pub(crate) fn run(subcommand: MachineCommand, out: &mut impl Write) -> anyhow::Result<()> {
    // Each arm writes its output and yields the write's `io::Result`; a failed request
    // returns early through `?` instead. A session arm writes nothing and returns `session`'s
    // result.
    match subcommand {
        MachineCommand::Start {
            name,
            image,
            ephemeral,
        } => writeln!(out, "{}", start(&name, image.as_deref(), ephemeral)?),
        MachineCommand::Stop { name } => match client()?.machine_stop(&name)? {
            MachineStop::Stopped => writeln!(out, "Machine {name} stopped"),
            // An ephemeral machine: its stop deletes it with its disk.
            MachineStop::Deleted => writeln!(out, "Machine {name} stopped and deleted"),
            MachineStop::NotRunning => writeln!(out, "Machine {name} not running"),
        },
        MachineCommand::Delete { name, force } => match client()?.machine_delete(&name, force)? {
            MachineDelete::Deleted => writeln!(out, "Machine {name} deleted"),
            MachineDelete::NotFound => writeln!(out, "Machine {name} not found"),
        },
        MachineCommand::Status { name, extended } => {
            let status = client()?.machine_status(&name)?;
            write!(out, "{}", render_status(&status, extended)?)
        }
        MachineCommand::List => client()?
            .machine_list()?
            .iter()
            .try_for_each(|row| writeln!(out, "{}", render_row(row))),
        MachineCommand::Exec {
            name,
            no_tty,
            command,
        } => {
            return session(
                &name,
                &command,
                is_tty(no_tty, &io::stdin(), &io::stdout(), &io::stderr()),
            );
        }
        MachineCommand::Shell { name } => {
            return session(&name, &[], true);
        }
    }
    .context("failed to write machine output")
}

/// Boots `name` with the configuration file's settings, and describes the outcome.
///
/// The spec names `image`, chosen, or the default image, not chosen. A machine that exists keeps
/// its own image unless the user chose one; a new machine boots the spec's image either way.
/// With `ephemeral`, the spec asks for a one-off machine, which its stop deletes.
fn start(name: &str, image: Option<&str>, ephemeral: bool) -> anyhow::Result<String> {
    let config = moonmchn::Config::load()?;
    let image = image.map(Image::resolve).transpose()?;
    let spec = machine_spec(config, image, ephemeral);

    Ok(match client()?.machine_start(name, spec)? {
        MachineStart::Started(status) => {
            format!("Machine {name} started{}", pid_suffix(status.pid))
        }
        MachineStart::AlreadyRunning(status) => {
            format!("Machine {name} already running{}", pid_suffix(status.pid))
        }
    })
}

/// The spec `start` sends: the configuration file's mounts, resources and `[egress]` lists as
/// written, `image`, chosen, or the default image, not chosen, and `ephemeral` as given. No
/// digest either way, since the daemon pins the image when the machine boots.
fn machine_spec(config: moonmchn::Config, image: Option<Image>, ephemeral: bool) -> machine::Spec {
    // The machine spec holds the configuration file's fields, plus the image.
    // Destructuring fails to compile once the file gains a field, and the literal below once
    // the machine spec does.
    let moonmchn::Config {
        mounts,
        resources,
        egress,
    } = config;

    let chosen = image.is_some();

    machine::Spec {
        // No digest: the daemon pins the image when the machine boots.
        image: machine::ImageSpec {
            name: image.unwrap_or_default(),
            digest: None,
            chosen,
        },
        mounts,
        resources,
        egress,
        ephemeral,
    }
}

/// Opens a session in machine `name`: resolves it through the daemon, then replaces this
/// process with the engine client, which runs `command`, or a login shell when it is empty,
/// with a terminal when `tty` is set. Returns only on failure.
fn session(name: &str, command: &[String], tty: bool) -> anyhow::Result<()> {
    client()?.machine_resolve(name)?;
    let mut client_command = moonmchn_smolmachines::session(name, command, tty)?;
    let program = client_command.get_program().to_owned();

    // Replaces this process with the engine client, so it returns only if that fails.
    let error = client_command.exec();

    Err(anyhow::Error::new(error).context(format!(
        "failed to run the engine client {}",
        program.display()
    )))
}

/// One line of `mchn list`: the machine's name, its state and pid, then `EPHEMERAL_MARK` for
/// an ephemeral machine. A durable machine, or a row whose record has no spec to read, gets no
/// mark.
fn render_row(row: &MachineStatus) -> String {
    let status = &row.status;
    let mark = if row.marker.as_ref().is_some_and(|spec| spec.ephemeral) {
        format!("  {EPHEMERAL_MARK}")
    } else {
        String::new()
    };
    format!(
        "{}  {}{}{mark}",
        status.name,
        status.state,
        pid_suffix(status.pid)
    )
}

/// ` (pid N)` for a machine with a process, and nothing otherwise.
fn pid_suffix(pid: Option<u32>) -> String {
    pid.map(|pid| format!(" (pid {pid})")).unwrap_or_default()
}

/// Renders a machine's state, or with `extended`, its name, state and spec.
fn render_status(status: &MachineStatus, extended: bool) -> anyhow::Result<String> {
    let state = format!("{}{}", status.status.state, pid_suffix(status.status.pid));
    if !extended {
        return Ok(format!("{state}\n"));
    }

    let mut text = format!("Name:   {}\nState:  {state}\n", status.status.name);
    // A machine caught between its claim and its marker has no spec yet.
    if let Some(spec) = &status.marker {
        text.push('\n');
        text.push_str(&spec.to_toml()?);
    }

    Ok(text)
}

// A terminal only when stdin, stdout and stderr are all terminals: a pipe or a
// redirect on any of them keeps the bytes exact and stderr apart.
fn is_tty(no_tty: bool, stdin: &Stdin, stdout: &Stdout, stderr: &Stderr) -> bool {
    !no_tty && stdin.is_terminal() && stdout.is_terminal() && stderr.is_terminal()
}

#[cfg(test)]
mod tests {
    use moonmchn::config::{Egress, Mount, Pattern, Resources};
    use moonmchn::machine::State;

    use super::*;

    #[test]
    fn machine_spec_carries_the_settings_and_the_unpinned_image() {
        let config = moonmchn::Config {
            mounts: vec![Mount {
                source: "/host/src".to_string(),
                target: "/workspace".to_string(),
                read_only: true,
            }],
            resources: Resources {
                cpus: Some(2),
                ..Resources::default()
            },
            egress: Egress {
                allow: vec![Pattern::parse("api.github.com").unwrap()],
                deny: vec![Pattern::parse("upload.pypi.org").unwrap()],
            },
        };
        let image = Image::parse("ghcr.io/org/name:latest").unwrap();

        let spec = machine_spec(config.clone(), Some(image.clone()), true);

        // No digest: the daemon pins the image when the machine boots.
        assert_eq!(
            spec.image,
            machine::ImageSpec {
                name: image,
                digest: None,
                chosen: true,
            }
        );
        assert_eq!(spec.mounts, config.mounts);
        assert_eq!(spec.resources, config.resources);
        assert_eq!(spec.egress, config.egress);
        assert!(spec.ephemeral);
    }

    fn report(state: State, pid: Option<u32>, spec: Option<machine::Spec>) -> MachineStatus {
        MachineStatus {
            status: machine::Status {
                name: "alpha".to_string(),
                state,
                pid,
            },
            marker: spec,
        }
    }

    #[test]
    fn a_list_row_marks_an_ephemeral_machine() {
        let ephemeral = machine::Spec {
            ephemeral: true,
            ..machine::Spec::default()
        };

        assert_eq!(
            render_row(&report(State::Running, Some(4242), Some(ephemeral))),
            "alpha  running (pid 4242)  ephemeral"
        );
        // A durable machine, and a row with no spec, get no mark.
        assert_eq!(
            render_row(&report(
                State::Running,
                Some(4242),
                Some(machine::Spec::default())
            )),
            "alpha  running (pid 4242)"
        );
        assert_eq!(
            render_row(&report(State::Stopped, None, None)),
            "alpha  stopped"
        );
    }

    #[test]
    fn renders_plain_status() {
        let running = report(State::Running, Some(4242), None);
        let starting = report(State::Starting, None, None);

        assert_eq!(
            render_status(&running, false).unwrap(),
            "running (pid 4242)\n"
        );
        assert_eq!(render_status(&starting, false).unwrap(), "starting\n");
    }

    #[test]
    fn renders_extended_status_with_and_without_configuration() {
        let spec = machine::Spec::default();
        let with = report(State::Running, Some(4242), Some(spec.clone()));
        let without = report(State::Running, Some(4242), None);

        let rendered = render_status(&with, true).unwrap();
        assert_eq!(
            rendered,
            format!(
                "Name:   alpha\nState:  running (pid 4242)\n\n{}",
                spec.to_toml().unwrap()
            )
        );
        assert!(rendered.contains("[image]"), "{rendered}");
        assert_eq!(
            render_status(&without, true).unwrap(),
            "Name:   alpha\nState:  running (pid 4242)\n"
        );
    }
}
