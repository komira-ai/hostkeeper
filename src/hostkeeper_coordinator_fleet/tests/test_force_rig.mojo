# =============================================================================
# test_force_rig.mojo -- `Releases.Force` and the force order a heartbeat answers with, over a coordinator answering heartbeats.
# =============================================================================
#
# The port of the rig tests of crates/hostkeeper-coordinator/src/force_tests.rs and force_targets_tests.rs that need the fleet package
# alone: the force is made by `call_force` of testing_calls (force_call.mojo over the coordinator's stores and fleet state) and
# the order is read from the typed answer of a heartbeat. The function-level tests of the force (its plan, refusals and records) are
# test_force_call.mojo's, test_force_plan.mojo's, test_force_apply.mojo's and test_force_release.mojo's.
#
# Ported: coordinator_force_over_a_standing_halt_sends_a_greater_generation, force_order_carries_the_registered_digest_and_no_command_field,
# a_daemon_that_did_not_announce_force_gets_no_force_order, a_host_that_reported_forced_failed_is_not_ordered_again_by_the_gate,
# force_skips_a_held_pair_unless_include_held_and_then_removes_no_hold (without its reads of `Services.List` and the status),
# a_role_force_orders_only_the_hosts_of_that_role, a_second_force_replaces_the_first, a_host_the_force_does_not_target_gets_no_force,
# a_target_held_after_the_force_gets_no_force_until_released, a_host_whose_daemon_no_longer_announces_force_gets_none,
# a_force_of_the_version_a_host_failed_to_start_orders_it_again, a_target_that_runs_or_is_updating_to_the_version_gets_no_force,
# a_force_of_the_version_a_healthy_host_runs_is_skipped_already_runs_version and a_forced_daemon_is_told_forced_v1_with_the_force.
#
# Not ported, with the step that has what they call:
#   - the tests that call `Releases.MarkBad`, `Releases.Halt`, the operator `hold` of a role, `Services.List`, `status`, CI's `set` call
#     and the operator `clear_halt` call (force_reaches_every_target_in_one_heartbeat_round_and_passes_the_slot,
#     a_force_with_include_held_leaves_a_role_hold_in_place, force_lifts_the_target_bad_mark_and_marks_each_version_left_bad,
#     force_suspends_automatic_rollback_until_a_newer_desired_version, an_order_below_min_version_is_never_issued,
#     only_the_operator_token_may_force, a_version_left_that_is_bad_already_is_not_marked_again, a_force_that_cannot_be_written_is_refused_as_store_failed,
#     a_ci_set_that_cannot_end_the_force_answers_an_ops_error, force_audit_entry_names_token_targets_and_slot_holders_passed): the calls are
#     the operator service's (H11) and CI's set route's; the function-level halves of the refusals and records are in the files above.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire import Health, Heartbeat, OrderId, Outcome, Phase, ServiceBeat, ServiceReply, Token, UpdateResult, Version

from hostkeeper_decide.testing import digest, version

from hostkeeper_coordinator_fleet.features import FEATURES
from hostkeeper_coordinator_fleet.halt import raise_by_operator
from hostkeeper_coordinator_fleet.orders import Order
from hostkeeper_coordinator_fleet.testing import (
    DB,
    Rig,
    WEB,
    beat_of,
    new_daemon,
    runs,
    web_rig,
)
from hostkeeper_coordinator_fleet.testing_calls import (
    ask_json,
    ask_typed,
    call_force,
    clear_halt_as_operator,
    hold_host,
    marks_of_service,
    old_daemon,
    operator,
    set_web,
    unhold_host,
)
from hostkeeper_coordinator_fleet.testing_forces import fleet_request, hosts_request, role_request

comptime DAEMON: StaticString = "daemon"
comptime STORAGE: StaticString = "storage"


def _both(web: String, db: String) raises -> Heartbeat:
    """A new daemon running `web` at `web` and `db` at `db`."""
    var out = List[ServiceBeat]()
    out.append(runs(String(WEB), web))
    out.append(runs(String(DB), db))
    return beat_of(new_daemon(), out^)


def _web_only(web: String) raises -> Heartbeat:
    var out = List[ServiceBeat]()
    out.append(runs(String(WEB), web))
    return beat_of(new_daemon(), out^)


def _failed_force() raises -> Heartbeat:
    """A new daemon running web at 1.0 whose last update, to 2.0, failed as the order force-1."""
    var one = runs(String(WEB), String("1.0"))
    var last = UpdateResult(version("2.0"), Outcome.FAILED)
    last.order_id = OrderId.parse(String("force-1"))
    one.last_update = Optional[UpdateResult](last^)
    var out = List[ServiceBeat]()
    out.append(one^)
    return beat_of(new_daemon(), out^)


def _old(web: String) raises -> Heartbeat:
    """A daemon that did not announce `forced-v1`, running `web` at `web`."""
    var out = List[ServiceBeat]()
    out.append(runs(String(WEB), web))
    return beat_of(old_daemon(), out^)


def _introduce(mut rig: Rig, host: String, role_name: String, var b: Heartbeat) raises:
    """`host` is heard before any desired state exists: it is told nothing."""
    var reply = ask_json(rig, host, role_name, b^)
    assert_true(reply == ServiceReply.nothing())


def _two_hosts() raises -> Rig:
    """A rig of the daemons d1 and d2, both running web and db at 1.0, with 1.0 and 2.0 of web registered and 2.0 desired."""
    var rig = web_rig()
    _introduce(rig, String("d1"), String(DAEMON), _both(String("1.0"), String("1.0")))
    _introduce(rig, String("d2"), String(DAEMON), _both(String("1.0"), String("1.0")))
    set_web(rig, String("1.0"), 1)
    set_web(rig, String("2.0"), 2)
    return rig^


def _force_fleet(mut rig: Rig, to: String) raises -> Int:
    """A fleet-wide force of web to `to` that the coordinator accepts; the hosts it targeted."""
    return Int(call_force(rig, fleet_request(String(WEB), to, String(WEB))).targeted)


def _is_forced(order: Optional[Order], to: String, n: Int, halt_generation: Int, generation: Int) raises -> Bool:
    """Whether `order` is the force number `generation` of `to` of web, whose package digest is `digest(n)` and whose halt
    generation is `halt_generation`."""
    if not order:
        return False
    var o = order.value().copy()
    return (
        o.kind == Order.FORCE
        and o.service == String(WEB)
        and o.version.value() == version(to)
        and o.digest == digest(n)
        and not o.index_digest
        and o.halt_generation == UInt64(halt_generation)
        and o.order_id == String("force-", generation)
        and o.order_try == 1
        and Bool(o.target)
    )


def _order_for(mut rig: Rig, host: String, var b: Heartbeat) raises -> Optional[Order]:
    return ask_typed(rig, host, String(DAEMON), b^).order.copy()


def _force_for(mut rig: Rig, host: String, role_name: String, var b: Heartbeat) raises -> Optional[Order]:
    """The order `host` is sent, if it is a force."""
    var order = ask_typed(rig, host, role_name, b^).order.copy()
    if order and order.value().kind == Order.FORCE:
        return order^
    return Optional[Order]()


# Proves: a halt standing when a force is made is cleared by it and the order carries a generation one greater than the one a
# clear counted: halted, cleared by the operator (generation 1), halted again, then forced, the host is ordered the force
# with halt generation 2, the generation is persisted, the answer's halts name it, the halt is gone, and the audit ends `halt`,
# `force`, `clear_halt`.
# Catches: a force that leaves the halt standing, one that sends the generation of the last clear (a host that lifted its own
# halt at that generation would not lift this one), or one that is not audited before the clear.
def test_coordinator_force_over_a_standing_halt_sends_a_greater_generation() raises:
    """A force over a standing halt sends a greater generation."""
    var rig = web_rig()
    _introduce(rig, String("d1"), String(DAEMON), _web_only(String("1.0")))
    set_web(rig, String("1.0"), 1)
    set_web(rig, String("2.0"), 2)
    _ = raise_by_operator(rig.core.ops, String(WEB), version("2.0"), operator(), String("disk tainted"))
    _ = clear_halt_as_operator(rig, String(WEB), String("disk replaced"))
    _ = raise_by_operator(rig.core.ops, String(WEB), version("2.0"), operator(), String("disk tainted"))
    assert_equal(marks_of_service(rig, String(WEB)).halt_generation, 1)
    assert_true(Bool(marks_of_service(rig, String(WEB)).halt))

    _ = _force_fleet(rig, String("2.0"))

    assert_true(_is_forced(_order_for(rig, String("d1"), _web_only(String("1.0"))), String("2.0"), 2, 2, 1))
    assert_equal(rig.fake.ops().services.get(String(WEB)).value().halt_generation, 2)
    assert_false(Bool(marks_of_service(rig, String(WEB)).halt))
    var seen = rig.core.ops.audit_after(0)
    var n = len(seen)
    assert_true(n >= 3)
    assert_equal(seen[n - 3].action, "halt")
    assert_equal(seen[n - 2].action, "force")
    assert_equal(seen[n - 1].action, "clear_halt")


# Proves: the order a force sends carries the package digest CI registered for the version, the service, the version, the order id
# `force-1`, the first try and the halt generation, and the protobuf order carries each in its `force`.
# Catches: an order that names no digest or another one, or an order id or try that drifts.
def test_force_order_carries_the_registered_digest_and_no_command_field() raises:
    """A force order carries the registered digest."""
    var rig = web_rig()
    _introduce(rig, String("d1"), String(DAEMON), _web_only(String("1.0")))
    set_web(rig, String("1.0"), 1)
    set_web(rig, String("2.0"), 7)
    _ = _force_fleet(rig, String("2.0"))

    var order = _order_for(rig, String("d1"), _web_only(String("1.0")))
    assert_true(_is_forced(order, String("2.0"), 7, 1, 1))
    var sent = order.value().to_proto()
    assert_equal(sent.order_id, "force-1")
    assert_equal(sent.try_, 1)
    assert_equal(sent._oneof0_case, 4)
    var verb = sent.force.value().copy()
    assert_equal(verb.service, String(WEB))
    assert_equal(verb.version, "2.0")
    assert_equal(verb.package_digest, digest(7))
    assert_equal(verb.halt_generation, 1)
    assert_equal(verb.index_digest, "")
    assert_true(Bool(verb.target))


# Proves: a target whose daemon did not announce `forced-v1` is listed skipped as `daemon_too_old`, is not counted in `targeted`,
# its heartbeats carry no force order, and the host that did announce it is ordered the force.
# Catches: a force order sent to a daemon that would refuse the unknown verb, or a skipped host counted as targeted.
def test_a_daemon_that_did_not_announce_force_gets_no_force_order() raises:
    """A daemon that did not announce force gets no force order."""
    var rig = web_rig()
    _introduce(rig, String("d1"), String(DAEMON), _web_only(String("1.0")))
    _introduce(rig, String("d2"), String(DAEMON), _old(String("1.0")))
    set_web(rig, String("1.0"), 1)
    set_web(rig, String("2.0"), 2)

    var response = call_force(rig, fleet_request(String(WEB), String("2.0"), String(WEB)))

    assert_equal(response.targeted, 1)
    assert_equal(len(response.skipped), 1)
    assert_equal(response.skipped[0].node_id, "d2")
    assert_equal(response.skipped[0].reason, "daemon_too_old")
    var record = marks_of_service(rig, String(WEB)).force.value().copy()
    assert_equal(len(record.hosts), 1)
    assert_equal(record.hosts[0], "d1")
    for _ in range(2):
        assert_false(Bool(_force_for(rig, String("d2"), String(DAEMON), _old(String("1.0")))))
    assert_true(_is_forced(_order_for(rig, String("d1"), _web_only(String("1.0"))), String("2.0"), 2, 1, 1))


# Proves: a host that reported the force's own order failed (order id force-1) is not ordered again by the force and the gate
# tells it nothing; a second force to another registered version orders it again as force-2.
# Catches: a force order resent to a host that failed it for ever, a gate that retries the failed version, or a second force that
# cannot reach the host again.
def test_a_host_that_reported_forced_failed_is_not_ordered_again_by_the_gate() raises:
    """A host that reported forced failed is not ordered again by the gate."""
    var rig = web_rig()
    _introduce(rig, String("d1"), String(DAEMON), _web_only(String("1.0")))
    set_web(rig, String("1.0"), 1)
    set_web(rig, String("1.5"), 3)
    set_web(rig, String("2.0"), 2)
    _ = _force_fleet(rig, String("2.0"))
    assert_true(_is_forced(_order_for(rig, String("d1"), _web_only(String("1.0"))), String("2.0"), 2, 1, 1))

    var failed = _failed_force()
    var told = ask_typed(rig, String("d1"), String(DAEMON), failed.copy())
    assert_false(Bool(told.order))  # the failed force is not sent again
    assert_true(told.reply == ServiceReply.nothing())  # and the gate does not retry

    _ = _force_fleet(rig, String("1.5"))
    assert_true(_is_forced(_order_for(rig, String("d1"), failed^), String("1.5"), 3, 2, 2))


# Proves: a second force replaces the first: the record is the second's, its generation is 2 and so is the order id, and a host
# is ordered the second version only.
# Catches: two forces standing at once, or a generation that does not count on.
def test_a_second_force_replaces_the_first() raises:
    """A second force replaces the first."""
    var rig = web_rig()
    _introduce(rig, String("d1"), String(DAEMON), _web_only(String("1.0")))
    set_web(rig, String("1.0"), 1)
    set_web(rig, String("1.5"), 3)
    set_web(rig, String("2.0"), 2)
    _ = _force_fleet(rig, String("2.0"))
    _ = _force_fleet(rig, String("1.5"))

    var record = marks_of_service(rig, String(WEB)).force.value().copy()
    assert_true(record.version == version("1.5"))
    assert_equal(record.generation, 2)
    assert_equal(marks_of_service(rig, String(WEB)).force_generation, 2)
    assert_true(_is_forced(_order_for(rig, String("d1"), _web_only(String("1.0"))), String("1.5"), 3, 2, 2))


# Proves: a host the force does not target is sent no force order, and one it targets is.
# Catches: a force order sent to every host that runs the service.
def test_a_host_the_force_does_not_target_gets_no_force() raises:
    """A host the force does not target gets no force."""
    var rig = _two_hosts()
    var names = List[String]()
    names.append(String("d1"))
    var response = call_force(rig, hosts_request(String(WEB), String("2.0"), names^))
    assert_equal(response.targeted, 1)
    assert_false(Bool(_force_for(rig, String("d2"), String(DAEMON), _both(String("1.0"), String("1.0")))))
    assert_true(_is_forced(_order_for(rig, String("d1"), _both(String("1.0"), String("1.0"))), String("2.0"), 2, 1, 1))


# Proves: a role target orders only the hosts of that role that run the service, and the record of the force names the role.
# Catches: a role force that orders hosts of another role.
def test_a_role_force_orders_only_the_hosts_of_that_role() raises:
    """A role force orders only the hosts of that role."""
    var rig = web_rig()
    _introduce(rig, String("s1"), String(STORAGE), _both(String("1.0"), String("1.0")))
    _introduce(rig, String("d1"), String(DAEMON), _both(String("1.0"), String("1.0")))
    set_web(rig, String("1.0"), 1)
    set_web(rig, String("2.0"), 2)

    var response = call_force(rig, role_request(String(WEB), String("2.0"), String(STORAGE)))

    assert_equal(response.targeted, 1)
    var record = marks_of_service(rig, String(WEB)).force.value().copy()
    assert_equal(len(record.hosts), 1)
    assert_equal(record.hosts[0], "s1")
    assert_false(Bool(_force_for(rig, String("d1"), String(DAEMON), _both(String("1.0"), String("1.0")))))
    var order = ask_typed(rig, String("s1"), String(STORAGE), _both(String("1.0"), String("1.0"))).order.copy()
    assert_true(_is_forced(order, String("2.0"), 2, 1, 1))


# Proves: a pair an operator holds after the force was ordered is sent no force order while the hold stands, and is sent it again
# when the hold is released.
# Catches: a force order that reaches a pair held since, or one that is lost for good by a hold.
def test_a_target_held_after_the_force_gets_no_force_until_released() raises:
    """A target held after the force gets no force until released."""
    var rig = _two_hosts()
    _ = _force_fleet(rig, String("2.0"))
    hold_host(rig, String(WEB), String("d1"))
    assert_false(Bool(_force_for(rig, String("d1"), String(DAEMON), _both(String("1.0"), String("1.0")))))
    unhold_host(rig, String(WEB), String("d1"))
    assert_true(_is_forced(_order_for(rig, String("d1"), _both(String("1.0"), String("1.0"))), String("2.0"), 2, 1, 1))


# Proves: a fleet-wide force skips a pair an operator holds and lists it as `held`, without include_held it is sent no force, and
# with include_held the second force orders it (generation 2), the hold standing afterwards.
# Catches: a force that orders a held pair without being asked, one that leaves the pair out with include_held, or one that drops
# the hold it passed.
def test_force_skips_a_held_pair_unless_include_held_and_then_removes_no_hold() raises:
    """A force skips a held pair unless include_held and then removes no hold."""
    var rig = _two_hosts()
    hold_host(rig, String(WEB), String("d1"))

    var first = call_force(rig, fleet_request(String(WEB), String("2.0"), String(WEB)))
    assert_equal(len(first.held), 1)
    assert_equal(first.held[0], "d1")
    assert_equal(first.targeted, 1)
    var told = ask_typed(rig, String("d1"), String(DAEMON), _both(String("1.0"), String("1.0")))
    assert_true(told.reply == ServiceReply.nothing())  # the held pair is told nothing
    assert_false(Bool(told.order))  # and ordered no force
    assert_true(_is_forced(_order_for(rig, String("d2"), _both(String("1.0"), String("1.0"))), String("2.0"), 2, 1, 1))

    var second = call_force(rig, fleet_request(String(WEB), String("2.0"), String(WEB), True))
    assert_equal(len(second.held), 0)  # include_held skips nobody
    assert_equal(second.targeted, 2)
    assert_true(_is_forced(_order_for(rig, String("d1"), _both(String("1.0"), String("1.0"))), String("2.0"), 2, 2, 2))
    assert_equal(len(rig.core.ops.state().holds), 1)  # the hold stands


# Proves: a host whose daemon announced `forced-v1` when the force was made but no longer does in its heartbeat is sent no force
# order, and the order comes again when it announces it.
# Catches: a force order for a daemon that does not announce the feature now.
def test_a_host_whose_daemon_no_longer_announces_force_gets_none() raises:
    """A host whose daemon no longer announces force gets none."""
    var rig = _two_hosts()
    _ = _force_fleet(rig, String("2.0"))

    var running = List[ServiceBeat]()
    running.append(runs(String(WEB), String("1.0")))
    running.append(runs(String(DB), String("1.0")))
    assert_false(Bool(_force_for(rig, String("d1"), String(DAEMON), beat_of(old_daemon(), running^))))
    assert_true(_is_forced(_order_for(rig, String("d1"), _both(String("1.0"), String("1.0"))), String("2.0"), 2, 1, 1))


def _failed_to_start(ver: String, order_id: String) raises -> Heartbeat:
    """What d1 reports of web after the force `order_id` to `ver` failed as it started the service: it stays on `ver`, with
    the service absent and the failure as its last update."""
    var one = runs(String(WEB), ver)
    one.health = Health.ABSENT
    var last = UpdateResult(version(ver), Outcome.FAILED)
    last.phase = Optional[Phase](Phase.AFTER_COMMIT)
    last.reason = Token.parse(String("start_failed"))
    last.order_id = OrderId.parse(order_id)
    one.last_update = Optional[UpdateResult](last^)
    var out = List[ServiceBeat]()
    out.append(one^)
    out.append(runs(String(DB), String("1.0")))
    return beat_of(new_daemon(), out^)


def _force_id(order: Optional[Order]) -> Optional[String]:
    """The version and order id of a force order, if `order` is one; none for no order or another."""
    if order and order.value().kind == Order.FORCE:
        return Optional[String](String(order.value().version.value().as_str(), " ", order.value().order_id))
    return Optional[String]()


# Proves: a host that runs the forced version because the force failed as it started the service (absent, its last update the
# failure of `force-1`) is not ordered `force-1` again; a second force of the same version counts it in `targeted`, lists nothing
# skipped and sends it `force-2`, until it reports the verdict of `force-2`.
# Catches: a failed force that cannot be repaired by forcing the same version, because the host counts as done by its version alone;
# or a force resent for ever to a host that reported it.
def test_a_force_of_the_version_a_host_failed_to_start_orders_it_again() raises:
    """A force of the version a host failed to start orders it again."""
    var rig = _two_hosts()
    var names = List[String]()
    names.append(String("d1"))
    _ = call_force(rig, hosts_request(String(WEB), String("2.0"), names.copy()))
    assert_false(Bool(_force_id(_order_for(rig, String("d1"), _failed_to_start(String("2.0"), String("force-1"))))))

    var response = call_force(rig, hosts_request(String(WEB), String("2.0"), names^))

    assert_equal(response.targeted, 1)
    assert_equal(len(response.skipped), 0)
    var record = marks_of_service(rig, String(WEB)).force.value().copy()
    assert_equal(len(record.hosts), 1)
    assert_equal(record.hosts[0], "d1")
    var again = _force_id(_order_for(rig, String("d1"), _failed_to_start(String("2.0"), String("force-1"))))
    assert_true(Bool(again))
    assert_equal(again.value(), "2.0 force-2")
    assert_false(Bool(_force_id(_order_for(rig, String("d1"), _failed_to_start(String("2.0"), String("force-2"))))))


# Proves: a targeted host that already runs the forced version, healthy, is skipped `already_runs_version` and not counted in
# `targeted`, and is sent no force order; a targeted host that reports that it is updating to it is sent none either; a targeted host
# behind is, and is ordered again if it reports it is not updating.
# Catches: a force order that restarts a host that is already at the version or on its way, or an answer that counts a host the force
# sends nothing.
def test_a_target_that_runs_or_is_updating_to_the_version_gets_no_force() raises:
    """A target that runs or is updating to the version gets no force."""
    var rig = _two_hosts()
    _ = ask_typed(rig, String("d1"), String(DAEMON), _both(String("2.0"), String("1.0")))

    var response = call_force(rig, fleet_request(String(WEB), String("2.0"), String(WEB)))

    assert_equal(response.targeted, 1)  # d2 alone is ordered
    assert_equal(len(response.skipped), 1)
    assert_equal(response.skipped[0].node_id, "d1")
    assert_equal(response.skipped[0].reason, "already_runs_version")
    var record = marks_of_service(rig, String(WEB)).force.value().copy()
    assert_equal(len(record.hosts), 1)
    assert_equal(record.hosts[0], "d2")
    assert_false(Bool(_order_for(rig, String("d1"), _both(String("2.0"), String("1.0")))))
    var running = runs(String(WEB), String("1.0"))
    running.updating = Optional[Version](version("2.0"))
    var services = List[ServiceBeat]()
    services.append(running^)
    services.append(runs(String(DB), String("1.0")))
    assert_false(Bool(_order_for(rig, String("d2"), beat_of(new_daemon(), services^))))  # it is running the force
    assert_true(_is_forced(_order_for(rig, String("d2"), _both(String("1.0"), String("1.0"))), String("2.0"), 2, 1, 1))


# Proves: a force of the version a healthy host already runs is skipped `already_runs_version`, with `targeted` 0, the force recording
# no host and the host sent nothing; a host that runs it healthy whose last update failed to another version is settled there too.
# Catches: an answer that says a host was targeted when it gets no order.
def test_a_force_of_the_version_a_healthy_host_runs_is_skipped_already_runs_version() raises:
    """A force of the version a healthy host runs is skipped."""
    var rig = _two_hosts()
    var one = runs(String(WEB), String("2.0"))
    one.last_update = Optional[UpdateResult](UpdateResult(version("1.0"), Outcome.FAILED))
    var services = List[ServiceBeat]()
    services.append(one^)
    services.append(runs(String(DB), String("1.0")))
    var elsewhere = beat_of(new_daemon(), services^)
    _ = ask_typed(rig, String("d1"), String(DAEMON), _both(String("2.0"), String("1.0")))
    _ = ask_typed(rig, String("d2"), String(DAEMON), elsewhere.copy())

    var response = call_force(rig, fleet_request(String(WEB), String("2.0"), String(WEB)))

    assert_equal(response.targeted, 0)
    assert_equal(len(response.skipped), 2)
    assert_equal(response.skipped[0].node_id, "d1")
    assert_equal(response.skipped[0].reason, "already_runs_version")
    assert_equal(response.skipped[1].node_id, "d2")
    assert_equal(response.skipped[1].reason, "already_runs_version")
    assert_equal(len(marks_of_service(rig, String(WEB)).force.value().hosts), 0)
    assert_false(Bool(_force_for(rig, String("d1"), String(DAEMON), _both(String("2.0"), String("1.0")))))
    assert_false(Bool(_force_for(rig, String("d2"), String(DAEMON), elsewhere^)))


# Proves: `forced-v1` is acted on: a daemon that announced it is ordered the force once one is made for it (the order of a heartbeat
# that announces it), and the feature is one the coordinator advertises.
# Catches: a feature advertised that no order is sent for.
def test_a_forced_daemon_is_told_forced_v1_with_the_force() raises:
    """A forced daemon is told forced-v1 with the force."""
    var advertised = FEATURES()
    var found = False
    for i in range(len(advertised)):
        if advertised[i] == "forced-v1":
            found = True
    assert_true(found)
    var rig = _two_hosts()
    _ = _force_fleet(rig, String("2.0"))
    assert_true(_is_forced(_order_for(rig, String("d1"), _both(String("1.0"), String("1.0"))), String("2.0"), 2, 1, 1))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
