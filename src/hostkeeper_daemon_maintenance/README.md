# hostkeeper_daemon_maintenance

The daemon's maintenance turn in Mojo: the port of the maintenance modules of `crates/hostkeeper-daemon` (docs/design/mojo-hostkeeper.md,
step H22). The package sits below `hostkeeper_daemon`, which builds on it: the look (what a host has due), the stage, the upgraders
and the rebooters of the Linux kinds, the collectors, the facts joins, the run store and its drive, and the hook. Every module is imported
by its path (`from hostkeeper_daemon_maintenance.texts import split_whitespace`); its harness (`testing_*`) is in the package, so every
test program reaches it.

## Modules

| module | what it is |
|---|---|
| `tool_runner` | A program run to its end under a deadline, with its output (`ToolRunner`, `ProcessToolRunner`, `FakeToolRunner`), and the reasons a run is judged by (`run_failure`, `exit_failure`, `run_tool`, `run_ok`). Moved from `hostkeeper_daemon`. |
| `texts` | The `str` methods and integer arithmetic the parsers use, as functions: `split_whitespace`, `split_once`, `rsplit_once`, `strip_prefix`, `strip_suffix`, `rsplitn3`, `trim_end`, `parse_u64`, `parse_u8`, the saturating sums, `name_set`. |
| `versions` | `compare_versions`: runs of digits as numbers, anything else as bytes. |
| `report_bounds` | The 21 bounds of a maintenance report and `check_report`. |
| `collect_proto` | Makers of the generated maintenance messages. |
| `linux_scope` | `LinuxScope`, the value of `--maintenance-linux-scope`. Moved from `hostkeeper_daemon.daemon_flags`. |
| `look_ports` | The ports of a look: the clock, the log, the dispatcher, the source of the report. |
| `unix_source` | The wall clock of the look and of the run, one handle for both. |
| `probe_file` | `read_probe` and `write_probe`, the file a Mac probe leaves for the next report. |
| `collect`, `collect_root`, `collect_listing` | `Look`, `Section` and the collector traits; `HostRoot`; `listing` and `LockWait`. |
| `host`, `reboot`, `look_apt`, `look_apk`, `look_dnf`, `own`, `collectors`, `dispatch` | The look: the collectors of the host, the due reboot and each package manager's due packages, the packages hostkeeper installs itself (never reported due), the collectors of a platform and the production dispatcher. |
| `facts`, `facts_join` | What the host last found, the source of the heartbeat's report, and how the sections of a look join into it. |
| `stage`, `stage_apt`, `stage_apk`, `stage_dnf`, `stage_calls`, `stage_programs` | The stage of the `linux` kind (the hook's `prepare`): the disk and lock waits, each manager's download and the programs it runs. |
| `linux`, `linux_kinds`, `linux_apt`, `linux_apk`, `linux_dnf`, `linux_rebooter`, `reboot_check` | The Linux kinds of the hook: what they share, the `linux` and `reboot` kinds, the upgraders, the rebooters under systemd and OpenRC, and what a host says after an install. |
| `hook`, `hook_input`, `hook_kind`, `hook_linux_check`, `hook_linux_kinds`, `hook_params`, `hook_ports`, `hook_registry`, `hook_store` | The maintenance hook: its three steps over a registry of kinds, the run record on disk, the parameters it reads and the check of a Linux host. |
| `drive`, `runs`, `run_state`, `run_texts` | The run: the sequencer that writes the record before each launch and after each end and resumes at start, the sequencer's hold, the run state of the report and the words of a step's end. |
| `testing_collectors`, `testing_conformance`, `testing_drive`, `testing_hook`, `testing_linux`, `testing_linux_check`, `testing_look`, `testing_stage`, `testing_tool` | The harness the package's tests stand on: fake collectors and threads, the conformance checks of the hook, a scripted port for the sequencer, and fakes of the tools, clocks and logs. |

## Deviations

Each entry is a deviation of the port from the Rust; a step that adds modules appends its own.

- The runner every program of the package runs on is `ProcessToolRunner.in_c_locale()`: the daemon's environment less the service
  manager's variables, with `LC_ALL=C` and no `LANGUAGE`. It stands in for the Rust's empty environment, which komira reads as "inherit".
  The apt install's four variables still ride on `/usr/bin/env`.
- `ProcessToolRunner.run_capped` is new: a run whose standard output reached its bound is refused, not cut.
- A tool is run with its program and deadline as arguments (`ToolRunner.run()`), where the Rust `Launchctl` holds them.
- The bounds of a maintenance report live in `report_bounds` (the proto package is generated only); the daemon's copies of
  `MAX_RUN_ID` and `MAX_APPLIED` are this module's.
- Own packages are a byte-sorted unique `List[String]`, not a `BTreeSet`; `HostRoot.dirs_in` is byte-sorted, where the Rust's is
  in no order.
- `Collector.collect` raises a `String`, so a collector cannot kill the worker; `CollectorSet` stands for `Vec<Box<dyn Collector>>`.
- Rust's boxed `FnOnce` look job is the struct `LookJob`, with an explicit `abandon()`; every port is a type parameter, not a `dyn`.
- `LockHeld` is a trait with a static method used as a type parameter (`LockWait.listing[T, H]`), not a function pointer;
  `SleepWaiter.new()` (a closure) is dropped and `LockWait.host()` is the function `host_lock_wait`.
- `UnixSource` is one handle for the system clock and the testing clock; `set` and `advance` on a system source do nothing.
- `write_probe` flushes the file and its directory (it writes through `write_atomic`); the decode error text of `read_probe` is
  komira's decoder's, not prost's.
- The macOS half of `maintenance_collect.rs` (`APPLICATIONS`, `xcode_apps`) is step H29's; `Section.xcodes` and `Section.mac` are kept
  because the record format is shared with the Rust.
