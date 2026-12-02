# Repository Guidelines

## Project Structure & Module Organization

Moon MCHN is a Rust workspace for managing Linux microVMs on macOS and Linux.

- `crates/moonmchn/`: core library, configuration, daemon, and `Engine`/`Machine` traits.
- `crates/moonmchn-smolmachines/`: smolmachines engine adapter.
- `crates/moonmchn-cli/`: the `mchn` binary and command handlers.
- Unit tests live beside source; integration tests live in `crates/*/tests/`.
- `fuzz/`: separate Cargo workspace for gateway preamble and TLS-name fuzzing.
- `images/`: Nix image definitions; `assets/`: documentation artwork; `.github/`: workflows and scripts.

## Build, Test, and Development Commands

Enter `nix develop` for the pinned toolchain and development tools. The workspace uses Rust 2024 and requires Rust 1.99 or later. See [@docs/DEVELOPMENT.md](docs/DEVELOPMENT.md) for setup and tooling.

- `make build`: build all workspace crates in debug mode.
- `cargo run -p moonmchn-cli -- --help`: run the local CLI.
- `make fmt`: format Rust, fuzz targets, and Nix files.
- `make check`: type-check the workspace and the core library independently.
- `make lint`: run Clippy with warnings treated as errors.
- `make test`: run unit, integration, and documentation tests.
- `make ci`: run formatting, workflow linting, type checks, Clippy, tests, and documentation checks under a 256-file-descriptor limit.
- `make audit` / `make deny`: check dependency advisories and dependency policy.

## Coding Style & Naming Conventions

Use rustfmt's four-space Rust indentation and the Nix formatter through `make fmt`. Use `snake_case` for modules/functions, `PascalCase` for types/traits, and `SCREAMING_SNAKE_CASE` for constants.

Document public APIs. Workspace lints forbid unsafe code and reject production `unwrap`, `expect`, and panic paths. Follow [@docs/GUIDELINES.md](docs/GUIDELINES.md): bind guards to named variables, release locks before I/O, and move blocking daemon work onto the blocking pool.

## Testing Guidelines

Use Rust's test harness, Tokio for async tests, and `assert_cmd`/`predicates` for CLI assertions. Name tests after observable behavior, such as `setup_refuses_existing_file_and_suggests_force`. Isolate filesystem state with `tempfile`.

Add automated coverage for new behavior and bug fixes; no numeric coverage threshold is configured. Use `make test-unit` or `make test-integration` for focused runs. For parser changes, run `make fuzz FUZZ_SECONDS=60`.

## Commit & Pull Request Guidelines

Follow the history's Conventional Commits: `fix: ...`, `feat: ...`, `docs: ...`, or `chore(deps): ...`. Mark breaking changes with `!` and document migration steps in a `BREAKING CHANGE:` footer.

Discuss changes in an issue first unless they are small fixes. Describe behavior changes, link relevant issues, and list validation performed. Include regression tests and pass `make ci` on Linux and macOS, as required by `CONTRIBUTING.md`.
