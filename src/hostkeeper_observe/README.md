# hostkeeper_observe

The service observer of the hostkeeper daemon in Mojo: the port of the Rust crate `hostkeeper-observe`
(`crates/hostkeeper-observe`), step H19 of [the design page](../../docs/design/mojo-hostkeeper.md). The Rust crate stays the
one a release ships; this package is built and tested beside it, and the switch is a later step. Every module is imported by
its path (`from hostkeeper_observe.observer import Observer`).

- `observe`, `observer`: the values of one observation (`ServiceInput`, `ServiceState`, `VersionView`, `HealthView`,
  `Observation`) and `Observer`, which makes one from four ports: one consistent snapshot of a service from the service
  manager, the running process and the health URL.
- `beat`, `restarts`: `beat_health`, the `Health` and version an observation puts in the heartbeat, and `RestartWindow`, which
  counts the restarts of the last ten minutes across observations.
- `ports`, `error`, `limits`: the ports (`ServiceManager`, `ProcessProbe`, `HealthClient`, `ExpectedExe`, `CommandRunner`) with
  the values they answer with, their typed errors (`ObserveError`, `RunError`), and the limits, the `Digest` and the text
  helpers the others share.
- `url`, `health`: `HealthUrl` (a loopback `http` URL only) and `HttpHealthClient`, one GET over a `Connect`; `TcpConnect` is
  the real transport.
- `systemd`, `command`, `proc`, `socket`: the real adapters: `systemctl show` read into a unit's state and restarts, a child
  process with a bounded output and a deadline, `/proc` for a process's identity and executable, and the stale registration
  socket.
- `fake`, `fake_io`: the fakes of every port and of the transport, for the tests of this package and the daemon's.

Where the port differs from the Rust, a module's header says so. The decisions that recur:

- A Rust `Duration` is milliseconds (`connect_ms`, `read_ms`, `deadline_ms`); `[u8; 32]` is `Digest`, the array komira's `sha256`
  gives.
- The ports (`Ports`, the struct of four boxes) are the four type parameters of `Observer`; its traits are traits of handles, so a
  copy of a fake or of an observer shares what is behind it (an `ArcPointer` and a spin lock, in place of Rust's `Arc<Mutex>`).
- An enum with data is a struct with a `kind` and the fields of every case; an enum without is a struct over an integer. Each
  writes its Rust `Debug` form, and the errors write their `thiserror` text.
- A Rust `Result` is a typed raise (`raises ObserveError`). The Rust scripting of a fake with a `Result` is two methods, `then`
  and `then_error`.
- `VersionView` keeps the version of both `RECORDED` and `MISMATCH` in `version`.

## Examples

A tierstore instance that serves as process 101, with its sealed executable and a URL that answers 200, is live, healthy and
confirmed; the beat is healthy with the recorded version, and the observation has no reason to say otherwise:

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from hostkeeper_proto.agent import Health

from hostkeeper_observe.beat import beat_health
from hostkeeper_observe.fake import FakeExpectedExe, FakeHealthClient, FakeProcessProbe, FakeServiceManager
from hostkeeper_observe.limits import digest_of
from hostkeeper_observe.observe import Current, ObserveOptions, ServiceInput, ServiceState, VersionView
from hostkeeper_observe.observer import Observer
from hostkeeper_observe.ports import ActiveState, Deadline, ExeStat

var manager = FakeServiceManager()
manager.set("tierstore@9301.service", ActiveState.ACTIVE, Optional[UInt32](UInt32(101)))
var process = FakeProcessProbe()
process.set(UInt32(101), UInt64(5000), ExeStat(UInt64(1000), Int64(1), Int64(0)), digest_of(UInt8(7)))
var expected = FakeExpectedExe()
expected.seal("tierstore", "1.5.0", digest_of(UInt8(7)))
var health = FakeHealthClient()
health.answer("http://127.0.0.1:9301/healthz", UInt16(200))
var observer = Observer(manager.copy(), process.copy(), health.copy(), expected.copy(), ObserveOptions())

var run = List[String]()
run.append("tierstore@9301.service")
var svc = ServiceInput(
    "tierstore",
    Optional[Current](Current(run^, Optional[String]("http://127.0.0.1:{port}/healthz"))),
    Optional[String]("1.5.0"),
)
var seen = observer.observe(svc, Deadline(UInt64(1000), UInt64(1000)))
assert_true(seen.state == ServiceState.live())
assert_true(seen.version == VersionView.recorded("1.5.0", True))
assert_false(Bool(seen.reason_token()))
var beat = beat_health(seen)
assert_equal(beat[0].value, Health.HEALTH_HEALTHY)
assert_equal(beat[1].value(), "1.5.0")
```

A unit the manager cannot be asked about is never read as stopped: the round is `unobserved`, with the reason and what the
manager said:

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from hostkeeper_observe.fake import FakeExpectedExe, FakeHealthClient, FakeProcessProbe, FakeServiceManager
from hostkeeper_observe.observe import Current, ObserveOptions, ServiceInput, ServiceState, UnobservedReason
from hostkeeper_observe.observer import Observer
from hostkeeper_observe.ports import Deadline

var manager = FakeServiceManager()
manager.fail("web.service")
var observer = Observer(
    manager.copy(), FakeProcessProbe(), FakeHealthClient(), FakeExpectedExe(), ObserveOptions()
)
var run = List[String]()
run.append("web.service")
var svc = ServiceInput("web", Optional[Current](Current(run^, None)), None)
var seen = observer.observe(svc, Deadline(UInt64(1000), UInt64(1000)))
assert_true(seen.state.kind == ServiceState.UNOBSERVED)
assert_true(seen.state.reason == UnobservedReason.MANAGER_ERROR)
assert_equal(seen.reason_token().value(), "unobserved")
assert_equal(seen.state.detail, "the service manager cannot tell the state of web.service: failed on command")
```

The restart window counts the rise since a unit's oldest observation in the last 600 seconds, so the first observation counts
none, and a count that fell (a deploy restarted the unit by hand) starts the window again:

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from hostkeeper_observe.observe import RunUnitRestarts
from hostkeeper_observe.ports import UnitRestarts
from hostkeeper_observe.restarts import RestartWindow

var window = RestartWindow()
var times = List[UInt64]()
var counts = List[UInt32]()
var recents = List[UInt32]()
times.append(UInt64(1000))
counts.append(80)
recents.append(0)
times.append(UInt64(1060))
counts.append(85)
recents.append(5)
times.append(UInt64(1100))
counts.append(0)
recents.append(0)
times.append(UInt64(1110))
counts.append(2)
recents.append(2)
for i in range(len(times)):
    var seen = List[RunUnitRestarts]()
    seen.append(RunUnitRestarts("web.service", UnitRestarts(counts[i], "exit-code", Optional[Int32](Int32(1)))))
    assert_equal(window.record("web", seen, times[i]).value().recent, recents[i])
```
