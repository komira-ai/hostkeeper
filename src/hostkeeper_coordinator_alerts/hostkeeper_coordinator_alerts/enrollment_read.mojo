# =============================================================================
# enrollment_read.mojo -- what the alerts read of the enrollment store, and the facts they make of it.
# =============================================================================
#
# Ports `Coordinator::enrollment_facts` of crates/hostkeeper-coordinator/src/alerts.rs: the requests waiting for an operator (with,
# for a duplicate claim, the enrolled host it collides with, `collides_with`), the hosts heard that the store marks duplicate, and
# when the certificate the coordinator serves its hosts expires; nothing without an enrollment.
#
# Differences from the Rust:
# - The reading is over the small trait `EnrollmentRead`, of the four things the alerts ask of an enrollment, so this package does
#   not depend on the way the enrollment is made; `StoredEnrollment` is the coordinator's `Enrollment` read that way, `NoEnrollment`
#   is a coordinator without `--enrollment-dir` (the Rust's `None`), and the tests' fake is `testing_observe.FakeEnrollment`.
# - The expiry of the server certificate is a field of `StoredEnrollment` (the certificate file is the listener's, step H11's).
#
# Not here: the observation that calls it (observe.mojo).
# =============================================================================

from hostkeeper_coordinator_enrollment.enrollment import Enrollment
from hostkeeper_coordinator_enrollment.ops import EnrollmentOps
from hostkeeper_coordinator_enrollment.random import RandomSource
from hostkeeper_enrollment.records import Records
from hostkeeper_enrollment.rows import STATE_DUPLICATE_CLAIM, RecordedApproval, RequestView, state_word
from hostkeeper_enrollment.store_errors import StoreError
from hostkeeper_enrollment.validity import UnixClock
from hostkeeper_wire import HostId

from hostkeeper_decide.ordered import SSet

from hostkeeper_coordinator_alerts.collides import collides_with
from hostkeeper_coordinator_alerts.enrollment_facts import EnrollmentFacts, Waiting


trait EnrollmentRead:
    """What the alerts ask of the coordinator's enrollment."""

    def held(self) -> Bool:
        """Whether the coordinator has an enrollment store at all (`--enrollment-dir`)."""
        ...

    def pending(mut self) raises StoreError -> List[RequestView]:
        """The requests waiting for an operator, duplicate claims included."""
        ...

    def recorded_approvals(mut self) raises StoreError -> List[RecordedApproval]:
        """The approvals the store holds with their records."""
        ...

    def is_duplicate(mut self, host: HostId) -> Bool:
        """Whether the store marks `host` duplicate (a host the store cannot read counts as one)."""
        ...

    def server_not_after(self) -> UInt64:
        """When the certificate the coordinator serves its hosts expires, in unix seconds."""
        ...


struct NoEnrollment(EnrollmentRead, Movable):
    """A coordinator without an enrollment store: the alerts read nothing of one."""

    def __init__(out self):
        pass

    def held(self) -> Bool:
        return False

    def pending(mut self) raises StoreError -> List[RequestView]:
        return List[RequestView]()

    def recorded_approvals(mut self) raises StoreError -> List[RecordedApproval]:
        return List[RecordedApproval]()

    def is_duplicate(mut self, host: HostId) -> Bool:
        return False

    def server_not_after(self) -> UInt64:
        return 0


struct StoredEnrollment[R: Records, C: UnixClock, O: EnrollmentOps, G: RandomSource](EnrollmentRead, Movable):
    """The coordinator's `Enrollment`, read by the alerts, with the expiry of the certificate its listener serves."""

    var enrollment: Enrollment[Self.R, Self.C, Self.O, Self.G]
    """The enrollment."""
    var not_after: UInt64
    """When the server certificate expires, in unix seconds."""

    def __init__(out self, var enrollment: Enrollment[Self.R, Self.C, Self.O, Self.G], not_after: UInt64):
        self.enrollment = enrollment^
        self.not_after = not_after

    def held(self) -> Bool:
        return True

    def pending(mut self) raises StoreError -> List[RequestView]:
        return self.enrollment.store.pending(self.enrollment.clock.now_unix())

    def recorded_approvals(mut self) raises StoreError -> List[RecordedApproval]:
        return self.enrollment.store.recorded_approvals()

    def is_duplicate(mut self, host: HostId) -> Bool:
        return self.enrollment.is_duplicate(host)

    def server_not_after(self) -> UInt64:
        return self.not_after


def enrollment_facts[E: EnrollmentRead](mut enrollment: E, heard: List[HostId]) raises StoreError -> EnrollmentFacts:
    """What the enrollment store says that the alerts read, of the hosts `heard`: nothing without one. Raises the store's error
    when it cannot be read."""
    var out = EnrollmentFacts()
    if not enrollment.held():
        return out^
    var pending = enrollment.pending()
    var approvals = List[RecordedApproval]()
    var claim = state_word(STATE_DUPLICATE_CLAIM)
    for i in range(len(pending)):
        if pending[i].state == claim:
            approvals = enrollment.recorded_approvals()
            break
    for i in range(len(pending)):
        ref view = pending[i]
        var duplicate_claim = view.state == claim
        var renewal_of = Optional[String]()
        if view.renewal_of:
            renewal_of = Optional[String](view.renewal_of.value().as_str())
        var other_host = Optional[String]()
        if duplicate_claim:
            other_host = collides_with(view, approvals)
        out.waiting.append(
            Waiting(view.request_id.to_hex(), view.posted_unix, renewal_of^, duplicate_claim, other_host^)
        )
    var duplicates = SSet()
    for i in range(len(heard)):
        if enrollment.is_duplicate(heard[i]):
            _ = duplicates.add(heard[i].as_str())
    out.duplicates = duplicates^
    out.server_not_after = Optional[UInt64](enrollment.server_not_after())
    return out^
