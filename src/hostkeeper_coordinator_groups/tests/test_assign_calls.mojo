# =============================================================================
# test_assign_calls.mojo -- the assignment calls of `Services`: what `List` shows, the path an enrollment approval's services
# take, the cap on the entries, and a host assigned a service its role does not run being counted and ordered.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/assign_calls_tests.rs: `services_list_shows_assignments_next_to_holds_and_installed_versions`,
# `a_host_assigned_a_service_its_role_does_not_run_is_installed_and_updated`, `assignment_api_reasons_are_closed_tokens`,
# `an_approvals_services_are_assigned_by_the_path_assign_takes` and `a_change_past_the_cap_on_entries_is_refused`.
# Differences: the test of the closed tokens collects each refusal's number instead of its spelling (the numbers 1 to 10 of
# `ServicesRefusal` are the closed set of the Rust test), and the store that cannot be written is the fake backend's refusal;
# the operations state full to its cap is landed by the test as an audited change first.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.operator import (
    Assignment as ProtoAssignment,
    ListServicesRequest,
    MinVersion as ProtoMinVersion,
    AssignRequest,
    ServicesRefusal,
    SetMinVersionRequest,
    UnassignRequest,
)
from hostkeeper_wire import Heartbeat, ServiceBeat, ServiceReply
from hostkeeper_wire.names import RoleName

from hostkeeper_coordinator_store.assignment import Entry, ServiceAssignments
from hostkeeper_coordinator_store.audit import AuditEntry, Named
from hostkeeper_coordinator_store.fake import store_failure
from hostkeeper_coordinator_store.ops_store import Write

from hostkeeper_decide.decide_types import Gate, Skip, Why
from hostkeeper_decide.testing import id, role

from hostkeeper_coordinator_fleet.assignment import MAX_ENTRIES
from hostkeeper_coordinator_fleet.caller import Caller
from hostkeeper_coordinator_fleet.testing import beat_of, new_daemon, runs
from hostkeeper_coordinator_fleet.testing_calls import absent, installer

from hostkeeper_coordinator_groups.assign import assign, assign_host, list_services, set_min_version, unassign
from hostkeeper_coordinator_groups.operator_holds import OperatorRefused
from hostkeeper_coordinator_groups.testing import caller
from hostkeeper_coordinator_groups.testing_assign import (
    DB,
    WEB,
    ask_typed,
    assign_to,
    beats,
    exclude_host,
    hold_on,
    install_text,
    intents_of,
    min_of_host,
    min_of_role,
    order_text,
    order_to,
    refusal_of_assign,
    refusal_of_min,
    refusal_of_unassign,
    scope_role,
    serviced,
    set_min,
    set_service,
    told,
    unassign_from,
    update_reply,
    update_text,
    why_of,
    why_text,
)
from hostkeeper_coordinator_groups.testing_host_groups import NONE, World

comptime _S = ServicesRefusal


def _assignment_text(one: ProtoAssignment) -> String:
    var scope = String("none")
    if one._oneof0_case == 1:
        scope = "role " + one.role.value()
    elif one._oneof0_case == 2:
        scope = "host " + one.host.value()
    if one.removed:
        scope += " removed"
    return scope^


def _min_text(one: ProtoMinVersion) -> String:
    if one._oneof0_case == 1:
        return "role " + one.role.value() + " " + one.version
    return "host " + one.host.value() + " " + one.version


def _joined(items: List[String]) -> String:
    var out = String()
    for i in range(len(items)):
        out += items[i] + ","
    return out^


def _old(var services: List[ServiceBeat]) raises -> Heartbeat:
    return beat_of(new_daemon(), services^)


# Proves: `List` shows the operator's assignments, the minimum versions, the installed versions, the holds of an assigned host
# and the hosts ordered to uninstall, next to the hosts and roles of the rollout file, and lists no host the service is not
# assigned to (taken off it, excluded or of another role).
# Catches: a `List` that leaves out the operator's assignments, the minimum versions, the installed versions, the holds of an
# assigned host or the hosts ordered to uninstall, or lists a host the service is not assigned to.
def test_services_list_shows_assignments_next_to_holds_and_installed_versions() raises:
    var world = serviced()
    set_service(world, WEB, "2.0", 1)
    _ = ask_typed(world, "d1", "daemon", _old(beats(runs(WEB, "1.0"))))
    _ = ask_typed(world, "d2", "daemon", _old(beats(runs(WEB, "1.0"))))
    _ = ask_typed(world, "f1", "frontend", _old(List[ServiceBeat]()))
    _ = ask_typed(world, "s1", "storage", _old(beats(absent(WEB, "1.0"))))
    _ = ask_typed(world, "s2", "storage", _old(beats(runs(WEB, "1.0"))))
    hold_on(world, WEB, scope_role("storage"))
    _ = assign_to(world, WEB, "f1", "")
    _ = unassign_from(world, WEB, "d2", "", True)
    _ = set_min(world, WEB, min_of_role("1.5", "daemon"))
    _ = set_min(world, WEB, min_of_host("1.8", "d1"))
    exclude_host(world, WEB, "s2", "bad disk")

    var list = list_services(world.rig.c, world.seams, caller(), ListServicesRequest())
    assert_equal(len(list.services), 2)
    assert_equal(list.services[0].service, DB)
    assert_equal(list.services[1].service, WEB)
    var web = list.services[1].copy()
    assert_equal(web.desired_version.value(), "2.0")
    assert_equal(_joined(web.roles), "storage,daemon,")
    assert_equal(_joined(web.hosts), "d1,f1,s1,")
    assert_equal(_joined(web.uninstalling), "d2,")
    assert_equal(len(web.assignments), 2)
    assert_equal(_assignment_text(web.assignments[0]), "host d2 removed")
    assert_equal(_assignment_text(web.assignments[1]), "host f1")
    assert_equal(len(web.min_versions), 2)
    assert_equal(_min_text(web.min_versions[0]), "role daemon 1.5")
    assert_equal(_min_text(web.min_versions[1]), "host d1 1.8")
    assert_equal(len(web.assigned), 3)
    var d1 = web.assigned[0].copy()
    assert_equal(d1.node_id, "d1")
    assert_equal(d1.role, "daemon")
    assert_equal(d1.installed_version.value(), "1.0")
    assert_equal(d1.min_version.value(), "1.8")
    assert_equal(len(d1.holds), 0)
    var f1 = web.assigned[1].copy()
    assert_equal(f1.node_id, "f1")
    assert_equal(f1.role, "frontend")
    assert_false(Bool(f1.installed_version))
    assert_false(Bool(f1.min_version))
    assert_equal(len(f1.holds), 0)
    var s1 = web.assigned[2].copy()
    assert_equal(s1.node_id, "s1")
    assert_equal(s1.role, "storage")
    assert_false(Bool(s1.installed_version))
    assert_false(Bool(s1.min_version))
    assert_equal(len(s1.holds), 1)
    assert_equal(s1.holds[0].scope.value().role.value(), "storage")
    assert_equal(len(web.holds), 1)
    assert_equal(len(list.holds), 1)

    var db = list.services[0].copy()
    assert_false(Bool(db.desired_version))
    assert_equal(_joined(db.hosts), "d1,d2,s1,s2,")
    assert_true(len(db.assignments) == 0 and len(db.min_versions) == 0)
    assert_true(len(db.uninstalling) == 0 and len(db.holds) == 0)


# Proves: a host assigned a service its role does not run is counted and ordered: a frontend host given `web` by its own entry is
# ordered the install, then, once it runs an older version, the update.
# Catches: a host assigned a service its role does not run being left uncounted, so it is never updated.
def test_a_host_assigned_a_service_its_role_does_not_run_is_installed_and_updated() raises:
    var world = serviced()
    set_service(world, WEB, "2.0", 1)
    var first = ask_typed(world, "f1", "frontend", beat_of(installer(), List[ServiceBeat]()))
    assert_true(first.reply == ServiceReply.nothing())
    assert_equal(order_text(first.order), "none")
    _ = assign_to(world, WEB, "f1", "")
    var second = ask_typed(world, "f1", "frontend", beat_of(installer(), List[ServiceBeat]()))
    assert_true(second.reply == ServiceReply.nothing())
    assert_equal(order_text(second.order), install_text("2.0", 1))
    world.rig.at(2_200)
    var third = ask_typed(world, "f1", "frontend", beat_of(installer(), beats(runs(WEB, "1.0"))))
    assert_true(third.reply == update_reply(WEB, "2.0"))
    assert_equal(order_text(third.order), update_text(WEB, "2.0", 1, 2))


struct _Notes(Movable):
    """The refusals the closed-token test saw: the case that was refused and the number of its refusal."""

    var cases: List[String]
    var numbers: List[Int]

    def __init__(out self):
        self.cases = List[String]()
        self.numbers = List[Int]()

    def note(mut self, which: String, number: Int):
        self.cases.append(which.copy())
        self.numbers.append(number)

    def cases_of(self, number: Int) -> String:
        """The cases refused with `number`, in the order they were noted, `|` after each."""
        var out = String()
        for i in range(len(self.numbers)):
            if self.numbers[i] == number:
                out += self.cases[i] + "|"
        return out^


def _assign_by(mut world: World, who: Caller, node: String, service: String, role_name: String) -> Int:
    """The number of the refusal of an assign by `who`."""
    try:
        _ = assign(world.rig.c, world.seams, who, AssignRequest(node.copy(), service.copy(), role_name.copy()))
    except refused:
        return refused.number
    return NONE


def _refused_by(mut world: World, who: Caller, call: Int) -> Int:
    """The number of the refusal of the call `call` (0 assign, 1 unassign, 2 set a minimum, 3 list) by `who`, made with an
    empty request."""
    try:
        if call == 0:
            _ = assign(world.rig.c, world.seams, who, AssignRequest("d1", WEB, ""))
        elif call == 1:
            _ = unassign(world.rig.c, world.seams, who, UnassignRequest("", "", False, ""))
        elif call == 2:
            _ = set_min_version(world.rig.c, world.seams, who, SetMinVersionRequest("", Optional[ProtoMinVersion]()))
        else:
            _ = list_services(world.rig.c, world.seams, who, ListServicesRequest())
    except refused:
        return refused.number
    return NONE


# Proves: each of `Assign`, `Unassign`, `SetMinVersion` and `List` is refused for each reason its contract names, each refusal
# changes nothing, and together the refusals are every number of the closed set but `not_held` (`Unhold`'s).
# Catches: a refusal outside the closed set of `ServicesRefusal`, or a refusal path that is missing.
def test_assignment_api_reasons_are_closed_tokens() raises:
    var world = serviced()
    _ = told(world, "d1", beats(runs(WEB, "1.0")))
    _ = ask_typed(world, "f1", "frontend", beat_of(installer(), List[ServiceBeat]()))
    set_service(world, WEB, "2.0", 1)
    var seen = _Notes()
    var kinds = List[String]()
    kinds.append("anonymous")
    kinds.append("ci")
    for k in range(2):
        var who = Caller.anonymous()
        if k == 1:
            who = Caller.ci()
        for call in range(4):
            seen.note(kinds[k], _refused_by(world, who, call))
    seen.note("both", refusal_of_assign(world, WEB, "d1", "daemon"))
    seen.note("neither", refusal_of_assign(world, WEB, "", ""))
    seen.note("bad node", refusal_of_assign(world, WEB, "D1!", ""))
    seen.note("bad role", refusal_of_assign(world, WEB, "", "Daemon"))
    seen.note("unknown service", refusal_of_assign(world, "nope", "d1", ""))
    seen.note("unknown host", refusal_of_assign(world, WEB, "d9", ""))
    seen.note("unknown role", refusal_of_assign(world, WEB, "", "builder"))
    seen.note("not assigned", refusal_of_unassign(world, WEB, "", "frontend", False))
    seen.note("unknown role off", refusal_of_unassign(world, WEB, "", "builder", True))
    seen.note("no minimum", refusal_of_min(world, WEB, Optional[ProtoMinVersion]()))
    seen.note(
        "no scope", refusal_of_min(world, WEB, Optional[ProtoMinVersion](ProtoMinVersion("1.0", 0, Optional[String](), Optional[String]())))
    )
    seen.note("above desired", refusal_of_min(world, WEB, min_of_host("2.1", "d1")))
    seen.note("unknown service min", refusal_of_min(world, "nope", min_of_host("1.0", "d1")))
    assert_equal(len(intents_of(world, WEB)), 0)
    assert_equal(len(world.rig.c.core.ops.state().assignments), 0)

    world.rig.fake.refuse(store_failure())
    seen.note("store failed", refusal_of_assign(world, WEB, "d1", ""))
    seen.note("store failed min", refusal_of_min(world, WEB, min_of_role("1.0", "daemon")))
    assert_equal(len(world.rig.c.core.ops.state().assignments), 0)

    # The closed set: every number from `unauthorized` to `below_min_version` that `Services` gives, `not_held` apart.
    var missing = List[Int]()
    for number in range(_S.SERVICES_REFUSAL_UNAUTHORIZED, _S.SERVICES_REFUSAL_BELOW_MIN_VERSION + 1):
        if len(seen.cases_of(number).as_bytes()) == 0:
            missing.append(number)
    assert_equal(len(missing), 1)
    assert_equal(missing[0], _S.SERVICES_REFUSAL_NOT_HELD)
    for i in range(len(seen.numbers)):
        assert_true(
            seen.numbers[i] >= _S.SERVICES_REFUSAL_UNAUTHORIZED and seen.numbers[i] <= _S.SERVICES_REFUSAL_BELOW_MIN_VERSION,
            seen.cases[i],
        )
    assert_equal(seen.cases_of(_S.SERVICES_REFUSAL_UNAUTHORIZED), "anonymous|anonymous|anonymous|anonymous|")
    assert_equal(seen.cases_of(_S.SERVICES_REFUSAL_FORBIDDEN), "ci|ci|ci|ci|")
    assert_equal(
        seen.cases_of(_S.SERVICES_REFUSAL_INVALID_REQUEST), "both|neither|bad node|bad role|no minimum|no scope|"
    )
    assert_equal(seen.cases_of(_S.SERVICES_REFUSAL_UNKNOWN_ROLE), "unknown role|unknown role off|")
    assert_equal(seen.cases_of(_S.SERVICES_REFUSAL_UNKNOWN_HOST), "unknown host|")
    assert_equal(seen.cases_of(_S.SERVICES_REFUSAL_UNKNOWN_SERVICE), "unknown service|unknown service min|")
    assert_equal(seen.cases_of(_S.SERVICES_REFUSAL_NOT_ASSIGNED), "not assigned|")
    assert_equal(seen.cases_of(_S.SERVICES_REFUSAL_BELOW_MIN_VERSION), "above desired|")
    assert_equal(seen.cases_of(_S.SERVICES_REFUSAL_STORE_FAILED), "store failed|store failed min|")


# Proves: an enrollment approval's services take the path `Assign` takes: one call assigns each service to the new host by its
# own entry, one audit entry each, and the host, at its first heartbeat, is told to install them; a service the rollout file does
# not define assigns nothing. The install takes the first place of the plan's stage: the next host waits for the stage after.
# Catches: an enrollment approval's services taking another path than `Assign` (no entry, no audit, an unknown service half
# assigned).
def test_an_approvals_services_are_assigned_by_the_path_assign_takes() raises:
    var world = serviced()
    set_service(world, WEB, "2.0", 1)
    var unknown = List[String]()
    unknown.append(String(WEB))
    unknown.append(String("nope"))
    var host = id("n1")
    var builder = Optional[RoleName](role("builder"))
    var refused = NONE
    try:
        _ = assign_host(world.rig.c, world.seams, Named("operator"), host, builder.copy(), unknown)
    except why:
        refused = why.number
    assert_equal(refused, _S.SERVICES_REFUSAL_UNKNOWN_SERVICE)
    assert_equal(len(world.rig.c.core.ops.state().assignments), 0)

    var both = List[String]()
    both.append(String(DB))
    both.append(String(WEB))
    var entries = assign_host(world.rig.c, world.seams, Named("operator"), host, builder.copy(), both)
    assert_equal(len(entries), 2)
    assert_equal(entries[0].action, "assign")
    assert_equal(entries[0].service.value(), DB)
    assert_equal(entries[0].node_id.value(), "n1")
    assert_equal(entries[0].reason.value(), "host n1")
    assert_equal(entries[1].action, "assign")
    assert_equal(entries[1].service.value(), WEB)
    assert_equal(entries[1].node_id.value(), "n1")
    assert_equal(entries[1].reason.value(), "host n1")
    assert_equal(entries[1].seq, entries[0].seq + 1)
    var first = ask_typed(world, "n1", "builder", beat_of(installer(), List[ServiceBeat]()))
    assert_equal(order_text(first.order), install_text("2.0", 1), "db has no desired version")
    assert_equal(why_text(why_of(world, DB, "n1")), "no_desired")
    assert_equal(order_text(order_to(world, "n2", List[ServiceBeat]())), "none")
    assert_equal(why_text(why_of(world, WEB, "n2")), "stage_wait", "n1's install takes the one place of the first stage")


# Proves: a change past the cap on the entries is `invalid_request` and changes nothing; one that removes entries still goes
# through.
# Catches: no cap on the assignments the operations state keeps.
def test_a_change_past_the_cap_on_entries_is_refused() raises:
    var world = serviced()
    var open = world.rig.c.core.ops.open_change(Write.BEFORE_MEMORY)
    var full = ServiceAssignments()
    for n in range(MAX_ENTRIES):
        _ = full.hosts.insert("h" + String(n), Entry.INCLUDE)
    _ = open.state.assignments.insert(String(WEB), full^)
    _ = world.rig.c.core.ops.land(open^, AuditEntry.new("test", "seed"))
    assert_equal(refusal_of_assign(world, DB, "h1", ""), _S.SERVICES_REFUSAL_INVALID_REQUEST)
    assert_equal(refusal_of_min(world, WEB, min_of_host("1.0", "h1")), _S.SERVICES_REFUSAL_INVALID_REQUEST)
    assert_false(Bool(world.rig.c.core.ops.state().assignments.get(String(DB))))
    assert_equal(refusal_of_unassign(world, WEB, "h1", "", False), NONE)
    assert_equal(len(world.rig.c.core.ops.state().assignments.get(String(WEB)).value().hosts), MAX_ENTRIES - 1)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
