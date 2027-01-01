# =============================================================================
# test_operator_holds.mojo -- the holds the calls `Services.Hold` and `Services.Unhold` set: a hold of the same service and scope
# replaces the reason, the cap, each refusal, and the audit entry that says each scope.
# =============================================================================
#
# Ports eight of the tests of crates/hostkeeper-coordinator/src/holds_calls_tests.rs: the six that drive the two calls, the audit
# test and the store-failure test. Not ported: `an_ops_file_from_the_previous_release_still_reads` and
# `a_newer_schema_ops_file_is_refused` (they read the ops file through the previous release's reader and `OpsStore::open`, which
# the calls here do not reach). `list_services_lists_every_service_in_name_order_with_its_holds` (the `Services.List` call) is
# ported in test_services_list.mojo.
# Differences: the audit's entries are read from the store's log; `Coordinator::caller` (the bearer's kind) is the transport's, step
# H11, so a caller is built as the kind it names.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.operator import (
    HoldRequest,
    HoldResponse,
    HoldScope as ProtoScope,
    ServicesRefusal,
    UnholdRequest,
    UnholdResponse,
    WholeFleet,
)

from hostkeeper_coordinator_fleet.caller import Caller
from hostkeeper_coordinator_fleet.testing import web_db_services

from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.fake import audit_failure, store_failure
from hostkeeper_coordinator_store.holds import HoldMark, HoldScope
from hostkeeper_coordinator_store.ops_store import Write

from hostkeeper_coordinator_groups.operator_holds import MAX_HOLDS, OperatorRefused, hold, unhold
from hostkeeper_coordinator_groups.testing import caller
from hostkeeper_coordinator_groups.testing_host_groups import NONE, World

comptime _S = ServicesRefusal
comptime WEB = "web"
comptime DB = "db"


def _world() raises -> World:
    var world = World()
    world.rig.c.core.services = web_db_services()
    return world^


def scope_host(id: String) -> Optional[ProtoScope]:
    return Optional[ProtoScope](ProtoScope(1, Optional[String](id.copy()), Optional[String](), Optional[WholeFleet]()))


def scope_role(name: String) -> Optional[ProtoScope]:
    return Optional[ProtoScope](ProtoScope(2, Optional[String](), Optional[String](name.copy()), Optional[WholeFleet]()))


def scope_fleet() -> Optional[ProtoScope]:
    return Optional[ProtoScope](ProtoScope(3, Optional[String](), Optional[String](), Optional[WholeFleet](WholeFleet())))


def _hold(mut world: World, who: Caller, service: String, scope: Optional[ProtoScope], reason: String = "investigating") raises OperatorRefused -> HoldResponse:
    return hold(world.rig.c, world.seams, who, HoldRequest(scope.copy(), service.copy(), reason.copy()))


def _unhold(mut world: World, who: Caller, service: String, scope: Optional[ProtoScope], reason: String = "done") raises OperatorRefused -> UnholdResponse:
    return unhold(world.rig.c, world.seams, who, UnholdRequest(scope.copy(), service.copy(), reason.copy()))


def _held(mut world: World, service: String, scope: Optional[ProtoScope], reason: String = "investigating") -> Int:
    """The number of the refusal of a hold, or `NONE`."""
    try:
        _ = _hold(world, caller(), service, scope, reason)
    except refused:
        return refused.number
    return NONE


def _released(mut world: World, service: String, scope: Optional[ProtoScope]) -> Int:
    """The number of the refusal of an unhold, or `NONE`."""
    try:
        _ = _unhold(world, caller(), service, scope)
    except refused:
        return refused.number
    return NONE


def _mark(host: String) -> HoldMark:
    return HoldMark(String(WEB), HoldScope.host(host), "investigating", "operator", 1_800_000_000)


def _count(world: World) -> Int:
    return len(world.rig.c.core.ops.state().holds)


# Proves: a hold of the same service and scope replaces the reason (trimmed, by the same operator, at a time), and is audited
# `hold`; a hold of another service or of another scope is another hold.
# Catches: a second hold that is kept beside the first, or a replacement that is not audited.
def test_a_hold_of_the_same_service_and_scope_replaces_the_reason() raises:
    var world = _world()
    var first = _hold(world, caller(), WEB, scope_host("d1"))
    assert_equal(first.hold.value().reason, "investigating")
    var second = _hold(world, caller(), WEB, scope_host("d1"), "  a better reason  ")
    var shown = second.hold.value().copy()
    assert_equal(shown.service, WEB)
    assert_equal(shown.reason, "a better reason")
    assert_equal(shown.set_by, "operator")
    assert_true(shown.set_unix > 0)
    assert_equal(shown.scope.value().host.value(), "d1")
    assert_equal(second.entry.value().action, "hold")
    var holds = world.rig.c.core.ops.state().holds.copy()
    assert_equal(len(holds), 1)
    assert_equal(holds[0].reason, "a better reason")
    _ = _hold(world, caller(), DB, scope_host("d1"))
    _ = _hold(world, caller(), WEB, scope_host("d2"))
    assert_equal(_count(world), 3)


# Proves: a hold past the cap is refused (`invalid_request`) and changes nothing, a hold that replaces one at the cap is accepted,
# and once a hold is lifted there is room again.
# Catches: a cap that is not held, or one that refuses a replacement.
def test_a_hold_past_the_cap_is_refused_and_a_replacing_hold_at_the_cap_is_accepted() raises:
    var world = _world()
    var open = world.rig.c.core.ops.open_change(Write.BEFORE_MEMORY)
    for n in range(MAX_HOLDS):
        open.state.holds.append(_mark("h" + String(n)))
    _ = world.rig.c.core.ops.land(open^, AuditEntry.new("operator", "hold"))
    assert_equal(_count(world), MAX_HOLDS)
    assert_equal(_held(world, WEB, scope_host("extra")), _S.SERVICES_REFUSAL_INVALID_REQUEST)
    assert_equal(_held(world, DB, scope_host("h0")), _S.SERVICES_REFUSAL_INVALID_REQUEST)
    assert_equal(_count(world), MAX_HOLDS)
    _ = _hold(world, caller(), WEB, scope_host("h0"), "still looking")
    assert_equal(_count(world), MAX_HOLDS)
    var reason = String()
    var holds = world.rig.c.core.ops.state().holds.copy()
    for i in range(len(holds)):
        if holds[i].scope == HoldScope.host("h0"):
            reason = holds[i].reason.copy()
    assert_equal(reason, "still looking")
    _ = _unhold(world, caller(), WEB, scope_host("h1"))
    _ = _hold(world, caller(), WEB, scope_host("extra"))


# Proves: an unhold of a scope that is not held is `not_held`: with nothing held, of another scope, of another service, and once it
# is released.
# Catches: an unhold that answers for a hold of another service or scope.
def test_unhold_of_a_scope_not_held_is_refused() raises:
    var world = _world()
    assert_equal(_released(world, WEB, scope_host("d1")), _S.SERVICES_REFUSAL_NOT_HELD)
    _ = _hold(world, caller(), WEB, scope_fleet())
    assert_equal(_released(world, WEB, scope_host("d1")), _S.SERVICES_REFUSAL_NOT_HELD)
    assert_equal(_released(world, WEB, scope_role("daemon")), _S.SERVICES_REFUSAL_NOT_HELD)
    _ = _hold(world, caller(), WEB, scope_host("d1"))
    assert_equal(_released(world, DB, scope_host("d1")), _S.SERVICES_REFUSAL_NOT_HELD)
    assert_equal(_released(world, WEB, scope_fleet()), NONE)
    assert_equal(_released(world, WEB, scope_fleet()), _S.SERVICES_REFUSAL_NOT_HELD)
    assert_equal(_count(world), 1)


# Proves: a hold or unhold of a service the coordinator does not manage is `unknown_service`, whatever the scope.
# Catches: a hold of a service nothing runs.
def test_a_hold_or_unhold_of_an_unknown_service_is_refused() raises:
    var world = _world()
    assert_equal(_held(world, "nope", scope_host("d1")), _S.SERVICES_REFUSAL_UNKNOWN_SERVICE)
    assert_equal(_released(world, "nope", scope_host("d1")), _S.SERVICES_REFUSAL_UNKNOWN_SERVICE)
    assert_equal(_held(world, "nope", Optional[ProtoScope]()), _S.SERVICES_REFUSAL_UNKNOWN_SERVICE)
    assert_equal(_released(world, "nope", Optional[ProtoScope]()), _S.SERVICES_REFUSAL_UNKNOWN_SERVICE)
    assert_equal(_count(world), 0)


# Proves: a scope that is missing, empty, a host id or role name that breaks its grammar, and a reason that is empty, blank, holds a
# control character or is over 256 bytes, are `invalid_request`; the longest reason is accepted.
# Catches: a hold of a scope no host is in, or one with no reason.
def test_a_bad_scope_or_reason_is_an_invalid_request() raises:
    var world = _world()
    var invalid = _S.SERVICES_REFUSAL_INVALID_REQUEST
    var scopes = List[Optional[ProtoScope]]()
    scopes.append(Optional[ProtoScope]())
    scopes.append(Optional[ProtoScope](ProtoScope(0, Optional[String](), Optional[String](), Optional[WholeFleet]())))
    scopes.append(scope_host("Not A Host"))
    scopes.append(scope_host(""))
    scopes.append(scope_role("Bad_Role"))
    scopes.append(scope_role(""))
    for i in range(len(scopes)):
        assert_equal(_held(world, WEB, scopes[i]), invalid)
        assert_equal(_released(world, WEB, scopes[i]), invalid)
    var long = String()
    for _ in range(257):
        long += "x"
    var reasons = List[String]()
    reasons.append("")
    reasons.append("   ")
    reasons.append("line\nbreak")
    reasons.append(long)
    for i in range(len(reasons)):
        assert_equal(_held(world, WEB, scope_host("d1"), reasons[i]), invalid)
    assert_equal(_count(world), 0)
    var longest = String()
    for _ in range(256):
        longest += "x"
    assert_equal(_held(world, WEB, scope_host("d1"), longest), NONE)


# Proves: a CI token's call is `forbidden` and one with no token `unauthorized`, for a hold and an unhold, and changes nothing.
# Catches: a hold made by a caller that is no operator.
def test_a_caller_that_is_no_operator_may_not_hold() raises:
    var world = _world()
    var callers = List[Caller]()
    callers.append(Caller.ci())
    callers.append(Caller.anonymous())
    var wanted = List[Int]()
    wanted.append(_S.SERVICES_REFUSAL_FORBIDDEN)
    wanted.append(_S.SERVICES_REFUSAL_UNAUTHORIZED)
    for i in range(len(callers)):
        var held = NONE
        try:
            _ = _hold(world, callers[i], WEB, scope_host("d1"))
        except refused:
            held = refused.number
        assert_equal(held, wanted[i])
        var released = NONE
        try:
            _ = _unhold(world, callers[i], WEB, scope_host("d1"))
        except refused:
            released = refused.number
        assert_equal(released, wanted[i])
    assert_equal(_count(world), 0)


# Proves: a hold's audit entry says its scope in its reason (`host d1: investigating`, `role storage: ...`, `fleet: ...`) and names
# the node only for a host scope; an unhold says `host d1: done`; a scope describes itself as `host d1`, `role storage`, `fleet`
# and covers the hosts it names.
# Catches: an audit that does not say what was held, or a role hold that names a node.
def test_a_hold_names_its_scope_in_the_audit() raises:
    var world = _world()
    _ = _hold(world, caller(), WEB, scope_host("d1"))
    _ = _hold(world, caller(), WEB, scope_role("storage"))
    _ = _hold(world, caller(), DB, scope_fleet())
    _ = _unhold(world, caller(), WEB, scope_host("d1"))
    var held = List[AuditEntry]()
    var released = List[AuditEntry]()
    var log = world.audit()
    for i in range(len(log)):
        if log[i].action == "hold":
            held.append(log[i].copy())
        if log[i].action == "unhold":
            released.append(log[i].copy())
    assert_equal(len(held), 3)
    assert_equal(held[0].reason.value(), "host d1: investigating")
    assert_equal(held[1].reason.value(), "role storage: investigating")
    assert_equal(held[2].reason.value(), "fleet: investigating")
    assert_equal(held[0].node_id.value(), "d1")
    assert_false(Bool(held[1].node_id))
    assert_false(Bool(held[2].node_id))
    assert_equal(len(released), 1)
    assert_equal(released[0].reason.value(), "host d1: done")
    assert_equal(released[0].node_id.value(), "d1")
    assert_equal(HoldScope.host("d1").describe(), "host d1")
    assert_equal(HoldScope.role("storage").describe(), "role storage")
    assert_equal(HoldScope.fleet().describe(), "fleet")
    assert_true(HoldScope.host("d1").covers("d1", "daemon"))
    assert_false(HoldScope.host("d1").covers("d2", "daemon"))
    assert_true(HoldScope.role("storage").covers("d9", "storage"))
    assert_false(HoldScope.role("storage").covers("d9", "daemon"))
    assert_true(HoldScope.fleet().covers("d9", "anything"))


# Proves: a hold that cannot be written is `store_failed` (and `audit_unavailable` when only its audit line cannot) and changes
# nothing, and so is an unhold of a hold held.
# Catches: a hold in memory the store does not hold.
def test_a_hold_that_cannot_be_written_is_store_failed_and_changes_nothing() raises:
    var world = _world()
    _ = _hold(world, caller(), WEB, scope_host("d1"))
    world.rig.fake.refuse(store_failure())
    assert_equal(_held(world, DB, scope_host("d1")), _S.SERVICES_REFUSAL_STORE_FAILED)
    assert_equal(_released(world, WEB, scope_host("d1")), _S.SERVICES_REFUSAL_STORE_FAILED)
    assert_equal(_count(world), 1)
    world.rig.fake.heal()
    world.rig.fake.refuse(audit_failure())
    assert_equal(_held(world, DB, scope_host("d1")), _S.SERVICES_REFUSAL_AUDIT_UNAVAILABLE)
    world.rig.fake.heal()
    assert_equal(_count(world), 1)
    assert_equal(world.rig.c.core.ops.state().holds[0].service, WEB)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
