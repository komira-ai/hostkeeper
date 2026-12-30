# =============================================================================
# posted.mojo -- a request that stays pending is tried against the host inventory when it is posted.
# =============================================================================
#
# The part of crates/hostkeeper-coordinator/src/enrollment/by_record.rs that `Enrollment.enroll` runs for a request it has
# just posted (the Rust `Coordinator::approve_posted`): the ops port's inventory records are read and the pending request
# `id` is approved by the record it matches, when every condition of by_record_parts.mojo's header holds, otherwise left
# for an operator. The algorithm is `approve_by_record_in` of by_record_parts.mojo, which names neither `Enrollment` nor
# this module: `Enrollment.enroll` cannot import by_record.mojo (it imports `Enrollment`; Mojo has no cyclic imports).
#
# Differences from the Rust: no host groups are held here (the groups come with a later step), so the approval is made with `held` None, as by a
# coordinator that holds none; a coordinator that holds groups calls `approve_by_record` itself after `Enrollment.enrolled`.
# =============================================================================

from log import ArgStr, Field, error

from hostkeeper_coordinator_enrollment.by_record_parts import ByRecord, approve_by_record_in
from hostkeeper_coordinator_enrollment.ops import EnrollmentOps
from hostkeeper_coordinator_store.host_groups import HostGroups
from hostkeeper_coordinator_store.inventory import InventoryRecord
from hostkeeper_enrollment.names import KeyHash
from hostkeeper_enrollment.records import Records
from hostkeeper_enrollment.store_core import EnrollmentStore

comptime _MODULE = "hostkeeper_coordinator_enrollment.posted"


def approve_posted[
    R: Records, O: EnrollmentOps
](mut store: EnrollmentStore[R], mut ops: O, id: KeyHash, now: UInt64) -> Bool:
    """Tries the pending request `id` against the host inventory the ops port holds; True when a record approved it. An
    inventory that cannot be read approves nothing (logged)."""
    var records: List[InventoryRecord]
    try:
        records = ops.records()
    except e:
        error["cannot read the host inventory: no request is approved by a record", _MODULE](
            Field("why", ArgStr(String(e)))
        )
        return False
    if len(records) == 0:
        return False
    var done = approve_by_record_in(store, ops, id, Optional[HostGroups](), records, now)
    return done.kind == ByRecord.APPROVED
