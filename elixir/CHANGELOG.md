# Changelog

All notable changes to `fita_sh` and `fita_sh_tracing`, which go out together with the same version. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the versions follow the promise in [docs/versioning.md](../docs/versioning.md): a patch never changes what an app relies on; while in 0.x, a minor version may, and says so under **Breaking**.

## [Unreleased]

### Breaking

- Traces nobody asked for are left out by default: the passes of Oban's plugins (Stager, Cron, Pruner, Lifeline), a database query with no request or job behind it, and requests to a health probe or the metrics scrape (`contract/routine.json`), with everything inside them. The job itself stays. `trace_routine` (`FITA_TRACE_ROUTINE`) keeps them all; `ignore_paths` adds paths.
- A business rule that refused the request (Ash's `Invalid`) no longer marks the span as failed: it carries `refusal.type` and `refusal.message`. An exception below 500 (`Plug.Exception`) goes with its status, not as a 500.
- Without `FITA_RELEASE`, no release is sent (it used to send `RELEASE_VSN`, the project's fixed version), with one warning.
- A text logged alone as JSON becomes the log's message, level and fields (`contract/log-lines.json`).

### Added

- `FitaSh.TelemetryMetrics`: the metrics the app already declares with `Telemetry.Metrics`, sent with no collector in between.

## [0.1.0] - 2026-12-20

### Added

- The first version: `fita_sh` (logs through `Logger`, errors, metrics, events and flags decided on the server) and `fita_sh_tracing` (traces through OpenTelemetry).
