# hostkeeper_daemon_maintenance

The daemon's maintenance turn in Mojo: the port of the maintenance modules of `crates/hostkeeper-daemon` (docs/design/mojo-hostkeeper.md,
step H22). The package sits below `hostkeeper_daemon`, which builds on it: the look (what a host has due), the stage, the upgraders
and the rebooters of the Linux kinds, the collectors of the Linux hosts and of the Mac, the facts joins, the run store and its drive,
and the hook (its Linux kinds and the Mac's probe). Every module is imported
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
| `probe_file`, `probe_kind` | `read_probe` and `write_probe`, the file a Mac probe leaves for the next report, and the `probe` kind that writes it: the eight read-only programs it runs on a drained Mac, the cut of their output and the check of an Xcode archive it may be given (`ArchiveSteps`). |
| `macos_plan`, `macos_stage`, `macos_installers`, `macos_filevault`, `macos_apply`, `macos_kind`, `testing_macos` | The `macos` kind of a Mac: the stage that downloads the updates (`softwareupdate --download`, the space check, a major upgrade alone), the plan file the cutover keeps for the install, the programs that take the update account's password on standard input, the FileVault authenticated restart, the cutover, install and verify, and the harness of their tests. |
| `xcode_signature`, `xcode_store`, `xcode_programs`, `xcode_files`, `xcode_stage`, `xcode_apply`, `xcode_check`, `xcode_kind`, `testing_xcode` | The `xcode` kind: Apple's signature check of an archive, the store port (with `UnusableStore`, the host's, until the link has a client), the programs run in a directory, the staging directory's files, the stage, the apply and check, the probe's archive check (`ArchiveCheck`), the kind and its harness. |
| `words` | An argument list from its words. |
| `collect`, `collect_root`, `collect_listing` | `Look`, `Section` and the collector traits; `HostRoot`; `listing` and `LockWait`. |
| `host`, `reboot`, `look_apt`, `look_apk`, `look_dnf`, `own`, `collectors`, `dispatch` | The look: the collectors of the host, the due reboot and each package manager's due packages, the packages hostkeeper installs itself (never reported due), the collectors of a platform and the production dispatcher. |
| `look_macos`, `look_softwareupdate`, `look_mac`, `look_mac_boot`, `look_xcode`, `look_account`, `look_mdm`, `look_plist`, `mac_tools`, `ioreg_ids`, `dscl_text`, `collectors_mac` | The look of a Mac: its six collectors (`macos`, `boot`, `mac`, `xcode`, `update-account`, `mdm`) in the order a Mac lists them, the reader of `softwareupdate`'s two listings, the property-list port they read the Xcodes and the managed preferences through, the names of the Mac's programs and deadlines, the reader of `ioreg`'s serial (the part of `hostkeeper-enroll`'s `parse_ioreg` the look needs) and of `dscl`'s records. |
| `facts`, `facts_join` | What the host last found, the source of the heartbeat's report, and how the sections of a look join into it. |
| `stage`, `stage_apt`, `stage_apk`, `stage_dnf`, `stage_calls`, `stage_programs` | The stage of the `linux` kind (the hook's `prepare`): the disk and lock waits, each manager's download and the programs it runs. |
| `linux`, `linux_kinds`, `linux_apt`, `linux_apk`, `linux_dnf`, `linux_rebooter`, `reboot_check` | The Linux kinds of the hook: what they share, the `linux` and `reboot` kinds, the upgraders, the rebooters under systemd and OpenRC, and what a host says after an install. |
| `hook`, `hook_input`, `hook_kind`, `hook_linux_check`, `hook_linux_kinds`, `hook_params`, `hook_ports`, `hook_registry`, `hook_store` | The maintenance hook: its three steps over a registry of kinds, the run record on disk, the parameters it reads and the check of a Linux host. |
| `drive`, `runs`, `run_state`, `run_texts` | The run: the sequencer that writes the record before each launch and after each end and resumes at start, the sequencer's hold, the run state of the report and the words of a step's end. |
| `testing_collectors`, `testing_conformance`, `testing_mac`, `testing_drive`, `testing_hook`, `testing_linux`, `testing_linux_check`, `testing_look`, `testing_stage`, `testing_tool` | The harness the package's tests stand on: fake collectors and threads, the conformance checks of the hook, a scripted port for the sequencer, and fakes of the tools, clocks and logs. |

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
- The macOS half of `maintenance_collect.rs` (`APPLICATIONS`, `xcode_apps`) is in `collect`; `Section.xcodes` and `Section.mac` are
  filled by the Mac's collectors and joined by `facts_join`; the record format is shared with the Rust.
- The Mac's collectors live in this package, not in `hostkeeper_daemon_mac`: they implement `Collector` and `CollectorSet`, which this
  package owns, so putting them in `hostkeeper_daemon_mac` would make that package depend on this one while this one depends on it.
  This package depends on
  `hostkeeper_daemon_mac`, `hostkeeper_launchd`, `hostkeeper_package` and `hostkeeper_release` for what the collectors read
  (`xcode_clt`, `update_account`, `mac`, `bootid`).
- The Mac's collectors run each program through the one `ToolRunner` (program and deadline per call), where the Rust holds a
  `Launchctl` of one program each (`MacosPorts`, `MacPorts`, ...); the tests answer by program and argument with `KeyedToolRunner`.
- The collector `macos` reads the hardware serial with `ioreg_ids.parse_ioreg`, the port of `hostkeeper_enroll`'s `parse_ioreg`
  (step H18 ports the rest of that crate); `hostkeeper_enroll` can import it from here.
- The readers of `dscl -read` (`dscl_text`) are the ones `hostkeeper_daemon_ssh.login_account` holds too; that package is above this
  one, so they are written twice, and `login_account` can import these.
- The values of a property list are komira's `plist.PlistValue`; `look_plist.is_on` is `maintenance_mdm::is_on`, kept with the value it
  judges. A directory where a property list is expected is `Is a directory (os error 21)`, as the Rust read fails.
- The data volume's free bytes are komira's `statvfs` (`available_bytes`: the available blocks times the fragment size); its failure
  text is `statvfs of <path> failed: <komira's text>`.
- The boot id of a Mac is read by `hostkeeper_launchd.bootid.SysctlBootId` over a `ProcessRunner` (it runs `sysctl -n
  kern.bootsessionuuid`; there is no `sysctlbyname` in komira's libraries).
- The probe kind runs its programs through a `ToolRunner`; the Rust's `Programs` port, which runs them in the hook's launchd job, is
  the hook's macOS kind's (`macos_*`, `xcode_*` run theirs through `ToolRunner` and `Programs`). The archive check the probe may be given is
  the trait `ArchiveSteps`, which `xcode_check.ArchiveCheck` implements.
- The `xcode` kind's store is a port: `hostkeeper_link` has no client of the coordinator's `GET` paths, so a host's store is `UnusableStore`
  (every fetch is deferred `xcode_fetch_failed`); an Xcode installed or staged already is applied, one that must be fetched is not.
  `Stage.run_program`'s working directory and fixed `PATH` are `Programs` (`xcode_programs`), not the launchd job's runner.
- `hook_registry.MacRegistry` is the Mac's row of the Rust registry (macos, xcode, reboot as `Unsupported`, probe); `hostkeeper_daemon`'s
  `hook_mac_host` builds it.
- Not ported: `crates/hostkeeper-daemon/tests/maintenance_macos.rs` and `maintenance_macos_e2e.rs`, which drive the daemon's
  `maintenance_source` and its Mac construction (the daemon's, above this package).
