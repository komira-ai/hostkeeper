"""`hostkeeper_steps` is the update engine of hostkeeper in Mojo (docs/design/mojo-hostkeeper.md, step H16). The port of the
Rust crate `hostkeeper-steps` (crates/hostkeeper-steps), module by module, each imported by its path
(`from hostkeeper_steps.clock import Stamp`); README.md lists what each holds and the decisions of the port. The modules:

- `runner`, `runner_after`, `runner_window`, `order`, `order_util`, `switch`: the step runner, its order, its errors, the
  verify and rollback windows and the daemon's two ports around the hook's steps.
- `record`, `record_json`, `record_store`, `force`: the step record, its JSON, its durable store and the force journal.
- `resume`: the resume table of the daemon's start. `deadman`: the bound of the running step.
- `artifact`, `seal`: the verified staged tree, its digest and the seal of a package version.
- `layout`, `selfupdate`, `handover`, `bad`: the updater's own update (links, follow-on, settlement, hand-over, bad versions).
- `prune`: pruning a package directory to the versions a host keeps.
- `launcher`: `StepLauncher`, the port a step is run through, with the values it takes and gives.
- `step_log`: `Captured`, `StepLog` and `NoLog`: what a launcher hands its log after each run.
- `clock`, `capture`, `ceiling`, `reader`: `StepClock`, `BootId` and `Stamp`; the bounded tail of a hook's output; the prepare
  ceiling; `oldest_reader`.
- `fakes`, `rig`: the test support: a clock that moves when told to, a launcher that plays a script, scratch directories, and
  the runner's rig.
- `_sys`, `_json`, `_text`: the file layer over komira's `libc`, serde_json's layout and field readers, and Rust's `str`
  helpers (private).

Not ported: the maintenance turn (step H22) and the systemd launcher (H19, H20).
"""
