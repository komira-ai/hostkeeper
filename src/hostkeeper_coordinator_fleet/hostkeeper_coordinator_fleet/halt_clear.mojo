# =============================================================================
# halt_clear.mojo -- the lift of a standing halt, as a `clear_halt` makes it.
# =============================================================================
#
# The port of the helpers of crates/hostkeeper-coordinator/src/operate.rs that lift a halt and say so: `clear_standing`,
# `Lifted`, `past_held`, `lifted_entry` and `cleared`. They are pure over the marks of one service, and the halts of a
# host that clears itself (halt.rs, halt_heal.rs) and an operator's `clear_halt` (the operator call, `clear_halt` of the groups
# package's operate.mojo) lift a halt the same way, so they are here, below both. The rest of operate.rs (the operator actions of the JSON route,
# `exclude`, `label`, `reason`) is the groups package's.
#
# A clear lifts the standing halt, acknowledges its report and every report kept while it stood (one per host, so that a
# host that keeps reporting until it updates again does not raise the halt again) and counts the generation the agents
# are told. `past_held` also reads the highest generation a host reports holding a halt of the service under, since a
# host lifts its own halt only on a generation above the one it holds, which may be another coordinator's.
#
# Differences from the Rust: `Lifted` holds the halt in an `Optional` where the Rust boxes it; an `AuditBy` is a generic
# parameter; `u64::saturating_add` is `_counted`.
# =============================================================================

from hostkeeper_coordinator_store.audit import AuditBy, AuditEntry
from hostkeeper_coordinator_store.halts import Halt, HaltAck
from hostkeeper_coordinator_store.host_groups import GroupName
from hostkeeper_coordinator_store.ops_state import ServiceOps


def counted(generation: UInt64) -> UInt64:
    """One more than `generation`, and no more than the greatest generation (`u64::saturating_add(1)`)."""
    if generation == UInt64.max:
        return generation
    return generation + 1


def clear_standing(mut marks: ServiceOps) -> Optional[Halt]:
    """Lifts the halt standing in `marks`, as a clear does: the halt's report and every report kept while it stood are
    acknowledged, one per host, so that a host that keeps reporting until it updates again does not raise the halt again,
    and the generation counts. Answers the halt that stood; none when there was none."""
    if not marks.halt:
        return Optional[Halt]()
    var halt = marks.halt.take()
    var seen = marks.halt_seen.copy()
    marks.halt_seen = List[HaltAck]()
    var reports = List[HaltAck]()
    reports.append(HaltAck.of_halt(halt))
    for i in range(len(seen)):
        reports.append(seen[i].copy())
    for i in range(len(reports)):
        var kept = List[HaltAck]()
        for j in range(len(marks.halt_acked)):
            if marks.halt_acked[j].node_id != reports[i].node_id:
                kept.append(marks.halt_acked[j].copy())
        kept.append(reports[i].copy())
        marks.halt_acked = kept^
    marks.halt_generation = counted(marks.halt_generation)
    return Optional[Halt](halt^)


struct Lifted(Copyable, Movable):
    """What a `clear_halt` lifted (`past_held`): the halt that stood, or, with none, the halts hosts hold of their own."""

    var halt: Optional[Halt]
    """The halt that stood; none when only hosts held halts of their own (`Lifted::Held`)."""

    def __init__(out self, var halt: Optional[Halt]):
        self.halt = halt^

    def is_standing(self) -> Bool:
        """Whether a halt stood (`Lifted::Standing`)."""
        return Bool(self.halt)


def past_held(mut marks: ServiceOps, held: Optional[UInt64]) -> Optional[Lifted]:
    """Clears `marks` for a `clear_halt` while the highest generation a host reports holding a halt of the service under
    is `held` (`ServiceBeat.local_halt`; none when no host reports one): the standing halt as `clear_standing` does, and
    the generation then issued is one past both the last one issued and `held`. A host lifts its own halt only on a
    generation above the one it holds, which may be another coordinator's, above any this one issued (design 5.4); a clear
    that counted from its own last generation alone would never reach it. Answers what it lifted; none, and nothing
    changed, when no halt stood and no host holds one."""
    var issued = marks.halt_generation
    if held and held.value() > issued:
        issued = held.value()
    var standing = clear_standing(marks)
    var lifted = Lifted(standing^)
    if not lifted.is_standing() and not held:
        return Optional[Lifted]()
    marks.halt_generation = counted(issued)
    return Optional[Lifted](lifted^)


def cleared[B: AuditBy](by: B, service: String, group: Optional[GroupName], halt: Halt, reason: String) -> AuditEntry:
    """The `clear_halt` entry of the halt `halt` of `service` that `by` cleared, with `reason`, in `group`. An operator's
    halt names no host, so its entry names none."""
    var entry = AuditEntry.of(by, String("clear_halt"))
    entry.service = Optional[String](service.copy())
    if halt.node_id.byte_length() > 0:
        entry.node_id = Optional[String](halt.node_id.copy())
    if group:
        entry.host_group = Optional[String](group.value().as_str())
    entry.reason = Optional[String](reason.copy())
    return entry^


def lifted_entry[
    B: AuditBy
](by: B, service: String, group: Optional[GroupName], lifted: Lifted, reason: String) -> AuditEntry:
    """The `clear_halt` entry of what `by` lifted of `service` in `group`, with `reason`: a halt that stood names the host
    that raised it; one only hosts held names none."""
    if lifted.halt:
        return cleared(by, service, group, lifted.halt.value(), reason)
    var entry = AuditEntry.of(by, String("clear_halt"))
    entry.service = Optional[String](service.copy())
    if group:
        entry.host_group = Optional[String](group.value().as_str())
    entry.reason = Optional[String](reason.copy())
    return entry^
