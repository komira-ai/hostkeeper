# =============================================================================
# test_observer_probes.mojo -- the observer against the fakes, part 2: the health probes, the unmonitored service, the
# manifest it reads and the stable reason tokens. The port of the second half of crates/hostkeeper-observe/tests/observer.rs
# (the first half is test_observer.mojo).
# =============================================================================
#
# Ported here: only_a_2xx_is_healthy, port_placeholder_fills_from_the_number_after_at,
# one_probe_per_active_instance_and_all_must_pass, an_unmonitored_service_with_a_health_url_is_probed_once,
# old_step_records_and_manifests_without_health_still_observe, reason_tokens_are_stable.
# Not ported: none.
#
# Changes from the Rust: the Rust Result-scripting of the fakes is split in two (`then` and `then_error`); the tables of
# cases are helper calls, one per row; the manifest of tierstore 1.5.0 is built field by field from hostkeeper_config.
# =============================================================================

from hostkeeper_config.hostkeeper_version import HostkeeperVersion
from hostkeeper_config.manifest import FileEntry, Hook, Manifest, Timeouts
from hostkeeper_config.names import ServiceName, Version
from hostkeeper_config.platform import Platform
from toml import TomlKind, TomlValue

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_observe.error import ObserveError
from hostkeeper_observe.fake import FakeExpectedExe, FakeHealthClient, FakeProcessProbe, FakeServiceManager
from hostkeeper_observe.limits import Digest, digest_of, hex_digest
from hostkeeper_observe.observe import (
    Current,
    HealthView,
    Observation,
    ObserveOptions,
    ServiceInput,
    ServiceState,
    UnhealthyReason,
    UnobservedReason,
    VersionView,
)
from hostkeeper_observe.observer import Observer
from hostkeeper_observe.ports import ActiveState, Deadline, ExeStat, HealthReply, ProcessIdentity, UnitState

comptime A = "tierstore@9301.service"
"""The first instance of the run set."""
comptime B = "tierstore@9302.service"
"""The second instance of the run set."""
comptime URL_A = "http://127.0.0.1:9301/healthz"
"""The health URL of the first instance."""
comptime URL_B = "http://127.0.0.1:9302/healthz"
"""The health URL of the second instance."""
comptime PID: UInt32 = 101
"""The main process of the serving instance."""

comptime _Obs = Observer[FakeServiceManager, FakeProcessProbe, FakeHealthClient, FakeExpectedExe]
"""The observer over the four fakes."""


def _deadline() -> Deadline:
    """The deadline of every round: 2 seconds to connect, 3 to read."""
    return Deadline(UInt64(2000), UInt64(3000))


def _exe() -> Digest:
    """The sealed executable's digest."""
    return digest_of(UInt8(7))


def _wrapper() -> Digest:
    """The digest of a wrapper binary."""
    return digest_of(UInt8(9))


def _stat() -> ExeStat:
    """The stat of the sealed executable."""
    return ExeStat(UInt64(50000000), Int64(1000), Int64(5))


def _some(text: String) -> Optional[String]:
    """A present optional text."""
    return Optional[String](text)


def _pid(n: UInt32) -> Optional[UInt32]:
    """A present main process id."""
    return Optional[UInt32](n)


def _joined(items: List[String]) -> String:
    """The items as one text, each ended by a bar."""
    var out = String()
    for i in range(len(items)):
        out += items[i] + "|"
    return out^


def _one(a: String) -> List[String]:
    """A list of one text."""
    var out = List[String]()
    out.append(a)
    return out^


def _two(a: String, b: String) -> List[String]:
    """A list of two texts."""
    var out = List[String]()
    out.append(a)
    out.append(b)
    return out^


def _four(a: String, b: String, c: String, d: String) -> List[String]:
    """A list of four texts."""
    var out = List[String]()
    out.append(a)
    out.append(b)
    out.append(c)
    out.append(d)
    return out^


struct _Rig(Movable):
    """An observer over fakes, and a handle of each fake to script and read."""

    var manager: FakeServiceManager
    var process: FakeProcessProbe
    var health: FakeHealthClient
    var expected: FakeExpectedExe
    var observer: _Obs

    def __init__(out self, options: ObserveOptions):
        var manager = FakeServiceManager()
        var process = FakeProcessProbe()
        var health = FakeHealthClient()
        var expected = FakeExpectedExe()
        self.observer = _Obs(manager.copy(), process.copy(), health.copy(), expected.copy(), options)
        self.manager = manager^
        self.process = process^
        self.health = health^
        self.expected = expected^

    def serving(self):
        """Tierstore 1.5.0 as on a host mid-life: the first instance serving as pid 101 with the sealed executable and a
        healthy URL, the second a standby that is inactive."""
        self.manager.set(A, ActiveState.ACTIVE, _pid(PID))
        self.manager.set(B, ActiveState.INACTIVE, None)
        self.process.set(PID, UInt64(5000), _stat(), _exe())
        self.expected.seal("tierstore", "1.5.0", _exe())
        self.health.answer(URL_A, UInt16(200))

    def observe(self, svc: ServiceInput) -> Observation:
        """One round over the rig's fakes."""
        return self.observer.observe(svc, _deadline())


def _rig() -> _Rig:
    """A rig with the default options."""
    return _Rig(ObserveOptions())


def _with_current(run: List[String], url: Optional[String], recorded: Optional[String]) -> ServiceInput:
    """Tierstore whose current runs `run` and probes `url`, recorded at `recorded`."""
    return ServiceInput("tierstore", Optional[Current](Current(run.copy(), url.copy())), recorded.copy())


def _tierstore(recorded: Optional[String]) -> ServiceInput:
    """Tierstore with the run set and health URL of the design's example, at `recorded`."""
    return _with_current(_two(A, B), _some("http://127.0.0.1:{port}/healthz"), recorded)


def _unit(active: ActiveState, main_pid: Optional[UInt32]) -> UnitState:
    """A unit in `active` with `main_pid` and no restart counter."""
    return UnitState(active, "running", main_pid.copy(), None)


def _confirmed(version: String) -> VersionView:
    """The recorded version, confirmed by the hash."""
    return VersionView.recorded(version, True)


def _unconfirmed(version: String) -> VersionView:
    """The recorded version, not confirmed."""
    return VersionView.recorded(version, False)


def _unobserved(reason: UnobservedReason, detail: String) -> ServiceState:
    """A discarded round."""
    return ServiceState.unobserved(reason, detail)


def _process_error(pid: UInt32, why: String) -> ObserveError:
    """A process that cannot be read."""
    return ObserveError.process(pid, why)


def _token_is(seen: Observation, want: String) raises:
    """The observation's reason token is `want`."""
    var token = seen.reason_token()
    assert_true(Bool(token), "no reason token, wanted " + want)
    assert_equal(token.value(), want)


def _no_token(seen: Observation) raises:
    """The observation is plainly live, healthy and confirmed: it has no reason token."""
    var token = seen.reason_token()
    assert_false(Bool(token), "unexpected reason token")


def _unhealthy(reason: UnhealthyReason) -> HealthView:
    """An unhealthy view."""
    return HealthView.unhealthy(reason)


def _serving_answering(status: UInt16) -> _Rig:
    """A serving rig whose first instance's URL answers `status`."""
    var r = _rig()
    r.serving()
    r.health.answer(URL_A, status)
    return r^


def _health_at(status: UInt16) raises -> HealthView:
    """The health of tierstore when its first instance's URL answers `status`."""
    var r = _serving_answering(status)
    var seen = r.observe(_tierstore(_some("1.5.0")))
    return seen.health.copy()


# Catches a status outside 2xx read as healthy, or a 2xx read as unhealthy.
def test_only_a_2xx_is_healthy() raises:
    assert_true(_health_at(UInt16(199)) == _unhealthy(UnhealthyReason.STATUS_NON_2XX), "199")
    assert_true(_health_at(UInt16(200)) == HealthView.healthy(), "200")
    assert_true(_health_at(UInt16(204)) == HealthView.healthy(), "204")
    assert_true(_health_at(UInt16(299)) == HealthView.healthy(), "299")
    assert_true(_health_at(UInt16(300)) == _unhealthy(UnhealthyReason.REDIRECT), "300")
    assert_true(_health_at(UInt16(399)) == _unhealthy(UnhealthyReason.REDIRECT), "399")
    assert_true(_health_at(UInt16(404)) == _unhealthy(UnhealthyReason.STATUS_NON_2XX), "404")
    assert_true(_health_at(UInt16(500)) == _unhealthy(UnhealthyReason.STATUS_NON_2XX), "500")


# Catches `{port}` filled from anything but the number after the instance's `@`, and an instance with no such number being
# probed at all.
def test_port_placeholder_fills_from_the_number_after_at() raises:
    var r = _rig()
    r.serving()
    _ = r.observe(_tierstore(_some("1.5.0")))
    assert_equal(_joined(r.health.requests()), _joined(_one(URL_A)))

    var units = List[String]()
    units.append("tierstore@blue.service")
    units.append("tierstore.service")
    units.append("tierstore@0.service")
    units.append("tierstore@70000.service")
    units.append("tierstore@+93.service")
    units.append("tierstore@9303")
    units.append("tiercache@9303.service")
    for i in range(len(units)):
        var unit = units[i]
        var bad = _rig()
        bad.manager.set(unit, ActiveState.ACTIVE, None)
        var seen = bad.observe(
            _with_current(_one(unit), _some("http://127.0.0.1:{port}/healthz"), _some("1.5.0"))
        )
        assert_true(seen.health == _unhealthy(UnhealthyReason.URL_INVALID), unit)
        _token_is(seen, "url_invalid")
        assert_equal(len(bad.health.requests()), 0, unit)

    # A URL the probe refuses (a name, not a loopback literal) is invalid, and not asked.
    var named = _rig()
    named.serving()
    var svc = _with_current(_one(A), _some("http://localhost:{port}/healthz"), _some("1.5.0"))
    assert_true(named.observe(svc).health == _unhealthy(UnhealthyReason.URL_INVALID))
    assert_equal(len(named.health.requests()), 0)


def _both(a: UInt16, b: Optional[UInt16]) raises -> HealthView:
    """The health when both instances are active, the first answering `a` and the second `b` (not answering when none)."""
    var r = _rig()
    r.serving()
    r.manager.set(B, ActiveState.ACTIVE, _pid(UInt32(102)))
    r.health.answer(URL_A, a)
    if b:
        r.health.answer(URL_B, b.value())
    var seen = r.observe(_tierstore(_some("1.5.0")))
    assert_equal(_joined(r.health.requests()), _joined(_two(URL_A, URL_B)))
    return seen.health.copy()


# Catches one probe standing for the whole run set, a failing instance hidden by a passing one, or a URL with no
# placeholder asked once for several instances.
def test_one_probe_per_active_instance_and_all_must_pass() raises:
    assert_true(_both(UInt16(200), Optional[UInt16](UInt16(204))) == HealthView.healthy())
    assert_true(
        _both(UInt16(200), Optional[UInt16](UInt16(500))) == _unhealthy(UnhealthyReason.STATUS_NON_2XX)
    )
    assert_true(
        _both(UInt16(500), Optional[UInt16](UInt16(200))) == _unhealthy(UnhealthyReason.STATUS_NON_2XX)
    )
    # The first failure in run order is the one reported.
    assert_true(_both(UInt16(302), Optional[UInt16](UInt16(500))) == _unhealthy(UnhealthyReason.REDIRECT))
    # An active instance whose URL does not answer: up and not answering.
    assert_true(_both(UInt16(200), None) == _unhealthy(UnhealthyReason.UNREACHABLE))

    var fixed = _rig()
    fixed.serving()
    fixed.manager.set(B, ActiveState.ACTIVE, _pid(UInt32(102)))
    fixed.health.answer("http://127.0.0.1:8080/ready?deep=1", UInt16(200))
    var svc = _with_current(_two(A, B), _some("http://127.0.0.1:8080/ready?deep=1"), _some("1.5.0"))
    assert_true(fixed.observe(svc).health == HealthView.healthy())
    assert_equal(len(fixed.health.requests()), 2)

    # A one-off answer comes before the steady one.
    var once = _rig()
    once.serving()
    once.health.then(URL_A, HealthReply(UInt16(503), 0, List[UInt8]()))
    var tier = _tierstore(_some("1.5.0"))
    assert_true(once.observe(tier).health == _unhealthy(UnhealthyReason.STATUS_NON_2XX))
    assert_true(once.observe(tier).health == HealthView.healthy())


def _manifest(run: List[String], health_url: Optional[String]) raises -> Manifest:
    """The manifest of tierstore 1.5.0 as the daemon builds it from a version's `target.json`, with `run` as its run units
    and `health_url` as its health URL."""
    var command = List[String]()
    command.append("bin/tierstore")
    command.append("update-hook")
    var hook = Hook(
        command^,
        Optional[String](),
        Optional[String](),
        Optional[String](),
        UInt64(1600),
        Optional[UInt64](),
        UInt32(3),
        Timeouts(
            Optional[UInt64](),
            UInt64(300),
            UInt64(1000),
            UInt64(600),
            UInt64(1300),
            Optional[UInt64](),
        ),
        Optional[UInt64](),
    )
    return Manifest(
        ServiceName.parse("tierstore"),
        Version.parse("1.5.0"),
        Platform.LINUX_X86_64,
        HostkeeperVersion(UInt64(0), UInt64(4), UInt64(0)),
        hook^,
        _one("tierstore@.service"),
        run.copy(),
        health_url.copy(),
        List[FileEntry](),
        TomlValue(TomlKind.TABLE),
    )


def _unmonitored_case(
    status: Optional[UInt16], url: String, want: HealthView, token: Optional[String]
) raises:
    """One row of the unmonitored table: tierstore with no run unit and the health URL `url`, whose first instance's URL
    answers `status` (not at all when none)."""
    var r = _rig()
    if status:
        r.health.answer(URL_A, status.value())
    var seen = r.observe(_with_current(List[String](), _some(url), _some("1.5.0")))
    var what = url + " " + String(status.value() if status else UInt16(0))
    assert_true(seen.state == ServiceState.unmonitored(), what)
    assert_true(seen.version == VersionView.not_live(), what)
    assert_true(seen.health == want, what)
    if token:
        _token_is(seen, token.value())
    else:
        _token_is(seen, "unmonitored")
    var asked = 0
    if "{port}" not in url:
        asked = 1
    assert_equal(len(r.health.requests()), asked, what)
    assert_equal(len(r.manager.calls()), 0)
    assert_equal(len(r.process.calls()), 0)


# Catches a service with no run units whose manifest has a health URL being left unprobed, or probed for anything but that
# URL once: a 2xx is healthy, any other answer and no answer are unhealthy, a `{port}` URL (no instance to fill it from) is
# invalid and not asked, and a probe that cannot be made is `unobserved`. Neither the service manager nor the process is
# asked.
def test_an_unmonitored_service_with_a_health_url_is_probed_once() raises:
    _unmonitored_case(Optional[UInt16](UInt16(200)), URL_A, HealthView.healthy(), None)
    _unmonitored_case(
        Optional[UInt16](UInt16(500)),
        URL_A,
        _unhealthy(UnhealthyReason.STATUS_NON_2XX),
        _some("status_non_2xx"),
    )
    _unmonitored_case(
        Optional[UInt16](UInt16(301)), URL_A, _unhealthy(UnhealthyReason.REDIRECT), _some("redirect")
    )
    _unmonitored_case(None, URL_A, _unhealthy(UnhealthyReason.UNREACHABLE), _some("unreachable"))
    _unmonitored_case(
        Optional[UInt16](UInt16(200)),
        "http://127.0.0.1:{port}/healthz",
        _unhealthy(UnhealthyReason.URL_INVALID),
        _some("url_invalid"),
    )

    var broken = _rig()
    broken.health.then_error(URL_A, ObserveError.probe(URL_A, "too many open files"))
    assert_true(
        broken.observe(_with_current(List[String](), _some(URL_A), None)).state
        == _unobserved(
            UnobservedReason.HEALTH_ERROR,
            "tierstore: the probe of http://127.0.0.1:9301/healthz could not be made: too many open files",
        )
    )


# Catches a manifest without a health URL, or without run units, failing to observe: both shapes shipped before health was
# observed and stay valid.
def test_old_step_records_and_manifests_without_health_still_observe() raises:
    var current = Current.from_manifest(_manifest(_one(A), None))
    assert_true(current == Current(_one(A), None))
    var r = _rig()
    r.serving()
    var svc = _tierstore(_some("1.5.0"))
    svc.current = Optional[Current](current^)
    var seen = r.observe(svc)
    assert_true(seen.state == ServiceState.live())
    assert_true(seen.version == _confirmed("1.5.0"))
    assert_true(seen.health == HealthView.not_probed())
    assert_equal(len(r.health.requests()), 0)

    var no_run = Current.from_manifest(_manifest(List[String](), None))
    assert_equal(len(no_run.run), 0)
    var svc2 = _tierstore(_some("1.5.0"))
    svc2.current = Optional[Current](no_run^)
    var seen2 = r.observe(svc2)
    assert_true(seen2.state == ServiceState.unmonitored())
    _token_is(seen2, "unmonitored")


# Catches a reason token that changes spelling: the daemon's status shows these.
def test_reason_tokens_are_stable() raises:
    assert_equal(UnobservedReason.MANAGER_ERROR.token(), "manager_error")
    assert_equal(UnobservedReason.PROC_ERROR.token(), "proc_error")
    assert_equal(UnobservedReason.HEALTH_ERROR.token(), "health_error")
    assert_equal(UnobservedReason.CHANGED_DURING_ROUND.token(), "changed_during_round")
    assert_equal(UnhealthyReason.STATUS_NON_2XX.token(), "status_non_2xx")
    assert_equal(UnhealthyReason.REDIRECT.token(), "redirect")
    assert_equal(UnhealthyReason.UNREACHABLE.token(), "unreachable")
    assert_equal(UnhealthyReason.URL_INVALID.token(), "url_invalid")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
