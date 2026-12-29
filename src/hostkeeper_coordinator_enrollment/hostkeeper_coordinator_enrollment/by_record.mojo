# =============================================================================
# by_record.mojo -- approval by the host inventory, over the `Enrollment`.
# =============================================================================
#
# The port of `Enrollment::approve_by_record` and `Enrollment::approve_matching` of
# crates/hostkeeper-coordinator/src/enrollment/by_record.rs, whose conditions, `Waits` and `ByRecord` are in
# by_record_parts.mojo (the module of the same port that does not name `Enrollment`, so that the core of the enrollment can
# call it without a cycle of imports). This module re-exports `Waits`, `ByRecord`, the constants `INVENTORY_APPROVER` and
# `ACTION_AUTO_APPROVED` (from ops.mojo) and `record_auto_approval`.
#
# Differences from the Rust: the inventory (`records`), the groups held (`held`, PLAN S5) and the time (`now`) are
# arguments, where the Rust reads them from the ops store, the desired store and the clock; `approve_matching` takes the
# record whose host id it tries, where the Rust takes the host id; the Rust returns the request ids with their outcomes, and
# the answers here are in the order of the requests, the id being `approved.request.request_id` of an approved one.
# =============================================================================

from hostkeeper_coordinator_store.host_groups import HostGroups
from hostkeeper_coordinator_store.inventory import InventoryRecord
from hostkeeper_enrollment.names import KeyHash
from hostkeeper_enrollment.records import Records
from hostkeeper_enrollment.validity import UnixClock

from hostkeeper_coordinator_enrollment.by_record_parts import (
    ByRecord,
    Waits,
    approve_by_record_in,
    approve_matching_in,
    record_auto_approval,
)
from hostkeeper_coordinator_enrollment.enrollment import Enrollment
from hostkeeper_coordinator_enrollment.ops import ACTION_AUTO_APPROVED, EnrollmentOps, INVENTORY_APPROVER
from hostkeeper_coordinator_enrollment.random import RandomSource


def approve_by_record[
    R: Records, C: UnixClock, O: EnrollmentOps, G: RandomSource
](
    mut enrollment: Enrollment[R, C, O, G],
    id: KeyHash,
    held: Optional[HostGroups],
    records: List[InventoryRecord],
    now: UInt64,
) -> ByRecord:
    """Approves the pending request `id` by the record of `records` it matches, at `now`, when every condition in
    by_record_parts.mojo's header holds; otherwise the request stays as it was."""
    return approve_by_record_in(enrollment.store, enrollment.ops, id, held, records, now)


def approve_matching[
    R: Records, C: UnixClock, O: EnrollmentOps, G: RandomSource
](
    mut enrollment: Enrollment[R, C, O, G],
    record: InventoryRecord,
    held: Optional[HostGroups],
    records: List[InventoryRecord],
    now: UInt64,
) -> List[ByRecord]:
    """Tries `approve_by_record` on every pending request that matches `record` among `records` (the records as they are
    now): the requests it was tried on, in the order the store lists them, with what became of each."""
    return approve_matching_in(enrollment.store, enrollment.ops, record, held, records, now)
