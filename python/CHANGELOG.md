# Changelog

All notable user-facing changes to Flyrail for Python. Package versions are independent from
configuration bundle labels and shared format schema versions.

`curtains` writes each release's section from its commit messages when the release is cut.
Don't edit this file by hand or add an `Unreleased` section; `curtains` refuses to release while
one is present.

## 0.8.0 - 2027-01-02

### Features

- Add Loadout skill policy removal guard (#76)

### Fixes

- Canonicalize Loadout routing inputs on case-insensitive filesystems (#75)

## 0.7.1 - 2027-01-01

### Fixes

- Update Rust release file list in release tooling test (#64)
- Support skill policies of Loadout 0.13 and later (#71)
- Loadout skill writes leave other skills and links alone (#73)
- Leave candidate directories when resuming subtree cleanup (#74)

## 0.7.0 - 2026-12-26

### Features

- Add Loadout activation confirmation

### Fixes

- Package the rust crate where the release workflow expects it
- Build with go 1.27.5

## [0.6.0] - 2026-12-02


### Features

- Add the TypeScript package as a binding over the Rust crate

## [0.5.0] - 2026-11-26


### Features

- Add Rust and Swift release automation
- Add the Go implementation
- Add global loadout support


### Bug Fixes

- Gate ci coverage on combined macos and ubuntu data

## [0.4.0] - 2026-11-01


### Features

- Add full Rust implementation
- Add Rust feature parity
- Keep ownership state in an app-supplied state store
- Port the state store to Rust and stage transactions in the store
- Add Swift implementation
- Keep Swift ownership state in an app-supplied state store and gate CI on Swift


### Bug Fixes

- Bump urllib3 to 2.8.0
- Satisfy mypy on linux for xattr ignores
- Detect replaced recovery revisions
- Stop faking st_birthtime_ns on macOS stat results
- Bump certifi to 2026.10.19

## [0.3.0] - 2026-09-23


### Features

- Detect droid and refuse to translate for it

## [0.2.0] - 2026-09-22


### Features

- Report installed agents
- Summarize installation plans


### Bug Fixes

- Report every artifact and error a planned change covers

## [0.1.0] - 2026-09-20


### Features

- Python prototype
- Add reversible agent configuration bundles
- Add Python release process


### Bug Fixes

- Unblock Python release
- Initialize Windows lock files
- Separate Windows lock range
- Correct Windows filesystem semantics
- Ignore inherited git context in the release helper

[0.6.0]: https://github.com/nielsmadan/flyrail/compare/python-v0.5.0..python-v0.6.0
[0.5.0]: https://github.com/nielsmadan/flyrail/compare/python-v0.4.0..python-v0.5.0
[0.4.0]: https://github.com/nielsmadan/flyrail/compare/python-v0.3.1..python-v0.4.0
[0.3.0]: https://github.com/nielsmadan/flyrail/compare/python-v0.2.0..python-v0.3.0
[0.2.0]: https://github.com/nielsmadan/flyrail/compare/python-v0.1.0..python-v0.2.0
[0.1.0]: https://github.com/nielsmadan/flyrail/tree/python-v0.1.0

