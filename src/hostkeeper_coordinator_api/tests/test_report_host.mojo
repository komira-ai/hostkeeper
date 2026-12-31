# =============================================================================
# test_report_host.mojo -- the `Host` message's pieces: the platform, the installed version, the service beat, the update result.
# =============================================================================
#
# Proves what `report_host` (the port of lines 508-690 of crates/hostkeeper-coordinator/src/grpc/report.rs: `platform_of`,
# `installed_version`, `service_beat`, `update_result`) and `heard_unix` of `report_status` put into the `Host` and `ServiceHost` of
# `Hosts.List`, `Hosts.Get` and `Releases.Status`.
#
# Ports (grpc/tests/report.rs, through `status` there, at the function here): installed_version_is_unset_only_when_the_service_is_absent,
# a_stopped_service_keeps_its_installed_version_and_is_unhealthy, bare_heartbeat_maps_to_a_bare_service_beat,
# full_heartbeat_maps_every_fact_into_the_service_beat. New: the platform of a host, the update result's fields, `heard_unix`.
# The same rows through `status` are in test_report_status.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.agent import CommitState as ProtoCommit
from hostkeeper_proto.agent import FailureClass as ProtoClass
from hostkeeper_proto.agent import FailurePhase as ProtoPhase
from hostkeeper_proto.agent import Health as ProtoHealth
from hostkeeper_proto.agent import Outcome as ProtoOutcome
from hostkeeper_proto.agent import Platform as ProtoPlatform
from hostkeeper_wire import (
    Class,
    CommitState,
    DeferredReport,
    Health,
    Heartbeat,
    OrderId,
    Outcome,
    Phase,
    Platform,
    StepName,
    StepRun,
    Token,
    UpdateResult,
    Version,
)

from hostkeeper_decide.testing import beat, version

from hostkeeper_coordinator_api.report_host import installed_version, platform_of, service_beat, update_result
from hostkeeper_coordinator_api.report_status import heard_unix


def _full_update() raises -> UpdateResult:
    """A failed verdict with every optional fact set."""
    var out = UpdateResult(version("3.0"), Outcome.FAILED)
    out.phase = Optional[Phase](Phase.AFTER_COMMIT)
    out.class_ = Optional[Class](Class.RELEASE)
    out.reason = Token.parse("drain_bound")
    out.order_id = OrderId.parse("ord-7")
    out.order_try = Optional[UInt64](2)
    out.detail = Optional[String]("the state root is owned by uid 501")
    out.log_tail.append(String("chown: /var/lib/web: Operation not permitted"))
    return out^


def test_installed_version_is_unset_only_when_the_service_is_absent() raises:
    """Proves: a healthy or unhealthy service has its running version installed, an absent one has none whatever the heartbeat's version says."""
    var healthy = beat("2.0")
    assert_equal(installed_version(healthy).value(), "2.0")
    var unhealthy = beat("2.0")
    unhealthy.health = Health.UNHEALTHY
    assert_equal(installed_version(unhealthy).value(), "2.0")
    var absent = beat("2.0")
    absent.health = Health.ABSENT
    assert_false(Bool(installed_version(absent)))
    assert_equal(service_beat("web", absent).health.value, ProtoHealth.HEALTH_ABSENT)
    assert_equal(service_beat("web", absent).version, "2.0")


def test_a_stopped_service_keeps_its_installed_version_and_is_unhealthy() raises:
    """Proves: a service installed but not running keeps the version the host has installed, in the installed version and in its beat, and is unhealthy, not absent."""
    var stopped = beat("0.3.226")
    stopped.health = Health.UNHEALTHY
    assert_equal(installed_version(stopped).value(), "0.3.226")
    var shown = service_beat("web", stopped)
    assert_equal(shown.version, "0.3.226")
    assert_equal(shown.health.value, ProtoHealth.HEALTH_UNHEALTHY)


def test_bare_heartbeat_maps_to_a_bare_service_beat() raises:
    """Proves: a host that reports nothing beyond its version and health has a bare service beat named for the service, with every optional fact unset and the commit state unspecified."""
    var shown = service_beat("web", beat("2.0"))
    assert_equal(shown.name, "web")
    assert_equal(shown.version, "2.0")
    assert_equal(shown.health.value, ProtoHealth.HEALTH_HEALTHY)
    assert_equal(shown.commit.value, ProtoCommit.COMMIT_STATE_UNSPECIFIED)
    assert_false(Bool(shown.last_update))
    assert_false(Bool(shown.updating))
    assert_false(Bool(shown.step))
    assert_equal(len(shown.step_secs), 0)
    assert_false(shown.promotion_pending)
    assert_false(Bool(shown.deferred))
    assert_false(Bool(shown.pinned))
    assert_false(Bool(shown.record_try))
    assert_false(Bool(shown.installer))
    assert_false(Bool(shown.drift))
    assert_false(Bool(shown.local_halt))
    assert_false(Bool(shown.health_reason))
    assert_false(Bool(shown.health_body))
    assert_false(Bool(shown.restarts))


def test_full_heartbeat_maps_every_fact_into_the_service_beat() raises:
    """Proves: a heartbeat with every optional fact maps each into the service beat: the last update, the version it updates to, the step with its try, the commit state, the seconds of each step, the pending promotion, the declined update and the record try."""
    var b = beat("2.0")
    b.last_update = Optional[UpdateResult](_full_update())
    b.updating = Optional[Version](version("3.0"))
    b.step = Optional[StepRun](StepRun(StepName.parse("cutover").value().copy(), 2, None))
    b.commit = Optional[CommitState](CommitState.COMMITTED)
    b.step_secs.insert(StepName.parse("prepare").value().copy(), 4)
    b.step_secs.insert(StepName.parse("cutover").value().copy(), 9)
    b.promotion_pending = True
    b.deferred = Optional[DeferredReport](DeferredReport(version("3.0"), Token.parse("busy").value().copy(), 30))
    b.record_try = Optional[UInt64](2)

    var shown = service_beat("web", b)

    assert_equal(shown.name, "web")
    assert_equal(shown.version, "2.0")
    assert_equal(shown.health.value, ProtoHealth.HEALTH_HEALTHY)
    var last = shown.last_update.value().copy()
    assert_equal(last.target, "3.0")
    assert_equal(last.outcome.value, ProtoOutcome.OUTCOME_FAILED)
    assert_equal(last.phase.value, ProtoPhase.FAILURE_PHASE_AFTER_COMMIT)
    assert_equal(last.class_.value, ProtoClass.FAILURE_CLASS_RELEASE)
    assert_equal(last.reason, "drain_bound")
    assert_equal(last.order_try.value(), 2)
    assert_equal(last.order_id.value(), "ord-7")
    assert_equal(last.detail.value(), "the state root is owned by uid 501")
    assert_equal(len(last.log_tail), 1)
    assert_equal(last.log_tail[0], "chown: /var/lib/web: Operation not permitted")
    assert_equal(shown.updating.value(), "3.0")
    assert_equal(shown.step.value().name, "cutover")
    assert_equal(shown.step.value().attempt, 2)
    assert_false(Bool(shown.step.value().deferrals))
    assert_equal(shown.commit.value, ProtoCommit.COMMIT_STATE_COMMITTED)
    assert_equal(len(shown.step_secs), 2)
    assert_equal(shown.step_secs["prepare"], 4)
    assert_equal(shown.step_secs["cutover"], 9)
    assert_true(shown.promotion_pending)
    assert_equal(shown.deferred.value().target, "3.0")
    assert_equal(shown.deferred.value().reason, "busy")
    assert_equal(shown.deferred.value().retry_after_secs, 30)
    assert_equal(shown.record_try.value(), 2)
    assert_false(Bool(shown.pinned))
    assert_false(Bool(shown.installer))
    assert_false(Bool(shown.drift))


def test_an_update_result_with_no_reason_order_or_try_maps_to_an_empty_reason_and_none() raises:
    """Proves: a verdict with no reason, order, try, detail or log has an empty reason and those unset, the started time is never set, and the update is not forced."""
    var shown = update_result(UpdateResult(version("2.5"), Outcome.SUCCEEDED))
    assert_equal(shown.target, "2.5")
    assert_equal(shown.outcome.value, ProtoOutcome.OUTCOME_SUCCEEDED)
    assert_equal(shown.phase.value, ProtoPhase.FAILURE_PHASE_UNSPECIFIED)
    assert_equal(shown.class_.value, ProtoClass.FAILURE_CLASS_UNSPECIFIED)
    assert_equal(shown.reason, "")
    assert_false(Bool(shown.started_unix))
    assert_false(Bool(shown.order_try))
    assert_false(Bool(shown.order_id))
    assert_false(shown.forced)
    assert_false(Bool(shown.detail))
    assert_equal(len(shown.log_tail), 0)


def test_the_platform_of_a_host_is_the_one_it_sent() raises:
    """Proves: each platform a heartbeat can name maps to its own proto platform."""
    assert_equal(platform_of(Platform.LINUX_X86_64).value, ProtoPlatform.PLATFORM_LINUX_X86_64)
    assert_equal(platform_of(Platform.LINUX_ARM64).value, ProtoPlatform.PLATFORM_LINUX_ARM64)
    assert_equal(platform_of(Platform.DARWIN_ARM64).value, ProtoPlatform.PLATFORM_DARWIN_ARM64)


def test_heard_unix_is_the_wall_clock_less_the_whole_seconds_since_the_heartbeat() raises:
    """Proves: the unix time of a heartbeat is the wall clock less the seconds since it by the coordinator's clock, and a heartbeat in the future or a clock before the heartbeat saturates instead of wrapping."""
    assert_equal(heard_unix(1000, 1030, 1_800_001_030), 1_800_001_000)
    assert_equal(heard_unix(1000, 1000, 1_800_001_000), 1_800_001_000)
    assert_equal(heard_unix(1000, 900, 1_800_001_000), 1_800_001_000)
    assert_equal(heard_unix(0, 100, 40), 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
