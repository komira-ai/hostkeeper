# =============================================================================
# test_fleet_marks.mojo -- the operator's marks as the fleet reads them, the assignments, the halt scope, the cluster of
# packages and the ordered containers they sit in.
# =============================================================================
#
# The pure tests of crates/hostkeeper-coordinator/src/assignment_tests.rs (the entry that wins, the minimum version of a
# host, forgetting a host), holds_calls_tests.rs (what a hold's scope covers) and group_halt_scope_tests.rs (whom a halt
# holds), ported to this package; and new behaviour tests, each derived from the Rust code named in its docstring, of
# the parts of fleet_groups.rs (the group's rollout, force, halt and bad versions, the live limit, group mode), fleet.rs
# (`platform_of`), queue.rs (the order entries wait in, the stamps of a cluster) and of the ordered maps and sets that
# stand for Rust's `BTreeMap` and `BTreeSet`. What the fleet does with orders, tries, silence and moves is
# test_fleet_model.mojo's.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire import Platform, Version

from hostkeeper_decide.assignment import (
    Entry,
    Placement,
    ServiceAssignments,
    assigned,
    by_rollout,
    effective_min_version,
)
from hostkeeper_decide.cluster import Cluster, ClusterEntry, ClusterOrder
from hostkeeper_decide.consts import MAX_COUNT, QUIET_START
from hostkeeper_decide.desired import Desired, RoleLimits
from hostkeeper_decide.fleet import Fleet
from hostkeeper_decide.host import Node
from hostkeeper_decide.marks import HaltReport, HaltScope, HoldMark, HoldScope, Marks, halt_key, holding
from hostkeeper_decide.ordered import SMap, SSet, pair_first, pair_key, pair_second, sset_of
from hostkeeper_decide.rollouts import Rollout
from hostkeeper_decide.services import ServiceDef, Services
from hostkeeper_decide.settings import FailedHosts, GroupName, GroupScope
from hostkeeper_decide.testing import beat, id, version


def _web(extra: String) raises -> ServiceDef:
    """`web` on the roles `daemon` and `storage`, with `extra` lines of its definition (assignment_tests.rs `web`)."""
    var text = String('[[service]]\nname = "web"\nroles = ["daemon", "storage"]\n', extra, "\n")
    var parsed = Services.parse(text)
    var found = parsed.get("web")
    return found.take()


def _at(node: String, of_role: String) -> Placement:
    """The host `node` of the role `of_role`, with no labels."""
    return Placement(node, of_role, Optional[SMap[String]]())


def _labelled(node: String, of_role: String, key: String, value: String) -> Placement:
    """The host `node` of the role `of_role` with one label."""
    var labels = SMap[String]()
    labels.put(key, value)
    return Placement(node, of_role, Optional[SMap[String]](labels^))


def _min(def_: ServiceDef, entries: Optional[ServiceAssignments], node: String, of_role: String) -> String:
    """The text of the minimum version that applies to the host, or `none`."""
    var found = effective_min_version(def_, entries, _at(node, of_role))
    if not found:
        return String("none")
    return found.value().as_str()


def _group_def(group: String, name: String) raises -> ServiceDef:
    """The package `name` of the host group `group`, whose policy names no number of live rollouts."""
    return _limited_def(group, name, Optional[Int]())


def _limited_def(group: String, name: String, live: Optional[Int]) raises -> ServiceDef:
    """The package `name` of the host group `group`, whose policy allows `live` live rollouts."""
    var def_ = ServiceDef(name, List[String]())
    def_.scope = Optional[GroupScope](GroupScope(GroupName.parse(group), live, MAX_COUNT, FailedHosts.STOP, False))
    return def_^


def _roles(role: String) -> List[String]:
    """The list of the one role `role`."""
    var out = List[String]()
    out.append(role)
    return out^


def _pair(first: String, second: String) -> List[String]:
    var out = List[String]()
    out.append(first)
    out.append(second)
    return out^


def _one(member: String) -> SSet:
    """The set of `member`."""
    var out = SSet()
    _ = out.add(member)
    return out^


def _int(found: Optional[Int]) -> Int:
    """The number `found` holds, or -1 for none."""
    if not found:
        return -1
    return found.value()


def _entered(found: Optional[Rollout]) -> Int:
    """How many stages the rollout `found` has entered, or -1 for none."""
    if not found:
        return -1
    return found.value().entered


def _text(versions: List[Version]) -> String:
    """The versions joined by `,`."""
    var out = String()
    for i in range(len(versions)):
        if i > 0:
            out += ","
        out += versions[i].as_str()
    return out^


def _min_of(f: Fleet, def_: ServiceDef) raises -> String:
    """The text of the minimum version of `def_` for `a1`, or `none`."""
    var found = f.min_version(def_, id("a1"))
    if not found:
        return String("none")
    return found.value().as_str()


# ---- assignments ---------------------------------------------------------------------------------------------------


def test_a_host_entry_stands_before_its_roles_and_the_roles_before_the_rollout_file() raises:
    """assignment_tests.rs:54: the host's own entry stands before its role's, and the role's before the rollout file's;
    a selector's labels select a host that carries them. Catches an entry of the role standing before the host's own,
    the rollout file standing before an entry, or a selector's labels ignored in the base."""
    var def_ = _web("")
    var nothing = Optional[ServiceAssignments]()
    assert_true(assigned(def_, nothing, _at("d1", "daemon")))
    assert_false(assigned(def_, nothing, _at("f1", "frontend")))
    var entries = ServiceAssignments()
    entries.roles.put("daemon", Entry.EXCLUDE)
    entries.roles.put("frontend", Entry.INCLUDE)
    entries.hosts.put("d1", Entry.INCLUDE)
    entries.hosts.put("f2", Entry.EXCLUDE)
    var some = Optional[ServiceAssignments](entries^)
    assert_true(assigned(def_, some, _at("d1", "daemon")))
    assert_false(assigned(def_, some, _at("d2", "daemon")))
    assert_true(assigned(def_, some, _at("f1", "frontend")))
    assert_false(assigned(def_, some, _at("f2", "frontend")))
    assert_true(assigned(def_, some, _at("s1", "storage")))

    var zoned = _web('[service.selector]\nlabels = { zone = "a" }')
    assert_true(by_rollout(zoned, _labelled("d3", "daemon", "zone", "a")))
    assert_false(by_rollout(zoned, _at("d3", "daemon")))
    assert_false(by_rollout(zoned, _labelled("d3", "daemon", "zone", "b")))
    assert_true(assigned(zoned, nothing, _labelled("d3", "daemon", "zone", "a")))


def test_a_package_of_a_host_group_is_assigned_by_its_roles_whatever_the_entries_say() raises:
    """assignment.rs:142-148: a service made for a host group is assigned to the hosts of its roles alone, whatever the
    entries of an operator say. Catches an operator's exclusion of the group's name taking the group's hosts off a
    package."""
    var def_ = ServiceDef("web", _roles("alpha"))
    def_.scope = Optional[GroupScope](
        GroupScope(GroupName.parse("alpha"), Optional[Int](), MAX_COUNT, FailedHosts.STOP, False)
    )
    var entries = ServiceAssignments()
    entries.roles.put("alpha", Entry.EXCLUDE)
    entries.hosts.put("a1", Entry.EXCLUDE)
    var some = Optional[ServiceAssignments](entries^)
    assert_true(assigned(def_, some, _at("a1", "alpha")))
    assert_false(assigned(def_, some, _at("b1", "beta")))


def test_the_minimum_of_a_host_stands_before_its_roles_and_never_below_the_rollout_files() raises:
    """assignment_tests.rs:84: the minimum version set for a host stands before its role's, and a minimum set below the
    rollout file's `min_version` is that floor. Catches a role's minimum standing before the host's own, a minimum set
    below the rollout file's lowering the floor, or a floor that appears from nowhere."""
    var def_ = _web("")
    assert_equal(_min(def_, Optional[ServiceAssignments](), "d1", "daemon"), "none")
    var entries = ServiceAssignments()
    entries.role_min_versions.put("daemon", version("1.5"))
    entries.host_min_versions.put("d1", version("2.0"))
    var some = Optional[ServiceAssignments](entries^)
    assert_equal(_min(def_, some, "d1", "daemon"), "2.0")
    assert_equal(_min(def_, some, "d2", "daemon"), "1.5")
    assert_equal(_min(def_, some, "s1", "storage"), "none")

    var floored = _web('min_version = "1.8"')
    assert_equal(_min(floored, some, "d1", "daemon"), "2.0")
    assert_equal(_min(floored, some, "d2", "daemon"), "1.8", "never below the floor")
    assert_equal(_min(floored, some, "s1", "storage"), "1.8")
    assert_equal(_min(floored, Optional[ServiceAssignments](), "s1", "storage"), "1.8")


def test_forgetting_a_host_drops_only_its_own_entries() raises:
    """assignment_tests.rs:324: retiring a host drops its entry, its minimum version and its uninstall intent, and the
    role's entry, which other hosts follow, stays. Catches a retired host whose minimum version or uninstall intent is
    left behind, and a retirement that drops a role's entry."""
    var entries = ServiceAssignments()
    var nodes = _pair("s1", "s2")
    for i in range(len(nodes)):
        entries.hosts.put(nodes[i], Entry.INCLUDE)
        entries.host_min_versions.put(nodes[i], version("1.0"))
        entries.uninstall.put(nodes[i], UInt64(2))
    entries.roles.put("storage", Entry.INCLUDE)
    entries.forget_host("s1")
    var kept = ServiceAssignments()
    kept.hosts.put("s2", Entry.INCLUDE)
    kept.host_min_versions.put("s2", version("1.0"))
    kept.uninstall.put("s2", UInt64(2))
    kept.roles.put("storage", Entry.INCLUDE)
    assert_true(entries == kept)
    assert_false(entries != kept)
    assert_equal(entries.entry_count(), 4)
    var kept_order = entries.uninstall_order("s2")
    assert_equal(kept_order.value(), "uninstall-2")
    assert_false(Bool(entries.uninstall_order("s1")), "the retired host's intent is gone")


# ---- holds ---------------------------------------------------------------------------------------------------------


def _scopes(found: List[HoldMark]) -> String:
    """The scopes of `found`, as the audit says them, joined by `,`."""
    var out = String()
    for i in range(len(found)):
        if i > 0:
            out += ","
        out += found[i].scope.describe()
    return out^


def test_a_holds_scope_covers_the_hosts_it_names() raises:
    """holds_calls_tests.rs:530 and holds.rs:91: a host scope covers its host, a role scope every host of the role now,
    a fleet scope every host; `holding` picks, in order, the holds of the service whose scope covers the host. Catches a
    scope that covers the wrong host, a fleet hold that covers no host, and a hold of one service holding another."""
    var host = HoldScope.host("d1")
    var storage = HoldScope.role("storage")
    var everyone = HoldScope.fleet()
    assert_equal(host.describe(), "host d1")
    assert_equal(storage.describe(), "role storage")
    assert_equal(everyone.describe(), "fleet")
    assert_true(host.covers("d1", "daemon"))
    assert_false(host.covers("d2", "daemon"))
    assert_true(storage.covers("d9", "storage"))
    assert_false(storage.covers("d9", "daemon"))
    assert_true(everyone.covers("d9", "anything"))
    assert_true(host == HoldScope.host("d1"))
    assert_true(host != storage)

    var holds = List[HoldMark]()
    holds.append(HoldMark("web", host.copy()))
    holds.append(HoldMark("web", storage.copy()))
    holds.append(HoldMark("web", everyone.copy()))
    holds.append(HoldMark("db", everyone.copy()))
    assert_equal(_scopes(holding(holds, "web", "d1", "daemon")), "host d1,fleet")
    assert_equal(_scopes(holding(holds, "web", "d9", "storage")), "role storage,fleet")
    assert_equal(_scopes(holding(holds, "web", "d9", "daemon")), "fleet")
    assert_equal(_scopes(holding(holds, "db", "d9", "daemon")), "fleet")
    assert_equal(_scopes(holding(holds, "cache", "d1", "storage")), "")


# ---- halts ---------------------------------------------------------------------------------------------------------


def _reports(first: HaltReport, second: HaltReport) -> List[HaltReport]:
    var out = List[HaltReport]()
    out.append(first.copy())
    out.append(second.copy())
    return out^


def _scope() raises -> HaltScope:
    """The scope of the hook's halt of `m1` at 2.0, with the report of `m2` at 3.0 kept while it stood."""
    return HaltScope.of(False, _reports(HaltReport("m1", version("2.0")), HaltReport("m2", version("3.0"))))


def test_a_scope_holds_every_host_at_a_halted_version_and_its_hosts_after() raises:
    """group_halt_scope_tests.rs:219 and halt.rs:589-640: a halt holds every host while the desired version is one a
    report of it was for, or none is desired, and the hosts that reported it alone once another version is desired; an
    operator's halt, which names no host, holds every host at any version and no host of its own; a version reported
    twice is kept once. Catches a scope read from the halt alone, which forgets the reports kept with it, and an
    operator's empty host counted as a host."""
    var hosts = _scope()
    for which in range(3):
        var desired = Optional[Version]()
        if which == 0:
            desired = Optional[Version](version("2.0"))
        elif which == 1:
            desired = Optional[Version](version("3.0"))
        assert_true(hosts.holds_every_host(desired), String("case ", which))
        assert_true(hosts.holds(desired, "m3"), String("case ", which))
    var next = Optional[Version](version("4.0"))
    assert_false(hosts.holds_every_host(next))
    assert_true(hosts.holds(next, "m1"))
    assert_true(hosts.holds(next, "m2"))
    assert_false(hosts.holds(next, "m3"))

    var operators = HaltScope.of(True, _reports(HaltReport("", version("2.0")), HaltReport("", version("2.0"))))
    assert_true(operators.holds_every_host(next))
    assert_true(operators.holds(next, "m3"))
    assert_equal(len(operators.hosts), 0, "an empty host is no host")
    assert_equal(len(operators.targets), 1, "a version once")

    var twice = HaltScope.of(False, _reports(HaltReport("m1", version("2.0")), HaltReport("m2", version("2.0"))))
    assert_equal(len(twice.targets), 1)
    assert_equal(len(twice.hosts), 2)


def test_a_marks_halt_holds_by_its_scope_in_its_group_and_every_host_when_it_names_none() raises:
    """fleet_groups.rs:137-159 (`halt_holds`): a halted service holds every host while its scope says so, and the hosts
    of its scope after; the halt of a group is looked up under the group and the service's own is not the group's; a
    halted service whose marks name no scope holds every host. Catches the halt of one group holding another's package,
    a service's own halt holding a group's, and a scope that is ignored."""
    var marks = Marks()
    var two = Optional[Version](version("2.0"))
    var four = Optional[Version](version("4.0"))
    var nobody = Optional[String]()
    _ = marks.halted.add("web")
    marks.halt_scopes.put(halt_key(Optional[String](), "web"), _scope())
    assert_true(marks.halt_holds(Optional[String](), "web", two, nobody))
    assert_false(marks.halt_holds(Optional[String](), "web", four, nobody))
    assert_true(marks.halt_holds(Optional[String](), "web", four, Optional[String]("m1")))
    assert_false(marks.halt_holds(Optional[String](), "web", four, Optional[String]("m3")))
    assert_false(marks.halt_holds(Optional[String](), "db", two, nobody), "not halted")

    _ = marks.halted.add("db")
    assert_true(marks.halt_holds(Optional[String](), "db", four, Optional[String]("m3")), "a halt that names no scope")

    marks.group_halted.put("alpha", _one("web"))
    marks.halt_scopes.put(
        halt_key(Optional[String]("alpha"), "web"),
        HaltScope.of(False, _reports(HaltReport("a1", version("2.0")), HaltReport("a1", version("2.0")))),
    )
    assert_true(marks.halt_holds(Optional[String]("alpha"), "web", two, nobody))
    assert_false(marks.halt_holds(Optional[String]("alpha"), "web", four, nobody))
    assert_true(marks.halt_holds(Optional[String]("alpha"), "web", four, Optional[String]("a1")))
    assert_false(marks.halt_holds(Optional[String]("alpha"), "web", four, Optional[String]("a2")))
    assert_false(marks.halt_holds(Optional[String]("beta"), "web", two, nobody), "the halt of another group")
    assert_false(
        marks.halt_holds(Optional[String]("alpha"), "db", two, nobody), "the service's own halt is not the group's"
    )
    assert_equal(halt_key(Optional[String](), "web"), pair_key("", "web"))
    assert_equal(halt_key(Optional[String]("alpha"), "web"), pair_key("alpha", "web"))


def test_the_fleet_reads_bad_versions_and_halts_for_a_package_in_its_group() raises:
    """fleet_groups.rs:173-209: a version marked bad is bad for the package in every group alike; a halt of a package
    stands in its group alone; a service halted with no scope holds every host and stops every version. Catches a bad
    version that stops one group's package only, and a group's halt that stops the package of another."""
    var f = Fleet(0, QUIET_START)
    var marks = Marks()
    var bad = List[Version]()
    bad.append(version("3.0"))
    marks.bad.put("web", bad^)
    _ = marks.halted.add("db")
    marks.group_halted.put("alpha", _one("cache"))
    marks.halt_scopes.put(halt_key(Optional[String]("alpha"), "cache"), _scope())
    f.set_marks(marks^)
    assert_true(f.is_stopped("web", version("3.0")))
    assert_false(f.is_stopped("web", version("2.0")))
    assert_true(f.is_stopped("db", version("2.0")), "halted with no scope")
    assert_equal(_text(f.bad_versions("web")), "3.0")
    assert_equal(len(f.bad_versions("db")), 0)

    assert_true(f.is_stopped_in(_group_def("alpha", "web"), version("3.0")), "bad in every group")
    assert_false(f.is_stopped_in(_group_def("alpha", "web"), version("2.0")))
    assert_true(f.is_stopped_in(_group_def("alpha", "cache"), version("2.0")), "halted in its group")
    assert_false(f.is_stopped_in(_group_def("alpha", "cache"), version("4.0")), "a version the halt was not raised for")
    assert_false(f.is_stopped_in(_group_def("beta", "cache"), version("2.0")), "halted in another group")
    assert_false(f.is_stopped_in(ServiceDef("cache", List[String]()), version("2.0")), "the service's own halt")
    assert_true(f.halts_host_in(_group_def("alpha", "cache"), Optional[Version](version("4.0")), id("m1")))
    assert_false(f.halts_host_in(_group_def("alpha", "cache"), Optional[Version](version("4.0")), id("m3")))
    assert_false(f.halts_host_in(_group_def("alpha", "web"), Optional[Version](version("2.0")), id("m1")))


# ---- the marks of a group ------------------------------------------------------------------------------------------


def test_the_plan_position_and_the_force_of_a_package_of_a_group_are_the_groups() raises:
    """fleet_groups.rs:128-135, 202-215: where the plan of a package stands, and whom a standing force orders, are the
    group's for a package made for a group and the package's own otherwise. Catches the position of one group's plan
    read for another's, and a group's force read for the package alone."""
    var f = Fleet(0, QUIET_START)
    var marks = Marks()
    var own = Rollout()
    own.entered = 1
    marks.rollouts.put("web", own^)
    var of_alpha = Rollout()
    of_alpha.entered = 2
    var packages = SMap[Rollout]()
    packages.put("web", of_alpha^)
    marks.group_rollouts.put("alpha", packages^)
    marks.forced.put("web", _one("d1"))
    var forced = SMap[SSet]()
    forced.put("web", _one("a1"))
    marks.group_forced.put("alpha", forced^)
    f.set_marks(marks^)

    assert_equal(_entered(f.rollout_in(ServiceDef("web", List[String]()))), 1, "the package's own")
    assert_equal(_entered(f.rollout_in(_group_def("alpha", "web"))), 2, "the group's")
    assert_equal(_entered(f.rollout_in(_group_def("alpha", "db"))), -1, "a package the group has no position for")
    assert_equal(_entered(f.rollout_in(_group_def("beta", "web"))), -1, "a group with none")
    assert_equal(_entered(f.rollout_of("web")), 1)

    assert_true(f.is_forced_in(ServiceDef("web", List[String]()), id("d1")))
    assert_false(f.is_forced_in(ServiceDef("web", List[String]()), id("a1")))
    assert_true(f.is_forced_in(_group_def("alpha", "web"), id("a1")))
    assert_false(f.is_forced_in(_group_def("alpha", "web"), id("d1")), "the package's force is not the group's")
    assert_false(f.is_forced_in(_group_def("alpha", "db"), id("a1")), "a package the group forces nothing of")
    assert_false(f.is_forced_in(_group_def("beta", "web"), id("a1")), "a group that forces nothing")


def test_a_groups_policy_can_only_lower_the_live_rollouts() raises:
    """fleet_groups.rs:255 and group_decision_tests.rs:264: how many services may have a live rollout is the
    coordinator's number, which a group's policy can lower and never raise. Catches a policy that raises the
    coordinator's number."""
    var f = Fleet(0, QUIET_START)
    f.set_live_rollouts(3)
    assert_equal(f.live_limit(ServiceDef("web", List[String]())), 3, "a service of the rollout file")
    assert_equal(f.live_limit(_group_def("alpha", "web")), 3, "a policy that names none")
    assert_equal(f.live_limit(_limited_def("alpha", "web", Optional[Int](2))), 2, "lowered")
    assert_equal(f.live_limit(_limited_def("alpha", "web", Optional[Int](3))), 3)
    assert_equal(f.live_limit(_limited_def("alpha", "web", Optional[Int](5))), 3, "never raised")


def test_group_mode_reads_no_role_or_host_assignment_and_no_role_minimum() raises:
    """fleet_groups.rs:81-96 and group_marks_tests.rs:207: in group mode, from the next refresh of the marks on, the
    entries of an operator for a role or a host and the minimum versions of a role place and bound nothing, while the
    minimum version of a host and the uninstall intents stand; outside it every entry stands; the marks given are not
    changed. Catches the rollout file's assignment path still placing hosts beside the groups."""
    var f = Fleet(0, QUIET_START)
    f.record_named_in("web", id("a1"), "alpha", beat("1.0"), 100)
    var def_ = ServiceDef("web", _roles("alpha"))
    var entries = ServiceAssignments()
    entries.roles.put("alpha", Entry.EXCLUDE)
    entries.hosts.put("a1", Entry.EXCLUDE)
    entries.role_min_versions.put("alpha", version("9.0"))
    entries.uninstall.put("a1", UInt64(4))
    var plain = Marks()
    plain.assignments.put("web", entries.copy())
    f.set_marks(plain.copy())
    assert_false(f.in_group_mode())
    assert_false(f.is_assigned(def_, id("a1")), "the host's entry excludes it")
    assert_equal(_min_of(f, def_), "9.0")

    f.set_group_mode(True)
    f.set_marks(plain.copy())
    assert_true(f.in_group_mode())
    assert_true(f.is_assigned(def_, id("a1")), "the rollout file places it")
    assert_equal(_min_of(f, def_), "none", "the role's minimum bounds nothing")
    var intent = f.uninstall_order("web", id("a1"))
    assert_equal(intent.value(), "uninstall-4", "an intent stands")
    var given = plain.assignments.get("web")
    assert_equal(len(given.value().roles), 1, "the marks given are unchanged")

    var with_host = ServiceAssignments()
    with_host.host_min_versions.put("a1", version("2.0"))
    with_host.role_min_versions.put("alpha", version("9.0"))
    var marks = Marks()
    marks.assignments.put("web", with_host^)
    f.set_marks(marks^)
    assert_equal(_min_of(f, def_), "2.0", "the host's minimum stands")
    f.set_group_mode(False)
    f.set_marks(Marks())
    assert_false(f.in_group_mode())
    assert_equal(_min_of(f, def_), "none")


def test_the_platform_of_a_host_is_its_nodes_else_its_beats() raises:
    """fleet.rs:458: the platform of a host is the one its node named, else the one its last heartbeat of the service
    named; none for a service that never heard it and a host never heard of. Catches a beat's platform preferred to the
    node's, and a host's platform taken from a service that heard nothing of it."""
    var f = Fleet(0, QUIET_START)
    f.record_named_in("web", id("d1"), "storage", beat("1.0"), 100)
    var by_beat = f.platform_of("web", id("d1"))
    assert_true(Bool(by_beat))
    assert_true(by_beat.value() == Platform.LINUX_X86_64)
    assert_false(Bool(f.platform_of("db", id("d1"))), "a service that heard nothing of it")
    assert_false(Bool(f.platform_of("web", id("d9"))), "a host never heard of")
    f.note_node(id("d1"), Node("storage", Platform.DARWIN_ARM64, 100))
    var by_node = f.platform_of("web", id("d1"))
    assert_true(by_node.value() == Platform.DARWIN_ARM64, "the node's, not the beat's")
    var any_service = f.platform_of("db", id("d1"))
    assert_true(any_service.value() == Platform.DARWIN_ARM64, "whichever service is asked")


# ---- the cluster of packages ---------------------------------------------------------------------------------------


def _o(seq: Int, stamp: Int, at: Int, group: String, neg_priority: Int, name: String) -> ClusterOrder:
    """The place `(seq, stamp, at, group, neg_priority, name)`, a negative `seq` being none."""
    var set_seq = Optional[Int]()
    if seq >= 0:
        set_seq = Optional[Int](seq)
    return ClusterOrder(set_seq, stamp, UInt64(at), group, neg_priority, name)


def test_entries_wait_in_the_order_of_the_fields_of_their_place() raises:
    """queue.rs `Order`, a tuple of the number the desired version was set under (none first), when it was first seen,
    the group's last change, the group, the negated priority and the name, compared field by field: the first field
    that differs decides, and two places that agree on every field are equal. Catches two fields swapped, a field read
    in the wrong direction, and a name that is not the last tie-breaker."""
    var base = _o(5, 10, 100, "g", -2, "n")
    assert_true(_o(-1, 99, 999, "z", 9, "z") < base, "none before every number")
    assert_false(base < _o(-1, 99, 999, "z", 9, "z"))
    assert_true(_o(4, 99, 999, "z", 9, "z") < base, "the number set under")
    assert_true(_o(5, 9, 999, "z", 9, "z") < base, "first seen")
    assert_true(_o(5, 10, 99, "z", 9, "z") < base, "the group's last change")
    assert_true(_o(5, 10, 100, "a", 9, "z") < base, "the group")
    assert_true(_o(5, 10, 100, "g", -3, "z") < base, "the higher priority first")
    assert_true(_o(5, 10, 100, "g", -2, "m") < base, "the name")
    assert_false(base < _o(5, 10, 100, "g", -2, "m"))
    assert_true(base < _o(5, 10, 100, "g", -2, "o"))
    assert_equal(base.compare(_o(5, 10, 100, "g", -2, "o")), -1)
    assert_equal(base.compare(_o(5, 10, 100, "g", -2, "m")), 1)
    assert_equal(base.compare(_o(5, 10, 100, "g", -2, "n")), 0)
    assert_true(base == _o(5, 10, 100, "g", -2, "n"))
    assert_false(base != _o(5, 10, 100, "g", -2, "n"))
    assert_true(base != _o(5, 10, 100, "g", -2, "m"))
    assert_true(_o(-1, 1, 0, "g", 0, "n") < _o(-1, 2, 0, "g", 0, "n"), "two with no number go by when first seen")
    assert_true(_o(-1, 1, 0, "g", 0, "n") == _o(-1, 1, 0, "g", 0, "n"))


def _entry(group: String, name: String, priority: Int, target: String) raises -> ClusterEntry:
    """The package `name` of `group` listed at `priority`, wanting `target`."""
    var def_ = _group_def(group, name)
    def_.priority = priority
    var want = Desired(version(target), RoleLimits.max_updating_default(), RoleLimits())
    return ClusterEntry(def_^, Optional[Desired](want^))


def _of2(a: ClusterEntry, b: ClusterEntry) -> List[ClusterEntry]:
    var out = List[ClusterEntry]()
    out.append(a.copy())
    out.append(b.copy())
    return out^


def _of3(a: ClusterEntry, b: ClusterEntry, c: ClusterEntry) -> List[ClusterEntry]:
    var out = _of2(a, b)
    out.append(c.copy())
    return out^


def _of4(a: ClusterEntry, b: ClusterEntry, c: ClusterEntry, d: ClusterEntry) -> List[ClusterEntry]:
    var out = _of3(a, b, c)
    out.append(d.copy())
    return out^


def test_a_cluster_places_its_entries_by_first_sight_then_priority_then_name() raises:
    """queue.rs:110-121: the place of an entry is its stamp first (when the cluster first saw it), then, in a group, the
    higher priority, then the name; the first seen is before any later, whatever its priority or name. Catches a
    priority that outweighs the time the cluster first saw the entry."""
    var low = _entry("alpha", "web", 1, "2.0")
    var high_db = _entry("alpha", "db", 5, "2.0")
    var high_cache = _entry("alpha", "cache", 5, "2.0")
    var first = Cluster().refreshed(_of3(low, high_db, high_cache), 100)
    assert_true(first.order(high_cache) < first.order(high_db), "the same priority: by name")
    assert_false(first.order(high_db) < first.order(high_cache))
    assert_true(first.order(high_db) < first.order(low), "the higher priority first")
    assert_true(first.order(high_db) == first.order(high_db))
    assert_false(first.order(low) == first.order(high_db))

    var latest = _entry("alpha", "aaa", 9, "2.0")
    var second = first.refreshed(_of4(low, high_db, high_cache, latest), 200)
    assert_true(second.order(low) < second.order(latest), "first seen before a higher priority")
    assert_equal(second.stamp_of(latest), 200)
    assert_equal(second.stamp_of(low), 100)


def test_a_cluster_keeps_the_stamp_of_what_it_saw_and_of_a_package_that_wants_nothing_for_a_moment() raises:
    """queue.rs:81-108: an entry keeps the time the cluster first saw its version, a new one is stamped at the refresh,
    a package that wants no version for a moment keeps the stamp of the version it wanted, and a version no entry wants
    any more, once the package wants another, has none (zero). Catches a stamp renewed at every refresh, and a package
    that loses its place when its desired state is cleared and set again."""
    assert_true(Cluster().is_empty())
    var web2 = _entry("alpha", "web", 0, "2.0")
    var db1 = _entry("alpha", "db", 0, "1.0")
    var cache1 = _entry("alpha", "cache", 0, "1.0")
    var c1 = Cluster().refreshed(_of2(web2, db1), 100)
    assert_false(c1.is_empty())
    assert_equal(c1.stamp_of(web2), 100)
    assert_equal(c1.stamp_of(db1), 100)
    assert_equal(c1.stamp_of(cache1), 0, "an entry it never saw")
    var c2 = c1.refreshed(_of3(web2, db1, cache1), 200)
    assert_equal(c2.stamp_of(web2), 100, "kept")
    assert_equal(c2.stamp_of(cache1), 200, "new")

    var cleared = ClusterEntry(_group_def("alpha", "web"), Optional[Desired]())
    var c3 = c2.refreshed(_of3(cleared, db1, cache1), 300)
    assert_equal(c3.stamp_of(web2), 100, "a package that wants nothing keeps the place of its version")
    assert_equal(c3.stamp_of(cleared), 300)
    assert_equal(c3.stamp_of(db1), 100)

    var web3 = _entry("alpha", "web", 0, "3.0")
    var c4 = c3.refreshed(_of3(web3, db1, cache1), 400)
    assert_equal(c4.stamp_of(web3), 400)
    assert_equal(c4.stamp_of(web2), 0, "a version no entry wants any more")
    assert_equal(c4.stamp_of(cleared), 0)
    assert_equal(c4.stamp_of(db1), 100)
    assert_equal(len(c4.of("web")), 1)
    assert_equal(len(c4.in_group(GroupName.parse("alpha"))), 3)
    assert_equal(len(c4.in_group(GroupName.parse("beta"))), 0)


# ---- the ordered containers ----------------------------------------------------------------------------------------


def test_a_text_without_a_nul_is_wholly_the_first_part_of_a_pair() raises:
    """A `pair_key` holds its two parts around a NUL: a text with none is the first part and has no second; a key whose
    parts are empty reads back as empty parts. Catches a first part cut off a text that holds no second."""
    assert_equal(pair_first("abc"), "abc")
    assert_equal(pair_second("abc"), "")
    var key = pair_key("a", "b")
    assert_equal(pair_first(key), "a")
    assert_equal(pair_second(key), "b")
    assert_equal(pair_first(pair_key("", "b")), "")
    assert_equal(pair_second(pair_key("", "b")), "b")
    assert_equal(pair_first(pair_key("a", "")), "a")
    assert_equal(pair_second(pair_key("a", "")), "")


def test_pair_keys_sort_as_the_tuples_they_stand_for_do() raises:
    """Rust's `BTreeMap<(String, String), _>` visits `("a", "z")` before `("ab", "a")` and `("a", "b")` before both: the
    keys of a map of pairs visit in the same order, whatever the order they were put in. Catches a separator that sorts
    above a letter, which visits `("ab", "a")` first."""
    var map = SMap[Int]()
    map.put(pair_key("ab", "a"), 3)
    map.put(pair_key("a", "z"), 2)
    map.put(pair_key("a", "b"), 1)
    var keys = map.keys()
    assert_equal(len(keys), 3)
    assert_equal(pair_second(keys[0]), "b")
    assert_equal(pair_second(keys[1]), "z")
    assert_equal(pair_first(keys[2]), "ab")


def test_a_map_keeps_its_keys_in_order_and_says_whether_it_held_the_key() raises:
    """`BTreeMap::insert` replaces a value and keeps the key where it was, `remove` says whether the key was there, and
    the keys are visited in byte order. Catches a put of an old key that adds it twice, and a remove that reports the
    wrong thing."""
    var map = SMap[Int]()
    map.put("b", 2)
    map.put("a", 1)
    map.put("c", 3)
    map.put("b", 9)
    assert_equal(len(map), 3)
    assert_equal(_int(map.get("b")), 9)
    assert_equal(map.find("c"), 2)
    assert_equal(map.find("a"), 0)
    assert_equal(map.find("zzz"), -1)
    assert_false(map.contains("zzz"))
    assert_true(map.remove("a"))
    assert_false(map.remove("a"))
    assert_equal(map.find("c"), 1)
    assert_equal(map.key_at(0), "b")
    map.set_at(0, 5)
    assert_equal(map.value_at(0), 5)


def test_sets_are_equal_when_they_hold_the_same_members() raises:
    """`BTreeSet` equality is by members: the order they were added in is no difference, and one more or one fewer is.
    Catches a set equal to another that holds a member more."""
    var one = sset_of(_pair("x", "y"))
    var other = sset_of(_pair("y", "x"))
    assert_true(one == other)
    assert_false(one != other)
    var smaller = _one("x")
    assert_true(one != smaller)
    assert_false(one == smaller)
    assert_true(one.add("z"))
    assert_false(one.add("z"))
    assert_true(one != other)
    assert_true(one.remove("z"))
    assert_false(one.remove("z"))
    assert_true(one == other)
    assert_equal(len(one), 2)
    assert_false(one.is_empty())


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
