# =============================================================================
# test_halt.mojo -- the raising, the clear, the lift and the scope of a halt.
# =============================================================================
#
# The port of the behaviour the Rust halt tests (state_safety_halt_tests.rs, halt_race_tests.rs, halt_absent_tests.rs and
# group_local_halt_tests.rs) assert of crates/.../halt.rs: the Rust tests run a coordinator (a rig of heartbeats answered through
# `heartbeat_native`), so each test here is the Rust test of the same behaviour less its replies: `note` is what the coordinator
# does to a heartbeat before it decides, and the state of the ops store, the audit and the fake backend are read directly.
#
#   - ported as `test_<rust_name>`: the_origin_of_a_halt_is_its_reason (state_safety_halt_tests.rs).
#   - ported as a state-level test of the same behaviour, under a descriptive name: halt_race_tests.rs (a clear that got there
#     first, a halt another host raised first, a halt raised while the state was replaced), halt_absent_tests.rs (a host that
#     reports the service absent clears the halt it raised, and no other), state_safety_halt_tests.rs (a halt that could not be
#     written stands in memory; the end of an acknowledgement that could not be written holds the host),
#     group_local_halt_tests.rs (the halts of two groups are two). The rig versions are test_halt_race_rig.mojo's,
#     test_halt_absent.mojo's and, for the operator's clear, the groups package's test_halt_race_clears.mojo and
#     test_group_halt_scope.mojo.
#   - not ported, the replies of the decision (decide's tests hold them): the `ServiceReply` and `Hosts.Get` assertions of those
#     files; the operator calls are the groups package's (operator_calls.mojo, operate.mojo).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire import Health, HostId, LocalHalt, Outcome, Phase, Token, UpdateResult, Version

from hostkeeper_coordinator_store.audit import Named
from hostkeeper_coordinator_store.fake import Fake
from hostkeeper_coordinator_store.halts import Halt, HaltAck, HaltOrigin
from hostkeeper_coordinator_store.host_groups import GroupName
from hostkeeper_coordinator_store.ops_state import OpsState, ServiceOps
from hostkeeper_coordinator_store.ops_store import OpsStore, ops_on_fake

from hostkeeper_decide.decide_types import Decision, Gate
from hostkeeper_decide.desired import Desired
from hostkeeper_decide.fleet import Fleet
from hostkeeper_decide.ordered import SMap
from hostkeeper_decide.testing import HostSpec, LEGACY, beat, desired, fleet, id, kbf_services, native, version

from hostkeeper_coordinator_fleet.halt import (
    ARTIFACT_CHANGED,
    GroupTarget,
    HaltRefused,
    clear_if_absent,
    decide,
    end_ack,
    generations,
    lift_by_ci,
    lift_by_setter,
    note,
    origin_of_report,
    raise_by_operator,
    raise_by_operator_in,
    reported,
    standing_halt,
    stops,
    Lifted,
)
from hostkeeper_coordinator_fleet.testing_halts import (
    daemon_node,
    halting,
    web_holds,
    web_says,
    web_services,
)

comptime WEB: StaticString = "web"
comptime NOW = 1000


def _raised(fake: Fake, node: String, target: String, reason: String) raises -> OpsStore[Fake]:
    """A store over `fake` in which `node` has raised a halt of `web` at `target` for `reason`."""
    var ops = ops_on_fake(fake, OpsState())
    var services = web_services()
    var heard = web_says("1.0", Optional[UpdateResult](halting(target, reason)), Health.HEALTHY)
    _ = note(ops, services, Optional[String](), id(node), heard, daemon_node(NOW), NOW)
    return ops^


def _halt_of(ops: OpsStore[Fake]) -> Optional[Halt]:
    return ops.state().halt_in(Optional[GroupName](), String(WEB))


# Proves: a halt's origin is the updater when its report's reason is one the updater raises itself, and a hook's for any
# other reason and for none.
# Catches: a halt of a hook's check read as the updater's (CI's set of another version would lift it) or the reverse.
def test_the_origin_of_a_halt_is_its_reason() raises:
    """The origin of a halt is its reason."""
    assert_true(origin_of_report(Optional[UpdateResult](halting("2.0", String(ARTIFACT_CHANGED)))) == HaltOrigin.UPDATER)
    assert_true(origin_of_report(Optional[UpdateResult](halting("2.0", "check_a"))) == HaltOrigin.HOOK)
    assert_true(origin_of_report(Optional[UpdateResult](halting("2.0", ""))) == HaltOrigin.HOOK)
    assert_true(origin_of_report(Optional[UpdateResult]()) == HaltOrigin.HOOK)


# Proves: only a failed update in the `halt` phase is a halt; its check is the reason, `unspecified` when it has none, and it
# names the host and the target.
# Catches: a failure of another phase raised as a halt, or a halt with no reason that names no check.
def test_a_halt_is_a_failure_in_the_halt_phase() raises:
    """A halt is a failure in the halt phase."""
    var node = id("d1")
    assert_false(Bool(reported(Optional[UpdateResult](), node)))
    var done = UpdateResult(version("2.0"), Outcome.SUCCEEDED)
    assert_false(Bool(reported(Optional[UpdateResult](done.copy()), node)))
    var other = UpdateResult(version("2.0"), Outcome.FAILED)
    other.phase = Optional[Phase](Phase.BEFORE_COMMIT)
    assert_false(Bool(reported(Optional[UpdateResult](other^), node)))
    var plain = reported(Optional[UpdateResult](halting("2.0", "")), node).value().copy()
    assert_equal(plain.check, "unspecified")
    assert_equal(plain.node_id, "d1")
    assert_equal(plain.target, version("2.0"))
    var named = reported(Optional[UpdateResult](halting("2.0", "disk_full")), node).value().copy()
    assert_equal(named.check, "disk_full")


# Proves: a heartbeat that reports a halt raises it before the host is decided, naming the host, the check and the target,
# with one `halt` audit line by the coordinator, in memory and in the backend.
# Catches: a halt that is not kept, kept under another host, or kept with no audit line.
def test_a_halting_report_raises_the_halt_and_is_audited() raises:
    """A halting report raises the halt and is audited."""
    var fake = Fake()
    var ops = _raised(fake, "d1", "2.0", "disk_full")
    var halt = _halt_of(ops).value().copy()
    assert_equal(halt.node_id, "d1")
    assert_equal(halt.check, "disk_full")
    assert_equal(halt.target, version("2.0"))
    assert_equal(len(fake.audit()), 1)
    assert_equal(fake.audit()[0].action, "halt")
    assert_equal(fake.audit()[0].by, "coordinator")
    assert_equal(fake.audit()[0].detail.node_id.value(), "d1")
    assert_equal(fake.audit()[0].detail.reason.value(), "disk_full")
    assert_true(Bool(fake.ops().halt_in(Optional[GroupName](), String(WEB))))


# Proves: a second host's report while a halt stands is kept once with the halt, as a `halt_report` line; the same report
# again, and the halt's own report again, write nothing.
# Catches: a report kept twice, the halt's own report kept as a second one, or a report that is lost (the clear could not
# acknowledge it, and the host would raise the halt again).
def test_a_second_hosts_report_is_kept_beside_the_halt_once() raises:
    """A second host's report is kept beside the halt once."""
    var fake = Fake()
    var ops = _raised(fake, "d1", "2.0", "disk_full")
    var services = web_services()
    var heard = web_says("1.0", Optional[UpdateResult](halting("2.0", "disk_full")), Health.HEALTHY)
    _ = note(ops, services, Optional[String](), id("d2"), heard, daemon_node(NOW), NOW)
    _ = note(ops, services, Optional[String](), id("d2"), heard, daemon_node(NOW), NOW)
    _ = note(ops, services, Optional[String](), id("d1"), heard, daemon_node(NOW), NOW)
    var seen = ops.state().halt_seen_in(Optional[GroupName](), String(WEB))
    assert_equal(len(seen), 1)
    assert_equal(seen[0].node_id, "d2")
    assert_equal(len(fake.audit()), 2)
    assert_equal(fake.audit()[1].action, "halt_report")


# Proves: a report an operator's clear acknowledged raises nothing, and a different report from the same host ends the
# acknowledgement with a `halt_ack_ended` line, after which the halt is raised.
# Catches: a halt raised again by the report a clear just cleared, and an acknowledgement that outlives the report it was for.
def test_an_acknowledged_report_is_not_raised_again_and_a_new_one_ends_the_acknowledgement() raises:
    """An acknowledged report is not raised again; a new one ends the acknowledgement."""
    var fake = Fake()
    var state = OpsState()
    var marks = ServiceOps()
    var said = halting("2.0", "disk_full")
    marks.halt_acked.append(HaltAck(String("d1"), version("2.0"), Optional[UpdateResult](said.copy())))
    _ = state.services.insert(String(WEB), marks^)
    var ops = ops_on_fake(fake, state^)
    var services = web_services()
    var heard = web_says("1.0", Optional[UpdateResult](said.copy()), Health.HEALTHY)
    var noted = note(ops, services, Optional[String](), id("d1"), heard, daemon_node(NOW), NOW)
    assert_equal(len(noted.held), 0)
    assert_false(Bool(_halt_of(ops)))
    assert_equal(len(fake.audit()), 0)
    var other = web_says("1.0", Optional[UpdateResult](halting("3.0", "disk_full")), Health.HEALTHY)
    _ = note(ops, services, Optional[String](), id("d1"), other, daemon_node(NOW), NOW)
    assert_equal(len(ops.state().halt_acked_in(Optional[GroupName](), String(WEB))), 0)
    assert_equal(_halt_of(ops).value().target, version("3.0"))
    assert_equal(fake.audit()[0].action, "halt_ack_ended")
    assert_equal(fake.audit()[1].action, "halt")


# Proves: when the end of an acknowledgement cannot be written the acknowledgement stands and the heartbeat is answered with
# the service held: the host is ordered nothing of it.
# Catches: an order given while an acknowledgement that should have ended still swallows the host's new failure.
def test_an_acknowledgement_that_cannot_be_ended_holds_the_host() raises:
    """An acknowledgement that cannot be ended holds the host."""
    var fake = Fake()
    var state = OpsState()
    var marks = ServiceOps()
    marks.halt_acked.append(HaltAck(String("d1"), version("2.0"), Optional[UpdateResult](halting("2.0", "disk_full"))))
    _ = state.services.insert(String(WEB), marks^)
    var ops = ops_on_fake(fake, state^)
    var services = web_services()
    fake.fail()
    var heard = web_says("1.0", Optional[UpdateResult](), Health.HEALTHY)
    var noted = note(ops, services, Optional[String](), id("d1"), heard, daemon_node(NOW), NOW)
    assert_equal(len(noted.held), 1)
    assert_equal(noted.held[0], "web")
    assert_equal(len(ops.state().halt_acked_in(Optional[GroupName](), String(WEB))), 1)
    assert_true(
        not end_ack(ops, Optional[GroupName](), String(WEB), id("d1"), Optional[Halt]())
    )


# Proves: an acknowledgement of another host, or one for the very halt reported, is not ended and writes nothing.
# Catches: an acknowledgement of another host ended by this host's heartbeat.
def test_an_acknowledgement_of_another_host_or_of_the_same_report_stands() raises:
    """An acknowledgement of another host or of the same report stands."""
    var fake = Fake()
    var state = OpsState()
    var marks = ServiceOps()
    var said = halting("2.0", "disk_full")
    marks.halt_acked.append(HaltAck(String("d2"), version("2.0"), Optional[UpdateResult](said.copy())))
    marks.halt_acked.append(HaltAck(String("d1"), version("2.0"), Optional[UpdateResult](said.copy())))
    _ = state.services.insert(String(WEB), marks^)
    var ops = ops_on_fake(fake, state^)
    var same = reported(Optional[UpdateResult](said.copy()), id("d1"))
    assert_true(end_ack(ops, Optional[GroupName](), String(WEB), id("d1"), same))
    assert_equal(len(ops.state().halt_acked_in(Optional[GroupName](), String(WEB))), 2)
    assert_equal(fake.commits(), 0)


# Proves: a halt that could not be written stands in memory (it still stops the service) and not in the backend.
# Catches: a halt that is dropped when its write fails, so that the service goes on updating over a failure no version
# repairs.
def test_a_halt_that_could_not_be_written_stands_in_memory() raises:
    """A halt that could not be written stands in memory."""
    var fake = Fake()
    var ops = ops_on_fake(fake, OpsState())
    fake.fail()
    var services = web_services()
    var heard = web_says("1.0", Optional[UpdateResult](halting("2.0", "disk_full")), Health.HEALTHY)
    _ = note(ops, services, Optional[String](), id("d1"), heard, daemon_node(NOW), NOW)
    assert_true(Bool(_halt_of(ops)))
    assert_false(Bool(fake.ops().halt_in(Optional[GroupName](), String(WEB))))


# Proves: a host whose update of the service runs, a service no definition names, and a host the service does not count
# raise nothing.
# Catches: a halt raised from the `last_update` of the update before the one that runs, for an unknown service, or for a host
# of a role the service leaves out.
def test_an_updating_host_an_unknown_service_and_an_uncounted_host_raise_nothing() raises:
    """An updating host, an unknown service and an uncounted host raise nothing."""
    var fake = Fake()
    var ops = ops_on_fake(fake, OpsState())
    var services = web_services()
    var heard = web_says("1.0", Optional[UpdateResult](halting("2.0", "disk_full")), Health.HEALTHY)
    heard.services.value()[0].updating = Optional[Version](version("2.0"))
    _ = note(ops, services, Optional[String](), id("d1"), heard, daemon_node(NOW), NOW)
    assert_false(Bool(_halt_of(ops)))
    var elsewhere = web_says("1.0", Optional[UpdateResult](halting("2.0", "disk_full")), Health.HEALTHY)
    elsewhere.services.value()[0].name = "other"
    _ = note(ops, services, Optional[String](), id("d1"), elsewhere, daemon_node(NOW), NOW)
    assert_false(Bool(ops.state().halt_in(Optional[GroupName](), String("other"))))
    var storage = web_says("1.0", Optional[UpdateResult](halting("2.0", "disk_full")), Health.HEALTHY)
    var node = daemon_node(NOW)
    node.role = "storage"
    _ = note(ops, services, Optional[String](), id("d1"), storage, node, NOW)
    assert_false(Bool(_halt_of(ops)))
    assert_equal(fake.commits(), 0)


# Proves: the legacy service's own facts (the top of the heartbeat) raise a halt of it as a listed service's do.
# Catches: a halt in the top-level facts that is not read.
def test_the_legacy_services_top_level_facts_raise_a_halt() raises:
    """The legacy service's top-level facts raise a halt."""
    var fake = Fake()
    var ops = ops_on_fake(fake, OpsState())
    var services = web_services()
    var top = beat("1.0")
    top.last_update = Optional[UpdateResult](halting("2.0", "disk_full"))
    var noted = note(ops, services, Optional[String](String(WEB)), id("d1"), top, daemon_node(NOW), NOW)
    assert_equal(len(noted.cleared), 0)
    assert_equal(_halt_of(ops).value().node_id, "d1")


# Proves: a host that reports a halt and the service absent in one heartbeat gets the halt cleared at once, as a
# `clear_halt` by the coordinator whose reason says the host reports the service absent; the clear acknowledges the report
# so the next heartbeat does not raise it again.
# Catches: a halt of a service nothing is installed of that stays until an operator clears it, and one raised again at the
# next heartbeat.
def test_a_host_that_reports_the_service_absent_clears_the_halt_it_raised() raises:
    """A host that reports the service absent clears the halt it raised."""
    var fake = Fake()
    var ops = ops_on_fake(fake, OpsState())
    var services = web_services()
    var heard = web_says("1.0", Optional[UpdateResult](halting("2.0", "disk_full")), Health.ABSENT)
    var noted = note(ops, services, Optional[String](), id("d1"), heard, daemon_node(NOW), NOW)
    assert_equal(len(noted.cleared), 1)
    assert_equal(noted.cleared[0], "web")
    assert_false(Bool(_halt_of(ops)))
    assert_equal(fake.audit()[1].action, "clear_halt")
    assert_equal(
        fake.audit()[1].detail.reason.value(),
        "the host that raised it reports the service absent: nothing is left installed to protect",
    )
    var again = note(ops, services, Optional[String](), id("d1"), heard, daemon_node(NOW), NOW)
    assert_equal(len(again.cleared), 0)
    assert_false(Bool(_halt_of(ops)))


# Proves: the halt of an absent service is not cleared for a halt another host raised, one of an operator, one another host
# reported too, or one of a later try than the first; and with no halt it answers false.
# Catches: a halt cleared by a host that did not raise it (another host may still run the service), or a failing check that
# clears and retries at every heartbeat.
def test_an_absent_host_clears_only_the_halt_it_alone_raised_on_its_first_try() raises:
    """An absent host clears only the halt it alone raised on its first try."""
    var fake = Fake()
    var ops = _raised(fake, "d1", "2.0", "disk_full")
    assert_false(clear_if_absent(ops, Optional[GroupName](), String(WEB), id("d2")))
    assert_true(Bool(_halt_of(ops)))
    var services = web_services()
    var heard = web_says("1.0", Optional[UpdateResult](halting("2.0", "disk_full")), Health.HEALTHY)
    _ = note(ops, services, Optional[String](), id("d2"), heard, daemon_node(NOW), NOW)
    assert_false(clear_if_absent(ops, Optional[GroupName](), String(WEB), id("d1")))
    assert_true(Bool(_halt_of(ops)))
    var by_operator = ops_on_fake(Fake(), OpsState())
    _ = raise_by_operator(by_operator, String(WEB), version("2.0"), Named(String("alice")), String("hold"))
    assert_false(clear_if_absent(by_operator, Optional[GroupName](), String(WEB), id("d1")))
    var retried = UpdateResult(version("2.0"), Outcome.FAILED)
    retried.phase = Optional[Phase](Phase.HALT)
    retried.order_try = Optional[UInt64](2)
    var later = ops_on_fake(Fake(), OpsState())
    _ = note(later, services, Optional[String](), id("d1"), web_says("1.0", Optional[UpdateResult](retried^), Health.HEALTHY), daemon_node(NOW), NOW)
    assert_false(clear_if_absent(later, Optional[GroupName](), String(WEB), id("d1")))
    assert_true(Bool(_halt_of(later)))
    assert_false(clear_if_absent(ops_on_fake(Fake(), OpsState()), Optional[GroupName](), String(WEB), id("d1")))


# Proves: a clear of an absent service's halt that cannot be written leaves the halt standing.
# Catches: a halt dropped in memory while the file still holds it.
def test_a_clear_that_cannot_be_written_leaves_the_halt_standing() raises:
    """A clear that cannot be written leaves the halt standing."""
    var fake = Fake()
    var ops = _raised(fake, "d1", "2.0", "disk_full")
    fake.fail()
    assert_false(clear_if_absent(ops, Optional[GroupName](), String(WEB), id("d1")))
    assert_true(Bool(_halt_of(ops)))


# Proves: an operator's halt names no host, the check `operator` and the desired version; it is audited `halt` under the
# operator's name with the reason; a second halt of the same service is refused as already standing and writes nothing.
# Catches: an operator's halt that a host's report could lift, or a second halt that replaces the first.
def test_an_operator_raises_a_halt_once() raises:
    """An operator raises a halt once."""
    var fake = Fake()
    var ops = ops_on_fake(fake, OpsState())
    var entry = raise_by_operator(ops, String(WEB), version("2.0"), Named(String("alice")), String("hold the rollout"))
    assert_equal(entry.by, "alice")
    assert_equal(entry.reason.value(), "hold the rollout")
    var halt = _halt_of(ops).value().copy()
    assert_equal(halt.node_id, "")
    assert_equal(halt.check, "operator")
    assert_true(halt.origin == HaltOrigin.OPERATOR)
    var refused = False
    var refusal = String()
    var later = version("3.0")
    try:
        _ = raise_by_operator(ops, String(WEB), later, Named(String("alice")), String("again"))
    except why:
        refused = why.already
        refusal = String(why)
    assert_true(refused)
    assert_equal(refusal, "a halt stands already")
    assert_equal(_halt_of(ops).value().target, version("2.0"))
    assert_equal(len(fake.audit()), 1)


# Proves: an operator's halt that cannot be written is refused with the store's error and the halt stands in memory.
# Catches: a halt answered as raised though nothing was written, or one that does not stop the service.
def test_an_operators_halt_that_cannot_be_written_is_refused_and_stands_in_memory() raises:
    """An operator's halt that cannot be written is refused and stands in memory."""
    var fake = Fake()
    var ops = ops_on_fake(fake, OpsState())
    fake.fail()
    var store_error = False
    var refusal = String()
    var target = version("2.0")
    try:
        _ = raise_by_operator(ops, String(WEB), target, Named(String("alice")), String("hold"))
    except why:
        store_error = Bool(why.store) and not why.already
        refusal = String(why)
    assert_true(store_error)
    assert_true(String("the fake refuses this commit") in refusal)
    assert_true(Bool(_halt_of(ops)))


# Proves: a halt of a package in host groups is raised in each group named, at that group's version, one `halt` entry for
# each group naming it; a group already halted is left as it is, and when every group is halted the answer is `already`.
# Catches: a halt that holds one group's hosts at another group's version, an entry that does not name its group, or a
# second halt that replaces a group's.
def test_a_halt_in_groups_is_raised_in_each_group_at_its_own_version() raises:
    """A halt in groups is raised in each group at its own version."""
    var fake = Fake()
    var ops = ops_on_fake(fake, OpsState())
    var targets = List[GroupTarget]()
    targets.append(GroupTarget(GroupName(_checked="alpha"), version("2.0")))
    targets.append(GroupTarget(GroupName(_checked="beta"), version("3.0")))
    var made = raise_by_operator_in(ops, String(WEB), targets, Named(String("alice")), String("hold"))
    assert_equal(len(made), 2)
    assert_equal(made[0].host_group.value(), "alpha")
    assert_equal(made[1].host_group.value(), "beta")
    assert_equal(ops.state().halt_in(Optional[GroupName](GroupName(_checked="alpha")), String(WEB)).value().target, version("2.0"))
    assert_equal(ops.state().halt_in(Optional[GroupName](GroupName(_checked="beta")), String(WEB)).value().target, version("3.0"))
    var one = List[GroupTarget]()
    one.append(GroupTarget(GroupName(_checked="alpha"), version("4.0")))
    one.append(GroupTarget(GroupName(_checked="gamma"), version("4.0")))
    var more = raise_by_operator_in(ops, String(WEB), one, Named(String("alice")), String("hold"))
    assert_equal(len(more), 1)
    assert_equal(more[0].host_group.value(), "gamma")
    assert_equal(ops.state().halt_in(Optional[GroupName](GroupName(_checked="alpha")), String(WEB)).value().target, version("2.0"))
    var refused = False
    try:
        _ = raise_by_operator_in(ops, String(WEB), one, Named(String("alice")), String("hold"))
    except why:
        refused = why.already
    assert_true(refused)
    fake.fail()
    var store_error = False
    var fresh = List[GroupTarget]()
    fresh.append(GroupTarget(GroupName(_checked="delta"), version("5.0")))
    try:
        _ = raise_by_operator_in(ops, String(WEB), fresh, Named(String("alice")), String("hold"))
    except why:
        store_error = Bool(why.store)
    assert_true(store_error)


# Proves: CI's set of another version lifts the halt the updater raised: audited `lift_halt` by CI naming the version and
# the workflow, the report acknowledged, the generation counted; it does not lift the halt of the version itself, a hook's
# halt, an operator's halt, or one that has a hook's report kept with it; and no halt answers `NOTHING`.
# Catches: a hook's halt lifted by a CI write (the failure no release repairs would be ordered again), or the updater's halt
# of the version itself lifted by the set that raised it.
def test_ci_lifts_only_the_halt_the_updater_raised_at_another_version() raises:
    """CI lifts only the halt the updater raised at another version."""
    var fake = Fake()
    var ops = _raised(fake, "d1", "2.0", String(ARTIFACT_CHANGED))
    assert_true(lift_by_ci(ops, String(WEB), version("2.0"), String("release")) == Lifted.NOTHING)
    assert_true(Bool(_halt_of(ops)))
    assert_true(lift_by_ci(ops, String(WEB), version("3.0"), String("release")) == Lifted.LIFTED)
    assert_false(Bool(_halt_of(ops)))
    assert_equal(fake.audit()[1].action, "lift_halt")
    assert_equal(fake.audit()[1].by, "ci")
    assert_equal(fake.audit()[1].detail.reason.value(), "3.0 set by release")
    assert_equal(ops.state().halt_generation_in(Optional[GroupName](), String(WEB)), UInt64(1))
    assert_equal(len(ops.state().halt_acked_in(Optional[GroupName](), String(WEB))), 1)
    assert_true(lift_by_ci(ops, String(WEB), version("4.0"), String("release")) == Lifted.NOTHING)
    var hook = _raised(Fake(), "d1", "2.0", "disk_full")
    assert_true(lift_by_ci(hook, String(WEB), version("3.0"), String("release")) == Lifted.NOTHING)
    var mixed = _raised(Fake(), "d1", "2.0", String(ARTIFACT_CHANGED))
    _ = note(mixed, web_services(), Optional[String](), id("d2"), web_says("1.0", Optional[UpdateResult](halting("2.0", "disk_full")), Health.HEALTHY), daemon_node(NOW), NOW)
    assert_true(lift_by_ci(mixed, String(WEB), version("3.0"), String("release")) == Lifted.NOTHING)
    var operator = ops_on_fake(Fake(), OpsState())
    _ = raise_by_operator(operator, String(WEB), version("2.0"), Named(String("alice")), String("hold"))
    assert_true(lift_by_ci(operator, String(WEB), version("3.0"), String("release")) == Lifted.NOTHING)


# Proves: a lift whose write fails raises the store's error and the halt stands.
# Catches: a halt lifted in memory that the file still holds.
def test_a_lift_that_cannot_be_written_leaves_the_halt() raises:
    """A lift that cannot be written leaves the halt."""
    var fake = Fake()
    var ops = _raised(fake, "d1", "2.0", String(ARTIFACT_CHANGED))
    fake.fail()
    var failed = False
    try:
        _ = lift_by_setter(ops, Optional[GroupName](), String(WEB), version("3.0"), Named(String("ci")), String("release"))
    except _:
        failed = True
    assert_true(failed)
    assert_true(Bool(_halt_of(ops)))


# Proves: a halt stops an update plan only while every host is held at the desired version: it does for a version the halt
# was raised for and not for another; no halt stops nothing.
# Catches: a plan that goes on past a halt of its own version, or one stopped for a version the halt narrowed away from.
def test_a_halt_stops_a_plan_only_at_the_version_it_holds_every_host() raises:
    """A halt stops a plan only at the version it holds every host."""
    var fake = Fake()
    var ops = _raised(fake, "d1", "2.0", "disk_full")
    var marks = ops.marks(String(WEB))
    assert_true(stops(marks, version("2.0")))
    assert_false(stops(marks, version("3.0")))
    assert_false(stops(ServiceOps(), version("2.0")))
    assert_true(Bool(standing_halt(ops.state(), Optional[GroupName](), String(WEB))))


def _kbf_fleet(running: String) raises -> Fleet:
    """A fleet of one daemon, `d1`, of the legacy service `kbf` running `running`, over `native`."""
    var hosts = List[HostSpec]()
    hosts.append(HostSpec("d1", "daemon", beat(running)))
    var wants = SMap[Desired]()
    wants.put(String(LEGACY), desired("2.0", 0, 0))
    return native(fleet(NOW, hosts^), wants)


# Proves: the decision for a host a standing halt holds is the closed gate `HALTED`, read off the ops store under its lock; a
# host that holds a halt of its own is `HALTED_HERE`, and `STALE_HALT_HERE` when the generation it holds is above the one
# the ops store issued; with no halt the rules decide and order the update.
# Catches: a decision that does not read the store's halt (a halted service ordered), or reads the generation of another
# service.
def test_the_decision_reads_the_halt_and_the_generation_off_the_store() raises:
    """The decision reads the halt and the generation off the store."""
    var services = kbf_services()
    var wants = SMap[Desired]()
    wants.put(String(LEGACY), desired("2.0", 0, 0))
    var f = _kbf_fleet("1.0")
    var fake = Fake()
    var ops = ops_on_fake(fake, OpsState())
    var free = decide(ops, services, wants, String(LEGACY), f, id("d1"), NOW)
    assert_true(free.kind == Decision.UPDATE)
    var top = beat("1.0")
    top.last_update = Optional[UpdateResult](halting("2.0", "disk_full"))
    var kbf_node = daemon_node(NOW)
    kbf_node.announced.put(String(LEGACY), Health.HEALTHY)
    _ = note(ops, services, Optional[String](String(LEGACY)), id("d2"), top, kbf_node^, NOW)
    var held = decide(ops, services, wants, String(LEGACY), f, id("d1"), NOW)
    assert_true(held.kind == Decision.GATE)
    assert_true(held.closed == Gate.HALTED)
    var own_hosts = List[HostSpec]()
    var own = beat("1.0")
    own.local_halt = Optional[LocalHalt](LocalHalt(Optional[Token](), UInt64(3), Optional[UInt64]()))
    own_hosts.append(HostSpec("d1", "daemon", own^))
    var mine = native(fleet(NOW, own_hosts^), wants)
    var quiet = ops_on_fake(Fake(), OpsState())
    assert_true(decide(quiet, services, wants, String(LEGACY), mine, id("d1"), NOW).closed == Gate.STALE_HALT_HERE)
    var state = OpsState()
    var marks = ServiceOps()
    marks.halt_generation = 3
    _ = state.services.insert(String(LEGACY), marks^)
    var issued = ops_on_fake(Fake(), state^)
    assert_true(decide(issued, services, wants, String(LEGACY), mine, id("d1"), NOW).closed == Gate.HALTED_HERE)


# Proves: the generations told are those of the defined services an operator cleared a halt of, and a service with no clear
# is not named.
# Catches: a generation of a service no longer defined told to an agent (it refuses an answer with more than it reads), or a
# zero told for a service never cleared.
def test_the_generations_told_are_those_of_the_defined_services_cleared() raises:
    """The generations told are those of the defined services cleared."""
    var state = OpsState()
    var web = ServiceOps()
    web.halt_generation = 4
    _ = state.services.insert(String(WEB), web^)
    var gone = ServiceOps()
    gone.halt_generation = 9
    _ = state.services.insert(String("gone"), gone^)
    var ops = ops_on_fake(Fake(), state^)
    var told = generations(ops, web_services())
    assert_equal(len(told), 1)
    assert_equal(told.get(String(WEB)).value(), UInt64(4))
    var plain = generations(ops_on_fake(Fake(), OpsState()), web_services())
    assert_equal(len(plain), 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
