# =============================================================================
# inventory_memory.mojo -- the memory an inventory record says is installed in its server.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/inventory_memory.rs: `Enrollment.UpdateRecord` sets it, and every record
# `Enrollment` answers (`ListRecords`, `AddRecord`, `UpdateRecord`, `OpenRecord`) says it as `installed_memory_bytes` and
# `memory_modules`. The memory is not a field of the record in the ops file: the coordinator keeps it with the host's capacity
# baseline, under the host id the record names, so a record removed and added again names the memory it had. A record whose
# host has none answers 0 and 0.
#
# Differences from the Rust: the baselines are a seam (`Baselines` of seams.mojo; their store is step H12's), so
# `installed_memories` takes the seam where the Rust reads `Coordinator.health.baselines`.
# =============================================================================

from log import ArgStr, Field, warn

from hostkeeper_proto.enrollment import EnrollmentRefusal, InventoryRecord as ProtoRecord, UpdateRecordRequest

from hostkeeper_coordinator_groups.operator_holds import OperatorRefused
from hostkeeper_coordinator_groups.seams import Baselines, Memory


struct Memories(Copyable, Movable):
    """The installed memory (bytes, modules) the coordinator holds of each host, by host id."""

    var held: List[Memory]

    def __init__(out self, var held: List[Memory]):
        self.held = held^

    def fill(self, mut shown: ProtoRecord):
        """Says in `shown` the memory its host id has; it keeps the 0 and 0 it has for a host with none."""
        for i in range(len(self.held)):
            if self.held[i].host_id == shown.host_id:
                shown.installed_memory_bytes = self.held[i].bytes
                shown.memory_modules = self.held[i].modules
                return


def installed_memories[M: Baselines](mut baselines: M) -> Memories:
    """The installed memory of every host that has a baseline. A baseline store that cannot be read gives none, with a warning:
    the records are answered with no memory rather than not at all."""
    try:
        return Memories(baselines.installed_memories())
    except why:
        warn["the installed memory of the records is not known: they say none", "hostkeeper_coordinator_groups.inventory_memory"](
            Field("why", ArgStr(String(why)))
        )
        return Memories(List[Memory]())


struct MemoryGiven(Copyable, Movable):
    """The installed memory an update gives, when it gives one."""

    var given: Bool
    var bytes: UInt64
    var modules: UInt32

    def __init__(out self, given: Bool, bytes: UInt64, modules: UInt32):
        self.given = given
        self.bytes = bytes
        self.modules = modules


def memory_of(request: UpdateRecordRequest) raises OperatorRefused -> MemoryGiven:
    """The installed memory `request` gives: none when it gives neither field (the record's is left as it is), else both, where
    the bytes are 0 exactly when the modules are (0 and 0 clears it); `invalid_request` for any other."""
    var bytes = request.installed_memory_bytes
    var modules = request.memory_modules
    if not bytes and not modules:
        return MemoryGiven(False, 0, 0)
    if bytes and modules and (bytes.value() == 0) == (modules.value() == 0):
        return MemoryGiven(True, bytes.value(), modules.value())
    raise OperatorRefused(EnrollmentRefusal.ENROLLMENT_REFUSAL_INVALID_REQUEST)


def describe(bytes: UInt64, modules: UInt32) -> String:
    """What the audit line of an update says of the memory it set."""
    if bytes == 0:
        return String("installed memory cleared")
    return String("installed memory ", bytes, " bytes in ", modules, " modules")
