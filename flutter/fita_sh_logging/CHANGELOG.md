# Changelog

The versions follow the promise in [docs/versioning.md](../../docs/versioning.md): a patch never changes what an app relies on; while in 0.x, a minor version may, and says so under **Breaking**.

## 0.2.0

### Breaking

- None. It asks for `fita_sh` 0.2.0, whose own changelog lists what changed there.

### Added

- The stack given with the error (`log.severe('failed', e, stack)`) goes with it.

## 0.1.0

- The first version: the `logging` package's `Logger.root` going to Fita.
