# =============================================================================
# test_operator_calls.mojo -- `Releases.Halt`, `Hosts.Abort` and `Hosts.Exclude`: the operator's calls that stop or steer a rollout.
# =============================================================================
#
# Ports `abort_is_queued_for_the_next_heartbeat_takes_no_slot_and_is_sent_once`,
# `halt_raised_by_an_operator_blocks_every_host_until_clear_halt`,
# `exclude_abandon_frees_the_slot_of_a_mid_update_host_and_audits_possibly_mid_update`, `exclude_without_abandon_keeps_the_slot`,
# `an_excluded_host_that_failed_and_is_unhealthy_holds_no_slot`, `every_new_operator_method_refuses_a_ci_token_and_no_token` (for
# the calls of this file), `a_store_that_cannot_be_written_refuses_as_store_failed` (for `exclude` and `abort`),
# `exclude_past_the_cap_is_capacity` and `exclude_and_abort_refuse_a_bad_request_and_change_nothing` of
# crates/hostkeeper-coordinator/src/marks_tests.rs. New tests of a halt in the groups of a coordinator that holds them
# (group_halt.rs) and of a halt that cannot be written or has no reason.
# Not ported, with the reason: the part of the abort test that reads the JSON route and a daemon that predates `abort-v1`
# (the route and the transport that maps a bearer to a caller are H11's), the end of the halt test that lifts it with the
# JSON route's `clear_halt` (H11's `operate`; the lift itself is the fleet's `clear_halt` tests), the alert log lines (no log
# capture here), the status that says why a host is held (H11's: the tests read what the host is told), and the
# bearer mapping of `every_new_operator_method_refuses_a_ci_token_and_no_token`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.operator import AbortRequest, ExcludeRequest, HaltRequest, HostsRefusal, ReleasesRefusal
from hostkeeper_wire import Class, Health, OrderId, Outcome, ServiceBeat, Token, UpdateResult, Version

from hostkeeper_coordinator_fleet.caller import Caller
from hostkeeper_coordinator_fleet.testing import runs, web_db_services

from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.fake import audit_failure, store_failure
from hostkeeper_coordinator_store.halts import HaltOrigin
from hostkeeper_coordinator_store.ops_state import MAX_EXCLUDED, Exclusion
from hostkeeper_coordinator_store.ops_store import Write

from hostkeeper_coordinator_groups.operator_calls import abort, exclude, halt
from hostkeeper_coordinator_groups.operator_holds import OperatorRefused
from hostkeeper_coordinator_groups.testing import caller
from hostkeeper_coordinator_groups.testing_host_groups import NONE, SELF, World, packages_of

comptime WEB = "web"
comptime _H = HostsRefusal
comptime _R = ReleasesRefusal
comptime _ONE_STAGE = "stages = [100]"
comptime _PLAIN = '{"version":"2.0","min_up":{"storage":0,"frontend":0}}'
comptime _ONE_SLOT = '{"version":"2.0","min_up":{"storage":0,"frontend":0},"max_updating":{"daemon":1}}'


def _world(extra: String = "") raises -> World:
    var world = World()
    world.rig.c.core.services = web_db_services(extra)
    return world^


def _beat(running: String) raises -> List[ServiceBeat]:
    var out = List[ServiceBeat]()
    out.append(runs(WEB, running))
    return out^


def _updating(running: String, target: String) raises -> List[ServiceBeat]:
    var one = runs(WEB, running)
    one.updating = Optional[Version](Version.parse(target))
    var out = List[ServiceBeat]()
    out.append(one^)
    return out^


def _failed_unhealthy(running: String, target: String) raises -> List[ServiceBeat]:
    """A daemon at `running` of `web` whose last update, to `target`, failed, and which reports `web` unhealthy: the shape of a host
    the farm excluded after its update stalled."""
    var one = runs(WEB, running)
    one.health = Health.UNHEALTHY
    var report = UpdateResult(Version.parse(target), Outcome.FAILED)
    report.reason = Token.parse("protocol_unreadable")
    report.order_id = OrderId.parse("install-1")
    report.order_try = Optional[UInt64](1)
    one.last_update = Optional[UpdateResult](report^)
    var out = List[ServiceBeat]()
    out.append(one^)
    return out^


def _told(mut world: World, host: String, var listed: List[ServiceBeat]) raises -> String:
    return world.told_beats(host, listed^, "daemon")


def _abort_of(node: String, service: String) -> AbortRequest:
    return AbortRequest(node.copy(), service.copy(), "stuck")


def _exclude_of(node: String, service: String, abandon: Bool) -> ExcludeRequest:
    return ExcludeRequest(service.copy(), node.copy(), "host gone", abandon)


def _halt_of(service: String) -> HaltRequest:
    return HaltRequest(service.copy(), "disk tainted")


def _aborted(mut world: World, who: Caller, request: AbortRequest) -> Int:
    try:
        _ = abort(world.rig.c, world.seams, who, request)
    except refused:
        return refused.number
    return NONE


def _excluded(mut world: World, who: Caller, request: ExcludeRequest) -> Int:
    try:
        _ = exclude(world.rig.c, world.seams, world.enrolled, who, request)
    except refused:
        return refused.number
    return NONE


def _halted(mut world: World, who: Caller, request: HaltRequest) -> Int:
    try:
        _ = halt(world.rig.c, world.seams, who, request)
    except refused:
        return refused.number
    return NONE


# Proves: an abort is queued for the next heartbeat of a daemon that takes it, takes no slot, and is sent once: an unheard host is
# `unknown_host`; the entry is `abort` about the service and host; asking again queues nothing more but is audited; the host is told
# `abort` with the order `abort-<seq>` of the first entry, and nothing the next time; a host behind is still ordered its update.
# Catches: an abort sent twice, one that takes the host's slot, or one answered for a host the coordinator never heard.
def test_abort_is_queued_for_the_next_heartbeat_takes_no_slot_and_is_sent_once() raises:
    var world = _world()
    assert_equal(_told(world, "d1", _beat("2.0")), "")
    assert_equal(_told(world, "d2", _beat("1.0")), "")
    world.set_json(WEB, _PLAIN)
    assert_equal(_aborted(world, caller(), _abort_of("d9", WEB)), _H.HOSTS_REFUSAL_UNKNOWN_HOST)
    var first = abort(world.rig.c, world.seams, caller(), _abort_of("d1", WEB))
    assert_true(first.queued)
    var entry = first.entry.value().copy()
    assert_equal(entry.action, "abort")
    assert_equal(entry.service.value(), WEB)
    assert_equal(entry.node_id.value(), "d1")
    var again = abort(world.rig.c, world.seams, caller(), _abort_of("d1", WEB))
    assert_true(again.queued)
    assert_true(again.entry.value().seq > entry.seq)
    assert_equal(_told(world, "d1", _beat("2.0")), String("abort web abort-", entry.seq))
    assert_equal(_told(world, "d1", _beat("2.0")), "")
    # The abort took no slot: the host behind is still ordered.
    assert_true(_told(world, "d2", _beat("1.0")).startswith("update"))


# Proves: an operator's halt tells every host nothing, is kept in the operations state as the operator's (check `operator`, origin
# operator, at the desired version), is refused twice (`already_halted`) and for a service with no desired version
# (`invalid_request`), and survives a CI set of another version.
# Catches: a halt that lets a host through, that is recorded as a host's or the updater's (so CI lifts it), that is raised twice, or
# that is raised without a version.
def test_halt_raised_by_an_operator_blocks_every_host_until_clear_halt() raises:
    var world = _world()
    assert_equal(_told(world, "d1", _beat("1.0")), "")
    assert_equal(_told(world, "d2", _beat("1.0")), "")
    world.set_json(WEB, _PLAIN)
    var done = halt(world.rig.c, world.seams, caller(), _halt_of(WEB))
    assert_equal(done.entry.value().action, "halt")
    assert_equal(_told(world, "d1", _beat("1.0")), "")
    assert_equal(_told(world, "d2", _beat("1.0")), "")
    var marks = world.rig.c.core.ops.marks(WEB)
    assert_equal(marks.halt.value().check, "operator")
    assert_true(marks.halt.value().origin == HaltOrigin.OPERATOR)
    assert_equal(marks.halt.value().target.as_str(), "2.0")
    assert_equal(_halted(world, caller(), _halt_of(WEB)), _R.RELEASES_REFUSAL_ALREADY_HALTED)
    assert_equal(_halted(world, caller(), _halt_of("db")), _R.RELEASES_REFUSAL_INVALID_REQUEST)
    # CI's next version does not lift an operator's halt.
    world.set_json(WEB, '{"version":"3.0","min_up":{"storage":0,"frontend":0}}', 2)
    assert_equal(_told(world, "d1", _beat("1.0")), "")
    assert_true(Bool(world.rig.c.core.ops.marks(WEB).halt))


# Proves: a halt of a coordinator that holds host groups halts the package in each group that lists it, at that group's own desired
# version, with one audit entry for each group, naming it; a package no group lists is `not_in_host_group`; a package with no desired
# version in any group is `invalid_request`; the same halt again is `already_halted`.
# Catches: a halt that stops one group only, or one raised at the wrong version, or a halt of a package nobody runs.
def test_a_halt_in_the_groups_of_a_package_halts_each_group_that_lists_it() raises:
    var world = World()
    world.rig.c.core.services = web_db_services()
    _ = world.put("alpha", packages_of(SELF, "svc"))
    _ = world.put("beta", packages_of(SELF, "svc"))
    _ = world.put("gamma", packages_of(SELF))
    assert_equal(_halted(world, caller(), _halt_of("svc")), _R.RELEASES_REFUSAL_INVALID_REQUEST)
    world.deploy("alpha", "svc", "2.0", 1)
    world.deploy("beta", "svc", "3.0", 2)
    var before = len(world.audit())
    var done = halt(world.rig.c, world.seams, caller(), _halt_of("svc"))
    assert_equal(done.entry.value().action, "halt")
    var entries = world.audit_after(before)
    assert_equal(len(entries), 2)
    assert_equal(entries[0].host_group.value(), "alpha")
    assert_equal(entries[1].host_group.value(), "beta")
    assert_equal(_halted(world, caller(), _halt_of("svc")), _R.RELEASES_REFUSAL_ALREADY_HALTED)
    assert_equal(_halted(world, caller(), _halt_of(WEB)), _R.RELEASES_REFUSAL_NOT_IN_HOST_GROUP)
    assert_equal(_halted(world, caller(), _halt_of("nope")), _R.RELEASES_REFUSAL_UNKNOWN_SERVICE)


# Proves: excluding a mid-update host with `abandon` frees the slot it held at once: the next host, told nothing while the first held
# the role's one slot, is ordered the update; the entry is `exclude_abandon` about the host with `possibly_mid_update` in its
# reason, and the exclusion stands in the operations state.
# Catches: an abandon that leaves the slot held, or one audited as a plain exclusion.
def test_exclude_abandon_frees_the_slot_of_a_mid_update_host_and_audits_possibly_mid_update() raises:
    var world = _world(_ONE_STAGE)
    world.set_json(WEB, _ONE_SLOT)
    assert_equal(_told(world, "d1", _updating("1.0", "2.0")), "")
    assert_equal(_told(world, "d2", _beat("1.0")), "")
    var done = exclude(world.rig.c, world.seams, world.enrolled, caller(), _exclude_of("d1", WEB, True))
    var entry = done.entry.value().copy()
    assert_equal(entry.action, "exclude_abandon")
    assert_equal(entry.node_id.value(), "d1")
    assert_true("possibly_mid_update" in entry.reason.value())
    var excluded = world.rig.c.core.ops.state().excluded.copy()
    assert_equal(len(excluded), 1)
    assert_equal(excluded[0].node_id, "d1")
    assert_true(_told(world, "d2", _beat("1.0")).startswith("update"))


# Proves: excluding a host without `abandon` leaves the slot it holds: the next host is still told nothing, and the entry is a
# plain `exclude` with the operator's reason.
# Catches: an exclusion that frees a slot a host may still be using, or that is audited as an abandon.
def test_exclude_without_abandon_keeps_the_slot() raises:
    var world = _world(_ONE_STAGE)
    world.set_json(WEB, _ONE_SLOT)
    assert_equal(_told(world, "d1", _updating("1.0", "2.0")), "")
    assert_equal(_told(world, "d2", _beat("1.0")), "")
    var done = exclude(world.rig.c, world.seams, world.enrolled, caller(), _exclude_of("d1", WEB, False))
    var entry = done.entry.value().copy()
    assert_equal(entry.action, "exclude")
    assert_equal(entry.reason.value(), "host gone")
    assert_equal(_told(world, "d2", _beat("1.0")), "")


# Proves: excluding a host whose last update failed and that stays unhealthy frees its role's update slot, with or without
# `abandon`, and it stays free at that host's later heartbeats: the next host of the role is ordered its update.
# Catches: an excluded host that counts against its role's `max_updating` while it runs no update.
def test_an_excluded_host_that_failed_and_is_unhealthy_holds_no_slot() raises:
    for round in range(2):
        var abandon = round == 0
        var world = _world(_ONE_STAGE)
        world.set_json(WEB, _ONE_SLOT)
        assert_equal(_told(world, "d1", _failed_unhealthy("2.0", "1.5")), "")
        assert_equal(_told(world, "d2", _beat("1.0")), "")
        _ = exclude(world.rig.c, world.seams, world.enrolled, caller(), _exclude_of("d1", WEB, abandon))
        assert_equal(_told(world, "d1", _failed_unhealthy("2.0", "1.5")), "")
        assert_true(_told(world, "d2", _beat("1.0")).startswith("update"))


# Proves: a CI token is `forbidden` and no token `unauthorized` for `halt`, `abort` and `exclude`, before the request is looked at,
# and the refusal changes nothing.
# Catches: a call that lets CI or an anonymous caller steer the rollout, or that answers one with the other's refusal.
def test_every_new_operator_method_refuses_a_ci_token_and_no_token() raises:
    var world = _world()
    assert_equal(_told(world, "d1", _beat("1.0")), "")
    world.set_json(WEB, _PLAIN)
    var before = world.state()
    var audited = len(world.audit())
    assert_equal(_halted(world, Caller.ci(), _halt_of(WEB)), _R.RELEASES_REFUSAL_FORBIDDEN)
    assert_equal(_aborted(world, Caller.ci(), _abort_of("d1", WEB)), _H.HOSTS_REFUSAL_FORBIDDEN)
    assert_equal(_excluded(world, Caller.ci(), _exclude_of("d1", WEB, False)), _H.HOSTS_REFUSAL_FORBIDDEN)
    assert_equal(_halted(world, Caller.anonymous(), _halt_of(WEB)), _R.RELEASES_REFUSAL_UNAUTHORIZED)
    assert_equal(_aborted(world, Caller.anonymous(), _abort_of("d1", WEB)), _H.HOSTS_REFUSAL_UNAUTHORIZED)
    assert_equal(_excluded(world, Caller.anonymous(), _exclude_of("d1", WEB, False)), _H.HOSTS_REFUSAL_UNAUTHORIZED)
    assert_true(world.state().same(before))
    assert_equal(len(world.audit()), audited)


# Proves: a store that cannot be written refuses `exclude` and `halt` as `store_failed` (and as `audit_unavailable` when only the
# audit line cannot be kept, for `exclude`); `abort`, the operator's way out, is queued all the same and stands pending.
# Catches: a failed write answered as done, or as a different refusal; or an abort refused because storage fails.
def test_a_store_that_cannot_be_written_refuses_as_store_failed() raises:
    var world = _world()
    assert_equal(_told(world, "d1", _beat("1.0")), "")
    world.set_json(WEB, _PLAIN)
    world.rig.fake.refuse(store_failure())
    var aborted = abort(world.rig.c, world.seams, caller(), _abort_of("d1", WEB))
    assert_true(aborted.queued)
    assert_true(world.rig.c.core.ops.halt_unwritten())
    assert_equal(_excluded(world, caller(), _exclude_of("d1", WEB, False)), _H.HOSTS_REFUSAL_STORE_FAILED)
    world.rig.fake.heal()
    world.rig.fake.refuse(audit_failure())
    assert_equal(_excluded(world, caller(), _exclude_of("d1", WEB, False)), _H.HOSTS_REFUSAL_AUDIT_UNAVAILABLE)
    world.rig.fake.heal()
    assert_equal(len(world.rig.c.core.ops.state().excluded), 0)


# Proves: a halt whose reason is blank is `invalid_request` and raises nothing; a halt that cannot be written is `store_failed`, and
# the halt stands in memory all the same, so that no host is ordered past it, and is not raised twice.
# Catches: a halt with no reason, or a failed write that lets the hosts through.
def test_a_halt_that_cannot_be_written_or_has_no_reason_is_refused() raises:
    var world = _world()
    assert_equal(_told(world, "d1", _beat("1.0")), "")
    world.set_json(WEB, _PLAIN)
    var blank = _halt_of(WEB)
    blank.reason = "   "
    assert_equal(_halted(world, caller(), blank), _R.RELEASES_REFUSAL_INVALID_REQUEST)
    assert_false(Bool(world.rig.c.core.ops.marks(WEB).halt))
    world.rig.fake.refuse(store_failure())
    assert_equal(_halted(world, caller(), _halt_of(WEB)), _R.RELEASES_REFUSAL_STORE_FAILED)
    assert_true(Bool(world.rig.c.core.ops.marks(WEB).halt))
    assert_equal(_told(world, "d1", _beat("1.0")), "")
    assert_equal(_halted(world, caller(), _halt_of(WEB)), _R.RELEASES_REFUSAL_ALREADY_HALTED)


# Proves: a state already holding `MAX_EXCLUDED` other exclusions refuses another host as `capacity`, and still takes a change to a
# host it already excludes.
# Catches: a cap that is not checked (the file grows without bound) or that refuses the edit of an exclusion that stands.
def test_exclude_past_the_cap_is_capacity() raises:
    var world = _world()
    var open = world.rig.c.core.ops.open_change(Write.BEFORE_MEMORY)
    for n in range(MAX_EXCLUDED):
        open.state.excluded.append(Exclusion(String(WEB), "x" + String(n), String("seed")))
    _ = world.rig.c.core.ops.land(open^, AuditEntry.new("operator", "exclude"))
    assert_equal(_excluded(world, caller(), _exclude_of("d1", WEB, False)), _H.HOSTS_REFUSAL_CAPACITY)
    assert_equal(len(world.rig.c.core.ops.state().excluded), MAX_EXCLUDED)
    _ = exclude(world.rig.c, world.seams, world.enrolled, caller(), _exclude_of("x0", WEB, False))
    assert_equal(len(world.rig.c.core.ops.state().excluded), MAX_EXCLUDED)


# Proves: `exclude` and `abort` refuse a service that is not managed, a node id that is none and a reason that is blank, each with
# its own refusal, and change nothing.
# Catches: a request taken before it is checked, or a refusal that names the wrong field.
def test_exclude_and_abort_refuse_a_bad_request_and_change_nothing() raises:
    var world = _world()
    assert_equal(_told(world, "d1", _beat("1.0")), "")
    var before = world.state()
    var audited = len(world.audit())
    assert_equal(_excluded(world, caller(), _exclude_of("d1", "nope", False)), _H.HOSTS_REFUSAL_UNKNOWN_SERVICE)
    assert_equal(_excluded(world, caller(), _exclude_of("Bad_Node", WEB, False)), _H.HOSTS_REFUSAL_INVALID_REQUEST)
    var blank = _exclude_of("d1", WEB, False)
    blank.reason = ""
    assert_equal(_excluded(world, caller(), blank), _H.HOSTS_REFUSAL_INVALID_REQUEST)
    assert_equal(_aborted(world, caller(), _abort_of("Bad_Node", WEB)), _H.HOSTS_REFUSAL_INVALID_REQUEST)
    assert_equal(_aborted(world, caller(), _abort_of("d1", "nope")), _H.HOSTS_REFUSAL_UNKNOWN_SERVICE)
    var bell = _abort_of("d1", WEB)
    bell.reason = "\u0007"
    assert_equal(_aborted(world, caller(), bell), _H.HOSTS_REFUSAL_INVALID_REQUEST)
    assert_true(world.state().same(before))
    assert_equal(len(world.audit()), audited)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
