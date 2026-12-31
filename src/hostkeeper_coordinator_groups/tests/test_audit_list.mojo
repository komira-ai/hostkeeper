# =============================================================================
# test_audit_list.mojo -- `Audit.List`: the entries of the audit, paged, filtered, and read as their actors.
# =============================================================================
#
# Ports `audit_list_pages_filters_and_caps_the_limit` of crates/hostkeeper-coordinator/src/marks_tests.rs,
# `the_audit_list_filters_by_group` and `a_coordinator_that_holds_no_group_lists_no_entry_for_a_group` of group_calls_tests.rs.
# Not ported: `audit_list_of_a_store_with_no_file_lists_its_ring` and `audit_list_of_an_unreadable_audit_file_is_store_failed`
# (they swap the store for a volatile one and break a file on disk; the Fake backend here has no file, and its failing reads are
# asserted as `store_failed` below), `audit_list_returns_time_and_token_name` and its fellows of audit_list_tests.rs (the line
# times come from an audit file the files backend writes), and the part of the group test that pauses rollouts and sets minimum
# versions (the rollout calls are test_group_rollouts.mojo's, and the minimum version test_group_assign.mojo's).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.entry import Actor
from hostkeeper_proto.operator import AuditRefusal, ListAuditRequest, ListAuditResponse

from hostkeeper_coordinator_fleet.caller import Caller
from hostkeeper_coordinator_fleet.testing import web_db_services

from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.fake import store_failure
from hostkeeper_coordinator_store.ops_store import Write

from hostkeeper_coordinator_groups.operator_calls import MAX_AUDIT_PAGE, audit_list
from hostkeeper_coordinator_groups.operator_host_groups import host_groups_remove
from hostkeeper_coordinator_groups.testing import caller
from hostkeeper_coordinator_groups.testing_host_groups import NONE, SELF, World, packages_of, remove_of

comptime _A = AuditRefusal
comptime WEB = "web"


def _request() -> ListAuditRequest:
    return ListAuditRequest(UInt64(0), UInt32(0), None, None, None, None, None, False, None)


def _record(mut world: World, by: String, action: String, service: String, node: Optional[String]) raises:
    var entry = AuditEntry.new(by, action)
    entry.service = Optional[String](service.copy())
    entry.node_id = node.copy()
    var open = world.rig.c.core.ops.open_change(Write.BEFORE_MEMORY)
    _ = world.rig.c.core.ops.land(open^, entry^)


def _seqs(page: ListAuditResponse) -> List[UInt64]:
    var out = List[UInt64]()
    for i in range(len(page.entries)):
        out.append(page.entries[i].seq)
    return out^


def _span(first: Int, last: Int) -> List[UInt64]:
    var out = List[UInt64]()
    for n in range(first, last + 1):
        out.append(UInt64(n))
    return out^


def _page(mut world: World, request: ListAuditRequest) raises -> ListAuditResponse:
    return audit_list(world.rig.c, caller(), request)


def _refused(mut world: World, request: ListAuditRequest) -> Int:
    try:
        _ = audit_list(world.rig.c, caller(), request)
    except refused:
        return refused.number
    return NONE


# Proves: `Audit.List` pages the audit in order: a limit of 0 or above 256 is 256, `since_seq` continues from `next_seq`, each
# filter keeps only its entries, the coordinator's and CI's entries read as their actors, and a filter that is no actor, action,
# service name or node id is refused.
# Catches: a page past the cap, a `next_seq` that repeats or skips entries, a filter that lets other entries through, an actor mapped
# wrong, or a bad filter taken as "no filter".
def test_audit_list_pages_filters_and_caps_the_limit() raises:
    var world = World()
    world.rig.c.core.services = web_db_services()
    for _ in range(300):
        _record(world, "operator", "exclude", WEB, Optional[String]("d1"))
    _record(world, "ci", "lift_halt", "db", Optional[String]())
    _record(world, "coordinator", "last_good", WEB, Optional[String]())
    _record(world, "operator", "abort", WEB, Optional[String]("d2"))

    var all = _page(world, _request())
    assert_equal(len(all.entries), 256)
    assert_equal(all.next_seq, 256)
    assert_equal(all.entries[0].seq, 1)
    var wide = _request()
    wide.limit = 1000
    assert_equal(len(_page(world, wide).entries), MAX_AUDIT_PAGE)
    var few = _request()
    few.limit = 10
    var ten = _page(world, few)
    assert_true(_seqs(ten) == _span(1, 10))
    assert_equal(ten.next_seq, 10)

    var next = _request()
    next.since_seq = all.next_seq
    var rest = _page(world, next)
    assert_true(_seqs(rest) == _span(257, 303))
    assert_equal(rest.next_seq, 303)
    var after = _request()
    after.since_seq = rest.next_seq
    var end = _page(world, after)
    assert_equal(len(end.entries), 0)
    assert_equal(end.next_seq, 303)

    var by_ci = _request()
    by_ci.actor = Optional[String]("ci")
    var ci = _page(world, by_ci)
    assert_true(_seqs(ci) == _span(301, 301))
    assert_equal(ci.entries[0].by.number(), Actor.ACTOR_CI)
    assert_equal(ci.entries[0].action, "lift_halt")
    var by_coordinator = _request()
    by_coordinator.actor = Optional[String]("coordinator")
    var coordinator = _page(world, by_coordinator)
    assert_true(_seqs(coordinator) == _span(302, 302))
    assert_equal(coordinator.entries[0].by.number(), Actor.ACTOR_COORDINATOR)
    var by_operator = _request()
    by_operator.actor = Optional[String]("operator")
    var operators = _page(world, by_operator)
    assert_equal(len(operators.entries), 256)
    for i in range(len(operators.entries)):
        assert_equal(operators.entries[i].by.number(), Actor.ACTOR_OPERATOR)

    var aborts = _request()
    aborts.action = Optional[String]("abort")
    assert_true(_seqs(_page(world, aborts)) == _span(303, 303))
    var db = _request()
    db.service = Optional[String]("db")
    assert_true(_seqs(_page(world, db)) == _span(301, 301))
    var d2 = _request()
    d2.node_id = Optional[String]("d2")
    assert_true(_seqs(_page(world, d2)) == _span(303, 303))
    var d1 = _request()
    d1.node_id = Optional[String]("d1")
    d1.since_seq = 256
    assert_true(_seqs(_page(world, d1)) == _span(257, 300))
    var narrow = _request()
    narrow.actor = Optional[String]("operator")
    narrow.service = Optional[String](WEB)
    narrow.node_id = Optional[String]("d2")
    assert_true(_seqs(_page(world, narrow)) == _span(303, 303))

    var newest = _request()
    newest.newest = True
    newest.limit = 3
    assert_true(_seqs(_page(world, newest)) == _span(301, 303))

    var bad = List[ListAuditRequest]()
    var unknown_actor = _request()
    unknown_actor.actor = Optional[String]("root")
    bad.append(unknown_actor^)
    var upper = _request()
    upper.action = Optional[String]("Mark_Bad")
    bad.append(upper^)
    var empty = _request()
    empty.action = Optional[String]("")
    bad.append(empty^)
    var long = _request()
    long.action = Optional[String](String("a") * 65)
    bad.append(long^)
    var spaced = _request()
    spaced.service = Optional[String]("bad name")
    bad.append(spaced^)
    var node = _request()
    node.node_id = Optional[String]("Bad_Node")
    bad.append(node^)
    var name = _request()
    name.by_name = Optional[String]("Bad Name")
    bad.append(name^)
    for i in range(len(bad)):
        assert_equal(_refused(world, bad[i]), _A.AUDIT_REFUSAL_INVALID_REQUEST)


# Proves: a CI token is `forbidden` and no token `unauthorized` for `Audit.List`; an audit that cannot be read is `store_failed`,
# not an empty page.
# Catches: a listing that CI may read, or an unreadable audit answered as "no entries".
def test_audit_list_refuses_callers_that_are_no_operator_and_an_unreadable_audit() raises:
    var world = World()
    _record(world, "operator", "exclude", WEB, Optional[String]("d1"))
    var refused = Int(NONE)
    try:
        _ = audit_list(world.rig.c, Caller.ci(), _request())
    except why:
        refused = why.number
    assert_equal(refused, _A.AUDIT_REFUSAL_FORBIDDEN)
    try:
        _ = audit_list(world.rig.c, Caller.anonymous(), _request())
    except why:
        refused = why.number
    assert_equal(refused, _A.AUDIT_REFUSAL_UNAUTHORIZED)
    world.rig.fake.refuse_reads(store_failure())
    assert_equal(_refused(world, _request()), _A.AUDIT_REFUSAL_STORE_FAILED)
    world.rig.fake.heal()
    assert_equal(len(_page(world, _request()).entries), 1)


# Proves: the audit lists by host group: the entries of a group are those that name it, a group the audit never names lists none, a
# filter that is no group name is refused where the coordinator holds a group, and no filter lists more than any group.
# Catches: a group filter that lets the entries of another group through, or one that is not read as a group name.
def test_the_audit_list_filters_by_group() raises:
    var world = World()
    _ = world.put("alpha", packages_of(SELF, "svc"))
    _ = world.put("beta", packages_of(SELF, "svc"))
    world.deploy("alpha", "svc", "2.0", 1)
    var alpha = _request()
    alpha.host_group = Optional[String]("alpha")
    var of_alpha = _page(world, alpha)
    assert_true(len(of_alpha.entries) > 0)
    for i in range(len(of_alpha.entries)):
        assert_equal(of_alpha.entries[i].host_group.value(), "alpha")
    var beta = _request()
    beta.host_group = Optional[String]("beta")
    var of_beta = _page(world, beta)
    assert_true(len(of_beta.entries) > 0)
    for i in range(len(of_beta.entries)):
        assert_equal(of_beta.entries[i].host_group.value(), "beta")
    var nothing = _request()
    nothing.host_group = Optional[String]("nothing")
    assert_equal(len(_page(world, nothing).entries), 0)
    assert_true(len(_page(world, _request()).entries) > len(of_alpha.entries))
    var bad = _request()
    bad.host_group = Optional[String]("Bad Name")
    assert_equal(_refused(world, bad), _A.AUDIT_REFUSAL_INVALID_REQUEST)


# Proves: a coordinator that holds no host group lists no audit entry for a `host_group` filter, whatever its log keeps of the
# groups it held, answers `next_seq` as the request's `since_seq` and does not read the filter as a group name.
# Catches: a filter read against the log of a coordinator that holds no group, which would list the entries of the groups removed.
def test_a_coordinator_that_holds_no_group_lists_no_entry_for_a_group() raises:
    var world = World()
    _ = world.put("alpha", packages_of(SELF, "web"))
    var alpha = _request()
    alpha.host_group = Optional[String]("alpha")
    assert_true(len(_page(world, alpha).entries) > 0)
    _ = host_groups_remove(world.rig.c, world.seams, world.enrolled, caller(), remove_of("alpha"))
    assert_equal(len(_page(world, alpha).entries), 0)
    var bad = _request()
    bad.host_group = Optional[String]("Bad Name")
    assert_equal(len(_page(world, bad).entries), 0)
    var since = _request()
    since.since_seq = 1
    since.host_group = Optional[String]("alpha")
    var listed = _page(world, since)
    assert_equal(len(listed.entries), 0)
    assert_equal(listed.next_seq, 1)
    assert_true(len(_page(world, _request()).entries) > 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
