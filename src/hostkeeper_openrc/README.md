# hostkeeper_openrc

The OpenRC side of the daemon in Mojo: the port of the Rust crate `hostkeeper-openrc` (`crates/hostkeeper-openrc`), step H19
of [the design page](../../docs/design/mojo-hostkeeper.md). The Rust crate stays the one a release ships; this package is
built and tested beside it, and the switch is a later step. Every module is imported by its path
(`from hostkeeper_openrc.manager import state_of`).

- `rc_service`: `RcService`, the unit control of an OpenRC host (`UnitControl` of hostkeeper_placed): `rc-service <service>
  stop`, `start` or `status` through a `CommandLauncher`, nothing for `daemon_reload`; and `service_name`, the check that a unit is the name of an OpenRC
  service (1 to 255 bytes of ASCII letters, digits, dot, underscore and hyphen, the first a letter or a digit), so that
  `rc-service` never reads it as an option or a path.
- `manager`: `OpenrcServiceManager`, the observer's service manager. A service with no init script is not found and nothing
  runs; otherwise the exit of `rc-service <service> status` is the state (`state_of`), and the pid of a started service is
  the one in its `child_pid` file (`parse_child_pid`).
- `launcher`, `launcher_parts`: `OpenrcLauncher`, the step launcher. Each step is a child in a process group of its own, in a
  clean environment, with its output kept in two rings; its bound sends SIGTERM and, a stop timeout later on the injected
  clock, SIGKILL to the whole group; when the leader ends, the rest of the group gets SIGKILL; a file in the steps directory
  names each running step so that a daemon started again can stop it. `launcher_parts` holds the decisions on values (the
  watch, the checks of a call, the text of a process's stat and of a step's file) and the capture of the output.
- `testing`: what the tests stand on: a clock that moves when it is read, a log that keeps what it is given, a rig (a scratch
  directory and a launcher over it), shell scripts as steps, and reads of the process table.

Where the port differs from the Rust, a module's header says so. The decisions that recur:

- Ports are type parameters (`OpenrcServiceManager[R]` over a command runner, `OpenrcLauncher[C, L]` over a clock and a log),
  and a launcher with no log holds a `NoLog`.
- A launcher is a handle: its copies run, and stop, the same units.
- A time is a number of milliseconds or seconds, named as such.
- The launcher reads its children's output in its own loop, on non-blocking descriptors, where Rust has a thread for each
  stream; the clock is read once every 50 milliseconds of real time while a step runs, and no test asserts a time.

## Examples

A service name is a file name that `rc-service` cannot read as an option or a path; the check says which name it refused:

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from hostkeeper_openrc.rc_service import service_name

assert_equal(service_name("net.eth0"), "net.eth0")
var refused = String()
try:
    _ = service_name("-s")
except e:
    refused = String(e)
assert_equal(refused, '"-s" is not the name of an OpenRC service')
```

The exits of `rc-service status` and the text of a `child_pid` file read as OpenRC means them:

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from hostkeeper_observe.ports import ActiveState
from hostkeeper_openrc.manager import parse_child_pid, state_of

var crashed = state_of(32).value().copy()
assert_true(crashed.active == ActiveState.FAILED)
assert_equal(crashed.words, "crashed")
assert_false(Bool(state_of(5)))
assert_equal(parse_child_pid("123\n").value(), UInt32(123))
assert_false(Bool(parse_child_pid("0")))
```

A step is a script run in a process group of its own; its exit and the last line it printed are what the launcher reports (the
clock is the fake the tests use, which stands still, so the bound never passes). The launcher is Linux's, as the Rust's tests of
it are (`#![cfg(target_os = "linux")]`): it finds a step's process in `/proc`, so on a Mac the example below runs nothing, and the
tests of the launcher (`tests/test_launcher.mojo`, `test_launcher_escapee.mojo`, `test_launcher_stop.mojo`) are not built there:

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from std.sys import CompilationTarget

from runtime_paths import test_tmpdir

from hostkeeper_hook import Step
from hostkeeper_openrc.launcher import openrc_launcher
from hostkeeper_steps._sys import chmod, join, write_atomic
from hostkeeper_steps.fakes import FakeClock, scratch
from hostkeeper_steps.launcher import Bound, Invocation, StepCall

comptime if CompilationTarget.is_linux():
    var dir = scratch(test_tmpdir(), "readme_openrc")
    write_atomic(dir, "hook", String("#!/bin/sh\necho ready\nexit 75\n").as_bytes())
    chmod(join(dir, "hook"), 0o755)
    var launcher = openrc_launcher(join(dir, "steps"), FakeClock())
    var call = StepCall(
        "web",
        Invocation(Step.CUTOVER, Optional[String](), Optional[String]("/var/lib/updater/params.toml")),
        List[String](),
        join(dir, "hook"),
        "updater-web-cutover-1",
        Bound.seconds(60),
    )
    var got = launcher.run(call)
    assert_equal(got.code.value(), 75)
    assert_equal(got.last_line.value(), "ready")
else:
    print("skipped: the openrc launcher example: the Rust launcher tests are Linux-only, a Mac has no OpenRC")
```
