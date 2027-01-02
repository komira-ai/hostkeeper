# =============================================================================
# enrollment_port.mojo -- the real enrollment as the `Enrolling` this package asks of it.
# =============================================================================
#
# `Enrollment[R, C, O, G]` of hostkeeper_coordinator_enrollment has four generic parameters; Mojo has no trait object, so they
# stop here: `EnrollmentPort[R, C, O, G]` holds the enrollment and implements `Enrolling` (the enrollment's calls, the heartbeat's
# marks and the host groups' reads and writes) for the `Api` to name. Its copies share one enrollment, which every method uses
# under one lock: the Rust `Arc<Enrollment>`.
#
# Differences from the Rust:
#   * `approve_matching` finds the record of `host_id` in `records` and hands it to the enrollment, which takes the record where the
#     Rust takes its id; the host groups the Rust reads from the desired state are not passed (`held=None`), so a request approved by
#     a record is placed by its role.
#   * `forget_updating` does nothing: the store's `note_running` of this port is written on the next heartbeat, as the enrollment's
#     own notes say it is not ported.
#   * `set_membership` answers the host as it was before the write, which the caller writes back when its own write fails.
# =============================================================================

from std.memory import ArcPointer

from sync import SpinMutex

from hostkeeper_coordinator_store.inventory import InventoryRecord
from hostkeeper_enrollment.names import HostId as StoreHostId
from hostkeeper_enrollment.records import Records
from hostkeeper_enrollment.rows import EnrolledHost as StoreHost, HostHeld as StoreHeld, RunningReport
from hostkeeper_enrollment.store_errors import StoreError
from hostkeeper_enrollment.store_running import set_membership as store_set_membership
from hostkeeper_enrollment_store.store import Claims as StoreClaims, RunningBmc
from hostkeeper_enrollment.validity import UnixClock
from hostkeeper_proto.enrollment import HostHeld
from hostkeeper_proto.operator import HostsRefusal
from hostkeeper_wire.names import HostId

from hostkeeper_coordinator_enrollment.approve import ApproveInput, approve as enrollment_approve
from hostkeeper_coordinator_enrollment.approve_parts import Approved, Refused
from hostkeeper_coordinator_enrollment.pending_list import list_pending as enrollment_list_pending
from hostkeeper_coordinator_enrollment.reject import reject as enrollment_reject
from hostkeeper_coordinator_store.host_groups import HostGroups
from hostkeeper_proto.enrollment import ListPendingRequest, ListPendingResponse, RejectRequest, RejectResponse
from hostkeeper_coordinator_enrollment.by_record import approve_matching as enrollment_approve_matching
from hostkeeper_coordinator_enrollment.enrollment import Enrollment
from hostkeeper_coordinator_enrollment.errors import RpcError
from hostkeeper_coordinator_enrollment.identity import Admission, admission as enrollment_admission, identity_of
from hostkeeper_coordinator_enrollment.ops import EnrollmentOps
from hostkeeper_coordinator_enrollment.random import RandomSource
from hostkeeper_coordinator_enrollment.reject import deny_host as enrollment_deny_host
from hostkeeper_coordinator_enrollment.rpc import Method
from hostkeeper_coordinator_groups.claims import Claims
from hostkeeper_coordinator_groups.seams import EnrolledError, EnrolledHost, EnrolledHosts, KeptBmc

from hostkeeper_coordinator_api.enrolling import Enrolling


struct _PortCell[R: Records, C: UnixClock, O: EnrollmentOps, G: RandomSource](Movable):
    """The enrollment and the lock every use of it is made under."""

    var mutex: SpinMutex
    var enrollment: Enrollment[Self.R, Self.C, Self.O, Self.G]

    def __init__(out self, var enrollment: Enrollment[Self.R, Self.C, Self.O, Self.G]):
        self.mutex = SpinMutex()
        self.enrollment = enrollment^


def _claims_of(claims: StoreClaims) -> Claims:
    """The groups' spelling of what a host claimed."""
    var out = Claims()
    out.machine_id = claims.machine_id.copy()
    out.dmi_serial = claims.dmi_serial.copy()
    out.dmi_product_uuid = claims.dmi_product_uuid.copy()
    out.addresses = claims.addresses.copy()
    out.mac_serial = claims.mac_serial.copy()
    out.mac_platform_uuid = claims.mac_platform_uuid.copy()
    out.bmc_mac = claims.bmc_mac.copy()
    return out^


def _groups_host(host: StoreHost) -> EnrolledHost:
    """The host groups' row of the store's host."""
    var out = EnrolledHost(host.host_id.as_str(), host.role.as_str(), host.host_group, host.moving_from.copy())
    out.claims = _claims_of(host.claims)
    out.approved_unix = host.approved_unix
    out.first_heartbeat_unix = host.first_heartbeat_unix.copy()
    out.first_serving_unix = host.first_serving_unix.copy()
    if host.bmc:
        out.bmc = Optional[KeptBmc](KeptBmc(host.bmc.value().ip, host.bmc.value().mac, host.bmc.value().at_unix))
    return out^


def _held_number(held: StoreHeld) -> Int:
    """The number of the proto's `HostHeld` for what the store holds."""
    if held.kind == StoreHeld.APPROVED:
        return HostHeld.HOST_HELD_APPROVED
    if held.kind == StoreHeld.DENIED:
        return HostHeld.HOST_HELD_DENIED
    if held.kind == StoreHeld.RETIRED:
        return HostHeld.HOST_HELD_RETIRED
    return HostHeld.HOST_HELD_NONE


struct EnrollmentPort[R: Records, C: UnixClock, O: EnrollmentOps, G: RandomSource](Enrolling, Copyable, Movable):
    """The enrollment `Enrollment[R, C, O, G]` as an `Enrolling`; its copies share the enrollment."""

    var _cell: ArcPointer[_PortCell[Self.R, Self.C, Self.O, Self.G]]

    def __init__(out self, var enrollment: Enrollment[Self.R, Self.C, Self.O, Self.G]):
        self._cell = ArcPointer[_PortCell[Self.R, Self.C, Self.O, Self.G]](_PortCell[Self.R, Self.C, Self.O, Self.G](enrollment^))

    # -- the host groups' side ---------------------------------------------------------------------------------------------

    def has_enrollment(self) -> Bool:
        return True

    def enrolled_hosts(self) raises EnrolledError -> List[EnrolledHost]:
        self._cell[].mutex.lock()
        var hosts = List[StoreHost]()
        var failure = Optional[String]()
        try:
            hosts = self._cell[].enrollment.store.enrolled_hosts()
        except e:
            failure = Optional[String](String(e))
        self._cell[].mutex.unlock()
        if failure:
            raise EnrolledError(failure.take())
        var out = List[EnrolledHost]()
        for i in range(len(hosts)):
            out.append(_groups_host(hosts[i]))
        return out^

    def enrolled_host(self, node_id: String) raises EnrolledError -> Optional[EnrolledHost]:
        var id = _store_id(node_id)
        if not id:
            return Optional[EnrolledHost]()
        self._cell[].mutex.lock()
        var host = Optional[StoreHost]()
        var failure = Optional[String]()
        try:
            host = self._cell[].enrollment.store.enrolled_host(id.value())
        except e:
            failure = Optional[String](String(e))
        self._cell[].mutex.unlock()
        if failure:
            raise EnrolledError(failure.take())
        if host:
            return Optional[EnrolledHost](_groups_host(host.value()))
        return Optional[EnrolledHost]()

    def held(self, node_id: String) raises EnrolledError -> Int:
        var id = _store_id(node_id)
        if not id:
            return HostHeld.HOST_HELD_NONE
        self._cell[].mutex.lock()
        var held = StoreHeld(StoreHeld.NONE)
        var failure = Optional[String]()
        try:
            held = self._cell[].enrollment.store.held(id.value())
        except e:
            failure = Optional[String](String(e))
        self._cell[].mutex.unlock()
        if failure:
            raise EnrolledError(failure.take())
        return _held_number(held)

    def set_membership(
        mut self, node_id: String, group: String, var moving_from: Optional[String]
    ) raises EnrolledError -> EnrolledHost:
        var id = _store_id(node_id)
        if not id:
            raise EnrolledError(String("no host is enrolled with the id"), True)
        self._cell[].mutex.lock()
        var before = Optional[StoreHost]()
        var failure = Optional[EnrolledError]()
        try:
            before = self._cell[].enrollment.store.enrolled_host(id.value())
            if before:
                _ = store_set_membership(self._cell[].enrollment.store, id.value(), group, moving_from^)
            else:
                failure = Optional[EnrolledError](EnrolledError(String("no host is enrolled with the id"), True))
        except e:
            failure = Optional[EnrolledError](EnrolledError(String(e), e.kind == StoreError.NO_HOST))
        self._cell[].mutex.unlock()
        if failure:
            raise failure.take()
        return _groups_host(before.value())

    def forget_updating(mut self, node_id: String, service: String):
        pass

    def deny_host(mut self, node_id: String) raises EnrolledError -> Bool:
        var id = _store_id(node_id)
        if not id:
            raise EnrolledError(String("no host is enrolled with the id"), True)
        self._cell[].mutex.lock()
        var fresh = False
        var failure = Optional[EnrolledError]()
        try:
            fresh = enrollment_deny_host(self._cell[].enrollment, id.value())
        except refusal:
            if Int(refusal.value) == HostsRefusal.HOSTS_REFUSAL_UNKNOWN_HOST:
                failure = Optional[EnrolledError](EnrolledError(String("no host is enrolled with the id"), True))
            else:
                failure = Optional[EnrolledError](EnrolledError(String("the deny row cannot be written")))
        self._cell[].mutex.unlock()
        if failure:
            raise failure.take()
        return fresh

    def retire(mut self, node_id: String):
        var id = _wire_id(node_id)
        if id:
            self.retire_host(id.value())

    def approve_matching(mut self, host_id: String, records: List[InventoryRecord]):
        for i in range(len(records)):
            if records[i].host_id == host_id:
                self._cell[].mutex.lock()
                var now = self._cell[].enrollment.clock.now_unix()
                _ = enrollment_approve_matching(self._cell[].enrollment, records[i], None, records, now)
                self._cell[].mutex.unlock()
                return

    def list_pending(
        mut self, request: ListPendingRequest, records: List[InventoryRecord], now: UInt64, by_group: Bool
    ) raises Refused -> ListPendingResponse:
        self._cell[].mutex.lock()
        var answer = Optional[ListPendingResponse]()
        var failure = Optional[Refused]()
        try:
            answer = Optional[ListPendingResponse](enrollment_list_pending(self._cell[].enrollment, request, records, now, by_group))
        except e:
            failure = Optional[Refused](e^)
        self._cell[].mutex.unlock()
        if failure:
            raise failure.take()
        return answer.take()

    def approve_pending(mut self, input: ApproveInput, held: Optional[HostGroups], by: String) raises Refused -> Approved:
        self._cell[].mutex.lock()
        var answer = Optional[Approved]()
        var failure = Optional[Refused]()
        try:
            answer = Optional[Approved](enrollment_approve(self._cell[].enrollment, input, held, by))
        except e:
            failure = Optional[Refused](e^)
        self._cell[].mutex.unlock()
        if failure:
            raise failure.take()
        return answer.take()

    def reject_pending(mut self, request: RejectRequest, by: String) raises Refused -> RejectResponse:
        self._cell[].mutex.lock()
        var answer = Optional[RejectResponse]()
        var failure = Optional[Refused]()
        try:
            answer = Optional[RejectResponse](enrollment_reject(self._cell[].enrollment, request, by))
        except e:
            failure = Optional[Refused](e^)
        self._cell[].mutex.unlock()
        if failure:
            raise failure.take()
        return answer.take()

    # -- the agent service's and the heartbeat's side ------------------------------------------------------------------------

    def call(mut self, method: Method, body: Span[UInt8, _], peer_der: Optional[List[UInt8]]) raises RpcError -> List[UInt8]:
        self._cell[].mutex.lock()
        var answer = List[UInt8]()
        var failure = Optional[RpcError]()
        try:
            answer = self._cell[].enrollment.call(method, body, peer_der)
        except e:
            failure = Optional[RpcError](e^)
        self._cell[].mutex.unlock()
        if failure:
            raise failure.take()
        return answer^

    def admit(mut self, der: Span[UInt8, _]) raises RpcError -> Admission:
        self._cell[].mutex.lock()
        var admitted = Admission.unknown()
        var failure = Optional[RpcError]()
        try:
            admitted = identity_of(self._cell[].enrollment, der)
        except e:
            failure = Optional[RpcError](e^)
        self._cell[].mutex.unlock()
        if failure:
            raise failure.take()
        return admitted^

    def admission(mut self, host: HostId) -> Admission:
        self._cell[].mutex.lock()
        var admitted = enrollment_admission(self._cell[].enrollment, host)
        self._cell[].mutex.unlock()
        return admitted^

    def is_duplicate(mut self, host: HostId) -> Bool:
        self._cell[].mutex.lock()
        var duplicate = self._cell[].enrollment.is_duplicate(host)
        self._cell[].mutex.unlock()
        return duplicate

    def report_live(mut self, host: HostId, machine_id: String):
        self._cell[].mutex.lock()
        self._cell[].enrollment.report_live(host, machine_id)
        self._cell[].mutex.unlock()

    def note_heartbeat(mut self, host: HostId):
        self._cell[].mutex.lock()
        self._cell[].enrollment.note_heartbeat(host)
        self._cell[].mutex.unlock()

    def note_serving(mut self, host: HostId):
        self._cell[].mutex.lock()
        self._cell[].enrollment.note_serving(host)
        self._cell[].mutex.unlock()

    def note_running(mut self, host: HostId, running: RunningReport):
        self._cell[].mutex.lock()
        self._cell[].enrollment.note_running(host, running)
        self._cell[].mutex.unlock()

    def retire_host(mut self, host: HostId):
        self._cell[].mutex.lock()
        self._cell[].enrollment.retire(host)
        self._cell[].mutex.unlock()

    def note_bmc(mut self, host: HostId, ip: String, mac: String):
        self._cell[].mutex.lock()
        self._cell[].enrollment.note_bmc(host, Optional[RunningBmc](RunningBmc(ip, mac, UInt64(0))))
        self._cell[].mutex.unlock()


def _store_id(node_id: String) -> Optional[StoreHostId]:
    """The store's host id spelled `node_id`; none when it does not read as one."""
    try:
        return Optional[StoreHostId](StoreHostId.parse(node_id))
    except:
        return Optional[StoreHostId]()


def _wire_id(node_id: String) -> Optional[HostId]:
    """The wire's host id spelled `node_id`; none when it does not read as one."""
    try:
        return Optional[HostId](HostId.parse(node_id))
    except:
        return Optional[HostId]()
