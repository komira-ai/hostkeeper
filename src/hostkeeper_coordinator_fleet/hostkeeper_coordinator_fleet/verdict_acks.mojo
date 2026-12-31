# =============================================================================
# verdict_acks.mojo -- the verdicts of a heartbeat that the coordinator stores, and the acks of its answer that rest on them.
# =============================================================================
#
# The port of the part of crates/hostkeeper-coordinator/src/verdict_file.rs that reads the fleet and a heartbeat: `asks`,
# `fill`, `acknowledge` and `to_proto`. The verdicts' store (`VerdictFile`) is `hostkeeper_coordinator_store.verdict_store`.
#
# A host resends its newest verdict per service until the coordinator acknowledges it by service, order id and try (only to an
# agent that announced `FEATURE`). A heartbeat of such an agent whose service entry carries no `last_update` is read as carrying
# the standing verdict of the host (`fill`), unless the host runs the version wanted and the verdict is about another one: that
# verdict is superseded, not read, and the caller forgets it. A verdict is acknowledged only once it is durable, and an answer
# whose write failed acknowledges none.
#
# Differences from the Rust: `fill` takes the desired version of a service as the list of `Wanted` the caller read, where the
# Rust takes a closure; a verdict that stands for nothing (the verdict of a `clear_record`) is flagged in the `Heard` the store
# takes, where the Rust asks `clear_record` of it when it records.
# =============================================================================

from log import ArgStr, Field, error

from hostkeeper_proto.agent import VerdictAck as ProtoVerdictAck
from hostkeeper_wire import Heartbeat, HostId, UpdateResult, VerdictAck, Version
from hostkeeper_wire import VERDICT_ACKS_FEATURE

from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.verdict_store import Heard, ServiceCounted, VerdictFile
from hostkeeper_coordinator_store.verdicts import Counted as StoreCounted

from hostkeeper_decide.fleet import Fleet

from hostkeeper_coordinator_fleet.clear_record import is_verdict as is_clear_record
from hostkeeper_coordinator_fleet.fleet_state import FleetState

comptime FEATURE: StaticString = VERDICT_ACKS_FEATURE
"""The feature an agent announces to be acknowledged its verdicts."""


struct Wanted(Copyable, Movable):
    """The desired version of a service, as the caller read it."""

    var service: String
    var version: Version

    def __init__(out self, var service: String, var version: Version):
        self.service = service^
        self.version = version^


struct Filled(Copyable, Movable):
    """What `fill` found: what the heartbeat itself said of each service's verdict, and the services whose standing verdict it
    superseded."""

    var heard: List[Heard]
    var superseded: List[String]

    def __init__(out self):
        self.heard = List[Heard]()
        self.superseded = List[String]()


def asks(beat: Heartbeat) -> Bool:
    """Whether the agent that sent `beat` announced `FEATURE`."""
    for i in range(len(beat.agent_features)):
        if beat.agent_features[i] == String(FEATURE):
            return True
    return False


def _wanted_of(wanted: List[Wanted], service: String) -> Optional[Version]:
    for i in range(len(wanted)):
        if wanted[i].service == service:
            return Optional[Version](wanted[i].version.copy())
    return Optional[Version]()


def _standing[
    B: Backend
](
    file: VerdictFile[B], wanted: List[Wanted], host: HostId, service: String, runs: Version, mut out: Filled
) -> Optional[UpdateResult]:
    """The verdict standing for `host` of `service` that a heartbeat of a host running `runs` is read as carrying, if any."""
    var kept = file.standing(service, host)
    if not kept:
        return Optional[UpdateResult]()
    var want = _wanted_of(wanted, service)
    var reached = Bool(want) and want.value() == runs and kept.value().target != runs
    if reached:
        out.superseded.append(service.copy())
        return Optional[UpdateResult]()
    return kept^


def fill[
    B: Backend
](
    file: VerdictFile[B],
    legacy: Optional[String],
    host: HostId,
    mut beat: Heartbeat,
    wanted: List[Wanted],
) -> Filled:
    """`beat` of `host`, an agent that announced `FEATURE`, with the standing verdict of each service whose entry carries none,
    the legacy service's (`legacy`, the top-level fields) among them; what the heartbeat itself said of each; and the services
    whose standing verdict the heartbeat superseded, which the caller forgets."""
    var out = Filled()
    if legacy:
        out.heard.append(Heard(legacy.value().copy(), beat.last_update.copy(), _stands_for_nothing(beat.last_update)))
        if not beat.last_update:
            beat.last_update = _standing(file, wanted, host, legacy.value(), beat.version, out)
    if beat.services:
        for i in range(len(beat.services.value())):
            ref one = beat.services.value()[i]
            out.heard.append(Heard(one.name.copy(), one.last_update.copy(), _stands_for_nothing(one.last_update)))
            if not one.last_update:
                one.last_update = _standing(file, wanted, host, one.name, one.version, out)
    return out^


def _stands_for_nothing(last: Optional[UpdateResult]) -> Bool:
    return Bool(last) and is_clear_record(last.value())


def stands_for_nothing_of(var service: String, var last: Optional[UpdateResult]) -> Heard:
    """What a heartbeat said of the verdict of `service`, flagged when it is a `clear_record`'s."""
    var flag = _stands_for_nothing(last)
    return Heard(service^, last^, flag)


def acknowledge[
    B: Backend
](file: VerdictFile[B], state: FleetState, host: HostId, heard: List[Heard], names: List[String]) -> List[VerdictAck]:
    """Stores what the heartbeat of `host` said (`heard`, of the services it is counted or kept in) and the verdicts the fleet
    counts of each service of `names`, and answers the acks: each verdict heard that is the one standing for the host once the
    write returned. When the write fails, it is logged and nothing is acknowledged."""
    var counted = List[ServiceCounted]()
    for i in range(len(names)):
        var verdicts = List[StoreCounted]()
        var of = state.counted_of(names[i])
        for j in range(len(of)):
            verdicts.append(StoreCounted(of[j].host.copy(), of[j].report.copy()))
        counted.append(ServiceCounted(names[i].copy(), verdicts^))
    try:
        file.record(host, heard, counted)
    except why:
        error["verdicts not written: none acknowledged", "hostkeeper_coordinator_fleet.verdict_acks"](
            Field("node_id", ArgStr(host.as_str())), Field("error", ArgStr(String(why)))
        )
        return List[VerdictAck]()
    var acks = List[VerdictAck]()
    for i in range(len(heard)):
        if not heard[i].last:
            continue
        var report = heard[i].last.value().copy()
        if not report.order_id or not report.order_try:
            continue
        var ack = VerdictAck(heard[i].service.copy(), report.order_id.value().copy(), report.order_try.value())
        var standing = file.standing(heard[i].service, host)
        var durable = is_clear_record(report) or (Bool(standing) and standing.value() == report)
        var seen = False
        for j in range(len(acks)):
            if acks[j] == ack:
                seen = True
        if durable and not seen:
            acks.append(ack^)
    return acks^


def to_proto(acks: List[VerdictAck]) -> List[ProtoVerdictAck]:
    """The acks of an answer as `hostkeeper.agent.v1` says them (`HeartbeatResponse.acks`)."""
    var out = List[ProtoVerdictAck]()
    for i in range(len(acks)):
        out.append(ProtoVerdictAck(acks[i].service.copy(), String(acks[i].order_id.as_str()), acks[i].order_try))
    return out^
