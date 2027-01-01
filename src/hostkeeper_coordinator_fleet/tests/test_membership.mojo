# =============================================================================
# test_membership.mojo -- which hosts a service counts: selectors, exclusions, absent and missing hosts, and what each does
# to the convergence.
# =============================================================================
#
# The port of the behaviour crates/hostkeeper-coordinator/src/membership_tests.rs asserts of `membership`, `standing`,
# `members`, `account`, `deferred_count` and the convergence over them. The Rust tests run a coordinator: a rig of heartbeats
# answered through `heartbeat_native` and `operate`, then `status`. Here a `_Farm` does what a heartbeat does to the fleet (it
# notes the node, then records, drops or ignores the host's word of the service as `standing` says), and the convergence is
# `convergence_of`, so each test is a Rust test of the same name less its replies, `operate` and `status`:
#
#   - ported as `test_<rust_name>`: a_selected_live_v2_host_that_never_announced_the_service_is_missing_and_blocks_converged,
#     a_host_without_heartbeat_v2_is_unmanaged_not_missing, an_excluded_host_is_not_counted_and_status_gives_its_reason (the
#     reason is in `members`), an_exclusion_applies_to_a_service_without_a_selector, labels_select_and_changing_them_moves_a_host_out,
#     a_service_no_selected_host_announces_is_in_progress, a_down_selected_host_is_down_not_missing,
#     an_absent_host_is_not_up_and_is_not_ordered_over_the_json_route (the count, not the order),
#     a_host_that_declined_the_version_is_counted_deferred_until_its_wait_ends,
#     a_deferred_host_is_not_counted_deferred_while_cordoned_for_repair (the cordon is a mark, not a repair run),
#     a_selector_leaves_out_the_roles_it_does_not_name, a_definition_without_a_selector_counts_exactly_as_before.
#   - not ported, the replies of the decision (decide's tests hold them): the `ServiceReply` assertions of the tests above, and
#     `a_kbf_less_v2_host_is_a_node_and_is_selected_for_other_services`, `heartbeat_v2_is_advertised_and_acted_on` (the status
#     and the answer of a coordinator; the features are test_features.mojo's).
#   - not ported, held by decide's tests: `a_selector_naming_a_role_the_definition_lacks_is_refused` and
#     `selector_new_refuses_with_a_typed_error_that_prints_the_old_text` (test_selector_settings.mojo, test_services.mojo).
#
# The other tests are new behaviour tests of what the Rust tests reach through `status`: the placement of a node by every rule,
# the standing of each, `account`, what `members` shows, how a place and a member are written, the hosts in repair that have not
# reported, and the picks and the halt on `convergence_of`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire import Agent, AgentName, DeferredReport, Health, ORDER_FEATURE, Platform, Token, UpdateResult, Version

from hostkeeper_coordinator_store.halts import Halt, HaltOrigin
from hostkeeper_coordinator_store.ops_state import Exclusion, HostOps, OpsState, ServiceOps
from hostkeeper_coordinator_store.ordered import OrderedMap

from hostkeeper_decide.consts import HEARTBEAT_V2, INSTALL_FEATURE, QUIET_START, TARGET_FEATURE
from hostkeeper_decide.desired import Desired
from hostkeeper_decide.fleet import Fleet
from hostkeeper_decide.host import Node
from hostkeeper_decide.marks import HoldMark, HoldScope, Marks
from hostkeeper_decide.ordered import SMap
from hostkeeper_decide.picks_state import Heard
from hostkeeper_decide.services import ServiceDef, Services
from hostkeeper_decide.testing import beat, desired, id, native, version

from hostkeeper_coordinator_fleet.bridge import marks_of
from hostkeeper_coordinator_fleet.converge_types import Convergence, HostCounts, State
from hostkeeper_coordinator_fleet.convergence_of import convergence_of
from hostkeeper_coordinator_fleet.converge import converge_service
from hostkeeper_coordinator_fleet.membership import (
    Member,
    Membership,
    Standing,
    account,
    deferred_count,
    host_counts_of,
    in_repair_unheard,
    members,
    membership,
    standing,
)
from hostkeeper_coordinator_fleet.testing import COMMIT

comptime DAEMONS: StaticString = """[[service]]
name = "other"
roles = ["daemon"]
[service.selector]
roles = ["daemon"]
"""
comptime DAEMONS_OF_TWO_ROLES: StaticString = """[[service]]
name = "other"
roles = ["daemon", "storage"]
[service.selector]
roles = ["daemon"]
"""
comptime NO_SELECTOR: StaticString = """[[service]]
name = "other"
roles = ["daemon"]
"""
comptime ZONE_A: StaticString = """[[service]]
name = "other"
roles = ["daemon"]
[service.selector]
labels = { zone = "a" }
"""

comptime START = 2_000
"""When the hosts heartbeat, past the quiet start."""


struct _Said(Copyable, Movable):
    """A service a heartbeat lists: its name, its version and its health."""

    var name: String
    var version: String
    var health: Health

    def __init__(out self, name: String, version: String, health: Health):
        self.name = name.copy()
        self.version = version.copy()
        self.health = health


def _other() -> _Said:
    return _Said("other", "3.0", Health.HEALTHY)


struct _Farm(Movable):
    """A service over a fleet and the operator's state, past the quiet start: what a heartbeat and an operator's action do
    to them is `send`, `relabel`, `exclude`, `include` and `cordon`."""

    var def_: ServiceDef
    var fleet: Fleet
    var ops: OpsState
    var cordoned: List[String]
    """The hosts a repair run cordons."""

    def __init__(out self, text: String) raises:
        self.def_ = Services.parse(text).get("other").value().copy()
        self.fleet = Fleet(0, QUIET_START)
        self.ops = OpsState()
        self.cordoned = List[String]()

    def marks(mut self):
        """Hands the operator's state, and the cordons, to the fleet."""
        var marks = marks_of(self.ops)
        for i in range(len(self.cordoned)):
            _ = marks.in_maintenance.add(self.cordoned[i])
            _ = marks.cordoned_for_repair.add(self.cordoned[i])
        self.fleet.set_marks(marks^)

    def refresh(mut self, name: String, now: Int) raises:
        """Applies the standing of the node `name` to what the fleet keeps of its word of the service."""
        var node = self.fleet.node(id(name)).value().copy()
        if standing(self.def_, id(name), node, self.ops, now) == Standing.DROPPED:
            self.fleet.drop_in(self.def_.name, id(name))

    def send(mut self, name: String, role_name: String, v2: Bool, said: List[_Said], now: Int = START) raises:
        """The heartbeat of the host `name`: its node is noted, then its word of the service is recorded, dropped or left."""
        var node = Node(role_name, Platform.LINUX_X86_64, now)
        if v2:
            node.features.append(String(HEARTBEAT_V2))
        for i in range(len(said)):
            node.announced.put(said[i].name, said[i].health)
        self.fleet.note_node(id(name), node.copy())
        var placed = standing(self.def_, id(name), node, self.ops, now)
        if placed == Standing.DROPPED:
            self.fleet.drop_in(self.def_.name, id(name))
        elif placed == Standing.COUNTED:
            for i in range(len(said)):
                if said[i].name == self.def_.name:
                    var b = beat(said[i].version)
                    b.health = said[i].health
                    self.fleet.record_named_in(self.def_.name, id(name), role_name, b^, now)

    def relabel(mut self, name: String, labels: List[String], now: Int = START) raises:
        """The operator sets the labels of the host `name` (pairs of key, value in `labels`)."""
        var held = OrderedMap[String]()
        for i in range(0, len(labels), 2):
            _ = held.insert(labels[i], labels[i + 1])
        _ = self.ops.hosts.insert(name, HostOps(held^))
        self.marks()
        if self.fleet.node(id(name)):
            self.refresh(name, now)

    def exclude(mut self, name: String, reason: String, now: Int = START) raises:
        """The operator takes the host `name` out of the service."""
        self.ops.excluded.append(Exclusion(self.def_.name, name, reason))
        self.marks()
        if self.fleet.node(id(name)):
            self.refresh(name, now)

    def include(mut self, name: String):
        """The operator puts the host `name` back."""
        var kept = List[Exclusion]()
        for i in range(len(self.ops.excluded)):
            if self.ops.excluded[i].node_id != name:
                kept.append(self.ops.excluded[i].copy())
        self.ops.excluded = kept^
        self.marks()

    def cordon(mut self, hosts: List[String]):
        """A repair run cordons `hosts`, and no other host."""
        self.cordoned = hosts.copy()
        self.marks()

    def want(self) raises -> Optional[Desired]:
        return Optional[Desired](desired("3.0", 0, 0))

    def picked(self) raises -> Fleet:
        """The fleet as `native` picks it for the desired state of the service."""
        var wants = SMap[Desired]()
        wants.put(self.def_.name, desired("3.0", 0, 0))
        return native(self.fleet, wants)

    def convergence(self, now: Int = START) raises -> Convergence:
        return convergence_of(self.def_, self.want(), self.picked(), self.ops, now, String(COMMIT))

    def members(self, now: Int = START) raises -> List[Member]:
        return members(self.def_, self.picked(), self.ops, self.want(), now)


def _counts(missing: Int, absent: Int, excluded: Int, unmanaged: Int, deferred: Int = 0) -> HostCounts:
    return HostCounts(missing, absent, excluded, unmanaged, deferred)


def _hosts_of(c: Convergence) raises -> HostCounts:
    """The counts of the hosts a convergence does not count, which it must show."""
    assert_true(Bool(c.hosts), "the answer shows the hosts it does not count")
    return c.hosts.value().copy()


def _daemon(farm: _Farm, name: String) raises -> Membership:
    """Where the node `name` stands for the service at `START`."""
    return membership(farm.def_, id(name), farm.fleet.node(id(name)).value().copy(), farm.ops, START)


def _none() -> List[_Said]:
    return List[_Said]()


def _one(var said: _Said) -> List[_Said]:
    var out = List[_Said]()
    out.append(said^)
    return out^


# Proves: a host selected for the service that never announced it is missing, and the service is in progress until it
# announces; when it stops announcing it is missing again and no longer counted at the desired version.
# Catches: the denominator hole: a host selected for the service that never announced it leaving the farm reading converged.
def test_a_selected_live_v2_host_that_never_announced_the_service_is_missing_and_blocks_converged() raises:
    """A selected live v2 host that never announced the service is missing and blocks converged."""
    var farm = _Farm(String(DAEMONS))
    farm.send("d1", "daemon", True, _one(_other()))
    farm.send("d2", "daemon", True, _none())
    var c = farm.convergence()
    assert_equal(_hosts_of(c), _counts(1, 0, 0, 0))
    assert_true(c.state == State.IN_PROGRESS)
    farm.send("d2", "daemon", True, _one(_other()))
    c = farm.convergence()
    assert_equal(_hosts_of(c), _counts(0, 0, 0, 0))
    assert_true(c.state == State.CONVERGED)
    farm.send("d2", "daemon", True, _none())
    c = farm.convergence()
    assert_equal(_hosts_of(c), _counts(1, 0, 0, 0))
    assert_true(c.state == State.IN_PROGRESS)
    assert_equal(c.roles[0].at_desired, 1)


# Proves: a selected host that cannot announce (its agent did not announce `heartbeat-v2`) is unmanaged, not missing, whether or
# not it listed the service: it is not counted, so the farm converges on the host that is.
# Catches: the deadlock with old agents: a selected host that cannot announce counted missing for ever.
def test_a_host_without_heartbeat_v2_is_unmanaged_not_missing() raises:
    """A host without heartbeat-v2 is unmanaged, not missing."""
    var farm = _Farm(String(DAEMONS))
    farm.send("d1", "daemon", True, _one(_other()))
    farm.send("d2", "daemon", False, _none())
    farm.send("d3", "daemon", False, _one(_Said("other", "1.0", Health.HEALTHY)))
    var c = farm.convergence()
    assert_equal(_hosts_of(c), _counts(0, 0, 0, 2))
    assert_true(c.state == State.CONVERGED)
    assert_equal(c.roles[0].at_desired, 1)
    assert_true(_daemon(farm, "d2") == Membership.UNMANAGED)
    assert_true(_daemon(farm, "d3") == Membership.UNMANAGED)
    assert_equal(len(farm.fleet.hosts_of("other")), 1)


# Proves: an excluded host is not counted and `members` gives the operator's reason; counted again once included.
# Catches: an excluded host counted, and the status silent about why.
def test_an_excluded_host_is_not_counted_and_status_gives_its_reason() raises:
    """An excluded host is not counted, and its reason is listed."""
    var farm = _Farm(String(DAEMONS))
    farm.exclude("d2", "disk replaced")
    farm.send("d1", "daemon", True, _one(_other()))
    farm.send("d2", "daemon", True, _one(_Said("other", "1.0", Health.HEALTHY)))
    var c = farm.convergence()
    assert_equal(_hosts_of(c), _counts(0, 0, 1, 0))
    assert_true(c.state == State.CONVERGED)
    assert_equal(len(farm.fleet.hosts_of("other")), 1)
    var listed = farm.members()
    assert_equal(len(listed), 1)
    assert_equal(listed[0], Member("d2", "daemon", Membership.EXCLUDED, Optional[String]("disk replaced")))
    farm.include("d2")
    farm.send("d2", "daemon", True, _one(_Said("other", "1.0", Health.HEALTHY)))
    assert_equal(_hosts_of(farm.convergence()), _counts(0, 0, 0, 0))
    assert_equal(len(farm.members()), 0)


# Proves: an exclusion applies to a service without a selector: the host is dropped at once, and the counts appear only when
# there is something to count.
# Catches: an exclusion that needs a selector, or that leaves the excluded host's earlier heartbeat in the counts.
def test_an_exclusion_applies_to_a_service_without_a_selector() raises:
    """An exclusion applies to a service without a selector."""
    var farm = _Farm(String(NO_SELECTOR))
    farm.send("d1", "daemon", False, _one(_other()))
    farm.send("d2", "daemon", False, _one(_Said("other", "1.0", Health.HEALTHY)))
    var c = farm.convergence()
    assert_true(c.state == State.IN_PROGRESS)
    assert_false(Bool(c.hosts))
    farm.exclude("d2", "moved")
    c = farm.convergence()
    assert_true(c.state == State.CONVERGED)
    assert_equal(_hosts_of(c), _counts(0, 0, 1, 0))


# Proves: a host is selected by the labels the operator gives it, a change moves it in at once, and moving it out drops what it
# said.
# Catches: labels read from the wrong place or cached.
def test_labels_select_and_changing_them_moves_a_host_out() raises:
    """Labels select, and changing them moves a host out."""
    var farm = _Farm(String(ZONE_A))
    farm.relabel("d1", ["zone", "a"])
    farm.send("d1", "daemon", True, _one(_other()))
    farm.send("d2", "daemon", True, _none())
    var c = farm.convergence()
    assert_equal(_hosts_of(c), _counts(0, 0, 0, 0))
    assert_true(c.state == State.CONVERGED)
    farm.relabel("d2", ["zone", "a"])
    c = farm.convergence()
    assert_equal(_hosts_of(c), _counts(1, 0, 0, 0))
    assert_true(c.state == State.IN_PROGRESS)
    farm.relabel("d2", ["zone", "b"])
    assert_true(farm.convergence().state == State.CONVERGED)
    farm.relabel("d1", List[String]())
    c = farm.convergence()
    assert_equal(len(c.roles), 0)
    assert_true(c.state == State.IN_PROGRESS)


# Proves: a service no selected host announces is in progress: hosts that are not selected do not count, so nothing is at the
# desired version.
# Catches: a service no selected host announces reading converged.
def test_a_service_no_selected_host_announces_is_in_progress() raises:
    """A service no selected host announces is in progress."""
    var farm = _Farm(String(ZONE_A))
    farm.send("d1", "daemon", True, _one(_other()))
    var c = farm.convergence()
    assert_equal(_hosts_of(c), _counts(0, 0, 0, 0))
    assert_equal(len(c.roles), 0)
    assert_true(c.state == State.IN_PROGRESS)


# Proves: a silent selected host that never announced is down, not missing, and one that did is down in the role counts; an
# operator's action does not forget a down host.
# Catches: liveness checked after membership.
def test_a_down_selected_host_is_down_not_missing() raises:
    """A down selected host is down, not missing."""
    var farm = _Farm(String(DAEMONS))
    farm.send("d1", "daemon", True, _one(_other()))
    farm.send("d2", "daemon", True, _one(_other()))
    farm.send("d3", "daemon", True, _none())
    farm.send("d1", "daemon", True, _one(_other()), START + 100)
    var c = farm.convergence(START + 100)
    assert_equal(_hosts_of(c), _counts(0, 0, 0, 0))
    assert_equal(c.roles[0].down, 1)
    assert_true(c.state == State.CONVERGED)
    assert_true(membership(farm.def_, id("d3"), farm.fleet.node(id("d3")).value().copy(), farm.ops, START + 100) == Membership.DOWN)
    farm.relabel("d9", ["x", "y"], START + 100)
    assert_equal(farm.convergence(START + 100).roles[0].down, 1)


# Proves: an absent host holds the service in progress even at the desired version, and says why; once it reports the service
# healthy the count is gone and the service converged.
# Catches: an absent host counted up.
def test_an_absent_host_is_not_up_and_is_not_ordered_over_the_json_route() raises:
    """An absent host is not up."""
    var farm = _Farm(String(DAEMONS))
    farm.send("d1", "daemon", True, _one(_Said("other", "3.0", Health.ABSENT)))
    var c = farm.convergence()
    assert_equal(_hosts_of(c), _counts(0, 1, 0, 0))
    assert_true(c.state == State.IN_PROGRESS)
    farm.send("d1", "daemon", True, _one(_other()))
    c = farm.convergence()
    assert_equal(_hosts_of(c), _counts(0, 0, 0, 0))
    assert_true(c.state == State.CONVERGED)


def _declining(mut farm: _Farm, now: Int) raises:
    """The host d1 beats `other` at 1.0 and declines 3.0 for a reason, to retry in 300 seconds."""
    farm.send("d1", "daemon", True, _one(_Said("other", "1.0", Health.HEALTHY)), now)
    var b = beat("1.0")
    b.deferred = Optional[DeferredReport](DeferredReport(version("3.0"), Token.parse("drain_bound").value().copy(), UInt64(300)))
    farm.fleet.record_named_in("other", id("d1"), "daemon", b^, now)


# Proves: a host that declined the desired version is counted `deferred` while its backoff lasts and not after.
# Catches: a deferral not shown in the counts, or shown after its wait.
def test_a_host_that_declined_the_version_is_counted_deferred_until_its_wait_ends() raises:
    """A host that declined the version is counted deferred until its wait ends."""
    var farm = _Farm(String(DAEMONS))
    _declining(farm, START)
    assert_equal(_hosts_of(farm.convergence()).deferred, 1)
    assert_equal(_hosts_of(farm.convergence(START + 400)).deferred, 0)


# Proves: a host within the wait that follows its deferral is counted `deferred`, but not while a repair run cordons it, when the
# convergence names it in repair instead; once put back it is counted `deferred` again and named in repair no longer.
# Catches: a host out for repair counted among the hosts that declined the version.
def test_a_deferred_host_is_not_counted_deferred_while_cordoned_for_repair() raises:
    """A deferred host is not counted deferred while cordoned for repair."""
    var farm = _Farm(String(DAEMONS))
    _declining(farm, START)
    assert_equal(_hosts_of(farm.convergence()).deferred, 1)
    farm.cordon(["d1"])
    var c = farm.convergence()
    assert_equal(_hosts_of(c).deferred, 0)
    assert_equal(len(c.in_repair), 1)
    assert_equal(c.in_repair[0], "d1")
    farm.cordon(List[String]())
    c = farm.convergence()
    assert_equal(_hosts_of(c).deferred, 1)
    assert_equal(len(c.in_repair), 0)
    assert_equal(deferred_count(farm.def_, farm.fleet, Optional[Version](), START), 0)


# Proves: a selector that names roles selects those alone: a host of a role it leaves out is not counted, not missing, even
# when the service runs on its role.
# Catches: a selector that names roles selecting every role of the service.
def test_a_selector_leaves_out_the_roles_it_does_not_name() raises:
    """A selector leaves out the roles it does not name."""
    var farm = _Farm(String(DAEMONS_OF_TWO_ROLES))
    farm.send("d1", "daemon", True, _one(_other()))
    farm.send("s1", "storage", True, _one(_Said("other", "1.0", Health.HEALTHY)))
    var c = farm.convergence()
    assert_equal(_hosts_of(c), _counts(0, 0, 0, 0))
    assert_true(c.state == State.CONVERGED)
    assert_true(_daemon(farm, "s1") == Membership.NOT_SELECTED)


# Proves: a definition without a selector changes nothing of what it counts or says: no `hosts` in its answer, no members, and a
# host that announces is counted whatever its agent.
# Catches: a definition without a selector counting or saying differently.
def test_a_definition_without_a_selector_counts_exactly_as_before() raises:
    """A definition without a selector counts exactly as before."""
    var farm = _Farm(String(NO_SELECTOR))
    farm.send("d1", "daemon", False, _one(_Said("other", "1.0", Health.HEALTHY)))
    farm.send("d2", "daemon", False, _none())
    var c = farm.convergence()
    assert_false(Bool(c.hosts))
    assert_equal(len(farm.members()), 0)
    assert_equal(len(farm.fleet.hosts_of("other")), 1)
    assert_true(_daemon(farm, "d2") == Membership.NOT_SELECTED)
    assert_true(_daemon(farm, "d1") == Membership.PRESENT)


# Proves: the placement of a node: a node the agent of which is the service runs it whether or not its heartbeat lists it, and is
# present, never missing; a node of a role the service is not assigned to is not selected; an agent that listed the service
# healthy is present, and a v2 agent that takes installs is missing it until it announces it.
# Catches: a daemon the package installed (it lists no service of its own name) read as missing for the service that is itself.
def test_a_node_whose_agent_is_the_service_is_present_whether_or_not_it_lists_it() raises:
    """A node whose agent is the service is present whether or not it lists it."""
    var farm = _Farm(String(NO_SELECTOR))
    var node = Node("daemon", Platform.LINUX_X86_64, START)
    assert_true(membership(farm.def_, id("d1"), node, farm.ops, START) == Membership.NOT_SELECTED)
    node.features.append(String(ORDER_FEATURE))
    node.agent = Optional[Agent](Agent(AgentName.parse("other").value().copy(), version("1.0")))
    assert_true(membership(farm.def_, id("d1"), node, farm.ops, START) == Membership.PRESENT)
    var elsewhere = Node("daemon", Platform.LINUX_X86_64, START)
    elsewhere.features.append(String(ORDER_FEATURE))
    elsewhere.agent = Optional[Agent](Agent(AgentName.parse("hostkeeper").value().copy(), version("1.0")))
    assert_true(membership(farm.def_, id("d2"), elsewhere, farm.ops, START) == Membership.NOT_SELECTED)
    var installing = Node("daemon", Platform.LINUX_X86_64, START)
    installing.features.append(String(HEARTBEAT_V2))
    installing.features.append(String(INSTALL_FEATURE))
    assert_true(membership(farm.def_, id("d3"), installing, farm.ops, START) == Membership.MISSING)
    var stranger = Node("mac-daemon", Platform.LINUX_X86_64, START)
    stranger.features.append(String(HEARTBEAT_V2))
    stranger.features.append(String(INSTALL_FEATURE))
    assert_true(membership(farm.def_, id("d4"), stranger, farm.ops, START) == Membership.NOT_SELECTED)
    assert_true(membership(farm.def_, id("d3"), installing, farm.ops, START + 1_000) == Membership.DOWN)


# Proves: what a heartbeat does to a node's place: present and absent are recorded, an excluded host is dropped, a selector's
# hosts that are not selected, unmanaged or missing are dropped, and without a selector those and a down host are left.
# Catches: a service without a selector forgetting the hosts it heard, as it never has.
def test_the_standing_of_a_node_follows_its_membership_and_the_selector() raises:
    """The standing of a node follows its membership and the selector."""
    var with_selector = _Farm(String(DAEMONS))
    with_selector.send("p", "daemon", True, _one(_other()))
    with_selector.send("a", "daemon", True, _one(_Said("other", "3.0", Health.ABSENT)))
    with_selector.send("m", "daemon", True, _none())
    with_selector.send("u", "daemon", False, _none())
    with_selector.send("n", "storage", True, _none())
    with_selector.exclude("x", "no")
    with_selector.send("x", "daemon", True, _one(_other()))
    var names: List[String] = ["p", "a", "m", "u", "n", "x"]
    var expected: List[Standing] = [Standing.COUNTED, Standing.COUNTED, Standing.DROPPED, Standing.DROPPED, Standing.DROPPED, Standing.DROPPED]
    for i in range(len(names)):
        var node = with_selector.fleet.node(id(names[i])).value().copy()
        assert_true(standing(with_selector.def_, id(names[i]), node, with_selector.ops, START) == expected[i], names[i])
    var plain = _Farm(String(NO_SELECTOR))
    plain.send("n", "storage", True, _none())
    plain.send("d", "daemon", True, _one(_other()))
    plain.send("m", "daemon", True, _none())
    assert_true(standing(plain.def_, id("n"), plain.fleet.node(id("n")).value().copy(), plain.ops, START) == Standing.IGNORED)
    assert_true(standing(plain.def_, id("d"), plain.fleet.node(id("d")).value().copy(), plain.ops, START + 1_000) == Standing.IGNORED)
    assert_true(standing(plain.def_, id("m"), plain.fleet.node(id("m")).value().copy(), plain.ops, START) == Standing.IGNORED)
    assert_equal(String(Standing.COUNTED), "counted")
    assert_equal(String(Standing.DROPPED), "dropped")
    assert_equal(String(Standing.IGNORED), "ignored")


# Proves: a farm with a missing or an absent host is not converged, `deferred` is counted in the hosts shown, and the hosts are
# shown for a service with a selector or when any is not counted, and not otherwise.
# Catches: a farm with a host missing read converged, and counts shown where there is nothing to say.
def test_account_demotes_a_converged_farm_with_a_missing_or_absent_host_and_shows_the_counts_that_say_something() raises:
    """`account` demotes a converged farm with a missing or absent host."""
    var plain = _Farm(String(NO_SELECTOR))
    var converged = Convergence(False, State.CONVERGED, String(COMMIT))
    var none = List[Member]()
    var kept = account(converged^, plain.def_, none, 0)
    assert_true(kept.state == State.CONVERGED)
    assert_false(Bool(kept.hosts))
    var deferring = account(Convergence(False, State.CONVERGED, String(COMMIT)), plain.def_, none, 2)
    assert_equal(_hosts_of(deferring), _counts(0, 0, 0, 0, 2))
    var gone = List[Member]()
    gone.append(Member("d1", "daemon", Membership.MISSING, Optional[String]()))
    gone.append(Member("d2", "daemon", Membership.ABSENT, Optional[String]()))
    gone.append(Member("d3", "daemon", Membership.EXCLUDED, Optional[String]("r")))
    gone.append(Member("d4", "daemon", Membership.UNMANAGED, Optional[String]()))
    var demoted = account(Convergence(False, State.CONVERGED, String(COMMIT)), plain.def_, gone, 0)
    assert_true(demoted.state == State.IN_PROGRESS)
    assert_equal(_hosts_of(demoted), _counts(1, 1, 1, 1))
    assert_equal(host_counts_of(gone), _counts(1, 1, 1, 1))
    var only_excluded = List[Member]()
    only_excluded.append(Member("d3", "daemon", Membership.EXCLUDED, Optional[String]("r")))
    var held = account(Convergence(False, State.CONVERGED, String(COMMIT)), plain.def_, only_excluded, 0)
    assert_true(held.state == State.CONVERGED)
    var selecting = _Farm(String(DAEMONS))
    var shown = account(Convergence(False, State.BLOCKED, String(COMMIT)), selecting.def_, none, 0)
    assert_true(shown.state == State.BLOCKED)
    assert_equal(_hosts_of(shown), _counts(0, 0, 0, 0))
    assert_equal(String(Membership.NOT_SELECTED), "not_selected")
    assert_equal(String(Membership.DOWN), "down")
    assert_equal(String(Membership.PRESENT), "present")


# Proves: without a selector a missing host is shown only while the order path would tell it to install the service: with a
# desired version that picks it an entry, and no hold; a host an operator holds the pair on, or a host with no desired state, is
# left out; and a host cordoned for repair is left out and named in `in_repair_unheard`.
# Catches: a host that would never be ordered the service counted missing, which would keep the farm from converging.
def test_a_missing_host_of_a_service_without_a_selector_is_shown_only_when_it_would_be_ordered() raises:
    """A missing host of a service without a selector is shown only when it would be ordered."""
    var farm = _Farm(String(NO_SELECTOR))
    farm.send("d1", "daemon", True, _one(_other()))
    var node = Node("daemon", Platform.LINUX_X86_64, START)
    node.features.append(String(HEARTBEAT_V2))
    node.features.append(String(INSTALL_FEATURE))
    node.features.append(String(TARGET_FEATURE))
    farm.fleet.note_node(id("d2"), node^)
    var at = farm.picked()
    var listed = List[String]()
    listed.append("apt")
    at.picks.hear("d2", Heard.of(listed^, SMap[String]()).value().copy())
    var shown = members(farm.def_, at, farm.ops, farm.want(), START)
    assert_equal(len(shown), 1)
    assert_equal(shown[0], Member("d2", "daemon", Membership.MISSING, Optional[String]()))
    assert_equal(len(members(farm.def_, at, farm.ops, Optional[Desired](), START)), 0)
    var held = Marks()
    held.holds.append(HoldMark("other", HoldScope.host("d2")))
    at.set_marks(held^)
    assert_equal(len(members(farm.def_, at, farm.ops, farm.want(), START)), 0)
    var cordoned = Marks()
    _ = cordoned.cordoned_for_repair.add("d2")
    at.set_marks(cordoned^)
    assert_equal(len(members(farm.def_, at, farm.ops, farm.want(), START)), 0)
    var unheard = in_repair_unheard(farm.def_, at, farm.ops, farm.want(), START)
    assert_equal(len(unheard), 1)
    assert_equal(unheard[0], "d2")
    assert_equal(len(in_repair_unheard(farm.def_, at, farm.ops, Optional[Desired](), START)), 0)


# Proves: `convergence_of` names the hosts in repair that have not reported the service beside those that have, sorted and
# each once; counts the picks of a release kept for the version; and is `halted` naming the halt when one stands.
# Catches: a host in repair that never reported the service named nowhere, a name twice, and a halt the answer does not say.
def test_the_convergence_names_the_hosts_in_repair_the_picks_and_the_halt() raises:
    """The convergence names the hosts in repair, the picks and the halt."""
    var farm = _Farm(String(DAEMONS))
    farm.send("d1", "daemon", True, _one(_other()))
    farm.send("d2", "daemon", True, _none())
    farm.send("d0", "daemon", True, _one(_other()))
    farm.cordon(["d2", "d1"])
    var c = farm.convergence()
    assert_equal(len(c.in_repair), 2)
    assert_equal(c.in_repair[0], "d1")
    assert_equal(c.in_repair[1], "d2")
    assert_equal(_hosts_of(c), _counts(0, 0, 0, 0))
    assert_true(Bool(c.picks))
    assert_equal(c.picks.value().picked, 2)
    assert_true(c.state == State.CONVERGED)
    var stopped = ServiceOps()
    stopped.halt = Optional[Halt](Halt("d0", "disk", version("3.0"), Optional[UpdateResult](), HaltOrigin.HOOK))
    _ = farm.ops.services.insert("other", stopped^)
    var halted = farm.convergence()
    assert_true(halted.state == State.HALTED)
    assert_equal(halted.halt.value().node_id, "d0")
    assert_equal(halted.halt.value().check, "disk")
    assert_equal(len(halted.roles), len(c.roles))


# Proves: each place a node can stand is written as the answer writes it, in snake case, and a member that is not counted is
# written as its node, role and place; two members are the same when the node, role, place and reason are.
# Catches: a place written under another's name, and members told apart by a field the answer does not show.
def test_a_place_and_a_member_are_written_as_the_answer_writes_them() raises:
    """A place and a member are written as the answer writes them."""
    assert_equal(Membership.EXCLUDED.as_str(), "excluded")
    assert_equal(Membership.NOT_SELECTED.as_str(), "not_selected")
    assert_equal(Membership.DOWN.as_str(), "down")
    assert_equal(Membership.ABSENT.as_str(), "absent")
    assert_equal(Membership.PRESENT.as_str(), "present")
    assert_equal(Membership.MISSING.as_str(), "missing")
    assert_equal(Membership.UNMANAGED.as_str(), "unmanaged")
    var down = Member(String("d1"), String("daemon"), Membership.DOWN, Optional[String]())
    assert_equal(String(down), "d1 daemon down")
    assert_true(down == Member(String("d1"), String("daemon"), Membership.DOWN, Optional[String]()))
    assert_true(down != Member(String("d1"), String("daemon"), Membership.ABSENT, Optional[String]()))
    assert_true(Membership.DOWN != Membership.PRESENT)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
