# =============================================================================
# enrollment_facts.mojo -- what the alerts read beyond the fleet, the ops state and the services, read once per observation.
# =============================================================================
#
# Ports `Waiting` and `EnrollmentFacts` of crates/hostkeeper-coordinator/src/alerts.rs: the pending requests, the duplicates, the
# certificate's expiry, the prerequisites of each host, the desired versions of a coordinator with no host group and the facts of host
# health.
#
# Differences from the Rust: this struct is in a module of its own so that `log_alerts` (which `HealthFacts` is of) and `alerts` do not
# import each other; `due` is the `Due` of updates.mojo, whose `kept` holds the maintenance reports the fleet's node holds in the Rust;
# `refusing` is the groups' `HostRun`s.
#
# Not here: the reading of these facts from the stores (`enrollment_facts` of enrollment_read.mojo, and `find_alerts` of observe.mojo).
# =============================================================================

from hostkeeper_proto.agent import PrerequisitesReport
from hostkeeper_wire import Version

from hostkeeper_decide.ordered import SMap, SSet

from hostkeeper_coordinator_groups.placements import HostRun
from hostkeeper_coordinator_xcode.xcode_store import Taken
from hostkeeper_coordinator_xcode.xcode_version import XcodeRelease

from hostkeeper_coordinator_alerts.host_map import HostMap
from hostkeeper_coordinator_alerts.log_alerts import HealthFacts
from hostkeeper_coordinator_alerts.updates import Due


struct Waiting(Copyable, Equatable, Movable, Writable):
    """A pending enrollment request, as the alerts read it."""

    var request_id: String
    """Its id, in hex."""
    var posted_unix: UInt64
    """When the coordinator received it, unix seconds."""
    var renewal_of: Optional[String]
    """The host it renews, if it is a renewal."""
    var duplicate_claim: Bool
    """Whether it is a duplicate claim."""
    var other_host: Optional[String]
    """For a duplicate claim, the enrolled host it collides with, when one is known."""

    def __init__(
        out self,
        var request_id: String,
        posted_unix: UInt64,
        var renewal_of: Optional[String],
        duplicate_claim: Bool,
        var other_host: Optional[String],
    ):
        self.request_id = request_id^
        self.posted_unix = posted_unix
        self.renewal_of = renewal_of^
        self.duplicate_claim = duplicate_claim
        self.other_host = other_host^

    def __eq__(self, other: Self) -> Bool:
        return (
            self.request_id == other.request_id
            and self.posted_unix == other.posted_unix
            and self.renewal_of == other.renewal_of
            and self.duplicate_claim == other.duplicate_claim
            and self.other_host == other.other_host
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the request's id and the time it was posted."""
        writer.write("Waiting(", self.request_id, ", posted ", self.posted_unix, ")")


struct EnrollmentFacts(Copyable, Movable):
    """What the alerts read beyond the fleet, the ops state and the services, read once per observation: what the enrollment store
    holds (empty for a coordinator without `--enrollment-dir`), the last prerequisites report of each host, and the hardware
    event logs and last health of the heard hosts."""

    var waiting: List[Waiting]
    """The pending requests, duplicate claims included."""
    var duplicates: SSet
    """The hosts heard since the start that the store marks duplicate."""
    var server_not_after: Optional[UInt64]
    """When the certificate the coordinator serves its hosts expires, unix seconds."""
    var prerequisites: HostMap[PrerequisitesReport]
    """The last prerequisites report of each host that sent one; not the store's, the coordinator's memory."""
    var xcode_waiting: Optional[XcodeRelease]
    """The release the alert `xcode_release_waiting` names, of the list kept and the Xcode store; none without a feed."""
    var xcode_taken: List[Taken]
    """The refusals of a second build under a held version that stand; empty without a store."""
    var due: Due
    """The hosts' groups and the Macs `xcode` is due on, for `updates_due`."""
    var wanted: SMap[Version]
    """For a coordinator with no host group, the desired version of each service that has one; a group's are its own."""
    var health: HealthFacts
    """The hardware event logs and the last health of the heard hosts."""
    var refusing: List[HostRun]
    """The hosts that stand refusing the jobs that wait for them."""

    def __init__(out self):
        """Facts of nothing."""
        self.waiting = List[Waiting]()
        self.duplicates = SSet()
        self.server_not_after = Optional[UInt64]()
        self.prerequisites = HostMap[PrerequisitesReport]()
        self.xcode_waiting = Optional[XcodeRelease]()
        self.xcode_taken = List[Taken]()
        self.due = Due()
        self.wanted = SMap[Version]()
        self.health = HealthFacts()
        self.refusing = List[HostRun]()
