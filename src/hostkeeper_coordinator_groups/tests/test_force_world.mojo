# =============================================================================
# test_force_world.mojo -- `Releases.Force` over a coordinator that also takes the operator's other calls and CI's set.
# =============================================================================
#
# Ports of crates/hostkeeper-coordinator/src/force_tests.rs that the fleet package's test_force_rig.mojo could not run, because
# they call `Releases.MarkBad`, `Releases.Halt`, a hold of a role, CI's set or the JSON route's `clear_halt`: the groups package
# has those calls. Ported: force_skips_a_held_pair_unless_include_held_and_then_removes_no_hold,
# a_force_with_include_held_leaves_a_role_hold_in_place, force_reaches_every_target_in_one_heartbeat_round_and_passes_the_slot,
# coordinator_refuses_force_for_hostkeeper_and_without_a_registered_digest, an_order_below_min_version_is_never_issued,
# a_fleet_force_without_the_service_name_confirmed_is_refused, only_the_operator_token_may_force,
# force_lifts_the_target_bad_mark_and_marks_each_version_left_bad, force_suspends_automatic_rollback_until_a_newer_desired_version
# and force_audit_entry_names_token_targets_and_slot_holders_passed.
#
# The other tests of force_tests.rs are the fleet package's, in test_force_rig.mojo. Differences from the Rust: the state a refused
# call must leave as it was is the world's `state()` (the desired state, the operations state and the enrollment's records,
# compared whole), where the Rust compares the bytes of the ops file; the status's reads (`status_ops`) are the operations state
# and the audit read directly, the status being the operator's view (H11).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.entry import Actor
from hostkeeper_proto.operator import ForceRequest, ListServicesRequest, ReleasesRefusal
from hostkeeper_wire import ServiceReply, Version

from hostkeeper_coordinator_store.holds import HoldScope

from hostkeeper_decide.testing import version

from hostkeeper_coordinator_fleet.caller import Caller
from hostkeeper_coordinator_fleet.testing_forces import fleet_request, hosts_request, role_request

from hostkeeper_coordinator_groups.assign import list_services
from hostkeeper_coordinator_groups.service_errors import SetError
from hostkeeper_coordinator_groups.testing import caller
from hostkeeper_coordinator_groups.testing_assign import (
    ask_typed,
    hold_on,
    scope_host,
    scope_role,
    update_reply,
    why_of,
)
from hostkeeper_coordinator_groups.testing_ci import digest_body, try_set
from hostkeeper_coordinator_groups.testing_farm import (
    DAEMON,
    DB,
    Intro,
    STORAGE,
    WEB,
    actions,
    both,
    ci_farm,
    db_updating_beat,
    deferring_beat,
    desired_of_web,
    entry_actions,
    failed_here_beat,
    force_as,
    force_at,
    force_fleet,
    force_request,
    halt_web,
    hosts_of,
    introduce,
    is_forced,
    joined,
    marks_of_web,
    mark_web_bad,
    order_for,
    refusal_of_force,
    registered,
    release_failure,
    skipped,
    two_hosts,
    updating_beat,
    versions_of,
    web_only,
    clear_web_halt,
)
from hostkeeper_coordinator_groups.testing_host_groups import World

comptime _R = ReleasesRefusal


struct ForceCase(Copyable, Movable):
    """A bad force and the refusal it is answered with."""

    var what: String
    var request: ForceRequest
    var want: Int

    def __init__(out self, what: String, var request: ForceRequest, want: Int):
        self.what = what.copy()
        self.request = request^
        self.want = want


def _intros(*hosts: Tuple[String, String]) raises -> List[Intro]:
    """The hosts `(name, role)`, each running `web` and `db` at 1.0 and told nothing yet."""
    var out = List[Intro]()
    for one in hosts:
        out.append(Intro(one[0], one[1], both("1.0", "1.0")))
    return out^


# Proves: a fleet-wide force skips a pair an operator holds and lists it as `held`, and with `include_held` orders it for that
# call only: the hold stands afterwards, in `Services.List` and in the operations state.
# Catches: a force that orders a held pair without being asked, one that leaves the pair out with `include_held`, or one that
# drops the hold it passed.
def test_force_skips_a_held_pair_unless_include_held_and_then_removes_no_hold() raises:
    var world = two_hosts()
    hold_on(world, String(WEB), scope_host("d1"))

    var first = force_fleet(world, "2.0", False)
    assert_equal(joined(first.held), "d1")
    assert_equal(first.targeted, 1)
    var held = ask_typed(world, "d1", String(DAEMON), both("1.0", "1.0"))
    assert_true(held.reply == ServiceReply.nothing())
    assert_false(Bool(held.order))
    assert_true(is_forced(order_for(world, "d2", both("1.0", "1.0")), "2.0", 2, 1, 1))

    var second = force_fleet(world, "2.0", True)
    assert_equal(len(second.held), 0)
    assert_equal(second.targeted, 2)
    assert_true(is_forced(order_for(world, "d1", both("1.0", "1.0")), "2.0", 2, 2, 2))

    var listed = list_services(world.rig.c, world.seams, caller(), ListServicesRequest())
    assert_equal(len(listed.holds), 1)
    assert_equal(listed.holds[0].service, String(WEB))
    assert_equal(listed.holds[0].scope.value().host.value(), "d1")
    var holds = world.ops().holds.copy()
    assert_equal(len(holds), 1)
    assert_true(holds[0].scope == HoldScope.host("d1"))


# Proves: a force with `include_held` orders the hosts of a role an operator holds and leaves the role hold in the operations
# state; the next force without it skips them again and sends them nothing.
# Catches: a force that removes a role hold to order its hosts, or an order that outlives the hold it passed.
def test_a_force_with_include_held_leaves_a_role_hold_in_place() raises:
    var world = ci_farm()
    introduce(world, _intros(("s1", String(STORAGE)), ("d1", String(DAEMON))))
    registered(world, versions_of(("1.0", 1), ("2.0", 2)))
    hold_on(world, String(WEB), scope_role(String(STORAGE)))

    var included = force_fleet(world, "2.0", True)
    assert_equal(included.targeted, 2)
    assert_equal(len(included.held), 0)
    var order = ask_typed(world, "s1", String(STORAGE), both("1.0", "1.0")).order.copy()
    assert_true(is_forced(order, "2.0", 2, 1, 1))
    var holds = world.ops().holds.copy()
    assert_equal(len(holds), 1)
    assert_true(holds[0].scope == HoldScope.role(String(STORAGE)))

    var plain = force_fleet(world, "2.0", False)
    assert_equal(joined(plain.held), "s1")
    assert_equal(plain.targeted, 1)
    assert_false(Bool(ask_typed(world, "s1", String(STORAGE), both("1.0", "1.0")).order))
    assert_true(is_forced(order_for(world, "d1", both("1.0", "1.0")), "2.0", 2, 2, 2))


# Proves: one force of a service reaches every target in one heartbeat round, whatever holds the gate closed for each: a host that
# holds the one live update slot elsewhere (`d4` updating `db`), a closed canary, a bake, a deferral (`d2`), a halt, a version
# marked bad and a host that failed the version (`d1`). A forced pair is outside the update plan, so the plan's gate no longer holds
# `d3`; `d1` and `d2` are still told nothing on the JSON reply, since a failure of the version and a deferral are rules before the
# plan's gate.
# Catches: a force that waits for the slot, the canary or a deferral, that leaves a failed host out, or that is refused over a bad
# mark or a halt; a forced pair that the plan's gate holds.
def test_force_reaches_every_target_in_one_heartbeat_round_and_passes_the_slot() raises:
    var world = ci_farm("canary = { count = 1 }\nbake_beats = 3")
    var hosts = List[Intro]()
    hosts.append(Intro("d1", String(DAEMON), failed_here_beat()))
    hosts.append(Intro("d2", String(DAEMON), deferring_beat()))
    hosts.append(Intro("d3", String(DAEMON), both("1.0", "1.0")))
    hosts.append(Intro("d4", String(DAEMON), db_updating_beat()))
    introduce(world, hosts^)
    registered(world, versions_of(("1.0", 1), ("2.0", 2)))
    mark_web_bad(world, "2.0")
    halt_web(world, "investigating")
    assert_true(ask_typed(world, "d1", String(DAEMON), failed_here_beat()).reply == ServiceReply.nothing())
    assert_true(ask_typed(world, "d2", String(DAEMON), deferring_beat()).reply == ServiceReply.nothing())
    assert_true(ask_typed(world, "d3", String(DAEMON), both("1.0", "1.0")).reply == ServiceReply.nothing())

    var response = force_fleet(world, "2.0", False)
    assert_equal(response.targeted, 3)
    assert_equal(len(response.held), 0)
    assert_equal(len(response.skipped), 0)
    assert_true(is_forced(order_for(world, "d1", failed_here_beat()), "2.0", 2, 1, 1))
    assert_true(is_forced(order_for(world, "d2", deferring_beat()), "2.0", 2, 1, 1))
    assert_true(is_forced(order_for(world, "d3", both("1.0", "1.0")), "2.0", 2, 1, 1))
    assert_false(Bool(marks_of_web(world).halt))
    assert_false(version("2.0") in marks_of_web(world).bad)
    assert_true(ask_typed(world, "d1", String(DAEMON), failed_here_beat()).reply == ServiceReply.nothing())
    assert_true(ask_typed(world, "d2", String(DAEMON), deferring_beat()).reply == ServiceReply.nothing())
    assert_false(Bool(why_of(world, String(WEB), "d3")))


# Proves: the coordinator refuses to force the service `hostkeeper` (`self_service`) and a version CI never registered a package
# digest for (`no_digest`), and each refusal leaves the operations state and the desired state as they were.
# Catches: a force of the updater's own service, a force with no digest to put in the order, or a refusal that writes before it
# refuses.
def test_coordinator_refuses_force_for_hostkeeper_and_without_a_registered_digest() raises:
    var world = two_hosts()
    hold_on(world, String(WEB), scope_role(String(STORAGE)))
    var before = world.state()
    var wanted = desired_of_web(world)

    assert_equal(refusal_of_force(world, fleet_request("hostkeeper", "2.0", "hostkeeper")), _R.RELEASES_REFUSAL_SELF_SERVICE)
    assert_equal(refusal_of_force(world, force_request(String(WEB), "9.9")), _R.RELEASES_REFUSAL_NO_DIGEST)
    assert_true(world.state().same(before))
    assert_true(desired_of_web(world).value() == wanted.value())


# Proves: with `min_version = "1.5"`, a force to 1.4 is refused as `below_min_version` and one to 1.5 is accepted; CI's set of 1.4
# is refused too, and the refusals change nothing, so 1.4 is never ordered to any host.
# Catches: a floor that a force passes, a floor that refuses the floor version itself, or a refusal that leaves the desired state
# or the operations state changed.
def test_an_order_below_min_version_is_never_issued() raises:
    var world = ci_farm('min_version = "1.5"')
    var hosts = List[Intro]()
    hosts.append(Intro("d1", String(DAEMON), web_only("1.6")))
    hosts.append(Intro("d2", String(DAEMON), web_only("1.5")))
    introduce(world, hosts^)
    registered(world, versions_of(("1.5", 1), ("1.6", 2)))
    hold_on(world, String(WEB), scope_role(String(STORAGE)))
    var before = world.state()

    assert_equal(refusal_of_force(world, force_request(String(WEB), "1.4")), _R.RELEASES_REFUSAL_BELOW_MIN_VERSION)
    var refused = Optional[SetError]()
    try:
        _ = try_set(world, digest_body("web", "1.4", 3))
    except why:
        refused = Optional[SetError](why^)
    assert_equal(refused.value().kind, SetError.BELOW_MIN_VERSION)
    assert_true(world.state().same(before))
    assert_equal(desired_of_web(world).value().as_str(), "1.6")
    var told = ask_typed(world, "d2", String(DAEMON), web_only("1.5"))
    assert_true(told.reply == update_reply("web", "1.6"))

    var floor = force_fleet(world, "1.5", False)
    assert_equal(floor.targeted, 1)
    assert_equal(joined(skipped(floor)), "d2:already_runs_version")
    assert_equal(desired_of_web(world).value().as_str(), "1.5")
    assert_true(is_forced(order_for(world, "d1", web_only("1.6")), "1.5", 1, 1, 1))


# Proves: a fleet-wide force whose `confirm_service` is not the service is refused as `confirm_mismatch`, and so is each other bad
# request with its own refusal (`unknown_target` for a role the service does not run on and for a host never heard from,
# `invalid_request` for no targets, an empty host list, a bad host id, a bad role name, a bad version and a bad reason,
# `unknown_service`); none of them touches the operations state.
# Catches: a fleet force that needs no confirmation, a request that is accepted with a target no host can match, or a refusal that
# writes before it refuses.
def test_a_fleet_force_without_the_service_name_confirmed_is_refused() raises:
    var world = two_hosts()
    hold_on(world, String(WEB), scope_role(String(STORAGE)))
    var before = world.state()
    var wanted = desired_of_web(world)

    var no_targets = force_request(String(WEB), "2.0")
    no_targets._oneof0_case = 0
    var bad_version = force_request(String(WEB), "x2")
    var bad_reason = force_request(String(WEB), "2.0")
    bad_reason.reason = String("   ")
    var invalid = _R.RELEASES_REFUSAL_INVALID_REQUEST
    var cases = List[ForceCase]()
    cases.append(ForceCase("a fleet confirmed with another service", fleet_request("web", "2.0", "db"), _R.RELEASES_REFUSAL_CONFIRM_MISMATCH))
    cases.append(ForceCase("a role the service does not run on", role_request("web", "2.0", "frontend"), _R.RELEASES_REFUSAL_UNKNOWN_TARGET))
    cases.append(ForceCase("a host never heard from", hosts_request("web", "2.0", hosts_of("ghost")), _R.RELEASES_REFUSAL_UNKNOWN_TARGET))
    cases.append(ForceCase("no targets", no_targets^, invalid))
    cases.append(ForceCase("an empty host list", hosts_request("web", "2.0", List[String]()), invalid))
    cases.append(ForceCase("a bad host id", hosts_request("web", "2.0", hosts_of("Bad Host")), invalid))
    cases.append(ForceCase("a bad role name", role_request("web", "2.0", "Bad_Role"), invalid))
    cases.append(ForceCase("a bad version", bad_version^, invalid))
    cases.append(ForceCase("a bad reason", bad_reason^, invalid))
    cases.append(ForceCase("an unknown service", fleet_request("nosuch", "2.0", "nosuch"), _R.RELEASES_REFUSAL_UNKNOWN_SERVICE))
    for i in range(len(cases)):
        assert_equal(refusal_of_force(world, cases[i].request.copy()), cases[i].want, cases[i].what)
        assert_true(world.state().same(before), cases[i].what)
        assert_true(desired_of_web(world).value() == wanted.value(), cases[i].what)


# Proves: only the operator token may force: a CI token is `forbidden` and no token is `unauthorized`, and neither changes the
# operations state.
# Catches: a force open to CI's token or to an anonymous caller.
def test_only_the_operator_token_may_force() raises:
    var world = two_hosts()
    hold_on(world, String(WEB), scope_role(String(STORAGE)))
    var before = world.state()
    var request = force_request(String(WEB), "2.0")

    var ci = Optional[Int]()
    try:
        _ = force_as(world, Caller.ci(), request.copy())
    except why:
        ci = Optional[Int](why.number)
    assert_equal(ci.value(), _R.RELEASES_REFUSAL_FORBIDDEN)
    var nobody = Optional[Int]()
    try:
        _ = force_as(world, Caller.anonymous(), request.copy())
    except why:
        nobody = Optional[Int](why.number)
    assert_equal(nobody.value(), _R.RELEASES_REFUSAL_UNAUTHORIZED)
    assert_true(world.state().same(before))


# Proves: a force lifts the bad mark of its target and marks bad each newer version a targeted host leaves, in the order the hosts
# are planned (by node id), once each and never an older one; the entries are `force`, `unmark_bad`, `mark_bad` (3.0), `mark_bad`
# (2.5); `bad` and `bad_by_force` hold the versions left and not the target; CI cannot set a version left bad.
# Catches: a target that stays marked bad, a version left unmarked or marked twice, an older version marked bad, or a left version
# that CI can set again.
def test_force_lifts_the_target_bad_mark_and_marks_each_version_left_bad() raises:
    var world = ci_farm()
    var hosts = List[Intro]()
    hosts.append(Intro("d1", String(DAEMON), web_only("3.0")))
    hosts.append(Intro("d2", String(DAEMON), web_only("2.5")))
    hosts.append(Intro("d3", String(DAEMON), web_only("3.0")))
    hosts.append(Intro("d4", String(DAEMON), web_only("1.0")))
    introduce(world, hosts^)
    registered(world, versions_of(("1.0", 1), ("2.0", 2)))
    mark_web_bad(world, "2.0")

    var response = force_fleet(world, "2.0", False)

    assert_equal(joined(entry_actions(response)), "force, unmark_bad, mark_bad, mark_bad")
    assert_equal(response.entries[2].reason.value(), "3.0 is left by the force to 2.0")
    assert_equal(response.entries[3].reason.value(), "2.5 is left by the force to 2.0")
    var marks = marks_of_web(world)
    assert_equal(len(marks.bad), 2)
    assert_true(marks.bad[0] == version("3.0") and marks.bad[1] == version("2.5"))
    assert_equal(len(marks.bad_by_force), 2)
    assert_true(marks.bad_by_force[0] == version("3.0") and marks.bad_by_force[1] == version("2.5"))
    var refused = Optional[SetError]()
    try:
        _ = try_set(world, digest_body("web", "3.0", 5))
    except why:
        refused = Optional[SetError](why^)
    assert_equal(refused.value().kind, SetError.BAD_VERSION)


# Proves: while a force stands, the automatic rollback of its service is suspended: release failures of the forced version on two
# hosts roll nothing back and mark nothing bad; CI's set of a newer version ends the force (`force_ended`, by `ci`), and release
# failures of that version then roll back to the last good one.
# Catches: a rollback that undoes the operator's force, a force that never ends, or a rollback that stays suspended after CI sets
# another version.
def test_force_suspends_automatic_rollback_until_a_newer_desired_version() raises:
    var world = ci_farm('rollback = "automatic"')
    var names = hosts_of("d1", "d2", "d3")
    for i in range(len(names)):
        var one = List[Intro]()
        one.append(Intro(names[i], String(DAEMON), web_only("1.0")))
        introduce(world, one^)
    registered(world, versions_of(("1.0", 1)))
    for i in range(len(names)):
        _ = ask_typed(world, names[i], String(DAEMON), web_only("1.0"))
    assert_equal(marks_of_web(world).last_good.value().as_str(), "1.0")
    registered(world, versions_of(("2.0", 2)))
    _ = force_fleet(world, "2.0", False)

    for i in range(2):
        _ = ask_typed(world, names[i], String(DAEMON), release_failure("2.0", Optional[String]("force-1")))
    assert_equal(desired_of_web(world).value().as_str(), "2.0")
    assert_equal(len(marks_of_web(world).bad), 0)
    assert_true(Bool(marks_of_web(world).force))

    _ = try_set(world, digest_body("web", "3.0", 3))
    assert_false(Bool(marks_of_web(world).force))
    var ended = Optional[String]()
    var seen = world.audit()
    for i in range(len(seen)):
        if seen[i].action == "force_ended":
            ended = Optional[String](seen[i].by.copy())
    assert_equal(ended.value(), "ci")
    for i in range(2):
        _ = ask_typed(world, names[i], String(DAEMON), release_failure("3.0"))
    assert_equal(desired_of_web(world).value().as_str(), "1.0")
    assert_equal(len(marks_of_web(world).bad), 1)
    assert_equal(marks_of_web(world).bad[0].as_str(), "3.0")


# Proves: the `force` entry names the operator's token as its actor, the targets and the hosts holding an update slot the force
# passed (`d4:db`), and not a forced target that held a slot itself (`d2` updating `web`).
# Catches: an audit that names no one, a force entry that omits what it passed, or one that lists a forced target as a holder
# passed.
def test_force_audit_entry_names_token_targets_and_slot_holders_passed() raises:
    var world = ci_farm()
    var hosts = List[Intro]()
    hosts.append(Intro("d1", String(DAEMON), web_only("1.0")))
    hosts.append(Intro("d2", String(DAEMON), updating_beat(String(WEB), "2.0")))
    hosts.append(Intro("d4", String(DAEMON), db_updating_beat()))
    introduce(world, hosts^)
    registered(world, versions_of(("1.0", 1), ("2.0", 2)))

    var response = force_fleet(world, "2.0", False)

    assert_equal(response.targeted, 2)
    assert_equal(response.entries[0].action, "force")
    assert_equal(response.entries[0].by.number(), Actor.ACTOR_OPERATOR)
    var recorded = Optional[String]()
    var by = String()
    var service = String()
    var seen = world.audit()
    for i in range(len(seen)):
        if seen[i].action == "force":
            by = seen[i].by.copy()
            service = seen[i].service.value().copy()
            recorded = seen[i].reason.copy()
    assert_equal(by, "operator")
    assert_equal(service, String(WEB))
    assert_equal(recorded.value(), "fix the farm; version 2.0; targets fleet; passed d4:db")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
