# =============================================================================
# testing_derive.mojo -- what the tests of `derive` build: a fleet of heard hosts, the enrollment facts of a quiet store, the alerts of
# the coordinator of kbf at 1000 s, and the words a list of alerts is compared by.
# =============================================================================
#
# Ports the helpers of the top of crates/hostkeeper-coordinator/src/alerts_tests.rs (`at`, `node`, `fleet_of`, `quiet_store`, `derived`,
# `marked`, `subject`, `waiting`). Not a test itself: the test files import it.
# =============================================================================

from hostkeeper_decide.consts import QUIET_START
from hostkeeper_decide.host import Node
from hostkeeper_decide.testing import LEGACY, beat, id, kbf_services
from hostkeeper_wire import Health, Platform

from hostkeeper_coordinator_fleet.fleet_state import FleetState
from hostkeeper_coordinator_store.ops_state import OpsState, ServiceOps

from hostkeeper_coordinator_alerts.alerts import Alert, At, Subject
from hostkeeper_coordinator_alerts.derive import derive
from hostkeeper_coordinator_alerts.enrollment_facts import EnrollmentFacts, Waiting
from hostkeeper_coordinator_alerts.kind import Kind
from hostkeeper_coordinator_alerts.thresholds import Thresholds

comptime UNIX: UInt64 = 1_800_000_000
"""The unix time of the coordinator's clock at 0."""


def at(seconds: Int) -> At:
    """The time `seconds` after the coordinator's start."""
    return At(seconds, UNIX + UInt64(seconds))


def node(seen: Int) -> Node:
    """A host noted as heard at `seen`: a Linux daemon that announced kbf healthy."""
    var out = Node("daemon", Platform.LINUX_X86_64, seen)
    out.announced.put(String(LEGACY), Health.HEALTHY)
    return out^


def fleet_of(hosts: List[String], seen: Int) raises -> FleetState:
    """A fleet started at 0 in which each of `hosts` heartbeated kbf at `seen`, running 1.0."""
    var state = FleetState(0, QUIET_START)
    for i in range(len(hosts)):
        state.note_node(id(hosts[i]), node(seen))
        state.record_named_in(String(LEGACY), id(hosts[i]), "daemon", beat("1.0"), seen)
    return state^


def names(*hosts: String) -> List[String]:
    """The names `hosts` as a list."""
    var out = List[String]()
    for host in hosts:
        out.append(String(host))
    return out^


def quiet_store() -> EnrollmentFacts:
    """An enrollment store with nothing pending and a certificate a year from expiring."""
    var out = EnrollmentFacts()
    out.server_not_after = Optional[UInt64](UNIX + 365 * 24 * 3600)
    return out^


def derived(state: FleetState, ops: OpsState, enrollment: EnrollmentFacts) raises -> List[Alert]:
    """The alerts of kbf's coordinator at 1000, with the default thresholds."""
    return derive(state, ops, kbf_services(), enrollment, at(1_000), Thresholds())


def marked(var marks: ServiceOps) -> OpsState:
    """The ops state with `marks` as kbf's."""
    var ops = OpsState()
    _ = ops.services.insert(String(LEGACY), marks^)
    return ops^


def subject(kind: Kind, service: String, host: String, version: String) -> Subject:
    """The subject of an alert of `kind` about `service`, `host` and `version`."""
    return Subject.of(kind, service=service, host=host, version=version)


def waiting(byte: String, duplicate_claim: Bool, other_host: Optional[String]) -> Waiting:
    """A pending request with the id of `byte` repeated 32 times."""
    return Waiting(byte * 32, UNIX + 10, Optional[String](), duplicate_claim, other_host.copy())


def shown(alerts: List[Alert]) -> List[String]:
    """Each of `alerts` as its text, to compare lists of alerts by and to read in a failure."""
    var out = List[String]()
    for i in range(len(alerts)):
        out.append(String(alerts[i]))
    return out^
