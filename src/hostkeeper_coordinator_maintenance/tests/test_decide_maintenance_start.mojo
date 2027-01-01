# =============================================================================
# test_decide_maintenance_start.mojo -- the rules of the start of a turn that the Rust tests reach only through the engine, and the
# verdicts of a host in its turn (decide_maintenance.mojo).
# =============================================================================
#
# New (no Rust counterpart at the decision: the Rust's tests of these rules are service_maintain_tests.rs, maintenance_turns_tests.rs,
# maintenance_packages_tests.rs and maintenance_repair_tests.rs, which drive the engine, service_maintain.mojo): the quiet start and a lost store,
# the backoff of a deferred host and the order id of its next offer, the offers a deferred host is given, a turn of `probe` and a
# repair turn (what their reports must list), a repair that holds no batch place and goes before another run's turn, the package
# update that keeps a host waiting, a host in its turn (the order to send again, or none), `turn_group`, `package_skip` and the
# skip of `macos`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.agent_maintenance import MaintainAction, MaintenanceKind, MaintenanceStep

from hostkeeper_wire import HostId

from hostkeeper_decide.fleet import id_of
from hostkeeper_decide.testing import beat, role, updating

from hostkeeper_coordinator_store.maintenance_runs import Act, Kind, Run, RunHost, Skip, Step

from hostkeeper_coordinator_store.holds import HoldMark, HoldScope
from hostkeeper_coordinator_store.ops_state import Exclusion

from hostkeeper_coordinator_maintenance.decide_maintenance import (
    Hold,
    Verdict,
    package_skip,
    places_of,
    turn_group,
)
from hostkeeper_coordinator_maintenance.maintenance_runs import MAX_OFFERED_AGAIN
from hostkeeper_coordinator_maintenance.testing import clean_mac
from hostkeeper_coordinator_maintenance.testing_decide import (
    Basis,
    ORDER,
    RUN,
    UNIX,
    at_step,
    ids,
    join,
    linux_only,
    linux_report,
    mac_report,
    scheduled,
    table,
    waiting,
    with_run,
)

from hostkeeper_proto.agent_maintenance import InstalledXcode


def _kinds(kind: Kind) -> List[Kind]:
    var out = List[Kind]()
    out.append(kind)
    return out^


def _probing() -> MaintenanceKind:
    return MaintenanceKind(MaintenanceKind.MAINTENANCE_KIND_PROBE)


# Proves: while the coordinator is in its quiet start, or has lost its store (which is the same), no host starts, and the same host
# starts when the quiet start has passed. Catches: a turn started while the fleet is still being rebuilt from heartbeats, which
# would count the serving hosts short.
def test_no_host_starts_in_the_quiet_start_or_after_a_lost_store() raises:
    var b = Basis()
    b.policy = table(1, 0)
    scheduled(b, ids("h1"), "web", linux_only())
    b.fleet.set_quiet_until(Optional[Int](b.now + 10))
    assert_false(b.starts("h1"))
    assert_equal(b.verdict("h1").hold, Hold.QUIET)
    b.fleet.set_quiet_until(Optional[Int](b.now))
    b.fleet.store_lost = True
    assert_equal(b.verdict("h1").hold, Hold.QUIET)
    b.fleet.store_lost = False
    assert_true(b.starts("h1"))


# Proves: a host that deferred its turn waits its group's `defer_backoff` since (300 seconds for the first deferral, doubling for
# each one after), is then offered its turn again under the next order id (`maintain-<run>-2`) at try 1, and is left alone once it
# was offered again `MAX_OFFERED_AGAIN` times. Catches: a deferred host offered again at the next heartbeat, an offer under the
# order id of the one the daemon ended, or a host offered forever.
def test_a_deferred_host_waits_its_backoff_and_is_offered_again_under_the_next_order_id() raises:
    var b = Basis()
    b.policy = table(1, 0)
    scheduled(b, ids("h1"), "web", linux_only())
    ref turn = b.state.maintenance_runs[0].hosts[0]
    turn.step = Step.DEFERRED
    turn.since_unix = UNIX - 299
    assert_false(b.starts("h1"))
    assert_equal(b.verdict("h1").hold, Hold.BACKOFF)
    b.state.maintenance_runs[0].hosts[0].since_unix = UNIX - 300
    var verdict = b.verdict("h1")
    assert_equal(verdict.kind, Verdict.START)
    assert_equal(verdict.ordered.value().order_id, "maintain-run-1900000000-1-2")
    assert_equal(verdict.ordered.value().order_try, 1)
    b.state.maintenance_runs[0].hosts[0].reason = "the stage failed"
    assert_equal(b.heard("h1").kind, Verdict.START)
    assert_equal(b.state.maintenance_runs[0].hosts[0].step, Step.STAGING)
    assert_equal(b.state.maintenance_runs[0].hosts[0].offered_again, 1)
    assert_equal(b.state.maintenance_runs[0].hosts[0].reason, "")
    b.state.maintenance_runs[0].hosts[0].step = Step.DEFERRED
    b.state.maintenance_runs[0].hosts[0].offered_again = 0

    b.state.maintenance_runs[0].hosts[0].offered_again = 1
    b.state.maintenance_runs[0].hosts[0].since_unix = UNIX - 599
    assert_equal(b.verdict("h1").hold, Hold.BACKOFF)
    b.state.maintenance_runs[0].hosts[0].since_unix = UNIX - 600
    assert_equal(b.verdict("h1").ordered.value().order_id, "maintain-run-1900000000-1-3")

    b.state.maintenance_runs[0].hosts[0].offered_again = MAX_OFFERED_AGAIN
    assert_equal(b.verdict("h1").kind, Verdict.FREE)


# Proves: the hosts that wait go before the deferred ones of a group, and the deferred ones by the fewest offers; a deferred host
# that has not backed off does not take a free place from the host after it. Catches: a deferred host offered again before a host
# that never had its turn.
def test_a_deferred_host_is_offered_after_the_hosts_that_wait() raises:
    var b = Basis()
    b.policy = table(1, 0)
    scheduled(b, ids("a1", "b1", "c1", "d1"), "web", linux_only())
    ref run = b.state.maintenance_runs[0]
    run.hosts[0].step = Step.DEFERRED
    run.hosts[0].since_unix = UNIX - 10000
    run.hosts[1].step = Step.DEFERRED
    run.hosts[1].since_unix = UNIX - 10000
    run.hosts[1].offered_again = 1
    run.hosts[3].step = Step.DEFERRED
    run.hosts[3].since_unix = UNIX
    assert_equal(b.verdict("c1").kind, Verdict.START)
    assert_equal(b.verdict("a1").hold, Hold.NOT_NEXT)
    assert_equal(b.verdict("b1").hold, Hold.NOT_NEXT)
    assert_equal(b.verdict("d1").hold, Hold.BACKOFF)
    b.state.maintenance_runs[0].hosts[2].step = Step.DONE
    assert_equal(b.verdict("a1").kind, Verdict.START)
    assert_equal(b.verdict("b1").hold, Hold.NOT_NEXT)


# Proves: a turn of `probe` starts only on a host whose last report lists `probe` on demand, and a host the coordinator has not
# heard within its liveness bound does not start at all. Catches: a daemon sent a kind it does not know, or a host that is gone
# started.
def test_a_probe_turn_needs_a_report_that_lists_probe_and_a_live_host() raises:
    var b = Basis()
    b.policy = table(1, 0)
    scheduled(b, ids("h1"), "web", _kinds(Kind.PROBE))
    assert_equal(b.verdict("h1").hold, Hold.NO_PROBE)
    var listing = linux_report()
    listing.on_demand.append(_probing())
    b.hear("h1", listing^)
    assert_equal(b.verdict("h1").kind, Verdict.START)
    b.hear("h1", linux_report(), seen=b.now - 46)
    assert_equal(b.verdict("h1").hold, Hold.NOT_LIVE)


# Proves: a repair turn starts on a host whose last kept report lists `repair` on demand and that runs no package update, whatever
# its group's batch and serving count say, holds no batch place of its group, and is not started while a package update runs.
# Catches: a broken host that waits for the batch it does not serve in, or a repair taken by a daemon that would refuse it.
def test_a_repair_turn_holds_no_batch_place_and_needs_a_report_that_lists_repair() raises:
    var b = Basis()
    b.policy = table(1, 1)
    scheduled(b, ids("h1", "h2"), "web", _kinds(Kind.REPAIR))
    b.state.maintenance_runs[0].kinds = _kinds(Kind.REPAIR)
    assert_equal(b.verdict("h1").hold, Hold.NO_REPAIR)
    var listing = linux_report()
    listing.on_demand.append(MaintenanceKind(MaintenanceKind.MAINTENANCE_KIND_REPAIR))
    b.hear("h1", listing.copy())
    b.hear("h2", listing^)
    assert_equal(b.verdict("h1").kind, Verdict.START)
    assert_equal(b.verdict("h2").kind, Verdict.START)
    assert_equal(b.heard("h1").kind, Verdict.START)
    assert_equal(b.state.maintenance_runs[0].hosts[0].step, Step.STAGING)
    assert_equal(places_of(b.state.maintenance_runs, "web", 0), 0)

    b.fleet.record_in(
        "tierstore", id_of("h2"), role("storage"), updating(beat("1.0"), "1.1"), b.now
    )
    var again = linux_report()
    again.on_demand.append(MaintenanceKind(MaintenanceKind.MAINTENANCE_KIND_REPAIR))
    b.hear("h2", again^)
    assert_equal(b.verdict("h2").hold, Hold.IN_PACKAGE_UPDATE)


# Proves: a host that waits in a repair run and in another run is offered the repair first; a host a repair run holds but that is
# not offered it now (its window ended) is offered no other run's turn. Catches: another run's turn started on a host that is
# cordoned for repair.
def test_a_repair_goes_first_and_cordons_the_host_from_other_runs() raises:
    var b = Basis()
    b.policy = table(2, 0)
    scheduled(b, ids("h1", "h2"), "web", linux_only())
    var repair = Run("repair-1", "why", "who", UNIX)
    repair.kinds = _kinds(Kind.REPAIR)
    repair.hosts.append(waiting("h1", "web", Kind.REPAIR))
    b.add_run(repair^)
    var listing = linux_report()
    listing.on_demand.append(MaintenanceKind(MaintenanceKind.MAINTENANCE_KIND_REPAIR))
    b.hear("h1", listing^)
    var first = b.verdict("h1")
    assert_equal(first.kind, Verdict.START)
    assert_equal(first.ordered.value().run_id, "repair-1")
    assert_equal(b.heard("h1").kind, Verdict.START)
    assert_equal(b.state.maintenance_runs[1].hosts[0].step, Step.STAGING)
    assert_equal(b.state.maintenance_runs[0].hosts[0].step, Step.WAITING)
    b.state.maintenance_runs[1].hosts[0].step = Step.WAITING

    b.state.maintenance_runs[1].window_end_unix = UNIX - 1
    var held = b.verdict("h1")
    assert_equal(held.kind, Verdict.WAITS)
    assert_equal(held.hold, Hold.CORDONED_FOR_REPAIR)
    assert_equal(b.verdict("h2").kind, Verdict.START)


# Proves: a host that runs a package update waits, and starts once it ends; the same holds through the host's other service.
# Catches: a maintenance turn started on a host in the middle of a package update.
def test_a_host_running_a_package_update_waits() raises:
    var b = Basis()
    b.policy = table(1, 0)
    scheduled(b, ids("h1"), "web", linux_only())
    b.fleet.record_in("tierstore", id_of("h1"), role("storage"), updating(beat("1.0"), "1.1"), b.now)
    b.hear("h1", linux_report())
    assert_equal(b.verdict("h1").hold, Hold.IN_PACKAGE_UPDATE)
    b.fleet.record_in("tierstore", id_of("h1"), role("storage"), beat("1.1"), b.now)
    b.hear("h1", linux_report())
    assert_equal(b.verdict("h1").kind, Verdict.START)


# Proves: a host in its turn is given the order again while its daemon has not reported it (the order of the offer), nothing once it
# reports it, and for a halted turn with an operator's act queued the act under the try it was queued under, at each heartbeat until
# the daemon reports another step. Catches: a lost answer that is a run that never starts, or an act sent once.
def test_a_host_in_its_turn_is_sent_its_order_again_until_its_daemon_reports_it() raises:
    var b = Basis()
    b.policy = table(1, 0)
    scheduled(b, ids("h1"), "web", linux_only())
    assert_true(b.starts("h1"))
    var again = b.verdict("h1")
    assert_equal(again.kind, Verdict.IN_TURN)
    assert_equal(again.resend.value().order_id, ORDER)
    assert_equal(again.resend.value().order_try, 1)
    assert_equal(again.resend.value().maintain.action.value, MaintainAction.MAINTAIN_ACTION_RUN)

    _ = b.tell("h1", with_run(linux_report(), RUN, ORDER, MaintenanceStep.MAINTENANCE_STEP_WAITING))
    assert_equal(b.verdict("h1").kind, Verdict.IN_TURN)
    assert_false(Bool(b.verdict("h1").resend))

    ref turn = b.state.maintenance_runs[0].hosts[0]
    turn.step = Step.HALTED
    turn.queued = Optional[Act](Act.PUT_BACK)
    turn.order_try = 3
    var halted = b.verdict("h1")
    var act = halted.resend.take()
    assert_equal(act.maintain.action.value, MaintainAction.MAINTAIN_ACTION_PUT_BACK)
    assert_equal(act.order_try, 3)
    b.state.maintenance_runs[0].hosts[0].queued = Optional[Act]()
    assert_false(Bool(b.verdict("h1").resend))


# Proves: a host that passes every rule and whose turn holds `macos` is left out of `macos` (a verdict of skip, naming the run, the
# group and why) when its report says it may not be ordered it, and started when it says it may; the kinds other than `macos`
# are never held back. Catches: a Mac ordered a macOS update its report says it cannot take, or a skip that holds back its Xcode.
def test_a_mac_that_may_not_be_ordered_macos_is_skipped_and_one_that_may_is_started() raises:
    var b = Basis()
    b.policy = table(1, 0)
    scheduled(b, ids("m1"), "web", _kinds(Kind.MACOS))
    var skipped = b.verdict("m1")
    assert_equal(skipped.kind, Verdict.SKIP)
    assert_equal(skipped.skipping.value().run_id, RUN)
    assert_equal(skipped.skipping.value().host_group, "web")
    assert_equal(skipped.skipping.value().why, Skip.NO_UPDATE_ACCOUNT)

    b.hear("m1", mac_report(List[InstalledXcode]()))
    assert_equal(b.verdict("m1").kind, Verdict.START)
    b.state.maintenance_runs[0].hosts[0].kinds = _kinds(Kind.LINUX)
    b.hear("m1", linux_report())
    assert_equal(b.verdict("m1").kind, Verdict.START)


# Proves: the group of a host's open turn is the group the run took it in, and whether it waits: none for a host in no run, for one
# in a run that ended, and for a done host; the group and not waiting for a host in its turn. Catches: the group's table read for a
# turn the host is not in.
def test_turn_group_names_the_group_of_the_open_turn_and_whether_it_waits() raises:
    var b = Basis()
    b.policy = table(1, 0)
    scheduled(b, ids("h1", "h2", "h3"), "web", linux_only())
    assert_true(b.starts("h1"))
    var who = HostId.parse("h1")
    var staged = turn_group(b.state, b.kept, who, UNIX)
    assert_equal(staged.value().group, "web")
    assert_false(staged.value().waits)
    var waits = turn_group(b.state, b.kept, HostId.parse("h2"), UNIX)
    assert_equal(waits.value().group, "web")
    assert_true(waits.value().waits)
    assert_false(Bool(turn_group(b.state, b.kept, HostId.parse("h9"), UNIX)))
    b.state.maintenance_runs[0].window_end_unix = UNIX - 1
    assert_true(Bool(turn_group(b.state, b.kept, HostId.parse("h2"), UNIX)), "h1 is in its turn: the run has not ended")
    b.state.maintenance_runs[0].hosts[0].step = Step.DONE
    assert_false(Bool(turn_group(b.state, b.kept, HostId.parse("h2"), UNIX)))
    assert_false(Bool(turn_group(b.state, b.kept, who, UNIX)))


# Proves: a hold that covers a host (by host, by role or the fleet) leaves it out as held, else an exclusion of it as excluded,
# else none; the role read is the one given. Catches: an exclusion reported as a hold, or a hold of another role read as the host's.
def test_a_package_leaves_out_a_host_it_holds_then_one_it_excludes() raises:
    var b = Basis()
    assert_false(Bool(package_skip(b.state, "h1", "web")))
    b.state.excluded.append(Exclusion("db", "h1", "broken"))
    assert_equal(package_skip(b.state, "h1", "web").value(), Skip.EXCLUDED)
    assert_false(Bool(package_skip(b.state, "h2", "web")))
    b.state.holds.append(HoldMark("web", HoldScope.role("db"), "held", "operator", 0))
    assert_equal(package_skip(b.state, "h1", "web").value(), Skip.EXCLUDED)
    assert_equal(package_skip(b.state, "h1", "db").value(), Skip.HELD)
    b.state.holds.append(HoldMark("web", HoldScope.fleet(), "held", "operator", 0))
    assert_equal(package_skip(b.state, "h1", "web").value(), Skip.HELD)




# Proves: the batch places of a group are the hosts in their turn and the done hosts still baking, of the runs that are not repair
# runs, each host once however many runs hold it, and of that group alone. Catches: a host that holds two places because two runs
# name it, or a repair or another group's host that takes a place.
def test_a_host_holds_one_batch_place_however_many_runs_hold_it() raises:
    var b = Basis()
    scheduled(b, ids("h1", "h2"), "web", linux_only())
    join(b, ids("o1"), "other", linux_only())
    b.state.maintenance_runs[0].hosts[0].step = Step.STAGING
    b.state.maintenance_runs[0].hosts[1].step = Step.DRAINING
    b.state.maintenance_runs[0].hosts[2].step = Step.STAGING
    var second = Run("run-2", "why", "who", UNIX)
    second.hosts.append(waiting("h1", "web", Kind.LINUX))
    second.hosts[0].step = Step.DONE
    second.hosts.append(waiting("h0", "web", Kind.LINUX))
    second.hosts[1].step = Step.DONE
    b.add_run(second^)
    assert_equal(places_of(b.state.maintenance_runs, "web", 0), 2)
    assert_equal(places_of(b.state.maintenance_runs, "web", 1), 3)
    assert_equal(places_of(b.state.maintenance_runs, "other", 1), 1)
    var repair = Run("repair-1", "why", "who", UNIX)
    repair.kinds = _kinds(Kind.REPAIR)
    repair.hosts.append(waiting("h5", "web", Kind.REPAIR))
    repair.hosts[0].step = Step.STAGING
    b.add_run(repair^)
    assert_equal(places_of(b.state.maintenance_runs, "web", 1), 3)


# Proves: each hold is named as the Rust's `Debug` writes its variant and holds compare by what they are. Catches: a hold logged
# under another hold's name.
def test_each_hold_is_named_as_its_variant() raises:
    var names: List[String] = [
        "Quiet",
        "Window",
        "Halted",
        "Backoff",
        "NoFeature",
        "Held",
        "Excluded",
        "GroupChanged",
        "InPackageUpdate",
        "NotLive",
        "Batch",
        "NotNext",
        "Serving",
        "XcodeStore",
        "NoProbe",
        "NoRepair",
        "CordonedForRepair",
    ]
    var holds: List[Hold] = [
        Hold.QUIET,
        Hold.WINDOW,
        Hold.HALTED,
        Hold.BACKOFF,
        Hold.NO_FEATURE,
        Hold.HELD,
        Hold.EXCLUDED,
        Hold.GROUP_CHANGED,
        Hold.IN_PACKAGE_UPDATE,
        Hold.NOT_LIVE,
        Hold.BATCH,
        Hold.NOT_NEXT,
        Hold.SERVING,
        Hold.XCODE_STORE,
        Hold.NO_PROBE,
        Hold.NO_REPAIR,
        Hold.CORDONED_FOR_REPAIR,
    ]
    for i in range(len(holds)):
        assert_equal(String(holds[i]), names[i])
        assert_true(holds[i] == holds[i])
        assert_true(holds[i] != holds[(i + 1) % len(holds)])


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
