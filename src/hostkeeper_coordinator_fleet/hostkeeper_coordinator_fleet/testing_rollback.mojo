# =============================================================================
# testing_rollback.mojo -- builders the rollback tests share.
# =============================================================================
#
# Test support, as testing.mojo is: the definitions, the heartbeats and the fleets of crates/hostkeeper-coordinator/src/
# rollback_tests.rs (`definition`, `def`, `failure`, `good`, `farm`, `release`, `plan_for`, `converged`, `all_at_one`) that the
# tests of the plan (test_rollback.mojo, test_rollback_membership.mojo, test_rollback_override.mojo) read.
# =============================================================================

from hostkeeper_wire import Class, Health, Heartbeat, Outcome, Phase, UpdateResult, Version

from hostkeeper_coordinator_store.ops_state import OpsState, ServiceOps

from hostkeeper_decide.consts import QUIET_START
from hostkeeper_decide.services import ServiceDef, Services
from hostkeeper_decide.desired import Desired
from hostkeeper_decide.ordered import SMap
from hostkeeper_decide.testing import LEGACY, beat, desired, id, native, role, version

from hostkeeper_coordinator_fleet.fleet_state import FleetState
from hostkeeper_coordinator_fleet.reconcile import Change, changes_text, plan

comptime AUTO: StaticString = 'rollback = "automatic"'
comptime NOW = 2000


def definition(extra: String) -> String:
    """`kbf` replaced by a service of daemons, with the definition lines `extra` in its table."""
    return String('[[service]]\nname = "kbf"\n', extra, '\nroles = ["daemon"]\n')


def def_of(extra: String) raises -> ServiceDef:
    return Services.parse(definition(extra)).get(String(LEGACY)).value().copy()


def failure(phase: Optional[Phase], class_: Optional[Class], target: String) raises -> Heartbeat:
    """A heartbeat of a host at 1.0 whose last update to `target` failed as `phase` and `class_` say."""
    var b = beat("1.0")
    var report = UpdateResult(version(target), Outcome.FAILED)
    report.phase = phase
    report.class_ = class_
    b.last_update = Optional[UpdateResult](report^)
    return b^


def good() raises -> ServiceOps:
    """The marks of a service whose last good version is 1.0."""
    var marks = ServiceOps()
    marks.last_good = Optional[Version](version("1.0"))
    return marks^


def started() -> FleetState:
    return FleetState(0, QUIET_START)


def farm(n: Int, failed_count: Int, phase: Optional[Phase], class_: Optional[Class]) raises -> FleetState:
    """`n` daemons at 1.0 that heartbeated at 2000, the first `failed_count` of which failed an update to 2.0 as `phase` and
    `class_` say."""
    var state = started()
    for i in range(n):
        var b = beat("1.0")
        if i < failed_count:
            b = failure(phase, class_, "2.0")
        state.record_in(String(LEGACY), id(String("d", i)), role("daemon"), b^, NOW)
    return state^


def release() -> Tuple[Optional[Phase], Optional[Class]]:
    return (Optional[Phase](Phase.AFTER_COMMIT), Optional[Class](Class.RELEASE))


def planned(
    def_: ServiceDef, want: Desired, marks: ServiceOps, state: FleetState, ops: OpsState, now: Int
) raises -> List[Change]:
    """`plan` over the hosts of `native` for `want` (the testutil `plan` of the Rust tests): each host is a node that lists an
    installer, and the desired version has a release that picks them."""
    var wants = SMap[Desired]()
    wants.put(def_.name, want.copy())
    var seen = state.copy()
    seen.fleet = native(seen.fleet, wants)
    return plan(def_, want, marks, seen, ops, now)


def picked(mut state: FleetState, versions: List[String], service: String = String(LEGACY)) raises:
    """Gives the hosts `state` knows a release of `service` at each of `versions`, as a rig that kept those releases does."""
    for i in range(len(versions)):
        var wants = SMap[Desired]()
        wants.put(service.copy(), desired(versions[i], 0, 0))
        state.fleet = native(state.fleet, wants)


def plan_for(def_: ServiceDef, marks: ServiceOps, state: FleetState) raises -> String:
    """What the plan says for `def_` at 2000 when 2.0 is wanted."""
    return changes_text(planned(def_, desired("2.0", 0, 0), marks, state, OpsState(), NOW))


def plan_one(def_: ServiceDef, marks: ServiceOps, state: FleetState) raises -> String:
    return changes_text(planned(def_, desired("1.0", 0, 0), marks, state, OpsState(), NOW))


comptime ROLLED_BACK: StaticString = "MarkBad(2.0); RollBackTo(1.0)"


def converged(beats: List[Heartbeat]) raises -> FleetState:
    var state = started()
    for i in range(len(beats)):
        state.record_in(String(LEGACY), id(String("d", i + 1)), role("daemon"), beats[i].copy(), NOW)
    return state^


def all_at_one() raises -> List[Heartbeat]:
    var out = List[Heartbeat]()
    for _ in range(6):
        out.append(beat("1.0"))
    return out^


