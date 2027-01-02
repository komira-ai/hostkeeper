"""`hostkeeper_steps` is the update engine of hostkeeper in Mojo (docs/design/mojo-hostkeeper.md, step H16). The port of the
Rust crate `hostkeeper-steps` (crates/hostkeeper-steps), module by module, each imported by its path
(`from hostkeeper_steps.clock import Stamp`); README.md lists what each holds and the decisions of the port. The modules:

- `runner`, `runner_after`, `runner_window`, `order`, `order_util`, `switch`: the step runner, its order, its errors, the
  verify and rollback windows and the daemon's two ports around the hook's steps.
- `record`, `record_json`, `record_store`, `force`: the step record, its JSON, its durable store and the force journal.
- `resume`: the resume table of the daemon's start. `deadman`: the bound of the running step.
- `artifact`, `seal`: the verified staged tree, its digest and the seal of a package version.
- `layout`, `selfupdate`, `handover`, `bad`: the updater's own update (links, follow-on, settlement, hand-over, bad versions).
- `runnable`: a version of the binary directory that is a runnable directory (a program and its `lib/`), beside the versions of
  one file: `PROGRAM`, `LIBS` and the check of one (`Layout` stages, runs and compares them).
- `prune`: pruning a package directory to the versions a host keeps.
- `launcher`: `StepLauncher`, the port a step is run through, with the values it takes and gives.
- `step_log`: `Captured`, `StepLog` and `NoLog`: what a launcher hands its log after each run.
- `clock`, `capture`, `ceiling`, `reader`: `StepClock`, `BootId` and `Stamp`; the bounded tail of a hook's output; the prepare
  ceiling; `oldest_reader`.
- `maintenance_record`, `maintenance_json`, `maintenance_store`: the maintenance run record (kinds, steps, the rules every record
  keeps), its JSON (serde's bytes, shared with the Rust daemon) and its store (read, written durably, set aside when corrupt).
- `fakes`, `rig`, `maintenance_rig`: the test support: a clock that moves when told to, a launcher that plays a script, scratch directories, and
  the runner's rig and the maintenance rig (names, boot ids and the records of the golden files).
- `_sys`, `_json`, `_text`: the file layer over komira's `libc`, serde_json's layout and field readers, and Rust's `str`
  helpers (private).

Not ported: the systemd launcher (H19, H20).
"""
