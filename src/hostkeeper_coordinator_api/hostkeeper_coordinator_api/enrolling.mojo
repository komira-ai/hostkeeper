# =============================================================================
# enrolling.mojo -- the enrollment as this package asks of it.
# =============================================================================
#
# The coordinator holds an `Enrollment` (`--enrollment-dir`) or none. This package asks it two kinds of question: the host
# groups' (`EnrolledHosts` of hostkeeper_coordinator_groups: who is enrolled, who is held, the membership writes) and the agent
# service's and the heartbeat path's: the `Enroll`, `Poll` and `Renew` calls, whether a certificate is admitted, and the marks a
# heartbeat leaves. `Enrolling` is both, so one value is the `E` of an `Api`: `NoEnrolling` here for a coordinator with no
# directory, `FakeEnrolling` (testing.mojo) over the groups' `FakeEnrolled`, and `EnrollmentPort` (enrollment_port.mojo) over
# `Enrollment[R, C, O, G]` of hostkeeper_coordinator_enrollment, whose copies share one enrollment (Mojo has no trait object, so
# the generic parameters of the enrollment stop at the port).
#
# `NoEnrolling` is what the frozen routes run on: the Rust rig of tests/support/rig.rs builds a coordinator with no enrollment, so a farm-CA
# updater is identified from its SAN prefixes alone and every heartbeat is admitted.
#
# Differences from the Rust: `Coordinator::enrollment` is an `Option<Arc<Enrollment>>`; here `has_enrollment` says whether there is
# one, and a call that needs one while there is none is the caller's to answer (the agent service answers `UNAVAILABLE`).
# =============================================================================

from hostkeeper_coordinator_enrollment.approve import ApproveInput
from hostkeeper_coordinator_enrollment.approve_parts import Approved, Refused
from hostkeeper_coordinator_enrollment.errors import RpcError
from hostkeeper_coordinator_enrollment.identity import Admission, Identity
from hostkeeper_coordinator_enrollment.rpc import Method
from hostkeeper_coordinator_groups.seams import EnrolledError, EnrolledHost, EnrolledHosts, NoEnrollment
from hostkeeper_coordinator_store.host_groups import HostGroups
from hostkeeper_coordinator_store.inventory import InventoryRecord
from hostkeeper_proto.enrollment import (
    EnrollmentRefusal,
    ListPendingRequest,
    ListPendingResponse,
    PendingEnrollment,
    RejectRequest,
    RejectResponse,
)
from hostkeeper_enrollment.store_running import RunningReport
from hostkeeper_wire.names import HostId


trait Enrolling(EnrolledHosts, Copyable, Movable, Deinitable):
    """The enrollment as the agent service and the heartbeat path ask of it. A copy shares what the original holds."""

    def call(mut self, method: Method, body: Span[UInt8, _], peer_der: Optional[List[UInt8]]) raises RpcError -> List[UInt8]:
        """`Enrollment.call()`: the encoded answer of `method` to the encoded request `body` of a peer whose certificate is
        `peer_der`, or why not."""
        ...

    def admit(mut self, der: Span[UInt8, _]) raises RpcError -> Admission:
        """`identity_of` of hostkeeper_coordinator_enrollment: who the client certificate `der` names and whether that host is
        admitted; `Admission.UNKNOWN` for a certificate of no host the store approved."""
        ...

    def admission(mut self, host: HostId) -> Admission:
        """`Coordinator::admission` of the Rust: whether the heartbeat of `host` is answered (`ADMITTED`), read for its final report
        only (`DENIED` with `retiring`), or refused (`DENIED`), by the host's deny row, for ANY identity (a farm-CA updater's too:
        the Rust `identify` tries the farm CA's SAN prefixes first and `admission` then asks the deny rows by host id). Without an
        enrollment every heartbeat is `ADMITTED`. Over `hostkeeper_coordinator_enrollment.identity.admission`."""
        ...

    def is_duplicate(mut self, host: HostId) -> Bool:
        """Whether `host` is marked duplicate: it is ordered nothing."""
        ...

    def report_live(mut self, host: HostId, machine_id: String):
        """Records that the daemon on `machine_id` speaks for `host` now."""
        ...

    def note_heartbeat(mut self, host: HostId):
        """Records that a heartbeat of `host` was accepted now."""
        ...

    def note_serving(mut self, host: HostId):
        """Records that a heartbeat of `host` reported a managed service installed and healthy."""
        ...

    def note_running(mut self, host: HostId, running: RunningReport):
        """Records what the host says it runs."""
        ...

    def retire_host(mut self, host: HostId):
        """Makes the deny row of the retiring `host` final (`Enrollment.retire`); `retire` of `EnrolledHosts` frees a slot."""
        ...

    def note_bmc(mut self, host: HostId, ip: String, mac: String):
        """Records that a heartbeat of `host` reported its BMC at `ip` with `mac` (each in its one spelling): kept with the host when it differs
        from the one the host record holds. A coordinator with no enrollment keeps nothing."""
        pass

    def list_pending(
        mut self, request: ListPendingRequest, records: List[InventoryRecord], now: UInt64, by_group: Bool
    ) raises Refused -> ListPendingResponse:
        """`Enrollment.list` (`list_pending` of hostkeeper_coordinator_enrollment): the requests waiting for an operator, each shown
        against the inventory `records` at `now`. An enrollment that holds none answers none (the default)."""
        return ListPendingResponse(List[PendingEnrollment](), String())

    def approve_pending(
        mut self, input: ApproveInput, held: Optional[HostGroups], by: String
    ) raises Refused -> Approved:
        """`Enrollment.approve` (`approve` of hostkeeper_coordinator_enrollment) by the operator `by`. An enrollment that holds
        none refuses `unknown_request` (the default)."""
        raise Refused(EnrollmentRefusal(EnrollmentRefusal.ENROLLMENT_REFUSAL_UNKNOWN_REQUEST))

    def reject_pending(mut self, request: RejectRequest, by: String) raises Refused -> RejectResponse:
        """`Enrollment.reject` (`reject` of hostkeeper_coordinator_enrollment) by the operator `by`. An enrollment that holds none
        refuses `unknown_request` (the default)."""
        raise Refused(EnrollmentRefusal(EnrollmentRefusal.ENROLLMENT_REFUSAL_UNKNOWN_REQUEST))


struct NoEnrolling(Enrolling, Copyable, Movable):
    """A coordinator with no enrollment directory: no host is enrolled, no call is answered, no certificate is a host's."""

    var _hosts: NoEnrollment

    def __init__(out self):
        self._hosts = NoEnrollment()

    def has_enrollment(self) -> Bool:
        return False

    def enrolled_hosts(self) raises EnrolledError -> List[EnrolledHost]:
        return self._hosts.enrolled_hosts()

    def enrolled_host(self, node_id: String) raises EnrolledError -> Optional[EnrolledHost]:
        return self._hosts.enrolled_host(node_id)

    def held(self, node_id: String) raises EnrolledError -> Int:
        return self._hosts.held(node_id)

    def set_membership(
        mut self, node_id: String, group: String, var moving_from: Optional[String]
    ) raises EnrolledError -> EnrolledHost:
        return self._hosts.set_membership(node_id, group, moving_from^)

    def forget_updating(mut self, node_id: String, service: String):
        pass

    def deny_host(mut self, node_id: String) raises EnrolledError -> Bool:
        return self._hosts.deny_host(node_id)

    def retire(mut self, node_id: String):
        pass

    def approve_matching(mut self, host_id: String, records: List[InventoryRecord]):
        pass

    def call(mut self, method: Method, body: Span[UInt8, _], peer_der: Optional[List[UInt8]]) raises RpcError -> List[UInt8]:
        raise RpcError.internal()

    def admit(mut self, der: Span[UInt8, _]) raises RpcError -> Admission:
        return Admission.unknown()

    def admission(mut self, host: HostId) -> Admission:
        return Admission(Admission.ADMITTED, Optional[Identity](), False)

    def is_duplicate(mut self, host: HostId) -> Bool:
        return False

    def report_live(mut self, host: HostId, machine_id: String):
        pass

    def note_heartbeat(mut self, host: HostId):
        pass

    def note_serving(mut self, host: HostId):
        pass

    def note_running(mut self, host: HostId, running: RunningReport):
        pass

    def retire_host(mut self, host: HostId):
        pass
