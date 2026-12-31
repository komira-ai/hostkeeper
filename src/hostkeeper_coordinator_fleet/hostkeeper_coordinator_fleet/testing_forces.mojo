# =============================================================================
# testing_forces.mojo -- builders the force tests share.
# =============================================================================
#
# Test support, as testing_halts.mojo is: the services, the hosts, the stores and the requests of the force rules
# (force_plan.mojo, force_call.mojo, group_force.mojo, readiness_restart.mojo). Nothing here is a Rust file's; the Rust tests
# build the same hosts through the coordinator's rig (`marks_support`).
# =============================================================================

from hostkeeper_proto.operator import FleetTarget, ForceRequest, HostList

from hostkeeper_coordinator_store._json import parse_document
from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.desired import Desired as StoreDesired
from hostkeeper_coordinator_store.desired_store import DesiredStore, KeepAll
from hostkeeper_coordinator_store.fake import Fake
from hostkeeper_coordinator_store.ops_state import OpsState
from hostkeeper_coordinator_store.ops_store import OpsStore, ops_on_fake
from hostkeeper_coordinator_store.registry import Digest, IndexRecord, Release
from hostkeeper_coordinator_store.releases import Release as Kept
from hostkeeper_coordinator_store.role_limits import RoleLimits
from hostkeeper_coordinator_store.write_record import WriteAsk

from hostkeeper_decide.consts import QUIET_START
from hostkeeper_decide.ordered import SMap
from hostkeeper_decide.desired import Desired
from hostkeeper_decide.services import Services
from hostkeeper_decide.testing import beat, desired, digest, id, native, role, version

from hostkeeper_coordinator_fleet.caller import Caller, Operator, TokenName
from hostkeeper_coordinator_fleet.consts import FORCED_FEATURE
from hostkeeper_coordinator_fleet.fleet_state import FleetState

comptime NOW: Int = 2000
"""The time the hosts of these tests were heard."""

comptime FORCE_SERVICES: StaticString = """[[service]]
name = "web"
roles = ["daemon", "storage"]
min_version = "0.5"

[[service]]
name = "db"
roles = ["daemon"]
"""
"""`web` (from 0.5 on) on the daemon and storage roles and `db` on the daemon role."""


def force_services() raises -> Services:
    """The services of `FORCE_SERVICES`."""
    return Services.parse(String(FORCE_SERVICES))


struct ForceHost(Copyable, Movable):
    """A host of a force test: its name, its role, what it runs of `web` and of `db` (empty: it does not run it)."""

    var name: String
    var role: String
    var web: String
    var db: String

    def __init__(out self, name: String, role: String, web: String, db: String = String()):
        self.name = name.copy()
        self.role = role.copy()
        self.web = web.copy()
        self.db = db.copy()


def forcing_state(hosts: List[ForceHost], wanted: String, started: Int = 0) raises -> FleetState:
    """A fleet state that heard each host of `hosts` at `NOW` and picks a release of `web` at `wanted` for them: every
    daemon lists `apt`, and announces `forced-v1` beside the features of `native`."""
    var state = FleetState(started, QUIET_START)
    for i in range(len(hosts)):
        var one = hosts[i].copy()
        if len(one.web.as_bytes()) > 0:
            state.record_in(String("web"), id(one.name), role(one.role), beat(one.web), NOW)
        if len(one.db.as_bytes()) > 0:
            state.record_in(String("db"), id(one.name), role(one.role), beat(one.db), NOW)
    var wants = SMap[Desired]()
    wants.put(String("web"), desired(wanted, 0, 0))
    wants.put(String("db"), desired(wanted, 0, 0))
    state.fleet = native(state.fleet, wants)
    for i in range(len(hosts)):
        announce(state, hosts[i].name, String(FORCED_FEATURE))
    return state^


def announce(mut state: FleetState, name: String, feature: String) raises:
    """The node `name` announces `feature` besides what it announced."""
    var node = state.fleet.node(id(name)).value().copy()
    node.features.append(feature.copy())
    state.fleet.note_node(id(name), node^)


def withdraw(mut state: FleetState, name: String, feature: String) raises:
    """The node `name` announces `feature` no more."""
    var node = state.fleet.node(id(name)).value().copy()
    var kept = List[String]()
    for i in range(len(node.features)):
        if node.features[i] != feature:
            kept.append(node.features[i].copy())
    node.features = kept^
    state.fleet.note_node(id(name), node^)


def stored(text: String, n: Int) raises -> StoreDesired:
    """The desired state of version `text` that CI registered the package digest `digest(n)` for."""
    var out = StoreDesired(
        version(text), RoleLimits.max_updating_default(), RoleLimits(), Optional[Digest](), Optional[IndexRecord]()
    )
    out.set_release(Optional[Release](Release.package(Digest.parse(digest(n)))))
    return out^


struct ForceStores[B: Backend]:
    """The two stores of a coordinator over one backend."""

    var ops: OpsStore[Self.B]
    var desired: DesiredStore[Self.B]

    def __init__(out self, var ops: OpsStore[Self.B], var desired: DesiredStore[Self.B]):
        self.ops = ops^
        self.desired = desired^


def set_with_release(desired: DesiredStore[Fake], service: String, text: String, n: Int) raises:
    """Sets `service` to the version `text` as CI sets a version with targets: no digest of its own, and a release whose one
    platform lists the entry `apt` pinned by `digest(n)`."""
    var wanted = StoreDesired(
        version(text), RoleLimits.max_updating_default(), RoleLimits(), Optional[Digest](), Optional[IndexRecord]()
    )
    var targets = String('{"linux-x86_64":{"entries":[{"installer":"apt","digest":"', digest(n), '"}]}}')
    var release = Kept.new(parse_document(targets), Optional[Digest]())
    _ = desired.record_as(service, wanted^, KeepAll(), WriteAsk(), Optional[Kept](release^))


def web_stores(fake: Fake) raises -> ForceStores[Fake]:
    """The stores over `fake` where CI registered 1.0 and 2.0 of `web` (the digests `digest(1)` and `digest(2)`) and 2.0 is
    desired."""
    var ops = ops_on_fake(fake, OpsState())
    var store = DesiredStore[Fake].open(fake.copy())
    _ = store.record(String("web"), stored("1.0", 1), KeepAll())
    _ = store.record(String("web"), stored("2.0", 2), KeepAll())
    return ForceStores[Fake](ops^, store^)


def operator(name: String) raises -> Caller:
    """The caller that is the operator `name`."""
    return Caller.of_operator(Operator.named(TokenName.parse(name)))


def fleet_request(service: String, version_text: String, confirm: String, include_held: Bool = False) -> ForceRequest:
    """A force of every host that runs `service`, confirmed by `confirm`."""
    return ForceRequest(
        service.copy(),
        version_text.copy(),
        String("fix the farm"),
        include_held,
        String(),
        1,
        Optional[FleetTarget](FleetTarget(confirm.copy())),
        Optional[String](),
        Optional[HostList](),
    )


def role_request(service: String, version_text: String, role_name: String) -> ForceRequest:
    """A force of the hosts of the role (or group) `role_name` that run `service`."""
    return ForceRequest(
        service.copy(),
        version_text.copy(),
        String("fix the farm"),
        False,
        String(),
        2,
        Optional[FleetTarget](),
        Optional[String](role_name.copy()),
        Optional[HostList](),
    )


def hosts_request(
    service: String, version_text: String, names: List[String], include_held: Bool = False
) -> ForceRequest:
    """A force of the hosts `names`."""
    return ForceRequest(
        service.copy(),
        version_text.copy(),
        String("fix the farm"),
        include_held,
        String(),
        3,
        Optional[FleetTarget](),
        Optional[String](),
        Optional[HostList](HostList(names.copy())),
    )

