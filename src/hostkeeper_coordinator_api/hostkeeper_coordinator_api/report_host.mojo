# =============================================================================
# report_host.mojo -- what a host's heartbeat says of one service, as `hostkeeper.agent.v1` messages.
# =============================================================================
#
# The port of lines 592-680 of crates/hostkeeper-coordinator/src/grpc/report.rs: `platform_of`, `installed_version`, `service_beat`
# and `update_result`. The heartbeat of a host in the status is already one service's own entry, so `service_beat` names the service
# it is given. A fact with no source on the heartbeat wire stays at its default: the start time and `forced` flag of an update, and
# the pin, the installer and the drift of a service beat (`Hosts.List` and `Hosts.Get` fill the last two in from the fleet).
#
# Differences from the Rust: none in what is mapped; the mapping is over the types of `hostkeeper_wire`.
# =============================================================================

from hostkeeper_proto.agent import DeferredReport as ProtoDeferred
from hostkeeper_proto.agent import DriftReport, LocalHalt as ProtoLocalHalt, PinReport
from hostkeeper_proto.host_health import ServiceRestarts
from hostkeeper_proto.agent import Platform as ProtoPlatform
from hostkeeper_proto.agent import ServiceBeat as ProtoServiceBeat
from hostkeeper_proto.agent import StepDeferrals as ProtoDeferrals
from hostkeeper_proto.agent import StepRun as ProtoStepRun
from hostkeeper_proto.agent import UpdateResult as ProtoUpdateResult
from hostkeeper_wire import Health, Heartbeat, Platform, UpdateResult

from hostkeeper_coordinator_api.report_enums import commit_state, failure_class, health, outcome, phase


def platform_of(platform: Platform) -> ProtoPlatform:
    """A platform by its name."""
    if platform == Platform.LINUX_X86_64:
        return ProtoPlatform(ProtoPlatform.PLATFORM_LINUX_X86_64)
    if platform == Platform.LINUX_ARM64:
        return ProtoPlatform(ProtoPlatform.PLATFORM_LINUX_ARM64)
    return ProtoPlatform(ProtoPlatform.PLATFORM_DARWIN_ARM64)


def installed_version(beat: Heartbeat) -> Optional[String]:
    """The version a host runs of the service, unless it reported the service absent: an absent service has no version
    installed, whatever the heartbeat's `version` says."""
    if beat.health == Health.ABSENT:
        return Optional[String]()
    return Optional[String](beat.version.as_str())


def update_result(result: UpdateResult) -> ProtoUpdateResult:
    """A verdict of the host, with the detail and the log tail the host gave of it. The proto's start time and `forced` flag
    have no source on the heartbeat wire."""
    var reason = String()
    if result.reason:
        reason = result.reason.value().as_str()
    var order_id = Optional[String]()
    if result.order_id:
        order_id = Optional[String](result.order_id.value().as_str())
    return ProtoUpdateResult(
        result.target.as_str(),
        outcome(result.outcome),
        phase(result.phase),
        failure_class(result.class_),
        reason^,
        Optional[UInt64](),
        result.order_try.copy(),
        order_id^,
        False,
        result.detail.copy(),
        result.log_tail.copy(),
    )


def _local_halt(beat: Heartbeat) -> Optional[ProtoLocalHalt]:
    """The halt the host kept itself, as it said it."""
    if not beat.local_halt:
        return Optional[ProtoLocalHalt]()
    var halt = beat.local_halt.value().copy()
    var reason = Optional[String]()
    if halt.reason:
        reason = Optional[String](halt.reason.value().as_str())
    return Optional[ProtoLocalHalt](ProtoLocalHalt(reason^, halt.generation, halt.age_secs.copy()))


def _step(beat: Heartbeat) -> Optional[ProtoStepRun]:
    """The step of the running update, with its deferrals."""
    if not beat.step:
        return Optional[ProtoStepRun]()
    var step = beat.step.value().copy()
    var deferrals = Optional[ProtoDeferrals]()
    if step.deferrals:
        var held = step.deferrals.value().copy()
        var reason = Optional[String]()
        if held.reason:
            reason = Optional[String](held.reason.value().as_str())
        deferrals = Optional[ProtoDeferrals](ProtoDeferrals(held.count, reason^, held.detail.copy(), held.since_unix.copy()))
    return Optional[ProtoStepRun](ProtoStepRun(step.name.as_str(), step.attempt, deferrals^))


def service_beat(service: String, beat: Heartbeat) -> ProtoServiceBeat:
    """What the host's last heartbeat said of `service`: the heartbeat of a host in the status is already the service's own
    entry."""
    var last = Optional[ProtoUpdateResult]()
    if beat.last_update:
        last = Optional[ProtoUpdateResult](update_result(beat.last_update.value()))
    var updating = Optional[String]()
    if beat.updating:
        updating = Optional[String](beat.updating.value().as_str())
    var step_secs = Dict[String, UInt64]()
    for i in range(len(beat.step_secs)):
        step_secs[beat.step_secs.name_at(i).as_str()] = beat.step_secs.secs_at(i)
    var deferred = Optional[ProtoDeferred]()
    if beat.deferred:
        var held = beat.deferred.value().copy()
        deferred = Optional[ProtoDeferred](ProtoDeferred(held.target.as_str(), held.reason.as_str(), held.retry_after_secs))
    var commit = beat.commit.copy()
    return ProtoServiceBeat(
        service.copy(),
        beat.version.as_str(),
        health(beat.health),
        last^,
        updating^,
        _step(beat),
        commit_state(commit),
        step_secs^,
        beat.promotion_pending,
        deferred^,
        Optional[PinReport](),
        beat.record_try.copy(),
        Optional[String](),
        Optional[DriftReport](),
        _local_halt(beat),
        Optional[String](),
        Optional[String](),
        Optional[ServiceRestarts](),
    )
