# =============================================================================
# test_assignment.mojo -- the rules of assignment as pure functions.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/assignment_tests.rs: which entry wins, the minimum version that applies to a host,
# what each change writes, which hosts an `Unassign` orders to uninstall, and the roles a service is listed with. Every test of
# the file is ported under its Rust name. The reads (`assigned`, `by_rollout`, `effective_min_version`) are the decision's,
# called over the store's entries through the bridge, as the coordinator calls them.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire import Version

from hostkeeper_coordinator_store.assignment import Entry, ServiceAssignments
from hostkeeper_coordinator_store.ordered import OrderedMap

from hostkeeper_decide.assignment import Placement, by_rollout, effective_min_version
from hostkeeper_decide.assignment import ServiceAssignments as Decided
from hostkeeper_decide.ordered import SMap
from hostkeeper_decide.services import ServiceDef, Services
from hostkeeper_decide.testing import version

from hostkeeper_coordinator_fleet.assignment import (
    MAX_ENTRIES,
    Change,
    Known,
    NotAssigned,
    Scope,
    apply,
    assigned,
    none,
    roles_of,
    set_min_version,
)
from hostkeeper_coordinator_fleet.bridge import assignments_of


def _web(extra: String) raises -> ServiceDef:
    """`web` on the roles `daemon` and `storage`, with `extra` lines of its definition."""
    var services = Services.parse(
        String('[[service]]\nname = "web"\nroles = ["daemon", "storage"]\n', extra, "\n")
    )
    return services.get("web").value().copy()


def _known(node_id: String, role: String, lists: Bool) -> Known:
    return Known(node_id, role, Optional[SMap[String]](), lists)


def _at(node_id: String, role: String) -> Placement:
    return Placement(node_id, role, Optional[SMap[String]]())


def _host(id: String) -> Scope:
    return Scope.host(id)


def _role(name: String) -> Scope:
    return Scope.role(name)


def _hosts() -> List[Known]:
    var out = List[Known]()
    out.append(_known("d1", "daemon", True))
    out.append(_known("f1", "frontend", False))
    return out^


def _is(found: List[String], expected: String) -> Bool:
    """Whether `found` is the names of `expected`, comma separated."""
    var joined = String()
    for i in range(len(found)):
        if i != 0:
            joined += ","
        joined += found[i]
    return joined == expected


def _min(def_: ServiceDef, entries: ServiceAssignments, id: String, role: String) -> Optional[String]:
    """The minimum version that applies to the host `id` of `role`, as text."""
    var found = effective_min_version(def_, Optional[Decided](assignments_of(entries)), _at(id, role))
    if not found:
        return Optional[String]()
    return Optional[String](String(found.value()))


def _refused(def_: ServiceDef, mut entries: ServiceAssignments, change: Change, known: List[Known]) -> Bool:
    """Whether `apply` refuses the change as `NotAssigned`."""
    try:
        _ = apply(def_, entries, change, known)
    except e:
        return String(e) == "the service is not assigned there"
    return False


# Catches: an entry of the role standing before the host's own, the rollout file standing before an entry, or a selector's
# labels ignored in the base.
def test_a_host_entry_stands_before_its_roles_and_the_roles_before_the_rollout_file() raises:
    """A host's entry stands before its role's and the role's before the rollout file's."""
    var def_ = _web("")
    assert_true(assigned(def_, Optional[ServiceAssignments](), _at("d1", "daemon")))
    assert_false(assigned(def_, Optional[ServiceAssignments](), _at("f1", "frontend")))
    var entries = ServiceAssignments()
    _ = entries.roles.insert("daemon", Entry.EXCLUDE)
    _ = entries.roles.insert("frontend", Entry.INCLUDE)
    _ = entries.hosts.insert("d1", Entry.INCLUDE)
    _ = entries.hosts.insert("f2", Entry.EXCLUDE)
    var held = Optional[ServiceAssignments](entries.copy())
    assert_true(assigned(def_, held, _at("d1", "daemon")))
    assert_false(assigned(def_, held, _at("d2", "daemon")))
    assert_true(assigned(def_, held, _at("f1", "frontend")))
    assert_false(assigned(def_, held, _at("f2", "frontend")))
    assert_true(assigned(def_, held, _at("s1", "storage")))

    var zoned = _web('[service.selector]\nlabels = { zone = "a" }')
    var zone_a = SMap[String]()
    zone_a.put("zone", "a")
    var labelled = Placement("d3", "daemon", Optional[SMap[String]](zone_a^))
    assert_true(by_rollout(zoned, labelled))
    assert_false(by_rollout(zoned, _at("d3", "daemon")))
    assert_true(assigned(zoned, Optional[ServiceAssignments](), labelled))


# Catches: a role's minimum standing before the host's own, a minimum set below the rollout file's `min_version` lowering the
# floor, or a floor that appears from nowhere.
def test_the_minimum_of_a_host_stands_before_its_roles_and_never_below_the_rollout_files() raises:
    """A host's minimum stands before its role's and never below the rollout file's."""
    var def_ = _web("")
    assert_false(Bool(effective_min_version(def_, Optional[Decided](), _at("d1", "daemon"))))
    var entries = ServiceAssignments()
    _ = entries.role_min_versions.insert("daemon", version("1.5"))
    _ = entries.host_min_versions.insert("d1", version("2.0"))
    assert_equal(_min(def_, entries, "d1", "daemon").value(), "2.0")
    assert_equal(_min(def_, entries, "d2", "daemon").value(), "1.5")
    assert_false(Bool(_min(def_, entries, "s1", "storage")))

    var floored = _web('min_version = "1.8"')
    assert_equal(_min(floored, entries, "d1", "daemon").value(), "2.0")
    assert_equal(_min(floored, entries, "d2", "daemon").value(), "1.8")  # never below the floor
    assert_equal(_min(floored, entries, "s1", "storage").value(), "1.8")


# Catches: a host assigned by its role alone after an `Assign` of it (so that taking the role off would take it off too), a role
# entry written where the rollout file already assigns the role, or an earlier removal left standing under the new assignment.
def test_an_assign_writes_the_hosts_entry_and_only_the_role_entries_the_rollout_file_does_not_make() raises:
    """An assign writes the host's entry and only the role entries the rollout file does not make."""
    var def_ = _web("")
    var entries = ServiceAssignments()
    var hosts = _hosts()
    _ = apply(def_, entries, Change.assign(_host("d1")), hosts)
    assert_true(entries.hosts.get("d1").value() == Entry.INCLUDE)
    var off = Change.take_off(_role("daemon"), True)
    assert_equal(len(apply(def_, entries, off, hosts)), 0)
    assert_true(assigned(def_, Optional[ServiceAssignments](entries.copy()), _at("d1", "daemon")))
    assert_equal(len(entries.uninstall), 0)
    entries = ServiceAssignments()
    _ = apply(def_, entries, Change.assign(_host("f1")), hosts)
    assert_true(entries.hosts.get("f1").value() == Entry.INCLUDE)
    _ = apply(def_, entries, Change.assign(_role("daemon")), hosts)
    assert_equal(len(entries.roles), 0)  # the rollout file runs it on daemon
    _ = apply(def_, entries, Change.assign(_role("frontend")), hosts)
    assert_true(entries.roles.get("frontend").value() == Entry.INCLUDE)

    _ = entries.hosts.insert("d1", Entry.EXCLUDE)
    _ = entries.roles.insert("storage", Entry.EXCLUDE)
    _ = apply(def_, entries, Change.assign(_host("d1")), hosts)
    assert_true(entries.hosts.get("d1").value() == Entry.INCLUDE)  # the removal is replaced
    _ = apply(def_, entries, Change.assign(_role("storage")), hosts)
    assert_false(Bool(entries.roles.get("storage")))

    # A selector's role is assigned whole by an entry: its labels no longer pick the hosts.
    var zoned = _web('[service.selector]\nlabels = { zone = "a" }')
    var fresh = ServiceAssignments()
    _ = apply(zoned, fresh, Change.assign(_role("daemon")), hosts)
    assert_true(fresh.roles.get("daemon").value() == Entry.INCLUDE)


# Catches: an `Unassign` of a scope that is not assigned changing anything, a removal that the rollout file would undo, or an
# added assignment kept as a removal.
def test_an_unassign_refuses_a_scope_not_assigned_and_writes_what_takes_the_service_off() raises:
    """An unassign refuses a scope not assigned and writes what takes the service off."""
    var def_ = _web("")
    var hosts = List[Known]()
    hosts.append(_known("d1", "daemon", True))
    hosts.append(_known("f1", "frontend", True))
    var entries = ServiceAssignments()
    assert_true(_refused(def_, entries, Change.take_off(_host("f1"), False), hosts))
    assert_true(_refused(def_, entries, Change.take_off(_role("frontend"), False), hosts))
    assert_true(entries.is_empty())

    assert_true(_is(apply(def_, entries, Change.take_off(_host("d1"), False), hosts), "d1"))
    assert_true(entries.hosts.get("d1").value() == Entry.EXCLUDE)
    assert_true(_refused(def_, entries, Change.take_off(_host("d1"), False), hosts))

    _ = apply(def_, entries, Change.assign(_host("f1")), hosts)
    assert_true(_is(apply(def_, entries, Change.take_off(_host("f1"), False), hosts), "f1"))
    assert_false(Bool(entries.hosts.get("f1")))  # nothing else assigns f1

    _ = apply(def_, entries, Change.assign(_role("frontend")), hosts)
    assert_true(_is(apply(def_, entries, Change.take_off(_role("frontend"), False), hosts), "f1"))
    assert_false(Bool(entries.roles.get("frontend")))
    assert_equal(len(apply(def_, entries, Change.take_off(_role("storage"), False), hosts)), 0)
    assert_true(entries.roles.get("storage").value() == Entry.EXCLUDE)
    assert_equal(len(entries.uninstall), 0)  # no uninstall was asked


# Catches: an uninstall ordered to a host that keeps an assignment (by its own entry), to one that does not list the service,
# under the generation of an earlier call, or kept once the host is assigned again.
def test_an_unassign_with_uninstall_orders_only_the_hosts_that_stop_being_assigned_and_list_it() raises:
    """An unassign with uninstall orders only the hosts that stop being assigned and list the service."""
    var def_ = _web("")
    var hosts = List[Known]()
    hosts.append(_known("d1", "daemon", True))
    hosts.append(_known("d2", "daemon", True))
    hosts.append(_known("d3", "daemon", False))
    var entries = ServiceAssignments()
    _ = entries.hosts.insert("d2", Entry.INCLUDE)
    var stopped = apply(def_, entries, Change.take_off(_role("daemon"), True), hosts)
    assert_true(_is(stopped, "d1,d3"))
    assert_equal(len(entries.uninstall), 1)
    assert_equal(entries.uninstall.get("d1").value(), UInt64(1))
    assert_equal(entries.uninstall_order("d1").value(), "uninstall-1")
    assert_false(Bool(entries.uninstall_order("d2")))

    _ = apply(def_, entries, Change.take_off(_host("d2"), True), hosts)
    assert_equal(entries.uninstall_order("d2").value(), "uninstall-2")
    assert_equal(entries.uninstall_order("d1").value(), "uninstall-1")

    # A call that stops no host that lists the service takes no generation.
    _ = apply(def_, entries, Change.take_off(_role("storage"), True), hosts)
    assert_equal(entries.uninstall_generation, UInt64(2))

    # Assigned again by their role, d1 and d2 are no longer ordered to uninstall; the generation stays, so a later order
    # never reuses an id.
    _ = apply(def_, entries, Change.assign(_role("daemon")), hosts)
    assert_equal(len(entries.uninstall), 0)  # assigned again
    assert_equal(entries.uninstall_generation, UInt64(2))
    assert_equal(entries.entry_count(), 1)  # the storage removal
    entries.roles = OrderedMap[Entry]()
    assert_false(entries.is_empty())  # the generation alone is kept


# Catches: a minimum version set under the wrong scope, or one that cannot be removed.
def test_a_minimum_version_is_set_and_removed_per_scope() raises:
    """A minimum version is set and removed per scope."""
    var entries = ServiceAssignments()
    set_min_version(entries, _host("d1"), Optional[Version](version("2.0")))
    set_min_version(entries, _role("daemon"), Optional[Version](version("1.0")))
    assert_equal(len(entries.host_min_versions), 1)
    assert_equal(len(entries.role_min_versions), 1)
    set_min_version(entries, _host("d1"), Optional[Version]())
    set_min_version(entries, _role("daemon"), Optional[Version]())
    assert_true(entries.is_empty())
    assert_equal(_host("d1").describe(), "host d1")
    assert_equal(_role("daemon").describe(), "role daemon")
    assert_equal(String(_role("daemon")), "role daemon")


# Catches: a role an operator took the service off still listed, or one it assigned left out.
def test_the_roles_listed_are_the_rollout_files_with_the_operators_entries_on_top() raises:
    """The roles listed are the rollout file's with the operator's entries on top."""
    var def_ = _web("")
    assert_true(_is(roles_of(def_, Optional[ServiceAssignments]()), "storage,daemon"))
    var entries = ServiceAssignments()
    _ = entries.roles.insert("storage", Entry.EXCLUDE)
    _ = entries.roles.insert("builder", Entry.INCLUDE)
    _ = entries.roles.insert("daemon", Entry.INCLUDE)
    assert_true(_is(roles_of(def_, Optional[ServiceAssignments](entries^)), "daemon,builder"))


# Proves: forgetting a host drops each kind of entry of its own (an assignment or exclusion, a minimum version, an uninstall it
# is ordered), while another host's entries and every role's stay.
# Catches: a retired host whose minimum version or uninstall intent is left behind, and a retirement that drops a role's entry,
# which other hosts of the role follow.
def test_forgetting_a_host_drops_only_its_own_entries() raises:
    """Forgetting a host drops only its own entries."""
    var entries = ServiceAssignments()
    var names = List[String]()
    names.append("s1")
    names.append("s2")
    for i in range(len(names)):
        _ = entries.hosts.insert(names[i], Entry.INCLUDE)
        _ = entries.host_min_versions.insert(names[i], version("1.0"))
        _ = entries.uninstall.insert(names[i], 2)
    _ = entries.roles.insert("storage", Entry.INCLUDE)
    entries.forget_host("s1")
    var kept = ServiceAssignments()
    _ = kept.hosts.insert("s2", Entry.INCLUDE)
    _ = kept.host_min_versions.insert("s2", version("1.0"))
    _ = kept.uninstall.insert("s2", 2)
    _ = kept.roles.insert("storage", Entry.INCLUDE)
    assert_true(entries == kept)


# Proves: a set of assignments holds nothing when every service's is empty, and the cap of the ops file is the Rust crate's.
# Catches: a file that names assignments that hold nothing, so the release before cannot read it.
def test_assignments_hold_nothing_when_every_service_holds_none() raises:
    """Assignments hold nothing when every service's is empty."""
    var held = OrderedMap[ServiceAssignments]()
    assert_true(none(held))
    _ = held.insert("web", ServiceAssignments())
    assert_true(none(held))
    var some = ServiceAssignments()
    some.uninstall_generation = 1
    _ = held.insert("db", some^)
    assert_false(none(held))
    assert_equal(MAX_ENTRIES, 4096)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
