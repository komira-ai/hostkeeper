# =============================================================================
# program_enrolling.mojo -- the enrollment of the program: a port of the enrollment when there is one, else none.
# =============================================================================
#
# The Rust coordinator holds `Option<Arc<Enrollment>>` (`--ca-key-file` makes one). The `Api` of hostkeeper_coordinator_api has ONE type `E` for its enrollment, known
# when the program is compiled, so the program's `E` is `MaybeEnrolling[P]`: a port `P` (`EnrollmentPort` over the production records) or nothing. With a port every
# method is the port's; without one every method is `NoEnrolling`'s (no host is enrolled, the agent service answers `UNAVAILABLE`, every heartbeat is admitted).
#
# Differences from the Rust, stated:
#   * The option is inside the type, not an `Option<Arc<..>>` of the coordinator: `has_enrollment` says which it is, as `NoEnrolling` and `EnrollmentPort` do.
#   * Copies share what the port shares (an `EnrollmentPort` is a handle over one enrollment); `NoEnrolling` holds nothing.
# =============================================================================

from hostkeeper_coordinator_api.enrolling import Enrolling, NoEnrolling
from hostkeeper_coordinator_enrollment.approve import ApproveInput
from hostkeeper_coordinator_enrollment.approve_parts import Approved, Refused
from hostkeeper_coordinator_enrollment.errors import RpcError
from hostkeeper_coordinator_enrollment.identity import Admission
from hostkeeper_coordinator_enrollment.rpc import Method
from hostkeeper_coordinator_groups.seams import EnrolledError, EnrolledHost
from hostkeeper_coordinator_store.host_groups import HostGroups
from hostkeeper_coordinator_store.inventory import InventoryRecord
from hostkeeper_enrollment.store_running import RunningReport
from hostkeeper_proto.enrollment import ListPendingRequest, ListPendingResponse, RejectRequest, RejectResponse
from hostkeeper_wire.names import HostId


struct MaybeEnrolling[P: Enrolling](Enrolling, Copyable, Movable):
    """The enrollment `P` when the coordinator has one, else `NoEnrolling`; a copy shares what `P`'s copies share."""

    var _port: Optional[Self.P]
    var _none: NoEnrolling

    def __init__(out self):
        """No enrollment."""
        self._port = Optional[Self.P]()
        self._none = NoEnrolling()

    def __init__(out self, var port: Self.P):
        """The enrollment `port`."""
        self._port = Optional[Self.P](port^)
        self._none = NoEnrolling()

    def has_enrollment(self) -> Bool:
        return Bool(self._port)

    def enrolled_hosts(self) raises EnrolledError -> List[EnrolledHost]:
        if self._port:
            return self._port.value().enrolled_hosts()
        return self._none.enrolled_hosts()

    def enrolled_host(self, node_id: String) raises EnrolledError -> Optional[EnrolledHost]:
        if self._port:
            return self._port.value().enrolled_host(node_id)
        return self._none.enrolled_host(node_id)

    def held(self, node_id: String) raises EnrolledError -> Int:
        if self._port:
            return self._port.value().held(node_id)
        return self._none.held(node_id)

    def set_membership(
        mut self, node_id: String, group: String, var moving_from: Optional[String]
    ) raises EnrolledError -> EnrolledHost:
        if self._port:
            return self._port.value().set_membership(node_id, group, moving_from^)
        return self._none.set_membership(node_id, group, moving_from^)

    def forget_updating(mut self, node_id: String, service: String):
        if self._port:
            self._port.value().forget_updating(node_id, service)

    def deny_host(mut self, node_id: String) raises EnrolledError -> Bool:
        if self._port:
            return self._port.value().deny_host(node_id)
        return self._none.deny_host(node_id)

    def retire(mut self, node_id: String):
        if self._port:
            self._port.value().retire(node_id)

    def approve_matching(mut self, host_id: String, records: List[InventoryRecord]):
        if self._port:
            self._port.value().approve_matching(host_id, records)

    def call(mut self, method: Method, body: Span[UInt8, _], peer_der: Optional[List[UInt8]]) raises RpcError -> List[UInt8]:
        if self._port:
            return self._port.value().call(method, body, peer_der)
        return self._none.call(method, body, peer_der)

    def admit(mut self, der: Span[UInt8, _]) raises RpcError -> Admission:
        if self._port:
            return self._port.value().admit(der)
        return self._none.admit(der)

    def admission(mut self, host: HostId) -> Admission:
        if self._port:
            return self._port.value().admission(host)
        return self._none.admission(host)

    def is_duplicate(mut self, host: HostId) -> Bool:
        if self._port:
            return self._port.value().is_duplicate(host)
        return False

    def report_live(mut self, host: HostId, machine_id: String):
        if self._port:
            self._port.value().report_live(host, machine_id)

    def note_heartbeat(mut self, host: HostId):
        if self._port:
            self._port.value().note_heartbeat(host)

    def note_serving(mut self, host: HostId):
        if self._port:
            self._port.value().note_serving(host)

    def note_running(mut self, host: HostId, running: RunningReport):
        if self._port:
            self._port.value().note_running(host, running)

    def retire_host(mut self, host: HostId):
        if self._port:
            self._port.value().retire_host(host)

    def note_bmc(mut self, host: HostId, ip: String, mac: String):
        if self._port:
            self._port.value().note_bmc(host, ip, mac)

    def list_pending(
        mut self, request: ListPendingRequest, records: List[InventoryRecord], now: UInt64, by_group: Bool
    ) raises Refused -> ListPendingResponse:
        if self._port:
            return self._port.value().list_pending(request, records, now, by_group)
        return self._none.list_pending(request, records, now, by_group)

    def approve_pending(mut self, input: ApproveInput, held: Optional[HostGroups], by: String) raises Refused -> Approved:
        if self._port:
            return self._port.value().approve_pending(input, held, by)
        return self._none.approve_pending(input, held, by)

    def reject_pending(mut self, request: RejectRequest, by: String) raises Refused -> RejectResponse:
        if self._port:
            return self._port.value().reject_pending(request, by)
        return self._none.reject_pending(request, by)
