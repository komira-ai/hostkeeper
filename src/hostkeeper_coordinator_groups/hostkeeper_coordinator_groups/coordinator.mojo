# =============================================================================
# coordinator.mojo -- the coordinator the groups' rows run on.
# =============================================================================
#
# The part of crates/hostkeeper-coordinator/src/service.rs's `Coordinator` that the layout and the outbound reads stand on:
# the fleet package's `Core` (the stores, the fleet and the clock), the lab's `LayoutStore`, and the job server's address and
# the `Placements` the reads of its metrics feed. Later steps add the fields of the rows they port (the host groups' store,
# the inventory, the alerts).
#
# What the Rust `Coordinator` holds as seams (the enrollment, the dials) is not a field here: a call that needs one takes it as
# a parameter (`EnrolledHosts` of seams.mojo, `Fetch` and `Origin`), as the fleet's calls take their `Seams`, so that the type
# stays generic over its backend alone.
#
# The service rows add the last word of each host of its services (`service_health`) and the trusted publishers the allow-list
# file stands for (`listed_publishers`); the verifier that checks CI's token is a parameter of the calls that check one.
#
# The repositories add three fields: the last report of each host of the repositories it holds (`repository_reports`), the bounds
# of a read of a repository's descriptor (`discovery`, `--repository-discover-secs` and `--repository-descriptor-max-bytes`) and
# the lock that keeps a removal of a repository and a service that names it apart (`repository_naming`). The client that reads an
# origin is a parameter of the calls that read one, as the other seams are.
# =============================================================================

from std.memory import ArcPointer

from sync import SpinMutex

from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.ordered import OrderedMap
from hostkeeper_coordinator_store.trusted_publishers import TrustedPublisher

from hostkeeper_coordinator_fleet.core import Core

from hostkeeper_coordinator_groups.layout_store import LayoutStore
from hostkeeper_coordinator_groups.metrics_url import MetricsUrl
from hostkeeper_coordinator_groups.placements import DEFAULT_REFUSES_JOBS_SECS, Placements
from hostkeeper_coordinator_groups.repository_discover import Limits
from hostkeeper_coordinator_groups.repository_report import Reports
from hostkeeper_coordinator_groups.service_health import ServiceHealth


struct NamingCell(Movable):
    """The lock `repository_naming` is."""

    var mutex: SpinMutex

    def __init__(out self):
        self.mutex = SpinMutex()


struct Coordinator[B: Backend](Movable):
    """The coordinator: the fleet's core, the layout, and what it reads of the job server."""

    var core: Core[Self.B]
    """The stores, the fleet and the clock."""
    var layout: LayoutStore[Self.B]
    """The lab's layout."""
    var job_url: Optional[MetricsUrl]
    """The address of the job server's metrics (`--job-server-metrics-url`); none: never read."""
    var placements: Placements
    """What the reads of the job server's metrics say of each host's refusals."""
    var repository_reports: Reports
    """What each host that announced `repositories-v1` last reported of the repositories it holds."""
    var discovery: Limits
    """The bounds of a read of a repository's descriptor."""
    var repository_naming: ArcPointer[NamingCell]
    """Held while a repository is removed, so that a service cannot be put naming it between the check that no service names it
    and the removal; the calls that put a service that names a repository take it too."""
    var service_health: ServiceHealth
    """What the hosts say of their services, and when each became unhealthy (service_health.mojo)."""
    var listed_publishers: OrderedMap[List[TrustedPublisher]]
    """The trusted publishers the allow-list file stands for, per package (`import_allow_list`): those of a package whose state
    holds none of its own."""

    def __init__(out self, var core: Core[Self.B], var layout: LayoutStore[Self.B]):
        """A coordinator over `core` and `layout` that reads no job server."""
        self.core = core^
        self.layout = layout^
        self.job_url = Optional[MetricsUrl]()
        self.placements = Placements(DEFAULT_REFUSES_JOBS_SECS)
        self.repository_reports = Reports()
        self.discovery = Limits()
        self.repository_naming = ArcPointer[NamingCell](NamingCell())
        self.service_health = ServiceHealth()
        self.listed_publishers = OrderedMap[List[TrustedPublisher]]()

    def with_discovery(var self, timeout_secs: Int, descriptor_max_bytes: Int) -> Self:
        """The same coordinator reading a repository's descriptor within `timeout_secs`, at most `descriptor_max_bytes` of it."""
        self.discovery = Limits(timeout_secs, descriptor_max_bytes)
        return self^

    def with_job_server(var self, var url: Optional[MetricsUrl], window_secs: Int) -> Self:
        """The same coordinator reading the job server's metrics at `url` (none: never), a host's refusals standing once they
        grew over `window_secs` seconds."""
        self.job_url = url^
        self.placements = Placements(window_secs)
        return self^
