# =============================================================================
# test_maintenance_runs_repair.mojo -- the repair run: what it holds and what it cordons (maintenance_runs.mojo).
# =============================================================================
#
# Ports a_repair_run_holds_its_host_from_waiting_and_cordons_it_from_the_order of
# crates/hostkeeper-coordinator/src/maintenance_runs_tests.rs. `is_repair` and `cordons_for_repair` are the fleet's
# (`run_is_repair`, `run_cordons_for_repair` of hostkeeper_coordinator_fleet.bridge, which the marks read), so the test reads them
# from there; `holds_for_repair` is this package's. Not ported: none.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_fleet.bridge import run_cordons_for_repair, run_is_repair

from hostkeeper_coordinator_store.maintenance_runs import Kind, Run, Step

from hostkeeper_coordinator_maintenance.maintenance_runs import holds_for_repair, put_back_undrained
from hostkeeper_coordinator_maintenance.testing import add, run


def _repair(step: Step) -> Run:
    """A repair run of one host, at `step`."""
    var out = run("run-r")
    out.kinds.append(Kind.REPAIR)
    add(out, "host-a", "web", step, 0)
    return out^


# Proves: a run is a repair run only when its kinds are exactly `[repair]`; it holds its host for repair while the host's turn
# waits, is deferred, or has started and not ended, and cordons it only from the order on (staging, refused, draining, putting
# back, halted held for repair), not while it waits or is deferred; neither once the host is done, or put back and done (before
# it drained among them), not when the run was cancelled, not for another host, and never for a run of other kinds whatever its
# host's step. Catches: a cordon that outlives the put back (the host never ordered again), one that starts before the order (a
# daemon that cannot take the repair kept from the update that would teach it the kind), a second repair run stored for a host
# one already waits for, or an ordinary halted maintenance turn read as a repair cordon.
def test_a_repair_run_holds_its_host_from_waiting_and_cordons_it_from_the_order() raises:
    var held: List[Step] = [
        Step.WAITING, Step.DEFERRED, Step.STAGING, Step.DRAINING, Step.PUTTING_BACK, Step.HALTED
    ]
    for i in range(len(held)):
        var step = held[i]
        var r = _repair(step)
        assert_true(run_is_repair(r), step.as_str())
        assert_true(holds_for_repair(r, "host-a"), step.as_str())
        assert_false(holds_for_repair(r, "host-b"), step.as_str())
        var ordered = not (step == Step.WAITING or step == Step.DEFERRED)
        assert_equal(run_cordons_for_repair(r, "host-a"), ordered, step.as_str())
        assert_false(run_cordons_for_repair(r, "host-b"), step.as_str())
    var refused = _repair(Step.STAGING)
    refused.hosts[0].reason = "busy: another turn"
    assert_true(run_cordons_for_repair(refused, "host-a"))
    var early = _repair(Step.STAGING)
    put_back_undrained(early.hosts[0], 70)
    var ended: List[Step] = [Step.DONE, Step.NOT_REACHED, Step.SKIPPED]
    for i in range(len(ended)):
        assert_false(holds_for_repair(_repair(ended[i]), "host-a"), ended[i].as_str())
        assert_false(run_cordons_for_repair(_repair(ended[i]), "host-a"), ended[i].as_str())
    assert_false(holds_for_repair(early, "host-a"))
    assert_false(run_cordons_for_repair(early, "host-a"))
    var cancelled = _repair(Step.HALTED)
    cancelled.cancelled_unix = Optional[UInt64](UInt64(10))
    assert_false(holds_for_repair(cancelled, "host-a"))
    assert_false(run_cordons_for_repair(cancelled, "host-a"))

    var others = List[List[Kind]]()
    others.append(List[Kind]())
    var linux: List[Kind] = [Kind.LINUX]
    var both: List[Kind] = [Kind.LINUX, Kind.REPAIR]
    others.append(linux^)
    others.append(both^)
    for i in range(len(others)):
        var other = run("run-o")
        other.kinds = others[i].copy()
        add(other, "host-a", "web", Step.HALTED, 0)
        assert_false(run_is_repair(other), String(i))
        assert_false(holds_for_repair(other, "host-a"), String(i))
        assert_false(run_cordons_for_repair(other, "host-a"), String(i))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
