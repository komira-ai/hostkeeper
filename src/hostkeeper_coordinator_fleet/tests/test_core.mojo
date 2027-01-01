# =============================================================================
# test_core.mojo -- the coordinator's heartbeat answered over a desired state, and the facts a heartbeat drops (core.mojo).
# =============================================================================
#
# The port of the heartbeat-only tests of crates/hostkeeper-coordinator/src/service_tests.rs and of
# crates/hostkeeper-coordinator/src/extras_dropped_tests.rs. The desired state is set through the desired-state store, as CI's
# call does (`set_desired_by` of the groups package's service_ci.mojo), and a heartbeat is answered by `heartbeat_with_orders`; a
# test reads the reply.
#
#   - service_tests.rs: with_no_desired_state_every_host_is_told_nothing_and_is_noted,
#     after_a_restart_a_host_that_was_updating_is_still_counted, hosts_that_beat_before_the_ordered_one_reports_are_not_ordered,
#     the_slot_frees_when_the_ordered_host_is_done, a_failed_report_ends_the_order, a_report_of_another_update_keeps_the_order,
#     an_order_nobody_reports_ages_out, a_host_that_asks_again_is_told_the_same_order, a_repeat_does_not_extend_the_hold,
#     a_failure_for_another_target_does_not_end_the_order, a_success_for_another_target_does_not_end_the_order,
#     an_order_for_a_new_version_replaces_the_old_one, a_silent_ordered_host_keeps_the_slot_past_order_age.
#   - extras_dropped_tests.rs: all three (a_dropped_fact_is_counted_by_name_in_the_status, ported as
#     a_dropped_fact_is_counted_by_name, a_host_and_fact_log_once_an_hour_and_every_beat_is_counted,
#     a_beat_logs_if_any_of_its_facts_is_due); the status that shows the counts is H11's, so a count is read from the
#     coordinator.
#   - not ported, the calls of CI and the operator (the groups package's) and the status (H11):
#     a_valid_ci_token_sets_the_state_hosts_are_told_about, a_token_the_allow_list_refuses_sets_nothing,
#     the_operator_token_does_not_set_the_state, a_valid_token_with_a_bad_body_sets_nothing,
#     failures_that_are_not_the_callers_are_told_apart, the_status_is_for_the_operator_token_only,
#     the_coordinators_debug_text_holds_no_secret, the_convergence_is_read_with_a_ci_token_and_nothing_else,
#     the_convergence_follows_the_heartbeats, the_status_shows_an_ordered_host_as_holding_a_slot.
#   - new: the verdicts counted before a restart count again, a commit of unknown outcome that landed is taken into memory, and a
#     dropped services list is counted apart from the facts.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire import Heartbeat, OrderId, Outcome, Phase, ServiceBeat, ServiceReply, UpdateResult, VERDICT_ACKS_FEATURE

from hostkeeper_coordinator_store.commit import Commit, Landing, Owned, Pair
from hostkeeper_coordinator_store.conformance_data import desired_at, rich_ops, rich_verdicts
from hostkeeper_coordinator_store.desired import Held as DesiredHeld
from hostkeeper_coordinator_store.ops_state import OpsState
from hostkeeper_coordinator_store.verdicts import Held as VerdictsHeld

from hostkeeper_decide.consts import DOWN_AFTER, ORDER_AGE, SILENT_UPDATE_AFTER
from hostkeeper_decide.testing import LEGACY, beat, id, last, role, updating, version

from hostkeeper_coordinator_fleet.testing import Rig, WEB, ask, beat_of, kbf_rig, new_daemon, runs, set_native, web_rig, who

comptime STATE: StaticString = '{"version":"2.0","max_updating":{"daemon":1},"min_up":{"storage":1,"frontend":1}}'
comptime ONE_STORAGE: StaticString = '{"version":"2.0","max_updating":{"storage":1},"min_up":{"storage":0,"frontend":0}}'
comptime THREE_STORAGE: StaticString = '{"version":"3.0","max_updating":{"storage":1},"min_up":{"storage":0,"frontend":0}}'


def _update(target: String) raises -> ServiceReply:
    return ServiceReply.update(Optional[String](), version(target))


def _nothing() -> ServiceReply:
    return ServiceReply.nothing()


def _storage(mut rig: Rig, host: String, var b: Heartbeat) raises -> ServiceReply:
    return ask(rig, host, "storage", b^)


def _started(state: String) raises -> Rig:
    """A rig past the quiet start with `state` set, kbf rolling in one stage: the stage holds every host, so the state's
    `max_updating` of the role is the only limit on the orders."""
    var rig = kbf_rig()
    set_native(rig, String(LEGACY), state)
    rig.at(2_100)
    return rig^


# Proves: with no desired state a host is told nothing, and its heartbeat is noted: the fleet holds the host in its role.
# Catches: a coordinator with no desired state telling a host to do something, and a heartbeat not being noted (the status
# would not list the host).
def test_with_no_desired_state_every_host_is_told_nothing_and_is_noted() raises:
    """With no desired state every host is told nothing and is noted."""
    var rig = kbf_rig()
    var reply = ask(rig, "d1", "daemon", beat("1.0"))
    assert_true(reply == _nothing())
    var state = rig.core.fleet_state()
    var node = state.fleet.node(id("d1"))
    assert_true(Bool(node))
    assert_equal(node.value().role, "daemon")
    assert_equal(len(state.fleet.nodes()), 1)


# Proves: a host is live from the heartbeat that noted it until `DOWN_AFTER` seconds later, and a host never heard is not live.
# Catches: a liveness that counts a silent host as live, or one off by a second at the boundary.
def test_a_host_is_live_for_down_after_seconds_from_its_heartbeat() raises:
    """A host is live for `DOWN_AFTER` seconds from its heartbeat."""
    var rig = kbf_rig()
    assert_false(rig.core.node_live(id("d1"), rig.core.now()))
    _ = ask(rig, "d1", "daemon", beat("1.0"))
    var seen = rig.core.now()
    assert_true(rig.core.node_live(id("d1"), seen))
    assert_true(rig.core.node_live(id("d1"), seen + DOWN_AFTER - 1))
    assert_false(rig.core.node_live(id("d1"), seen + DOWN_AFTER))
    assert_false(rig.core.node_live(id("d2"), seen))


# Proves: after the coordinator restarts, a host that was updating is still counted: the quiet start orders nothing, the host
# holds the only daemon slot while it reports updating, and the next host is ordered once it reports the new version.
# Catches: a restart that forgets a host is updating and orders a second one.
def test_after_a_restart_a_host_that_was_updating_is_still_counted() raises:
    """After a restart a host that was updating is still counted."""
    var rig = kbf_rig()
    set_native(rig, String(LEGACY), String(STATE))
    assert_true(ask(rig, "d1", "daemon", beat("1.0")) == _update("2.0"))
    rig.at(3_000)
    rig.restart()
    var busy = updating(beat("1.0"), "2.0")
    assert_true(ask(rig, "d1", "daemon", busy.copy()) == _nothing())
    rig.at(3_029)
    assert_true(ask(rig, "d2", "daemon", beat("1.0")) == _nothing())
    rig.at(3_030)
    _ = ask(rig, "d1", "daemon", busy.copy())
    assert_true(ask(rig, "d2", "daemon", beat("1.0")) == _nothing())
    _ = ask(rig, "d1", "daemon", beat("2.0"))
    assert_true(ask(rig, "d2", "daemon", beat("1.0")) == _update("2.0"))


# Proves: the first host to beat is ordered at once, and the hosts that beat after it wait, however many, while its order
# stands; its own repeat is told the same.
# Catches: the limit counted only from heartbeats, so every host that beats before the ordered one reports is ordered too (four
# of six storage hosts restarted within seconds with a limit of one).
def test_hosts_that_beat_before_the_ordered_one_reports_are_not_ordered() raises:
    """Hosts that beat before the ordered one reports are not ordered."""
    var rig = _started(String(ONE_STORAGE))
    assert_true(_storage(rig, "s1", beat("1.0")) == _update("2.0"))
    assert_true(_storage(rig, "s2", beat("1.0")) == _nothing())
    assert_true(_storage(rig, "s3", beat("1.0")) == _nothing())
    assert_true(_storage(rig, "s1", beat("1.0")) == _update("2.0"))
    assert_true(_storage(rig, "s3", beat("1.0")) == _nothing())


# Proves: the slot is held while the host reports updating, and the next host is ordered once it reports the new version.
# Catches: the slot freeing before the host is done, or never freeing.
def test_the_slot_frees_when_the_ordered_host_is_done() raises:
    """The slot frees when the ordered host is done."""
    var rig = _started(String(ONE_STORAGE))
    assert_true(_storage(rig, "s1", beat("1.0")) == _update("2.0"))
    _ = _storage(rig, "s1", updating(beat("1.0"), "2.0"))
    assert_true(_storage(rig, "s2", beat("1.0")) == _nothing())
    _ = _storage(rig, "s1", last(beat("2.0"), "2.0", Outcome.SUCCEEDED))
    assert_true(_storage(rig, "s2", beat("1.0")) == _update("2.0"))


# Proves: a host that reports its update failed holds no slot, and its order is over: the next host is ordered.
# Catches: a failed update leaving the order holding the slot after the host said so; when it is healthy again it is the
# failure rule that holds the slot, not the order.
def test_a_failed_report_ends_the_order() raises:
    """A failed report ends the order."""
    var rig = _started(String(ONE_STORAGE))
    assert_true(_storage(rig, "s1", beat("1.0")) == _update("2.0"))
    _ = _storage(rig, "s1", last(beat("1.0"), "2.0", Outcome.FAILED))
    assert_true(_storage(rig, "s2", beat("1.0")) == _update("2.0"))


# Proves: a report of an earlier success, or of a failure of some other version, leaves the order of the version asked for in
# place: the slot stays with the ordered host.
# Catches: such a report ending the order, which would give the slot away while the ordered update is still to come.
def test_a_report_of_another_update_keeps_the_order() raises:
    """A report of another update keeps the order."""
    var rig = _started(String(ONE_STORAGE))
    assert_true(_storage(rig, "s1", beat("1.0")) == _update("2.0"))
    _ = _storage(rig, "s1", last(beat("1.0"), "0.9", Outcome.SUCCEEDED))
    assert_true(_storage(rig, "s2", beat("1.0")) == _nothing())
    _ = _storage(rig, "s1", last(beat("1.0"), "1.5", Outcome.FAILED))
    assert_true(_storage(rig, "s2", beat("1.0")) == _nothing())


# Proves: an order nobody reports frees its slot at the order's age, not before: a host that still heartbeats (it did not hear
# the order) is told the same until then.
# Catches: an order for a host that never reports holding its slot for ever.
def test_an_order_nobody_reports_ages_out() raises:
    """An order nobody reports ages out."""
    var rig = _started(String(ONE_STORAGE))
    assert_true(_storage(rig, "s1", beat("1.0")) == _update("2.0"))
    rig.at(2_100 + ORDER_AGE - 1)
    assert_true(_storage(rig, "s1", beat("1.0")) == _update("2.0"))
    assert_true(_storage(rig, "s2", beat("1.0")) == _nothing())
    assert_true(_storage(rig, "s3", beat("1.0")) == _nothing())
    rig.at(2_100 + ORDER_AGE)
    assert_true(_storage(rig, "s2", beat("1.0")) == _update("2.0"))


# Proves: a host that asks again before it reports is told the same order, takes no second slot, and the others wait; once it
# reports updating it is told nothing.
# Catches: a host that asks again being refused, its own order counting against it, or the repeat taking a second slot.
def test_a_host_that_asks_again_is_told_the_same_order() raises:
    """A host that asks again is told the same order."""
    var rig = _started(String(ONE_STORAGE))
    assert_true(_storage(rig, "s1", beat("1.0")) == _update("2.0"))
    assert_true(_storage(rig, "s1", beat("1.0")) == _update("2.0"))
    assert_true(_storage(rig, "s2", beat("1.0")) == _nothing())
    _ = _storage(rig, "s1", updating(beat("1.0"), "2.0"))
    assert_true(_storage(rig, "s1", updating(beat("1.0"), "2.0")) == _nothing())


# Proves: a repeated ask does not move the order's time: the order ages from the first ask.
# Catches: a re-beating host extending its own hold, and an order for the same target restarting the clock.
def test_a_repeat_does_not_extend_the_hold() raises:
    """A repeat does not extend the hold."""
    var rig = _started(String(ONE_STORAGE))
    assert_true(_storage(rig, "s1", beat("1.0")) == _update("2.0"))
    rig.at(2_100 + ORDER_AGE - 1)
    _ = _storage(rig, "s2", beat("1.0"))
    _ = _storage(rig, "s3", beat("1.0"))
    assert_true(_storage(rig, "s1", beat("1.0")) == _update("2.0"))
    rig.at(2_100 + ORDER_AGE)
    assert_true(_storage(rig, "s2", beat("1.0")) == _update("2.0"))


# Proves: a report of a failed update to a different version, from a host still at the old version and not updating to the
# ordered one, leaves the order, so the host keeps its slot.
# Catches: any failure report ending an order.
def test_a_failure_for_another_target_does_not_end_the_order() raises:
    """A failure for another target does not end the order."""
    var rig = _started(String(ONE_STORAGE))
    assert_true(_storage(rig, "s1", beat("1.0")) == _update("2.0"))
    _ = _storage(rig, "s1", last(beat("1.0"), "1.5", Outcome.FAILED))
    assert_true(_storage(rig, "s2", beat("1.0")) == _nothing())


# Proves: a report of a successful update to a different version leaves the order, so the host keeps its slot.
# Catches: any report of a finished update ending an order.
def test_a_success_for_another_target_does_not_end_the_order() raises:
    """A success for another target does not end the order."""
    var rig = _started(String(ONE_STORAGE))
    assert_true(_storage(rig, "s1", beat("1.0")) == _update("2.0"))
    _ = _storage(rig, "s1", last(beat("1.0"), "1.5", Outcome.SUCCEEDED))
    assert_true(_storage(rig, "s2", beat("1.0")) == _nothing())


# Proves: a new desired version replaces the host's old order: the host is ordered to the new version, the order is dated from
# then, and it holds the slot until it ages out from that time.
# Catches: a new desired version leaving the host's old order in place.
def test_an_order_for_a_new_version_replaces_the_old_one() raises:
    """An order for a new version replaces the old one."""
    var rig = _started(String(ONE_STORAGE))
    assert_true(_storage(rig, "s1", beat("1.0")) == _update("2.0"))
    rig.at(2_100 + ORDER_AGE - 20)
    set_native(rig, String(LEGACY), String(THREE_STORAGE))
    _ = _storage(rig, "s2", beat("1.0"))
    assert_true(_storage(rig, "s1", beat("1.0")) == _update("3.0"))
    rig.at(2_100 + ORDER_AGE)
    assert_true(_storage(rig, "s2", beat("1.0")) == _nothing())


# Proves: an ordered host that sends nothing after keeps its slot past the order's age (design 5.4): at the age, at 900 seconds
# and one second short of the silent bound the next host is told nothing, and at the bound the silent host holds nothing.
# Catches: an order freeing its slot by age while its host is silent, so two updates are live.
def test_a_silent_ordered_host_keeps_the_slot_past_order_age() raises:
    """A silent ordered host keeps the slot past the order's age."""
    var rig = _started(String(ONE_STORAGE))
    assert_true(_storage(rig, "s1", beat("1.0")) == _update("2.0"))
    var afters = List[Int]()
    afters.append(ORDER_AGE)
    afters.append(900)
    afters.append(SILENT_UPDATE_AFTER - 1)
    for i in range(len(afters)):
        rig.at(2_100 + afters[i])
        assert_true(_storage(rig, "s2", beat("1.0")) == _nothing())
    rig.at(2_100 + SILENT_UPDATE_AFTER)
    assert_true(_storage(rig, "s2", beat("1.0")) == _update("2.0"))


def _failing_web(failed: Bool = True) raises -> Heartbeat:
    """A heartbeat of an agent that asks for acks, running `web` 1.0, that says an update to 2.0 failed (order o-1, try 1) when
    `failed`."""
    var report = UpdateResult(version("2.0"), Outcome.FAILED)
    report.order_id = Optional[OrderId](OrderId(_checked="o-1"))
    report.order_try = Optional[UInt64](1)
    report.phase = Optional[Phase](Phase.AFTER_COMMIT)
    var one = runs(String(WEB), "1.0")
    if failed:
        one.last_update = Optional[UpdateResult](report^)
    var services = List[ServiceBeat]()
    services.append(one^)
    var features = new_daemon()
    features.append(String(VERDICT_ACKS_FEATURE))
    return beat_of(features^, services^)


# Proves: the verdicts the fleet counted before the coordinator restarted count again when it starts: the host's failure is
# still counted for the service, from the file the verdicts are kept in.
# Catches: a restart that forgets the failures counted toward an automatic rollback.
def test_the_verdicts_counted_before_a_restart_count_again() raises:
    """The verdicts counted before a restart count again."""
    var rig = web_rig()
    set_native(rig, String(WEB), String(STATE))
    _ = ask(rig, "d1", "daemon", _failing_web(False))
    _ = ask(rig, "d1", "daemon", _failing_web())
    assert_equal(len(rig.core.fleet_state().counted_of(String(WEB))), 1)
    rig.restart()
    var counted = rig.core.fleet_state().counted_of(String(WEB))
    assert_equal(len(counted), 1)
    assert_equal(counted[0].host.as_str(), "d1")
    assert_equal(counted[0].report.target.as_str(), "2.0")


def _landing(landed: Bool) raises -> Landing:
    """The commit of unknown outcome that set a desired state, the operations state and the verdicts."""
    var change = Commit()
    change.desired = Optional[Pair[DesiredHeld]](Pair[DesiredHeld](DesiredHeld(), desired_at("2.0", "a")))
    change.ops = Optional[Pair[OpsState]](Pair[OpsState](OpsState(), rich_ops()))
    change.verdicts = Optional[Pair[VerdictsHeld]](Pair[VerdictsHeld](VerdictsHeld(), rich_verdicts()))
    return Landing(String("tx-1"), landed, Optional[Owned](Owned(change^)))


# Proves: a commit of unknown outcome that turned out to have landed is taken into memory at the next heartbeat's tending of the
# store: the desired state, the operations state and the verdicts it wrote are those the coordinator reads; one that did not land
# changes nothing.
# Catches: a coordinator that decides over a state older than the one the database holds, and one that takes in a change that
# never landed.
def test_a_commit_of_unknown_outcome_that_landed_is_taken_into_memory() raises:
    """A commit of unknown outcome that landed is taken into memory."""
    var rig = web_rig()
    rig.fake.settle(_landing(False))
    rig.core.tend_store(rig.core.now())
    assert_false(Bool(rig.core.desired.get(String("kbf"))))
    assert_equal(len(rig.core.ops.state().hosts), 0)
    rig.fake.settle(_landing(True))
    rig.core.tend_store(rig.core.now())
    assert_true(Bool(rig.core.desired.get(String("kbf"))))
    assert_true(len(rig.core.ops.state().hosts) > 0)
    assert_true(len(rig.core.verdicts.copy().services) > 0)


def _facts(first: String, second: String = "") -> List[String]:
    var out = List[String]()
    out.append(first)
    if second.byte_length() > 0:
        out.append(second)
    return out^


def _noted(rig: Rig, host: String, facts: List[String]) raises -> Bool:
    return rig.core.note_extras_dropped(who(host, "storage"), String("x"), facts)


# Proves: a dropped fact is counted by its name: each beat adds one to each fact it names, and the count is by fact name only.
# Catches: dropped facts going unseen, or counted by host or per beat of a fact.
def test_a_dropped_fact_is_counted_by_name() raises:
    """A dropped fact is counted by name."""
    var rig = kbf_rig()
    assert_equal(rig.core.extras_dropped("step"), 0)
    assert_equal(rig.core.extras_dropped("commit"), 0)
    _ = _noted(rig, "a1", _facts("step", "commit"))
    _ = _noted(rig, "a2", _facts("step"))
    assert_equal(rig.core.extras_dropped("commit"), 1)
    assert_equal(rig.core.extras_dropped("step"), 2)


# Proves: the whole map of dropped facts is every fact counted so far with its count, the names in order, and a copy: counting again
# does not change a map already read.
# Catches: a status route that reads the counts one name at a time and misses a fact it did not know to ask for.
def test_every_dropped_fact_is_listed_with_its_count() raises:
    """The dropped facts are listed whole."""
    var rig = kbf_rig()
    assert_equal(len(rig.core.extras_counts()), 0)
    _ = _noted(rig, "a1", _facts("step", "commit"))
    _ = _noted(rig, "a2", _facts("step"))
    var counts = rig.core.extras_counts()
    assert_equal(counts.keys()[0], "commit")
    assert_equal(counts.keys()[1], "step")
    assert_equal(counts.get("step").value(), 2)
    assert_equal(counts.get("commit").value(), 1)
    _ = _noted(rig, "a3", _facts("step"))
    assert_equal(counts.get("step").value(), 2)
    assert_equal(rig.core.extras_counts().get("step").value(), 3)


# Proves: a host and fact log once an hour: the same again does not, another fact of the host and another host's do, the first
# logs again an hour after the first and not a second before, and every call is counted.
# Catches: the warn on every beat of a host that keeps sending a bad fact.
def test_a_host_and_fact_log_once_an_hour_and_every_beat_is_counted() raises:
    """A host and fact log once an hour and every beat is counted."""
    var rig = kbf_rig()
    rig.at(10_000)
    assert_true(_noted(rig, "a1", _facts("step")))
    assert_false(_noted(rig, "a1", _facts("step")))
    assert_true(_noted(rig, "a1", _facts("commit")))
    assert_true(_noted(rig, "a2", _facts("step")))
    rig.at(10_000 + 3_600 - 1)
    assert_false(_noted(rig, "a1", _facts("step")))
    rig.at(10_000 + 3_600)
    assert_true(_noted(rig, "a1", _facts("step")))
    assert_false(_noted(rig, "a1", _facts("step")))
    assert_equal(rig.core.extras_dropped("commit"), 1)
    assert_equal(rig.core.extras_dropped("step"), 6)


# Proves: a beat with several bad facts, one of them logged this hour already, still logs while any of its facts is due, and
# does not once every one is logged.
# Catches: such a beat going unlogged.
def test_a_beat_logs_if_any_of_its_facts_is_due() raises:
    """A beat logs if any of its facts is due."""
    var rig = kbf_rig()
    rig.at(10_000)
    assert_true(_noted(rig, "a1", _facts("step")))
    assert_true(_noted(rig, "a1", _facts("step", "commit")))
    assert_false(_noted(rig, "a1", _facts("step", "commit")))


# Proves: a services list that was dropped is counted apart from the facts.
# Catches: a dropped list counted as a fact of its own name, or not counted.
def test_a_dropped_services_list_is_counted() raises:
    """A dropped services list is counted."""
    var rig = kbf_rig()
    assert_equal(rig.core.services_dropped(), 0)
    rig.core.note_services_dropped(who("a1", "storage"), String("bad"))
    rig.core.note_services_dropped(who("a2", "storage"), String("bad"))
    assert_equal(rig.core.services_dropped(), 2)
    assert_equal(rig.core.extras_dropped("services"), 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
