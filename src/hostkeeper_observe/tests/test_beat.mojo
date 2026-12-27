# =============================================================================
# test_beat.mojo -- from an observation to the heartbeat: the `Health` and version of a `ServiceBeat`, and the reason token
# the daemon's status shows. The port of crates/hostkeeper-observe/tests/beat.rs.
# =============================================================================
#
# Ported: a_hook_that_says_ok_while_the_service_is_down_never_bakes, beat_health_mapping_table,
# status_reports_the_reason_tokens_apart. Not ported: none.
#
# Changes from the Rust: the table of beat_health_mapping_table is one helper call per row (`_case`), numbered as the Rust
# numbers them; a `Health` is compared by its `value`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config._text import same_optional

from hostkeeper_hook import Step, Verdict
from hostkeeper_proto.agent import Health

from hostkeeper_observe.beat import beat_health
from hostkeeper_observe.fake import FakeExpectedExe, FakeHealthClient, FakeProcessProbe, FakeServiceManager
from hostkeeper_observe.limits import digest_of
from hostkeeper_observe.observe import (
    Current,
    HealthView,
    Observation,
    ObserveOptions,
    RunUnitRestarts,
    ServiceInput,
    ServiceState,
    UnhealthyReason,
    UnobservedReason,
    VersionView,
)
from hostkeeper_observe.observer import Observer
from hostkeeper_observe.ports import ActiveState, Deadline, ExeStat
from hostkeeper_steps.record import SCHEMA, HookSel, Progress, Record, State

comptime A = "tierstore@9301.service"
"""The first instance of the run set."""
comptime B = "tierstore@9302.service"
"""The second instance of the run set."""
comptime URL_A = "http://127.0.0.1:9301/healthz"
"""The health URL of the first instance."""

comptime _Obs = Observer[FakeServiceManager, FakeProcessProbe, FakeHealthClient, FakeExpectedExe]
"""The observer over the four fakes."""


def _deadline() -> Deadline:
    """The deadline of every round: one second to connect, one to read."""
    return Deadline(UInt64(1000), UInt64(1000))


def _repeat(text: String, times: Int) -> String:
    """`text` written `times` times."""
    var out = String()
    for _ in range(times):
        out += text
    return out^


def _succeeded_record() raises -> Record:
    """The step record of an update of tierstore to 1.5.0 whose `verify` exited 0 and ended the update `Succeeded`: what a
    hook that lies leaves behind."""
    return Record(
        SCHEMA,
        "tierstore",
        "1.5.0",
        _repeat("a", 64),
        _repeat("b", 64),
        Optional[String](),
        UInt64(7),
        "params.toml",
        Step.VERIFY,
        UInt32(1),
        State.finished(Verdict.succeeded(False), Optional[String]()),
        HookSel.NEW,
        Progress(),
    )


def _input(record: Record) -> ServiceInput:
    """What the daemon feeds the observer for a service whose last record is `record`: the version it names, and the
    manifest of `current`. The record's verdict has no field here to go to."""
    var run = List[String]()
    run.append(A)
    run.append(B)
    return ServiceInput(
        record.service.copy(),
        Optional[Current](Current(run^, Optional[String]("http://127.0.0.1:{port}/healthz"))),
        Optional[String](record.target_version.copy()),
    )


def _host(active: ActiveState, status: UInt16) -> _Obs:
    """A host whose run units are in `active` and whose health URL answers `status`."""
    var manager = FakeServiceManager()
    var pid = Optional[UInt32]()
    if active == ActiveState.ACTIVE:
        pid = Optional[UInt32](UInt32(101))
    manager.set(A, active, pid)
    manager.set(B, ActiveState.INACTIVE, None)
    var process = FakeProcessProbe()
    process.set(UInt32(101), UInt64(77), ExeStat(UInt64(10), Int64(1), Int64(0)), digest_of(UInt8(3)))
    var expected = FakeExpectedExe()
    expected.seal("tierstore", "1.5.0", digest_of(UInt8(3)))
    var health = FakeHealthClient()
    health.answer(URL_A, status)
    return _Obs(manager^, process^, health^, expected^, ObserveOptions())


def _beat_is(seen: Observation, want: Int, version: Optional[String], what: String) raises:
    """The beat of `seen` has health `want` and version `version`."""
    var beat = beat_health(seen)
    assert_equal(beat[0].value, want, what)
    assert_true(same_optional(beat[1], version), what)


# Catches a hook's verdict standing in for the service: the same `Succeeded` record gives an unhealthy beat while the units
# are down or the URL answers 500, and a healthy one only when the units run and the URL answers 200. Bake counts healthy
# beats, so it never advances on the hook's word alone.
def test_a_hook_that_says_ok_while_the_service_is_down_never_bakes() raises:
    var record = _succeeded_record()
    var svc = _input(record)
    var v = Optional[String]("1.5.0")

    var down = _host(ActiveState.INACTIVE, UInt16(200)).observe(svc, _deadline())
    assert_true(down.state == ServiceState.stopped())
    _beat_is(down, Health.HEALTH_UNHEALTHY, v, "down")
    assert_true(same_optional(down.reason_token(), Optional[String]("stopped")))

    var failing = _host(ActiveState.ACTIVE, UInt16(500)).observe(svc, _deadline())
    assert_true(failing.state == ServiceState.live())
    _beat_is(failing, Health.HEALTH_UNHEALTHY, v, "failing")
    assert_true(same_optional(failing.reason_token(), Optional[String]("status_non_2xx")))

    var serving = _host(ActiveState.ACTIVE, UInt16(200)).observe(svc, _deadline())
    _beat_is(serving, Health.HEALTH_HEALTHY, v, "serving")
    assert_false(Bool(serving.reason_token()))


def _observation(state: ServiceState, version: VersionView, health: HealthView) -> Observation:
    """An observation of tierstore recorded at 1.5.0."""
    return Observation(
        "tierstore",
        state.copy(),
        version.copy(),
        health.copy(),
        Optional[String]("1.5.0"),
        None,
        List[RunUnitRestarts](),
    )


def _recorded(confirmed: Bool) -> VersionView:
    """The recorded version 1.5.0, confirmed or not."""
    return VersionView.recorded("1.5.0", confirmed)


def _unhealthy(reason: UnhealthyReason) -> HealthView:
    """An unhealthy view."""
    return HealthView.unhealthy(reason)


def _mismatch() -> VersionView:
    """A running executable that is not the sealed one."""
    return VersionView.mismatch("1.5.0", "x")


def _case(
    n: Int,
    state: ServiceState,
    version: VersionView,
    health: HealthView,
    want: Int,
    versioned: Bool,
    token: Optional[String],
) raises:
    """One row of the mapping table: the observation's beat health and version, and its reason token."""
    var seen = _observation(state, version, health)
    var want_version = Optional[String]()
    if versioned:
        want_version = Optional[String]("1.5.0")
    _beat_is(seen, want, want_version, "case " + String(n) + ": " + String(seen))
    assert_true(same_optional(seen.reason_token(), token), "case " + String(n) + ": " + String(seen))


# Catches any shape of observation mapped to the wrong `Health`, version or reason token.
def test_beat_health_mapping_table() raises:
    var not_live = VersionView.not_live()
    var not_probed = HealthView.not_probed()
    var healthy = HealthView.healthy()
    var unobserved = ServiceState.unobserved(UnobservedReason.MANAGER_ERROR, "x")
    var absent = Optional[String]()
    _case(0, ServiceState.absent(), not_live, not_probed, Health.HEALTH_ABSENT, False, Optional[String]("absent"))
    _case(
        1,
        ServiceState.unmonitored(),
        not_live,
        not_probed,
        Health.HEALTH_UNSPECIFIED,
        True,
        Optional[String]("unmonitored"),
    )
    _case(
        2,
        ServiceState.unmonitored(),
        not_live,
        healthy,
        Health.HEALTH_HEALTHY,
        True,
        Optional[String]("unmonitored"),
    )
    _case(
        3,
        ServiceState.unmonitored(),
        not_live,
        _unhealthy(UnhealthyReason.UNREACHABLE),
        Health.HEALTH_UNHEALTHY,
        True,
        Optional[String]("unreachable"),
    )
    _case(
        4, ServiceState.stopped(), not_live, not_probed, Health.HEALTH_UNHEALTHY, True, Optional[String]("stopped")
    )
    _case(
        5,
        ServiceState.transitioning(),
        not_live,
        not_probed,
        Health.HEALTH_UNHEALTHY,
        True,
        Optional[String]("transitioning"),
    )
    _case(6, unobserved, not_live, not_probed, Health.HEALTH_UNHEALTHY, True, Optional[String]("unobserved"))
    _case(7, ServiceState.live(), _recorded(True), healthy, Health.HEALTH_HEALTHY, True, absent)
    _case(
        8,
        ServiceState.live(),
        _recorded(False),
        healthy,
        Health.HEALTH_HEALTHY,
        True,
        Optional[String]("version_unconfirmed"),
    )
    _case(
        9,
        ServiceState.live(),
        VersionView.unknown(),
        healthy,
        Health.HEALTH_HEALTHY,
        True,
        Optional[String]("version_unknown"),
    )
    _case(10, ServiceState.live(), _recorded(True), not_probed, Health.HEALTH_HEALTHY, True, absent)
    _case(
        11,
        ServiceState.live(),
        _recorded(False),
        not_probed,
        Health.HEALTH_HEALTHY,
        True,
        Optional[String]("version_unconfirmed"),
    )
    _case(
        12,
        ServiceState.live(),
        VersionView.unknown(),
        not_probed,
        Health.HEALTH_HEALTHY,
        True,
        Optional[String]("version_unknown"),
    )
    _case(
        13,
        ServiceState.live(),
        _mismatch(),
        healthy,
        Health.HEALTH_UNHEALTHY,
        True,
        Optional[String]("version_mismatch"),
    )
    _case(
        14,
        ServiceState.live(),
        _mismatch(),
        not_probed,
        Health.HEALTH_UNHEALTHY,
        True,
        Optional[String]("version_mismatch"),
    )
    _case(
        15,
        ServiceState.live(),
        _mismatch(),
        _unhealthy(UnhealthyReason.REDIRECT),
        Health.HEALTH_UNHEALTHY,
        True,
        Optional[String]("version_mismatch"),
    )
    _case(
        16,
        ServiceState.live(),
        _recorded(True),
        _unhealthy(UnhealthyReason.STATUS_NON_2XX),
        Health.HEALTH_UNHEALTHY,
        True,
        Optional[String]("status_non_2xx"),
    )
    _case(
        17,
        ServiceState.live(),
        _recorded(True),
        _unhealthy(UnhealthyReason.REDIRECT),
        Health.HEALTH_UNHEALTHY,
        True,
        Optional[String]("redirect"),
    )
    _case(
        18,
        ServiceState.live(),
        VersionView.unknown(),
        _unhealthy(UnhealthyReason.UNREACHABLE),
        Health.HEALTH_UNHEALTHY,
        True,
        Optional[String]("unreachable"),
    )
    _case(
        19,
        ServiceState.live(),
        _recorded(True),
        _unhealthy(UnhealthyReason.URL_INVALID),
        Health.HEALTH_UNHEALTHY,
        True,
        Optional[String]("url_invalid"),
    )

    # No version in the step record: an empty one in the beat.
    var unrecorded = _observation(ServiceState.stopped(), not_live, not_probed)
    unrecorded.recorded = None
    _beat_is(unrecorded, Health.HEALTH_UNHEALTHY, Optional[String](), "unrecorded")


# Catches the daemon's status losing the difference between a stopped service, one that runs the wrong executable, and one
# the daemon could not observe: three tokens, all different.
def test_status_reports_the_reason_tokens_apart() raises:
    var stopped = _observation(ServiceState.stopped(), VersionView.not_live(), HealthView.not_probed())
    var mismatch = _observation(ServiceState.live(), _mismatch(), HealthView.healthy())
    var unobserved = _observation(
        ServiceState.unobserved(UnobservedReason.PROC_ERROR, "x"), VersionView.not_live(), HealthView.not_probed()
    )
    assert_true(same_optional(stopped.reason_token(), Optional[String]("stopped")))
    assert_true(same_optional(mismatch.reason_token(), Optional[String]("version_mismatch")))
    assert_true(same_optional(unobserved.reason_token(), Optional[String]("unobserved")))
    # All three are unhealthy in the beat: the token is what tells them apart.
    assert_equal(beat_health(stopped)[0].value, Health.HEALTH_UNHEALTHY)
    assert_equal(beat_health(mismatch)[0].value, Health.HEALTH_UNHEALTHY)
    assert_equal(beat_health(unobserved)[0].value, Health.HEALTH_UNHEALTHY)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
