# Changelog

The versions follow the promise in [docs/versioning.md](../../docs/versioning.md): a patch never changes what an app relies on; while in 0.x, a minor version may, and says so under **Breaking**.

## Unreleased

### Fixed

- The iOS plugin builds with Xcode 26.

## 0.1.0

- The first version: Analytics, errors, native crashes (through Fita's Android and iOS SDKs), logs and Flags, with the project's public key.
- Symbols from `--split-debug-info`: the error carries the build id, and `dart run fita_sh:symbols` sends the `.symbols` files to Fita.
