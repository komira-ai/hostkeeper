# =============================================================================
# testing_observe.mojo -- the parts of a coordinator that an observation of the alerts reads beyond the fleet, and the calls of the
# tests that observe and list them.
# =============================================================================
#
# The counterpart, for the tests of `observe_alerts` and `list_alerts`, of what the Rust's tests get from `Coordinator`: the
# enrollment of requests (`FakeEnrollment`, whose reads fail while a test says so), the hardware event log (`Faulty`), the store of
# when services became unhealthy, Xcode with no list and no store, and what the coordinator keeps in memory (`Reads`). A `Station` is
# made beside a groups `World`, whose core, enrolled hosts and seams the observation reads. No production module imports this one.
# =============================================================================

from hostkeeper_coordinator_fleet.caller import Caller
from hostkeeper_coordinator_groups.service_health import MemoryUnhealthy
from hostkeeper_coordinator_groups.testing import caller
from hostkeeper_coordinator_groups.testing_host_groups import World
from hostkeeper_coordinator_xcode.testing_service import FarmXcode
from hostkeeper_coordinator_xcode.xcode_known import MemoryReleases, NoXcodeStore
from hostkeeper_enrollment.rows import RecordedApproval, RequestView
from hostkeeper_enrollment.store_errors import StoreError
from hostkeeper_proto.operator import Alert as ProtoAlert
from hostkeeper_proto.operator import ListAlertsRequest, ListAlertsResponse
from hostkeeper_wire import HostId

from hostkeeper_coordinator_alerts.alert_rows import AlertRows
from hostkeeper_coordinator_alerts.alerts import Alert, Observed
from hostkeeper_coordinator_alerts.book import Book
from hostkeeper_coordinator_alerts.enrollment_read import EnrollmentRead
from hostkeeper_coordinator_alerts.kind import Kind
from hostkeeper_coordinator_alerts.observe import AlertsRefused, Reads, find_alerts, list_alerts, observe_alerts
from hostkeeper_coordinator_alerts.testing_hardware import Faulty
from hostkeeper_coordinator_alerts.thresholds import Thresholds


struct FakeEnrollment(EnrollmentRead, Movable):
    """An enrollment of requests in memory: what it holds, and whether its reads fail."""

    var present: Bool
    var views: List[RequestView]
    var approvals: List[RecordedApproval]
    var duplicates: List[String]
    var not_after: UInt64
    var broken: Bool
    """Whether `pending` and `recorded_approvals` fail."""
    var approvals_read: Int
    """How many times `recorded_approvals` was called."""

    def __init__(out self):
        """No enrollment store."""
        self.present = False
        self.views = List[RequestView]()
        self.approvals = List[RecordedApproval]()
        self.duplicates = List[String]()
        self.not_after = 0
        self.broken = False
        self.approvals_read = 0

    def held(self) -> Bool:
        return self.present

    def pending(mut self) raises StoreError -> List[RequestView]:
        if self.broken:
            raise StoreError.io("requests", "the enrollment store cannot be read")
        return self.views.copy()

    def recorded_approvals(mut self) raises StoreError -> List[RecordedApproval]:
        self.approvals_read += 1
        if self.broken:
            raise StoreError.io("approvals", "the enrollment store cannot be read")
        return self.approvals.copy()

    def is_duplicate(mut self, host: HostId) -> Bool:
        for i in range(len(self.duplicates)):
            if self.duplicates[i] == host.as_str():
                return True
        return False

    def server_not_after(self) -> UInt64:
        return self.not_after


struct Station(Movable):
    """What an observation of a coordinator's alerts reads beside its core."""

    var log: Faulty
    var unhealthy: MemoryUnhealthy
    var enrollment: FakeEnrollment
    var xcode: FarmXcode
    var reads: Reads

    def __init__(out self):
        self.log = Faulty()
        self.unhealthy = MemoryUnhealthy()
        self.enrollment = FakeEnrollment()
        self.xcode = FarmXcode(MemoryReleases(), NoXcodeStore())
        self.reads = Reads()

    def observe[R: AlertRows](mut self, world: World, mut book: Book[R]) raises -> List[Observed]:
        """`observe_alerts` of the coordinator of `world`."""
        var seams = world.group_seams()
        return observe_alerts(
            book, world.rig.c.core, world.enrolled, self.enrollment, self.log, self.unhealthy, self.xcode, seams, self.reads
        )

    def found(mut self, world: World, thresholds: Thresholds = Thresholds()) raises -> List[Alert]:
        """`find_alerts` of the coordinator of `world`: nothing is noted."""
        var seams = world.group_seams()
        return find_alerts(
            world.rig.c.core, world.enrolled, self.enrollment, self.log, self.unhealthy, self.xcode, seams, self.reads, thresholds
        )[0].copy()

    def list_as[R: AlertRows](mut self, world: World, mut book: Book[R], who: Caller) raises -> Listed:
        """`Alerts.List` of the coordinator of `world`, called by `who`: what it answered, or the number of the refusal."""
        var seams = world.group_seams()
        try:
            return Listed(
                list_alerts(
                    book,
                    world.rig.c.core,
                    world.enrolled,
                    self.enrollment,
                    self.log,
                    self.unhealthy,
                    self.xcode,
                    seams,
                    self.reads,
                    who,
                    ListAlertsRequest(),
                ),
                Optional[Int](),
            )
        except refused:
            return Listed(ListAlertsResponse(List[ProtoAlert]()), Optional[Int](refused.number))

    def list[R: AlertRows](mut self, world: World, mut book: Book[R]) raises -> ListAlertsResponse:
        """`Alerts.List` as an operator; raises when it is refused."""
        var listed = self.list_as(world, book, caller())
        if listed.refusal:
            raise Error("Alerts.List refused: ", listed.refusal.value())
        return listed.response.copy()


struct Listed(Copyable, Movable):
    """What `Alerts.List` answered a caller: the alerts, or the number of the refusal."""

    var response: ListAlertsResponse
    var refusal: Optional[Int]

    def __init__(out self, var response: ListAlertsResponse, refusal: Optional[Int]):
        self.response = response^
        self.refusal = refusal


def of_kind(alerts: List[Observed], kind: Kind) -> List[Alert]:
    """The alerts of `kind` among `alerts`."""
    var out = List[Alert]()
    for i in range(len(alerts)):
        if alerts[i].alert.subject.kind == kind:
            out.append(alerts[i].alert.copy())
    return out^
