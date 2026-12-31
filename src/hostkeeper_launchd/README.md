# hostkeeper_launchd

The Mac's side of the daemon in Mojo: the port of the Rust crate `hostkeeper-launchd` (`crates/hostkeeper-launchd`), step H29
of [the design page](../../docs/design/mojo-hostkeeper.md). The Rust crate stays the one a release ships; this package is
built and tested beside it, and the switch is a later step. Every module is imported by its path
(`from hostkeeper_launchd.label import Label`).

- `label`: `Label`, the reverse-DNS label of a job (1 to 255 bytes of letters, digits, `.`, `_`, `-`): the daemon's, a step's,
  and the one `Label.from_unit` makes of a step unit name.
- `plist`: `daemon_plist`, `step_plist` and `service_plist`, byte for byte the goldens of `crates/hostkeeper-launchd/tests/golden`.
- `launchctl`: the `Launchctl` port (one command), its real runner `LaunchctlProcess`, the readers of `launchctl print` and
  `print-disabled` (`parse_print`, `parse_disabled`), `print_job`, `bootout_job` and the argument lists of the commands.
- `manager`: `LaunchdServiceManager`, the observer's service manager over `launchctl print`.
- `procid`: `LaunchdProcessProbe`, the observer's process probe over the `PidInfo` and `FileIdentity` ports.
- `bootid`: the boot id of a Mac from `kern.bootsessionuuid`.
- `unit_control`: `LaunchdUnitControl`, the linking side's `UnitControl` over `launchctl`, which waits for launchd to unload a job
  on an injected clock.
- `launcher`: `LaunchdLauncher`, the step launcher: each step a transient launchd job, read every `POLL_MS` until it ends, booted
  out at its bound. Time is the `Pace` port, so a test moves it by sleeping on a fake.
- `postinstall`: the script of the installer pkg.
- `stdin_process`: `StdinRun`, the runner of a program whose standard input is a pipe (a password goes there, never in an argument),
  its real runner `StdinProcess`, `run_ok` (an exit other than 0 is an error naming the step and the code alone) and the scripted
  `FakeStdinRun`.
- `testing`: what the tests stand on: `FakeLaunchctl`, `FakeLaunchd` (a stateful launchd), `FakePace`, `KeptLog`, `FakePidInfo` and
  `FakeFileIdentity`.
- `device_check`: the checks of the device program `launchd_device`, which release.yml's job `macos-device` runs as root on a Mac.

## Where the port differs from the Rust

Where a module's header says more, it is there. The decisions that recur:

- Ports are type parameters (`LaunchdLauncher[L, P, G]` over a `Launchctl`, a `Pace` and a `StepLog`; a launcher with no log holds
  a `NoLog`), and the fakes are handles whose copies share one state.
- A time is a number of milliseconds or seconds, named as such.
- `LaunchctlProcess` gives its child `PATH=/usr/bin:/bin:/usr/sbin:/sbin` where the Rust gives it no variable: komira reads an
  empty environment as the parent's. A deadline kills the child's whole process group.
- No FFI of this package's own: the boot id is `sysctl -n kern.bootsessionuuid` through a command runner, and the path of a pid is
  that of `ps -ww -o comm= -p <pid>`, where the Rust calls `proc_pidpath`. On a Mac the probe so cannot tell a path renamed over
  since the process started; it still detects a file replaced between its two reads.
- `FakeLaunchd` stands where the Rust tests' `SimLaunchd` did; its jobs end after a number of prints, with an `Ending`.
- Errors are structs with a `kind` and the fields of every case.

- `StdinProcess` (the runner of a program with input, in `stdin_process`) gives its child the same one variable `PATH`, writes the
  input from the caller's own thread where the Rust writes it from a thread of its own (a child that neither reads a long input nor
  ends holds the write; the inputs are passwords), and kills a process group at the deadline. `FakeStdinRun` and `StdinCall` are in
  `stdin_process`, not in `testing`.

Not ported: `platform` (it is `hostkeeper_config.platform`).

## Examples

The daemon's label, and the label of the job of a step unit:

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from hostkeeper_launchd.label import Label

assert_equal(Label.daemon().as_str(), "dev.hostkeeper.hostkeeper")
var label = Label.from_unit("updater-web-cutover-7")
assert_equal(label.as_str(), "dev.hostkeeper.hostkeeper.step.web.cutover.7")
```

A step is a launchd job. Here launchd is the fake the tests use, which ends the job at its first print, and the pace is the fake
that stands still until the launcher sleeps on it; the launcher reports the exit and the last line the step printed:

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from runtime_paths import test_tmpdir

from hostkeeper_hook import Step
from hostkeeper_launchd.launcher import LaunchdLauncher
from hostkeeper_launchd.testing import Ending, FakeLaunchd, FakePace
from hostkeeper_steps._sys import chmod, join, write_atomic
from hostkeeper_steps.fakes import scratch
from hostkeeper_steps.launcher import Bound, Invocation, StepCall
from hostkeeper_steps.step_log import NoLog

var dir = scratch(test_tmpdir(), "readme_launchd")
write_atomic(dir, "hook", String("#!/bin/sh\nexit 0\n").as_bytes())
chmod(join(dir, "hook"), 0o755)
var launchd = FakeLaunchd()
launchd.always_ends("dev.hostkeeper.hostkeeper.step.web.cutover.7", 0, Ending.exit(75, "ready\n", ""))
var launcher = LaunchdLauncher[FakeLaunchd, FakePace, NoLog](launchd.copy(), FakePace(), join(dir, "jobs"), NoLog())
var call = StepCall(
    "web",
    Invocation(Step.CUTOVER, Optional[String](), Optional[String]("/var/lib/updater/params.toml")),
    List[String](),
    join(dir, "hook"),
    "updater-web-cutover-7",
    Bound.seconds(60),
)
var got = launcher.run(call)
assert_equal(got.code.value(), 75)
assert_equal(got.last_line.value(), "ready")
```
