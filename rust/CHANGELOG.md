# Changelog

All notable user-facing changes to Flyrail for Rust. Package versions are independent from
configuration bundle labels and shared format schema versions.

`curtains` writes each release's section from its commit messages when the release is cut.
Don't edit this file by hand or add an `Unreleased` section; `curtains` refuses to release while
one is present.

## 0.3.0 - 2027-01-02

### Features

- Add Loadout skill policy removal guard (#76)

### Fixes

- Canonicalize Loadout routing inputs on case-insensitive filesystems (#75)

## 0.2.1 - 2027-01-01

### Fixes

- Sync typescript native Cargo.lock on Rust release (#63)
- Support skill policies of Loadout 0.13 and later (#71)
- Loadout skill writes leave other skills and links alone (#73)
- Leave candidate directories when resuming subtree cleanup (#74)

## 0.2.0 - 2026-12-26

### Features

- Add cancellable lock waits to the Rust crate
- Add Loadout activation confirmation

### Fixes

- Bound zip member inflation and harden TypeScript argument checks

## [0.1.0] - 2026-11-26


### Features

- Add full Rust implementation
- Add Rust feature parity
- Port the state store to Rust and stage transactions in the store
- Add Swift implementation
- Add Rust and Swift release automation
- Add the Go implementation
- Add global loadout support


### Bug Fixes

- Satisfy clippy under rust 1.99
- Detect replaced recovery revisions
- Support sha2 upgrades in checksum example
- Install rustfmt and clippy with the pinned toolchain
- Pass a state store to the Rust example package checks
- Fetch locked crates before vendoring in Rust package QA

[0.1.0]: https://github.com/nielsmadan/flyrail/tree/rust-v0.1.0

