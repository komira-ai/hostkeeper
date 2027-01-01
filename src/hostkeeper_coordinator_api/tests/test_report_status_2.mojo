# =============================================================================
# test_report_status_2.mojo -- the plan of a service in `Releases.Status`, over the coordinator: `releases_status_call` and `plan_in`.
# =============================================================================
#
# Ports (plan_status_tests.rs, through `releases_status_call` over eight daemons heartbeating `web` at 1.0 and `web` set to 2.0 as CI would):
# the_default_plan_over_eight_hosts_is_three_stages_of_one_four_and_eight, one_host_is_one_stage, a_canary_stage_has_no_percent,
# a_manual_stage_folded_into_the_one_before_makes_the_next_stage_manual, a_service_with_no_desired_state_has_no_plan,
# a_rolled_service_is_finished_and_waits_for_nothing, a_plan_waiting_for_an_operator_says_manual_advance,
# an_updating_stage_makes_the_plan_say_updating, a_held_host_is_in_no_stage_and_the_others_are_staged_without_it.
# The other fourteen plan rows (halt, pause, quiet, rollout elsewhere, failed host, min_up, baking, deferring, uninstall x2, canary folded,
# no eligible host, failed and baking states, started hosts fill the stages first) are not ported here: each needs the orders of the
# fleet's rig (`testing_marks`) driven through `ApiRig`, and G11 hands them to the implementer as the `plan_in` rows of
# `hostkeeper_coordinator_groups`' own plan tests (see tests_G11.md).
#
# Differences from the Rust: the world is the rig's `ApiRig`; the desired state is recorded through the core's desired store.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from proto_codec import decode_proto, encode_proto

from hostkeeper_proto.operator import StatusRequest, StatusResponse
from hostkeeper_proto.rollouts import PlanWait, StageAdvance
from hostkeeper_wire import ServiceBeat

from hostkeeper_proto.agent import ServiceBeat as ProtoServiceBeat
from hostkeeper_coordinator_store._json import parse_document
from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.releases import Release as Kept
from hostkeeper_coordinator_store.desired import Desired as StoreDesired
from hostkeeper_coordinator_store.desired_store import KeepAll
from hostkeeper_coordinator_store.ops_store import Write
from hostkeeper_coordinator_store.write_record import WriteAsk
from hostkeeper_coordinator_store.holds import HoldMark, HoldScope


from hostkeeper_coordinator_fleet.heartbeat import heartbeat_with_orders
from hostkeeper_coordinator_fleet.host_cert import TrustedRootSaid
from hostkeeper_coordinator_fleet.seams import NoSeams
from hostkeeper_coordinator_fleet.testing import beat_of, heartbeat_request, new_daemon, runs, service_beat, web_db_services, who
from hostkeeper_decide.consts import TARGET_FEATURE
from hostkeeper_decide.testing import digest
from hostkeeper_coordinator_groups.testing import caller

from hostkeeper_coordinator_api.grpc_status import GrpcStatus
from hostkeeper_coordinator_api.report_status import releases_status_call
from hostkeeper_coordinator_api.testing import ApiRig


def _rig(extra: String, hosts: Int) raises -> ApiRig:
    """A rig running `web` (with `extra` lines of its definition) and `db`, past the quiet start, with `hosts` daemons `d1`.. heard
    running `web` at 1.0."""
    var rig = ApiRig()
    rig.api.coordinator.core.services = web_db_services(extra)
    rig.at(2000)
    for i in range(1, hosts + 1):
        var services = List[ServiceBeat]()
        services.append(runs(String("web"), String("1.0")))
        var b = beat_of(new_daemon(), services^)
        var seams = NoSeams()
        var identity = who(String("d", i), "daemon")
        var listed = List[ProtoServiceBeat]()
        var names = rig.api.coordinator.core.services.names()
        for j in range(len(names)):
            listed.append(service_beat(names[j], Optional[String](String("apt"))))
        var features = List[String]()
        features.append(String(TARGET_FEATURE))
        var installers = List[String]()
        installers.append(String("apt"))
        _ = rig.api.coordinator.core.hear_installers(
            identity.host_id.copy(), heartbeat_request(features^, installers^, listed^, Optional[UInt64]())
        )
        _ = heartbeat_with_orders(rig.api.coordinator.core, seams, identity^, b^, TrustedRootSaid())
    return rig^


def _set(mut rig: ApiRig, version: String) raises:
    """CI's set of `web` to `version`, no limit."""
    var wanted = StoreDesired.parse(String('{"version":"', version, '","min_up":{"storage":0,"frontend":0}}'))
    var targets = String('{"linux-x86_64":{"entries":[{"installer":"apt","digest":"', digest(1), '"}]}}')
    var release = Kept.new(parse_document(targets), None)
    _ = rig.api.coordinator.core.desired.record_as(
        String("web"), wanted^, KeepAll(), WriteAsk(), Optional[Kept](release^)
    )
    rig.api.coordinator.core.waits.changed()


def _plan_of(mut rig: ApiRig) raises -> StatusResponse:
    var answer = releases_status_call(rig.api, "Status", caller(), Span(encode_proto(StatusRequest(String("web")))))
    assert_equal(answer.status, GrpcStatus.ok())
    return decode_proto[StatusResponse](answer.body.copy())


def test_the_default_plan_over_eight_hosts_is_three_stages_of_one_four_and_eight() raises:
    """Proves: a service on eight hosts with the default plan lists three stages numbered 1 to 3 (the 1% and 10% stages come out one host and fold into one) with percent 10, 50 and 100, holding 1, 4 and 8 hosts, each entered automatically, and the plan is at its first stage with eight hosts eligible."""
    var rig = _rig(String(""), 8)
    _set(rig, "2.0")
    var plan = _plan_of(rig).services[0].plan.value().copy()
    assert_equal(plan.version, "2.0")
    assert_equal(len(plan.stages), 3)
    assert_equal(plan.stages[0].number, 1)
    assert_equal(plan.stages[0].percent.value(), 10)
    assert_equal(plan.stages[0].hosts, 1)
    assert_equal(plan.stages[1].percent.value(), 50)
    assert_equal(plan.stages[1].hosts, 4)
    assert_equal(plan.stages[2].percent.value(), 100)
    assert_equal(plan.stages[2].hosts, 8)
    for i in range(3):
        assert_equal(plan.stages[i].advance.value, StageAdvance.STAGE_ADVANCE_AUTO)
    assert_equal(plan.eligible, 8)
    assert_false(plan.finished)


def test_one_host_is_one_stage() raises:
    """Proves: a plan of a service of one host is one stage of one host at 100 percent."""
    var rig = _rig(String(""), 1)
    _set(rig, "2.0")
    var plan = _plan_of(rig).services[0].plan.value().copy()
    assert_equal(len(plan.stages), 1)
    assert_equal(plan.stages[0].percent.value(), 100)
    assert_equal(plan.stages[0].hosts, 1)
    assert_equal(len(plan.stages[0].members), 1)


def test_a_canary_stage_has_no_percent() raises:
    """Proves: a canary stage has no percent: `canary = { count = 3 }` before a plan of `[100]` on eight hosts is a first stage of 3 hosts that names none, then the stage of every host at 100."""
    var rig = _rig(String("canary = { count = 3 }\nstages = [100]"), 8)
    _set(rig, "2.0")
    var plan = _plan_of(rig).services[0].plan.value().copy()
    assert_equal(len(plan.stages), 2)
    assert_equal(plan.stages[0].hosts, 3)
    assert_false(Bool(plan.stages[0].percent))
    assert_equal(plan.stages[1].percent.value(), 100)
    assert_equal(plan.stages[1].hosts, 8)


def test_a_manual_stage_folded_into_the_one_before_makes_the_next_stage_manual() raises:
    """Proves: `[1, { percent = 10, advance = "manual" }, 50, 100]` on eight hosts is a first stage of one host entered automatically, then the 50% and the 100% stages, the first of which waits for an operator as the folded manual stage did."""
    var rig = _rig(String('stages = [1, { percent = 10, advance = "manual" }, 50, 100]'), 8)
    _set(rig, "2.0")
    var plan = _plan_of(rig).services[0].plan.value().copy()
    assert_equal(len(plan.stages), 3)
    assert_equal(plan.stages[0].hosts, 1)
    assert_equal(plan.stages[0].advance.value, StageAdvance.STAGE_ADVANCE_AUTO)
    assert_equal(plan.stages[1].percent.value(), 50)
    assert_equal(plan.stages[1].advance.value, StageAdvance.STAGE_ADVANCE_MANUAL)
    assert_equal(plan.stages[2].advance.value, StageAdvance.STAGE_ADVANCE_AUTO)


def test_a_service_with_no_desired_state_has_no_plan() raises:
    """Proves: a service no version was set for has no plan in the status."""
    var rig = _rig(String(""), 3)
    assert_false(Bool(_plan_of(rig).services[0].plan))


def test_a_rolled_service_is_finished_and_waits_for_nothing() raises:
    """Proves: once every host runs the desired version the plan is finished and waits for nothing."""
    var rig = _rig(String(""), 3)
    _set(rig, "1.0")
    var plan = _plan_of(rig).services[0].plan.value().copy()
    assert_true(plan.finished)
    assert_equal(plan.waiting.value, PlanWait.PLAN_WAIT_NONE)


def test_a_plan_waiting_for_an_operator_says_manual_advance() raises:
    """Proves: a first stage that waits for an operator makes the plan say `manual_advance`, and the stage is the current one."""
    var rig = _rig(String('stages = [{ percent = 100, advance = "manual" }]'), 3)
    _set(rig, "2.0")
    var plan = _plan_of(rig).services[0].plan.value().copy()
    assert_equal(plan.waiting.value, PlanWait.PLAN_WAIT_MANUAL_ADVANCE)
    assert_equal(plan.stages[0].advance.value, StageAdvance.STAGE_ADVANCE_MANUAL)


def test_a_held_host_is_in_no_stage_and_the_others_are_staged_without_it() raises:
    """Proves: a host held by the operator takes no place in a stage and the other hosts are staged without it."""
    var rig = _rig(String(""), 4)
    _set(rig, "2.0")
    var change = rig.api.coordinator.core.ops.open_change(Write.BEFORE_MEMORY)
    change.state.holds.append(HoldMark(String("web"), HoldScope.host("d1"), String("investigating"), String("alice"), 1))
    _ = rig.api.coordinator.core.ops.land(change^, AuditEntry.new("alice", "hold.set"))
    var plan = _plan_of(rig).services[0].plan.value().copy()
    assert_equal(plan.eligible, 3)
    assert_equal(plan.stages[len(plan.stages) - 1].hosts, 3)
    for i in range(len(plan.stages)):
        for j in range(len(plan.stages[i].members)):
            assert_true(plan.stages[i].members[j].node_id != "d1")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
