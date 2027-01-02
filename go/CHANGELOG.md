# Changelog

All notable user-facing changes to Flyrail for Go. Package versions are independent from
configuration bundle labels and shared format schema versions.

`curtains` writes each release's section from its commit messages when the release is cut.
Don't edit this file by hand or add an `Unreleased` section; `curtains` refuses to release while
one is present.

## 0.3.0 - 2027-01-02

### Features

- Add Loadout skill policy removal guard (#76)

### Fixes

- Canonicalize Loadout routing inputs on case-insensitive filesystems (#75)

## 0.2.0 - 2027-01-01

### Features

- Add Loadout activation confirmation

### Fixes

- Build with go 1.27.5
- Support skill policies of Loadout 0.13 and later (#71)
- Loadout skill writes leave other skills and links alone (#73)
- Leave candidate directories when resuming subtree cleanup (#74)

## [0.1.0] - 2026-11-26


### Features

- Add the Go implementation
- Add global loadout support

[0.1.0]: https://github.com/nielsmadan/flyrail/tree/go/v0.1.0

