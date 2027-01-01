# hostkeeper_daemon_health

The daemon's reading of its host's health in Mojo: the port of the health core, the Linux hardware readers and the BMC of
`crates/hostkeeper-daemon` (docs/design/mojo-hostkeeper.md, step H21).

A record's texts are cut to their bounds at a character boundary:

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from hostkeeper_daemon_health.health_bounds import MAX_SOURCE, cut

assert_equal(cut("rasdaemon", MAX_SOURCE), "rasdaemon")
assert_equal(cut("née", 2), "n")
```

Each heartbeat reports the host's BMC: `HostBmc` asks the IPMI device for the LAN MAC, then the address of the channel that gave
it, and asks again once `REREAD_SECS` have passed, not before. Here over the package's fake IPMI and a clock the example sets:

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from hostkeeper_daemon_health.bmc import REREAD_SECS, HostBmc
from hostkeeper_daemon_health.ipmi_lan import LAN_IP_PARAMETER, LAN_MAC_PARAMETER
from hostkeeper_daemon_health.testing_ipmi import FakeIpmi, TestUnixClock, bytes_of

var ipmi = FakeIpmi()
ipmi.answer(1, LAN_MAC_PARAMETER, bytes_of(0, 0x11, 0x0C, 0xC4, 0x7A, 0, 0, 1))
ipmi.answer(1, LAN_IP_PARAMETER, bytes_of(0, 0x11, 192, 0, 2, 12))
var clock = TestUnixClock(1_000)
var bmc = HostBmc(ipmi.copy(), clock.copy())
var report = bmc.bmc().value().copy()
assert_equal(report.ip, "192.0.2.12")
assert_equal(report.mac, "0c:c4:7a:00:00:01")
assert_equal(ipmi.count(), 2)
clock.set(1_000 + REREAD_SECS - 1)
_ = bmc.bmc()
assert_equal(ipmi.count(), 2)
ipmi.clear()
ipmi.answer(1, LAN_MAC_PARAMETER, bytes_of(0, 0x11, 0x0C, 0xC4, 0x7A, 0, 0, 1))
ipmi.answer(1, LAN_IP_PARAMETER, bytes_of(0, 0x11, 192, 0, 2, 40))
clock.set(1_000 + REREAD_SECS)
assert_equal(bmc.bmc().value().ip, "192.0.2.40")
assert_equal(ipmi.count(), 4)
```

A Mac's boot time is the `sec` of what `sysctl -n kern.boottime` prints, and a kernel panic report is known by its incident id:

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from hostkeeper_daemon_health.boot_time import parse_kern_boottime
from hostkeeper_daemon_health.mac_panic import parse

assert_equal(parse_kern_boottime("{ sec = 1795176765, usec = 482911 } Fri Nov 20 12:12:45 2026"), 1795176765)
var report = parse("x.panic", '{"bug_type":"210","incident_id":"AB-01"}\n{}'.as_bytes(), 7).value().copy()
assert_equal(report.event_id, "panic:ab-01")
assert_equal(report.time_unix, 7)
```

## What is in it

- **The health core.** `health_state` and `health_state_io` (the state file: held records, source marks, the clean-shutdown
  marker), `host_health` (`HealthKeeper`, which holds the records and marks of the sources and builds each heartbeat's
  `HostHealth`), `capacity` and `filesystems` (the baseline and how full the disks are), `serial_baseline` (the serial console
  baseline), `shutdown_probe`, `boot_time`, `health_bounds` and `hardware_source` (the `HardwareSource` trait every reader
  implements).
- **The Linux hardware readers.** `smart` (`smartctl`), `hwmon` (temperatures), `rasdaemon` with `sqlite_read` (rasdaemon's
  database, read as a file, with no lock taken, so a database being written is read as it is or as busy), `kernel_sources` with
  its parts (`/dev/kmsg`, the journal of the boot before, ext4 counters, pstore dumps, taint flags, read-only remounts).
- **The BMC.** `ipmi`, `ipmi_frame` and `ipmi_device` (the IPMI device), `sel` and `sdr` (event log entries and sensor names),
  `sel_source` (the reader of the event log), `bmc` and `ipmi_lan` (the BMC's LAN address and MAC).
- **The workers.** `hardware_sources`: `poll` (one read handed to the keeper), `run` (a read, then a wait, until the sleeper says
  stop), `start_source` (a source's worker on a `Dispatch`; production is a detached komira `NamedThread`), `for_host` (the closed
  set of a Linux host's six sources, none on a Mac), `at_host` and `start_host`.
- **The Mac's hardware.** `mac_health` (the panic reports with the unexpected restart, the capacity, `for_host` for a Mac's four
  sources), `mac_panic` (a report parsed and classified), `mac_capacity` (`sysctl` and `system_profiler`), `mac_disk`
  (`diskutil`'s SMART verdict), `mac_thermal` (`pmset` and `powermetrics`, the rule and its mark), `mac_runs` (the `runs` ring of
  launchd jobs), `mac_run` and `mac_json` (what they share).
- **The harness.** `testing_*` modules, which the tests share and no production module imports.

## Where the port differs from the Rust

Everywhere: a trait object is a generic bound or a struct of concrete types; a `Result<_, E>` is `raises E` with an error whose
text is the Rust `Display`; a `BTreeMap` or `BTreeSet` is a list kept sorted in byte order; a duration is in milliseconds or
seconds as a plain number; text is split at ASCII white space where Rust splits at Unicode white space; and the generated
`HardwareEvent` has no equality, so tests compare fields or a rendered text. A Mac's hardware (its panic reports, capacity, disk and
thermal sources, the `runs` ring, the boot time through `sysctl`) is here too, in the `mac_*` modules listed below.

- **health_state, health_state_io.** Split in two for the 1000-line bound. A null member reads as its default and a struct
  member named twice reads its first (more lenient than serde); the parse error text is komira's, not serde_json's with line and
  column.
- **host_health.** `HealthKeeper[L, P]` is generic over its log and its shutdown probe, and a handle (copies share one keeper,
  through an `ArcPointer` and a spin lock; a lock cannot be poisoned). `at_host` takes the root and OpenRC's run directory, which
  the Rust reads from fixed places, and returns the keeper by value. If the health cannot be encoded its length counts as past the
  bound (one arm no test can reach). `HealthKeeper.runs` keeps a Mac's `runs` ring (`mac_runs.record`), and a Mac's boot time is read through the `CommandRunner` that `BootFacts.read(...)` and `at_host` take (`sysctl -n kern.boottime`).
- **capacity, filesystems.** komira's `statvfs` gives no mount flags, so a usage is never read-only (the Linux mount list already
  drops read-only mounts). A directory with a name that is not UTF-8 is refused by the listing: an SMBIOS directory with one reads
  as absent, a block or net directory as empty. `capacity_text` is an extra helper module.
- **serial_baseline, serial_baseline_files.** `SerialBaseline[R, C, L]` is generic over the command runner, the clock and the log;
  `at_host` gives one over the real `ProcessRunner`. The lock guards only reading and storing the last look and the owed flag, not
  the whole look. The Mac file replace is ported locally (`serial_baseline_files.replace`): its directories are made with the
  process umask, the temporary file is named after the pid in `/proc/self` and set to 0644. The command
  line is read once instead of twice. No poisoned-lock test (nothing to poison).
- **smart, smart_mark.** `smartctl` runs through the `CommandRunner` port with the program as the first word of the argument list;
  the real runner must be `ProcessRunner(MAX_STDOUT)`, and an output as long as that cap, or flagged cut by the runner, reads as
  "output past". The real runner hands the daemon's environment less the manager's variables. The error text of a runner that
  cannot run says so in plain words. Listing a disk directory uses komira's `list_dir`, which refuses a name that is not UTF-8
  (sysfs names are ASCII). `Path::exists` is a successful `real_path`. The mark is the Rust's JSON, read and written with komira's
  json; a mark of the wrong shape, or naming a member twice, is a first read. `smart_mark` is split out for the 1000-line bound.
- **hwmon.** Whole degrees are truncated toward zero explicitly. Sensor values are parsed by hand to accept what `i64::from_str`
  accepts (an optional sign, any number of leading zeros) and refuse overflow. A mark that is a JSON array is a first read.
- **rasdaemon, rasdaemon_mark, sqlite_read, sqlite_read_format.** komira's `libc` has no positioned read, so the database is
  read as a whole file snapshot at open and at each steady attempt (at most 256 MiB, refused beyond) and its change counter is
  read before and after; the path is resolved with `real_path` and opened without following a final link. Marks are written and
  read by hand to match serde_json's compact output; the error texts carry serde's wording without the "at line L column C"
  suffix. `lower` is ASCII only. A value's debug text is for text without escapes, and a real prints as Rust's `Display` for the
  cases the daemon sees. The source gives a mark only when it changed, reads the boot's start from `proc/stat` once, at its first
  read (0 when unreadable, which marks no record of the boot before).
- **kernel_sources and its parts** (`kernel_log`, `kernel_kmsg`, `kernel_journal`, `kernel_dumps`, `kernel_files`, `kernel_fs`,
  `kernel_marks`, `kernel_classify`, `kernel_text`). `journalctl`'s standard error is not available from the command port, so
  exit status 1 reads as "no boot before" (the Rust also wants "boot" in the message) and another failing status gives
  `journalctl ended with <how>: ` with an empty first line. `KernelLog` is generic over its kmsg and journal; `at_root` gives a
  `KernelSources` struct (and `log_at_root`, `files_at_root` give each alone) where the Rust gives a list of boxes. Journal lines
  are read with komira's strict json: an object naming a key twice reads its first member (serde_json reads the last). `/dev/kmsg`
  and pstore dump files are opened without following a final link (the Rust follows it). A pstore tail is read by chunks, keeping
  the last 256 KiB, because there is no seek (at most 512 KiB and a chunk in memory). `KernelBoot.of(keeper)` is here (not in a
  module of the keeper's), because `host_health` imports no source.
- **ipmi, ipmi_frame, ipmi_device.** komira's `libc` has no `poll`, so the receive ioctl is retried on `EAGAIN` with a 1 ms pause
  under a one-second monotonic deadline (generic over a clock and a pause, so tests use a manual clock); the driver returns at
  once when no message is queued, so the behaviour is that of poll then ioctl. The "get my address" ioctl is skipped: the BMC is
  always addressed as the system interface at lun 0. The device is opened for each question; the lock belongs to a `DevIpmi`
  value and its copies, not the process. An `EAGAIN` that ran out is `IoError.os(11)` of kind other (the Rust has `WouldBlock`).
- **sel, sel_tables, sel_mark, sel_source, sdr.** The tables are text tables, one row per line, checked against the Rust's by
  script (44 sensor types, 96 offsets, 12 thresholds, the generic states). The mark is written and read by hand to match
  serde_json. `SelReader[P]` is generic over its BMC port; the count of failures in a row stops at 1000 (the Rust saturates at
  `u32::MAX`; the wait is the same). `Decoded.counted` is an optional text.
- **ipmi_lan, bmc.** `ipmi_lan` is a stand-in for the `Ipmi` trait, `parse_lan_mac`, `parse_lan_ip` and `bmc_lan` of
  `hostkeeper_enroll`, which step H18 moves; the tests of enrollment's claims are H18's.
- **hardware_sources.** The sources are the concrete types of `HostSources` (six, held until `start_sources` takes each to its
  worker), and the Rust `start` over a list is `start_source`, one source at a time (a source is movable only); the sleeper is
  copied for each worker where the Rust takes a function that makes one; the dispatch (`Dispatch`, `ThreadDispatch`) is here until
  the link's package (step H18) has its own. A thread that cannot start is a line in the log, never a panic. Its tests run a
  worker in place (`InlineDispatch`) or count the starts (`CountingDispatch`), so no test races a thread. There are no Mac
  sources.
- **The Mac's hardware** (`mac_health`, `mac_panic`, `mac_capacity`, `mac_disk`, `mac_thermal`, `mac_runs`, `mac_run`, `mac_json`;
  the Mac's boot time in `boot_time`). They are in this package, not in `hostkeeper_daemon_mac`, because `hardware_sources` starts
  them and `hostkeeper_daemon_mac` is built on the packages above this one. Each program (`sysctl`, `system_profiler`, `diskutil`,
  `pmset`, `powermetrics`) runs through a `CommandRunner` with the program first in the argv; `for_host` gives the real
  `ProcessRunner`s and the tests give a scripted one. A JSON or property list is read with komira's `json` and `plist`, by the shape
  serde's derive reads. `HostReportDir` reads a report without following a link, and a file name that is not UTF-8 fails the
  listing. The sources are not started by the daemon yet: the daemon's health wiring comes with the links (step H18).
- **Tests.** Fixtures reach a test as `fixtures/<dir>/<file>` through the BUCK `test_data`. The SMART recordings are held as
  text in `testing_smart_fixtures`. The SQLite writer of the rasdaemon tests is each test file's own, over komira's `db_sqlite`
  (the package takes the driver for its tests alone). A test that makes a scratch directory ends by naming it, because Mojo
  destroys a value after its last use. The Rust tests that need the heartbeat loop (step H18), enrollment's claims, or a Mac
  (the Rust's `the_macs_own_programs_give_its_capacity`, which runs on a Mac only) are listed in their test file's header as not
  ported.
