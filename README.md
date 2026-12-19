# Flyrail

Libraries for applications that ship coding-agent configuration. Flyrail manages
skills, instructions, MCP registrations, hooks and supporting assets through
independently versioned bundles and reversible local resource ownership.

Each language implementation lives in its own directory and shares the bundle,
receipt and transaction formats in `spec/`.

| Implementation | Status | Documentation |
| --- | --- | --- |
| Python | Alpha; Python 3.11+ | [API and quickstart](python/README.md) |
| Rust | Alpha; Rust stable | [API and quickstart](rust/README.md) |
| Swift | Alpha; macOS 13+, Swift 6.2+ | [Installation and quickstart](swift/README.md) |
| Go | Alpha; Go 1.27+, macOS and Linux | [Quickstart and API](go/README.md) |
| TypeScript | Alpha; Node 24.14+, Bun 1.4.2+, Electron (tested on macOS; Linux Electron untested); binding over the Rust crate; unreleased (local two-tarball install) | [Quickstart and API](typescript/README.md) |

The TypeScript package is a binding over the Rust crate, so it shares the
durable formats by construction instead of reimplementing them.

Applications can also discover an existing global Loadout setup and offer to
install bundles into its source. Updates and removal preserve runtime assets
until the host confirms that generated configurations and running consumers no
longer need them. The host runs Loadout sync and coordinates that confirmation;
Flyrail provides discovery, previews, ownership, recovery and activation tokens.
See the [Loadout integration contract](spec/loadout.md).

## Repository

- `python/`: package, tests, examples, documentation and Python tooling.
- `rust/`: Rust crate and tooling.
- `swift/`: Swift package sources, tests and tooling; `Package.swift` is at the root.
- `go/`: Go module, example CLIs, documentation and tooling.
- `typescript/`: npm package, napi-rs addon over the Rust crate, tests, examples, documentation and tooling.
- `spec/`: language-independent formats, recovery protocol and shared fixtures.
- `.github/`: repository CI and dependency maintenance.

Application versions and bundle labels are independent. Flyrail compares bundle
labels for equality and checks content separately. Local edits are preserved
unless the host explicitly authorizes replacement. Unowned content conflicts by
default; explicit takeover records a baseline for restoration. Resource commits
are independent, and source-free removal retains unresolved ownership.

See the [shared specifications](spec/README.md) and
[implementation guidance](spec/porting.md) for ownership, interoperability and
filesystem limits.

The combined checksum examples for
[Python](python/examples/packaged/README.md),
[Rust](rust/examples/packaged/README.md) and
[Go](go/docs/examples.md) ship all four families through real
agent presets. Their status compares the bundled generation with installed
content and reports host prerequisites and activation separately.

## Development

`just setup` synchronizes the locked environment and installs the Git hooks.
`just check` runs the fast Python, Rust, Go and TypeScript gates; `check-integration` and
`check-package` also cover Swift, and `audit-dependencies` and `check-workflow`
are repository-wide:

```sh
just check
just check-integration
just check-package
just audit-dependencies
just check-workflow
```

Install the published packages with `python -m pip install pyflyrail` (import
package `flyrail`), `cargo add flyrail`, or a SwiftPM dependency on
`https://github.com/nielsmadan/flyrail`. The Go module is consumed through a
`go/vX.Y.Z` tag once released (`go get github.com/nielsmadan/flyrail/go/flyrail`);
until the first release, `@main` resolves a pseudo-version. Each
implementation is versioned and released separately with
`just release <python|rust|swift|go>`. `just release all` previews every implementation
with unreleased changes, asks once, then releases them one after another, each with its own
release commit and tag; `--dry-run` stops after the previews.

Without just, run `python3 python/scripts/check.py check` from this directory.
See [Python development](python/docs/development.md),
[Rust development](rust/docs/development.md),
[Go development](go/docs/development.md),
[TypeScript development](typescript/docs/development.md) and [Swift](swift/README.md) for
tool setup and the individual build/test commands. Generated logs, test
installations, reports and build outputs stay in ignored local directories.

Licensed under the [MIT License](LICENSE).
