# =============================================================================
# testing_inventory.mojo -- what the tests of the host inventory and the hosts' retirement are written with.
# =============================================================================
#
# The helpers of crates/hostkeeper-coordinator/src/inventory_tests.rs and its neighbours (`add_of`, `add`, `list`, `remove`,
# `hosts`, `record`, `linux`) over a `World`: a coordinator on the manual clock over a fake backend, an enrollment of in-memory
# hosts and baselines of in-memory memories. The calls answer the refusal's number or `NONE`.
# =============================================================================

from hostkeeper_config.platform import Platform

from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.inventory import InventoryRecord, RecordUse
from hostkeeper_coordinator_store.inventory_window import RecordWindow
from hostkeeper_coordinator_store.ops_store import Write

from hostkeeper_proto.agent import FullDiskAccess, HeartbeatRequest, Platform as ProtoPlatform, TrustedRootReason
from hostkeeper_proto.agent_maintenance import MaintenanceReport
from hostkeeper_proto.repositories import HostRepositories
from hostkeeper_proto.operator import Exclusion, Host as ProtoHost, HostService, RunningService
from hostkeeper_proto.enrollment import (
    AddRecordRequest,
    AddRecordResponse,
    InventoryRecord as ProtoRecord,
    ListRecordsRequest,
    ListRecordsResponse,
    OpenRecordRequest,
    OpenRecordResponse,
    RemoveRecordRequest,
    RemoveRecordResponse,
    UpdateRecordRequest,
    UpdateRecordResponse,
)

from hostkeeper_coordinator_groups.claims import Claims
from hostkeeper_coordinator_groups.inventory_match import mark_used
from hostkeeper_coordinator_groups.seams import EnrolledHost
from hostkeeper_coordinator_groups.inventory_calls import add_record, list_records, remove_record
from hostkeeper_coordinator_groups.inventory_open import open_record
from hostkeeper_coordinator_groups.inventory_update import update_record
from hostkeeper_coordinator_groups.operator_holds import OperatorRefused
from hostkeeper_coordinator_groups.testing import FakeBaselines, caller
from hostkeeper_coordinator_groups.testing_host_groups import NONE, World

comptime UNIX_START: UInt64 = 1_800_000_000
"""What the record of `record` was added at."""


def strs(*names: String) -> List[String]:
    """The texts `names`, as a list."""
    var out = List[String]()
    for name in names:
        out.append(name)
    return out^


def add_of(host: String, var data: List[String], bmc: String, role: String = "storage") -> AddRecordRequest:
    """An add of `host` with the data MACs `data` and the BMC MAC `bmc`, in the storage role."""
    return AddRecordRequest(
        host.copy(),
        role.copy(),
        data^,
        bmc.copy(),
        String(),
        String(),
        0,
        0,
        ProtoPlatform(ProtoPlatform.PLATFORM_UNSPECIFIED),
        String(),
    )


def list_of(limit: UInt32, token: String) -> ListRecordsRequest:
    """A page of the records."""
    return ListRecordsRequest(limit, token.copy(), Optional[Bool]())


def record(host: String, var data: List[String], bmc: String, serial: String) -> InventoryRecord:
    """A record as the ops file keeps it."""
    return InventoryRecord(
        host.copy(),
        String(),
        String(),
        data^,
        bmc.copy(),
        serial.copy(),
        String(),
        "operator",
        UNIX_START,
        0,
        Optional[RecordUse](),
        Optional[Platform](),
    )


def linux(var addresses: List[String], bmc: String) -> Claims:
    """A Linux host's claims: its interface addresses and its BMC MAC (empty for none)."""
    return Claims(addresses^, bmc)


def shown(r: ProtoRecord) -> String:
    """A record as text, every field of it."""
    var text = String()
    text += "host_id=" + r.host_id + " role=" + r.role + " macs="
    for i in range(len(r.data_macs)):
        text += r.data_macs[i] + ","
    text += " bmc=" + r.bmc_mac + " serial=" + r.serial + " notes=" + r.notes
    text += " added_by=" + r.added_by + " added_unix=" + String(r.added_unix)
    text += " enrolled=" + String(r.enrolled) + " held=" + String(r.host_held.value)
    text += " until=" + String(r.approve_until_unix) + " state=" + String(r.state.value)
    text += " used_by=" + r.used_by_request_id + " used_unix=" + String(r.used_unix)
    text += " platform=" + String(r.platform.value) + " group=" + r.host_group
    text += " enrolled_host=" + r.enrolled_host_id
    text += " memory=" + String(r.installed_memory_bytes) + "/" + String(r.memory_modules)
    return text^


struct Inv(Movable):
    """A coordinator, an enrollment and baselines, all in memory, and the inventory calls made on them as the operator."""

    var w: World
    var baselines: FakeBaselines

    def __init__(out self) raises:
        self.w = World()
        self.baselines = FakeBaselines()

    def with_window(mut self, for_secs: UInt64, max_secs: UInt64) raises:
        """Gives the ops store the approval window limits `for_secs` and `max_secs` (`--record-approve-for`,
        `--record-approve-max`)."""
        var window = RecordWindow.new(for_secs, max_secs)
        var ops = self.w.rig.c.core.ops^
        self.w.rig.c.core.ops = ops^.with_record_window(window)

    def start(self) -> UInt64:
        """The unix second the rig's clock reads when it is made."""
        return self.w.rig.c.core.ops.unix_now()

    def after(mut self, secs: Int):
        """Moves the clock to `secs` seconds after the time the rig started at (never back)."""
        self.w.rig.at(2000 + secs)

    def now(self) -> UInt64:
        """The unix second the coordinator's wall clock reads."""
        return self.w.rig.c.core.ops.unix_now()

    def add(mut self, request: AddRecordRequest) raises OperatorRefused -> AddRecordResponse:
        return add_record(self.w.rig.c, self.w.seams, self.w.enrolled, self.baselines, caller(), request)

    def add_refusal(mut self, request: AddRecordRequest) -> Int:
        """The number of the refusal of an add, or `NONE`."""
        try:
            _ = self.add(request)
        except refused:
            return refused.number
        return NONE

    def list(mut self, limit: UInt32, token: String) raises OperatorRefused -> ListRecordsResponse:
        return list_records(self.w.rig.c, self.w.enrolled, self.baselines, caller(), list_of(limit, token))

    def list_refusal(mut self, limit: UInt32, token: String) -> Int:
        try:
            _ = self.list(limit, token)
        except refused:
            return refused.number
        return NONE

    def remove(mut self, host: String, reason: String) raises OperatorRefused -> RemoveRecordResponse:
        return remove_record(self.w.rig.c, caller(), RemoveRecordRequest(host.copy(), reason.copy()))

    def remove_refusal(mut self, host: String, reason: String) -> Int:
        try:
            _ = self.remove(host, reason)
        except refused:
            return refused.number
        return NONE

    def update(mut self, request: UpdateRecordRequest) raises OperatorRefused -> UpdateRecordResponse:
        return update_record(self.w.rig.c, self.w.seams, self.w.enrolled, self.baselines, caller(), request)

    def update_refusal(mut self, request: UpdateRecordRequest) -> Int:
        try:
            _ = self.update(request)
        except refused:
            return refused.number
        return NONE

    def open(mut self, request: OpenRecordRequest) raises OperatorRefused -> OpenRecordResponse:
        return open_record(self.w.rig.c, self.w.seams, self.w.enrolled, self.baselines, caller(), request)

    def open_refusal(mut self, request: OpenRecordRequest) -> Int:
        try:
            _ = self.open(request)
        except refused:
            return refused.number
        return NONE

    def hosts(mut self) raises OperatorRefused -> List[String]:
        """The host ids of the records the coordinator lists."""
        var out = List[String]()
        var all = self.list(0, String())
        for i in range(len(all.records)):
            out.append(all.records[i].host_id.copy())
        return out^

    def hosts_unchecked(mut self) -> List[String]:
        """The host ids of the records the ops state holds, whatever the enrollment says."""
        var out = List[String]()
        var all = self.w.rig.c.core.ops.state().inventory.copy()
        for i in range(len(all)):
            out.append(all[i].host_id.copy())
        return out^

    def keep(mut self, var records: List[InventoryRecord]) raises:
        """Gives the ops state the records `records` (as one audited change)."""
        var open = self.w.rig.c.core.ops.open_change(Write.BEFORE_MEMORY)
        open.state.inventory = records^
        _ = self.w.rig.c.core.ops.land(open^, AuditEntry.new("test", "seed"))


def blank_host(node_id: String) -> ProtoHost:
    """A `Hosts` answer with every field at its default but the node id."""
    return ProtoHost(
        node_id.copy(),
        String(),
        False,
        0,
        Optional[HeartbeatRequest](),
        Dict[String, String](),
        List[Exclusion](),
        List[HostService](),
        String(),
        List[String](),
        String(),
        String(),
        0,
        Optional[UInt64](),
        Optional[String](),
        0,
        Optional[UInt64](),
        Optional[UInt64](),
        Optional[UInt64](),
        TrustedRootReason(0),
        List[String](),
        List[RunningService](),
        Optional[UInt64](),
        Optional[HostRepositories](),
        String(),
        Optional[MaintenanceReport](),
        Optional[UInt64](),
        False,
        FullDiskAccess(0),
    )


def enrolled_by(node_id: String, var claims: Claims, approved_unix: UInt64) -> EnrolledHost:
    """The host `node_id`, enrolled in the storage role from the request that claimed `claims`, approved at `approved_unix`."""
    var host = EnrolledHost(node_id, "storage", String())
    host.claims = claims^
    host.approved_unix = approved_unix
    return host^


def use_record(mut inv: Inv, host: String, request: String, at: UInt64) raises:
    """Marks the record of `host` used by the request `request` at `at`, as an approval does."""
    var open = inv.w.rig.c.core.ops.open_change(Write.BEFORE_MEMORY)
    mark_used(open.state.inventory, host, request, at)
    _ = inv.w.rig.c.core.ops.land(open^, AuditEntry.new("inventory", "enrollment.auto_approved"))
