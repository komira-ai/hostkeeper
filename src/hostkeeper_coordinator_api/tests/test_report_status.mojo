# =============================================================================
# test_report_status.mojo -- the status and the convergence as `hostkeeper.operator.v1` says them, over values built directly.
# =============================================================================
#
# Ports (crates/hostkeeper-coordinator/src/grpc/tests/report.rs, `report/plan.rs`, `report/halt_force_command.rs`; no coordinator, no
# socket): status_lists_every_service_in_name_order_with_the_top_level_facts, status_with_nothing_dropped_has_no_facts_and_no_audit,
# status_filter_keeps_only_the_named_service, status_filter_naming_no_service_answers_none,
# service_without_desired_or_marks_leaves_them_unset, service_counts_pass_through_and_saturate_at_the_largest_uint32,
# desired_state_carries_version_limits_and_digest, desired_state_without_digest_or_limits_leaves_them_empty,
# role_limits_iter_lists_roles_in_name_order, convergence_maps_each_state_by_name, convergence_carries_desired_halt_hosts_and_roles,
# service_with_an_ops_entry_and_no_force_has_default_marks, ops_entry_of_another_service_gives_no_marks,
# standing_force_is_named_in_the_convergence, service_marks_carry_halts_acks_versions_and_generations,
# standing_halt_without_a_report_has_none, host_not_among_the_members_is_present_with_its_own_facts,
# member_host_carries_its_membership_and_excluded_reason, member_without_a_reason_has_no_excluded_reason,
# host_lists_only_the_holds_of_its_service_that_cover_it, the_service_plan_is_carried_to_the_status,
# a_host_view_carries_the_stage_of_the_plan_that_takes_it, a_legacy_halt_names_the_force_to_the_desired_version,
# a_group_halt_names_the_group_and_its_desired_version, no_desired_version_and_cleared_halts_name_no_command,
# an_operators_halt_names_no_command_and_an_empty_word_is_quoted, the_command_is_quoted_for_a_shell_and_its_request_decodes_to_the_host.
# The rows of report.rs that map one enum (every_membership..., every_rollout_hold..., every_commit_state..., every_outcome_phase...) are
# in test_report_enums, those of one host's beat in test_report_host (installed_version_is_unset_only_when_the_service_is_absent,
# a_stopped_service_keeps_its_installed_version_and_is_unhealthy, bare_heartbeat_maps_to_a_bare_service_beat,
# full_heartbeat_maps_every_fact_into_the_service_beat; the same rows through `status` are `a_service_host_*` here).
#
# Differences from the Rust: the Rust test of the shell decode of the command's request reads it through the proto descriptor pool;
# here the JSON is read by komira's proto3 JSON decoder into a `ForceRequest`. The `Status` and `ServiceStatus` of `status_types` are built with
# their minimal constructors (`Status(commit)`, `ServiceStatus(convergence)`) and then filled field by field. Proto messages have no
# equality, so each test reads the fields the Rust test compares.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from proto_codec import decode_json

from hostkeeper_proto.agent import Health as ProtoHealth
from hostkeeper_proto.agent import Outcome as ProtoOutcome
from hostkeeper_proto.entry import Actor
from hostkeeper_proto.operator import ConvergenceState, DesiredState, ForceRequest, GateReason, StatusResponse
from hostkeeper_proto.operator import Membership as ProtoMembership
from hostkeeper_proto.operator import ServiceHost as ProtoServiceHost
from hostkeeper_proto.operator import ServiceStatus as ProtoServiceStatus
from hostkeeper_proto.rollouts import LiveRollout, PlanHost, PlanHostState, PlanStage, PlanWait, RolloutPlan, StageAdvance
from hostkeeper_wire import Health, Heartbeat, Outcome, Token, UpdateResult, Version
from hostkeeper_wire.wire_report import PackageDigest

from hostkeeper_decide.decide_types import Why
from hostkeeper_decide.desired import Desired, RoleLimits
from hostkeeper_decide.testing import beat, version

from hostkeeper_coordinator_fleet.converge_types import Convergence, HaltNote, HostCounts, RoleCounts, State
from hostkeeper_coordinator_fleet.membership import Member, Membership

from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.force import ForceRecord, ForceTargets
from hostkeeper_coordinator_store.groups_marks import GroupMarks
from hostkeeper_coordinator_store.halts import FailureAck, Halt, HaltAck, HaltOrigin
from hostkeeper_coordinator_store.holds import HoldMark, HoldScope
from hostkeeper_coordinator_store.host_groups import GroupName
from hostkeeper_coordinator_store.ops_state import OpsState, ServiceOps
from hostkeeper_coordinator_store.ordered import OrderedMap
from hostkeeper_coordinator_store.registry import Digest

from hostkeeper_coordinator_api.report_status import convergence, shell_word, status
from hostkeeper_coordinator_api.status_types import (
    AgentStatus,
    GroupStatus,
    HostStatus,
    ServiceHostStatus,
    ServiceStatus,
    Status,
)

comptime COMMIT: StaticString = "c0ffee"


def _conv(state: State) -> Convergence:
    return Convergence(False, state, String(COMMIT))


def _svc_host(node: String, role: String, var b: Heartbeat) -> ServiceHostStatus:
    return ServiceHostStatus(
        HostStatus(node.copy(), AgentStatus(String("hostkeeper-agent"), None), role.copy(), True, True, False, 0, b^),
        None,
        False,
        None,
    )


def _one_host(var host: ServiceHostStatus) -> List[ServiceHostStatus]:
    var out = List[ServiceHostStatus]()
    out.append(host^)
    return out^


def _svc(var hosts: List[ServiceHostStatus]) -> ServiceStatus:
    var out = ServiceStatus(_conv(State.CONVERGED))
    out.hosts = hosts^
    return out^


def _status_of(var one: ServiceStatus, var ops: OpsState) -> Status:
    """A status of the one service `web`."""
    var out = Status(String(COMMIT))
    out.per_service.put(String("web"), one^)
    out.ops = ops^
    return out^


def _mapped(var one: ServiceStatus, var ops: OpsState) raises -> ProtoServiceStatus:
    """The one service `web` of a status, mapped."""
    var out = status(_status_of(one^, ops^), String())
    assert_equal(len(out.services), 1)
    return out.services[0].copy()


def _mapped_host(var host: ServiceHostStatus, var members: List[Member], var ops: OpsState) raises -> ProtoServiceHost:
    """The one host of the service `web`, mapped, with `members` the service does not count."""
    var one = _svc(_one_host(host^))
    one.members = members^
    var out = _mapped(one^, ops^)
    assert_equal(len(out.hosts), 1)
    return out.hosts[0].copy()


def _plain_host(var b: Heartbeat) raises -> ProtoServiceHost:
    return _mapped_host(_svc_host("d1", "storage", b^), List[Member](), OpsState())


def _ops_with(name: String, var marks: ServiceOps) -> OpsState:
    var ops = OpsState()
    _ = ops.services.insert(name, marks^)
    return ops^


def _full_update() raises -> UpdateResult:
    var out = UpdateResult(version("3.0"), Outcome.FAILED)
    out.reason = Token.parse("drain_bound")
    return out^


def _halt(node: String, check: String, target: String) raises -> Halt:
    return Halt(node.copy(), check.copy(), version(target), None, HaltOrigin.HOOK)


def _desired_at(v: String) raises -> ServiceStatus:
    var one = _svc(List[ServiceHostStatus]())
    one.desired = Optional[Desired](Desired(version(v), RoleLimits(), RoleLimits()))
    return one^


def _member(node: String, state: Int) -> PlanHost:
    return PlanHost(node.copy(), String("storage"), PlanHostState(state), False)


def _two_stage_plan() -> RolloutPlan:
    """A plan of two stages: stage 1 takes `d0`, stage 2 takes `d1` and `d2`."""
    var first = List[PlanHost]()
    first.append(_member("d0", PlanHostState.PLAN_HOST_STATE_DONE))
    var second = List[PlanHost]()
    second.append(_member("d1", PlanHostState.PLAN_HOST_STATE_WAITING))
    second.append(_member("d2", PlanHostState.PLAN_HOST_STATE_WAITING))
    var stages = List[PlanStage]()
    stages.append(PlanStage(1, Optional[UInt32](34), 1, StageAdvance(StageAdvance.STAGE_ADVANCE_AUTO), first^))
    stages.append(PlanStage(2, Optional[UInt32](100), 3, StageAdvance(StageAdvance.STAGE_ADVANCE_MANUAL), second^))
    return RolloutPlan(
        String("2.0"),
        stages^,
        1,
        3,
        PlanWait(PlanWait.PLAN_WAIT_MANUAL_ADVANCE),
        False,
        None,
        None,
        False,
        List[String](),
        String(),
        List[LiveRollout](),
        None,
    )


def test_status_lists_every_service_in_name_order_with_the_top_level_facts() raises:
    """Proves: an empty filter lists every service in name order, and the status-wide facts (quiet, the services dropped, the facts dropped by name, the audit ring as entries by the operator) pass through."""
    var entry = AuditEntry.new(String("alice"), String("hold"))
    entry.seq = 4
    entry.service = Optional[String](String("web"))
    entry.node_id = Optional[String](String("d1"))
    entry.reason = Optional[String](String("freeze"))
    var ops = OpsState()
    ops.audit.append(entry^)
    var s = Status(String(COMMIT))
    s.per_service.put(String("zeta"), _svc(List[ServiceHostStatus]()))
    s.per_service.put(String("alpha"), _svc(List[ServiceHostStatus]()))
    s.ops = ops^
    s.quiet = True
    s.services_dropped = 7
    s.extras_dropped.put(String("step"), 2)
    s.extras_dropped.put(String("commit"), 1)

    var out = status(s, String())

    assert_equal(len(out.services), 2)
    assert_equal(out.services[0].service, "alpha")
    assert_equal(out.services[1].service, "zeta")
    assert_true(out.quiet)
    assert_equal(out.services_dropped, 7)
    assert_equal(len(out.facts_dropped), 2)
    assert_equal(out.facts_dropped["step"], 2)
    assert_equal(out.facts_dropped["commit"], 1)
    assert_equal(len(out.audit), 1)
    assert_equal(out.audit[0].seq, 4)
    assert_equal(out.audit[0].by.value, Actor.ACTOR_OPERATOR)
    assert_equal(out.audit[0].action, "hold")
    assert_equal(out.audit[0].service.value(), "web")
    assert_equal(out.audit[0].node_id.value(), "d1")
    assert_equal(out.audit[0].reason.value(), "freeze")
    assert_false(Bool(out.audit[0].at_unix))
    assert_equal(out.audit[0].by_name.value(), "alice")
    assert_false(Bool(out.audit[0].host_group))
    assert_false(Bool(out.audit[0].api_token))


def test_status_with_nothing_dropped_has_no_facts_and_no_audit() raises:
    """Proves: a coordinator with nothing dropped, no service and no audit answers the empty status: no service, not quiet, no facts, no entries."""
    var out = status(Status(String(COMMIT)), String())
    assert_equal(len(out.services), 0)
    assert_false(out.quiet)
    assert_equal(out.services_dropped, 0)
    assert_equal(len(out.facts_dropped), 0)
    assert_equal(len(out.audit), 0)


def test_status_filter_keeps_only_the_named_service() raises:
    """Proves: a filter that names a service answers that service alone."""
    var s = Status(String(COMMIT))
    s.per_service.put(String("alpha"), _svc(List[ServiceHostStatus]()))
    s.per_service.put(String("zeta"), _svc(List[ServiceHostStatus]()))
    var out = status(s, String("zeta"))
    assert_equal(len(out.services), 1)
    assert_equal(out.services[0].service, "zeta")


def test_status_filter_naming_no_service_answers_none() raises:
    """Proves: a filter that names no service the coordinator manages answers no service, not a refusal."""
    var s = Status(String(COMMIT))
    s.per_service.put(String("alpha"), _svc(List[ServiceHostStatus]()))
    assert_equal(len(status(s, String("nope")).services), 0)


def test_service_without_desired_or_marks_leaves_them_unset() raises:
    """Proves: a service with no desired state, no ops entry and no hosts has none of those in the answer, and its convergence has no force and no write record."""
    var out = _mapped(_svc(List[ServiceHostStatus]()), OpsState())
    assert_equal(out.service, "web")
    assert_false(Bool(out.desired))
    assert_false(Bool(out.marks))
    assert_equal(len(out.hosts), 0)
    var c = out.convergence.value().copy()
    assert_false(Bool(c.force))
    assert_false(Bool(c.record))


def test_service_counts_pass_through_and_saturate_at_the_largest_uint32() raises:
    """Proves: a service's counts pass through and a count above the largest uint32 is the largest uint32."""
    var one = _svc(List[ServiceHostStatus]())
    one.up = 9223372036854775807
    one.slots_held = 7
    var out = _mapped(one^, OpsState())
    assert_equal(out.up, 4294967295)
    assert_equal(out.slots_held, 7)


def test_desired_state_carries_version_limits_and_digest() raises:
    """Proves: the desired state keeps its version, the limits per role (the default maximum updating of every role, the minimum up named) and the package digest, and no release index."""
    var one = _svc(List[ServiceHostStatus]())
    var min_up = RoleLimits()
    min_up.set(String("storage"), 3)
    min_up.set(String("frontend"), 2)
    var want = Desired(version("3.0"), RoleLimits.max_updating_default(), min_up^)
    want.release_digest = PackageDigest.parse(String("a") * 64)
    one.desired = Optional[Desired](want^)

    var desired = _mapped(one^, OpsState()).desired.value().copy()

    assert_equal(desired.version, "3.0")
    assert_equal(len(desired.max_updating), 4)
    assert_equal(desired.max_updating["frontend"], 1)
    assert_equal(desired.max_updating["storage"], 1)
    assert_equal(desired.max_updating["daemon"], 2)
    assert_equal(desired.max_updating["mac-daemon"], 2)
    assert_equal(len(desired.min_up), 2)
    assert_equal(desired.min_up["storage"], 3)
    assert_equal(desired.min_up["frontend"], 2)
    assert_equal(desired.package_digest.value(), String("a") * 64)
    assert_false(Bool(desired.release_index_digest))


def test_desired_state_without_digest_or_limits_leaves_them_empty() raises:
    """Proves: a desired state with no digest and no limits has no package digest and empty maps."""
    var desired = _mapped(_desired_at("3.0"), OpsState()).desired.value().copy()
    assert_equal(desired.version, "3.0")
    assert_equal(len(desired.max_updating), 0)
    assert_equal(len(desired.min_up), 0)
    assert_false(Bool(desired.package_digest))
    assert_false(Bool(desired.release_index_digest))


def test_role_limits_iter_lists_roles_in_name_order() raises:
    """Proves: the role limits list their roles in name order with their numbers."""
    var limits = RoleLimits()
    limits.set(String("storage"), 3)
    limits.set(String("frontend"), 2)
    var roles = limits.roles()
    assert_equal(len(roles), 2)
    assert_equal(roles[0], "frontend")
    assert_equal(limits.get(roles[0]).value(), 2)
    assert_equal(roles[1], "storage")
    assert_equal(limits.get(roles[1]).value(), 3)


def test_convergence_maps_each_state_by_name() raises:
    """Proves: each convergence state maps to its own proto state, and a bare convergence has no desired version, halt, hosts, force or write record and names the coordinator's commit."""
    var states = List[State]()
    states.append(State.CONVERGED)
    states.append(State.BLOCKED)
    states.append(State.HALTED)
    states.append(State.IN_PROGRESS)
    var wants = List[Int]()
    wants.append(ConvergenceState.CONVERGENCE_STATE_CONVERGED)
    wants.append(ConvergenceState.CONVERGENCE_STATE_BLOCKED)
    wants.append(ConvergenceState.CONVERGENCE_STATE_HALTED)
    wants.append(ConvergenceState.CONVERGENCE_STATE_IN_PROGRESS)
    for i in range(len(states)):
        var got = convergence(_conv(states[i]))
        assert_equal(got.state.value, wants[i])
        assert_equal(got.coordinator_commit, COMMIT)
        assert_false(Bool(got.desired))
        assert_false(got.quiet)
        assert_equal(len(got.roles), 0)
        assert_false(Bool(got.halt))
        assert_false(Bool(got.hosts))
        assert_false(Bool(got.record))
        assert_false(Bool(got.force))
        assert_equal(len(got.in_repair), 0)
        assert_equal(len(got.installer_dropped), 0)


def test_convergence_carries_desired_halt_hosts_and_roles() raises:
    """Proves: a convergence with a desired version, a halt, host counts and role counts carries each into its proto field, the pinned count has no source and stays 0, a count past the largest uint32 saturates, and the halt has no report and no command without a desired version."""
    var c = _conv(State.HALTED)
    c.desired = Optional[Version](version("3.0"))
    c.quiet = True
    c.roles.append(RoleCounts(String("storage"), 4, 3, 2, 1))
    c.roles.append(RoleCounts(String("frontend"), 9223372036854775807, 0, 0, 0))
    c.halt = Optional[HaltNote](HaltNote(String("d1"), String("disk_full"), version("3.0")))
    c.hosts = Optional[HostCounts](HostCounts(1, 2, 3, 4, 9223372036854775807))

    var got = convergence(c)

    assert_equal(got.desired.value(), "3.0")
    assert_true(got.quiet)
    assert_equal(got.state.value, ConvergenceState.CONVERGENCE_STATE_HALTED)
    assert_equal(len(got.roles), 2)
    assert_equal(got.roles[0].role, "storage")
    assert_equal(got.roles[0].at_desired, 4)
    assert_equal(got.roles[0].updating, 3)
    assert_equal(got.roles[0].failed, 2)
    assert_equal(got.roles[0].down, 1)
    assert_equal(got.roles[0].pinned, 0)
    assert_equal(got.roles[1].role, "frontend")
    assert_equal(got.roles[1].at_desired, 4294967295)
    var halt = got.halt.value().copy()
    assert_equal(halt.node_id, "d1")
    assert_equal(halt.check, "disk_full")
    assert_equal(halt.target, "3.0")
    assert_false(Bool(halt.report))
    assert_equal(halt.force_command, "")
    var hosts = got.hosts.value().copy()
    assert_equal(hosts.picked, 0)
    assert_equal(hosts.no_target, 0)
    assert_equal(hosts.no_build_for_host, 0)
    assert_equal(hosts.installer_dropped, 0)
    assert_equal(hosts.missing, 1)
    assert_equal(hosts.absent, 2)
    assert_equal(hosts.excluded, 3)
    assert_equal(hosts.unmanaged, 4)
    assert_equal(hosts.deferred, 4294967295)
    assert_equal(got.coordinator_commit, COMMIT)
    assert_false(Bool(got.record))
    assert_false(Bool(got.force))
    assert_equal(len(got.in_repair), 0)


def test_service_with_an_ops_entry_and_no_force_has_default_marks() raises:
    """Proves: an ops entry for the service with no force gives empty marks and no force on the convergence."""
    var out = _mapped(_svc(List[ServiceHostStatus]()), _ops_with("web", ServiceOps()))
    var marks = out.marks.value().copy()
    assert_false(Bool(marks.halt))
    assert_equal(len(marks.halt_acked), 0)
    assert_equal(len(marks.halt_seen), 0)
    assert_equal(marks.halt_generation, 0)
    assert_false(Bool(marks.last_good))
    assert_equal(len(marks.bad), 0)
    assert_equal(len(marks.bad_by_force), 0)
    assert_equal(len(marks.failure_acked), 0)
    assert_equal(marks.force_generation, 0)
    assert_false(Bool(out.convergence.value().force))


def test_ops_entry_of_another_service_gives_no_marks() raises:
    """Proves: an ops entry of another service gives this one no marks."""
    var out = _mapped(_svc(List[ServiceHostStatus]()), _ops_with("other", ServiceOps()))
    assert_false(Bool(out.marks))


def test_standing_force_is_named_in_the_convergence() raises:
    """Proves: a standing force is put into the convergence of its service with version, generation and reason, and its generation is in the marks."""
    var marks = ServiceOps()
    marks.force = Optional[ForceRecord](
        ForceRecord(
            version("2.9"),
            5,
            String("rollback"),
            String("alice"),
            Digest.parse(String("b") * 64),
            None,
            0,
            ForceTargets.fleet(),
            False,
            List[String](),
        )
    )
    marks.force_generation = 5

    var out = _mapped(_svc(List[ServiceHostStatus]()), _ops_with("web", marks^))

    var force = out.convergence.value().force.value().copy()
    assert_equal(force.version, "2.9")
    assert_equal(force.generation, 5)
    assert_equal(force.reason, "rollback")
    assert_equal(out.marks.value().force_generation, 5)


def test_service_marks_carry_halts_acks_versions_and_generations() raises:
    """Proves: every mark of the ops state passes into the service's marks: a halt with its report, an acknowledgement with the report's reason as its check (empty with no reason, none with no report), the halts seen, the generations, the last good version, the bad versions and the failures acknowledged."""
    var marks = ServiceOps()
    var halt = Halt(String("d1"), String("disk_full"), version("3.0"), Optional[UpdateResult](_full_update()), HaltOrigin.UPDATER)
    marks.halt = Optional[Halt](halt^)
    var bad_disk = UpdateResult(version("2.5"), Outcome.SUCCEEDED)
    bad_disk.reason = Token.parse("bad_disk")
    marks.halt_acked.append(HaltAck(String("d2"), version("2.5"), Optional[UpdateResult](bad_disk^)))
    marks.halt_acked.append(HaltAck(String("d3"), version("2.5"), Optional[UpdateResult](UpdateResult(version("2.5"), Outcome.SUCCEEDED))))
    marks.halt_acked.append(HaltAck(String("d4"), version("2.5"), None))
    var seen_it = UpdateResult(version("2.5"), Outcome.SUCCEEDED)
    seen_it.reason = Token.parse("seen_it")
    marks.halt_seen.append(HaltAck(String("d5"), version("2.6"), Optional[UpdateResult](seen_it^)))
    marks.halt_generation = 9
    marks.last_good = Optional[Version](version("2.0"))
    marks.bad.append(version("2.7"))
    marks.bad.append(version("2.8"))
    marks.failure_acked.append(FailureAck(String("d6"), _full_update()))
    marks.force_generation = 3
    marks.bad_by_force.append(version("2.9"))

    var out = _mapped(_svc(List[ServiceHostStatus]()), _ops_with("web", marks^)).marks.value().copy()

    var h = out.halt.value().copy()
    assert_equal(h.node_id, "d1")
    assert_equal(h.check, "disk_full")
    assert_equal(h.target, "3.0")
    assert_equal(h.report.value().target, "3.0")
    assert_equal(h.report.value().outcome.value, ProtoOutcome.OUTCOME_FAILED)
    assert_equal(h.report.value().reason, "drain_bound")
    assert_equal(h.force_command, "")
    assert_equal(len(out.halt_acked), 3)
    assert_equal(out.halt_acked[0].node_id, "d2")
    assert_equal(out.halt_acked[0].check, "bad_disk")
    assert_equal(out.halt_acked[0].target, "2.5")
    assert_equal(out.halt_acked[0].report.value().reason, "bad_disk")
    assert_equal(out.halt_acked[1].node_id, "d3")
    assert_equal(out.halt_acked[1].check, "")
    assert_equal(out.halt_acked[1].report.value().reason, "")
    assert_equal(out.halt_acked[2].node_id, "d4")
    assert_equal(out.halt_acked[2].check, "")
    assert_false(Bool(out.halt_acked[2].report))
    assert_equal(len(out.halt_seen), 1)
    assert_equal(out.halt_seen[0].node_id, "d5")
    assert_equal(out.halt_seen[0].check, "seen_it")
    assert_equal(out.halt_seen[0].target, "2.6")
    assert_equal(out.halt_seen[0].report.value().target, "2.5")
    assert_equal(out.halt_generation, 9)
    assert_equal(out.last_good.value(), "2.0")
    assert_equal(len(out.bad), 2)
    assert_equal(out.bad[0], "2.7")
    assert_equal(out.bad[1], "2.8")
    assert_equal(len(out.bad_by_force), 1)
    assert_equal(out.bad_by_force[0], "2.9")
    assert_equal(len(out.failure_acked), 1)
    assert_equal(out.failure_acked[0].node_id, "d6")
    assert_equal(out.failure_acked[0].report.value().reason, "drain_bound")
    assert_equal(out.force_generation, 3)


def test_standing_halt_without_a_report_has_none() raises:
    """Proves: a standing halt that carries no report maps with no report."""
    var marks = ServiceOps()
    marks.halt = Optional[Halt](Halt(String("d1"), String("disk_full"), version("3.0"), None, HaltOrigin.HOOK))
    var halt = _mapped(_svc(List[ServiceHostStatus]()), _ops_with("web", marks^)).marks.value().halt.value().copy()
    assert_equal(halt.node_id, "d1")
    assert_equal(halt.check, "disk_full")
    assert_equal(halt.target, "3.0")
    assert_false(Bool(halt.report))
    assert_equal(halt.force_command, "")


def test_host_not_among_the_members_is_present_with_its_own_facts() raises:
    """Proves: a host not named among the members is present, and the host's role, liveness, slot and the service's own version pass through; a host that is not live has its service's health Silent in the view while the raw copy of its last heartbeat keeps the health it reported."""
    var h = _svc_host("d1", "storage", beat("2.0"))
    h.host.live = False
    h.host.up = True
    h.host.holds_slot = True
    var others = List[Member]()
    others.append(Member(String("d9"), String("storage"), Membership.DOWN, Optional[String](String("not mine"))))

    var out = _mapped_host(h^, others^, OpsState())

    assert_equal(out.node_id, "d1")
    assert_equal(out.role, "storage")
    assert_false(out.live)
    assert_false(Bool(out.excluded_reason))
    var view = out.view.value().copy()
    assert_equal(view.service, "web")
    assert_true(view.up)
    assert_true(view.holds_slot)
    assert_equal(view.gate_reason.value, GateReason.GATE_REASON_NONE)
    assert_equal(view.membership.value, ProtoMembership.MEMBERSHIP_PRESENT)
    assert_equal(len(view.holds), 0)
    assert_equal(view.installed_version.value(), "2.0")
    assert_equal(view.health.value, ProtoHealth.HEALTH_SILENT)
    assert_equal(out.beat.value().health.value, ProtoHealth.HEALTH_HEALTHY)
    assert_false(Bool(view.last_update))
    assert_false(Bool(view.excluded_reason))


def test_member_host_carries_its_membership_and_excluded_reason() raises:
    """Proves: a member of the service names its membership and its reason on both the host and its view."""
    var members = List[Member]()
    members.append(Member(String("d1"), String("storage"), Membership.EXCLUDED, Optional[String](String("maintenance"))))
    var out = _mapped_host(_svc_host("d1", "storage", beat("2.0")), members^, OpsState())
    assert_equal(out.excluded_reason.value(), "maintenance")
    var view = out.view.value().copy()
    assert_equal(view.membership.value, ProtoMembership.MEMBERSHIP_EXCLUDED)
    assert_equal(view.excluded_reason.value(), "maintenance")


def test_member_without_a_reason_has_no_excluded_reason() raises:
    """Proves: a member with no reason has no excluded reason on the host or on its view."""
    var members = List[Member]()
    members.append(Member(String("d1"), String("storage"), Membership.MISSING, None))
    var out = _mapped_host(_svc_host("d1", "storage", beat("2.0")), members^, OpsState())
    assert_false(Bool(out.excluded_reason))
    assert_false(Bool(out.view.value().excluded_reason))


def test_host_lists_only_the_holds_of_its_service_that_cover_it() raises:
    """Proves: only the holds of this service that cover the host (by node, by role or the whole fleet) are listed, in the order the ops state keeps them, each with its scope, service, reason, by and time."""
    var ops = OpsState()
    ops.holds.append(HoldMark(String("web"), HoldScope.host("d1"), String("freeze"), String("alice"), 11))
    ops.holds.append(HoldMark(String("other"), HoldScope.host("d1"), String("freeze"), String("alice"), 11))
    ops.holds.append(HoldMark(String("web"), HoldScope.host("d2"), String("freeze"), String("alice"), 11))
    ops.holds.append(HoldMark(String("web"), HoldScope.role("storage"), String("freeze"), String("alice"), 11))
    ops.holds.append(HoldMark(String("web"), HoldScope.role("frontend"), String("freeze"), String("alice"), 11))
    ops.holds.append(HoldMark(String("web"), HoldScope.fleet(), String("freeze"), String("alice"), 11))

    var holds = _mapped_host(_svc_host("d1", "storage", beat("2.0")), List[Member](), ops^).view.value().holds.copy()

    assert_equal(len(holds), 3)
    assert_equal(holds[0].scope.value().host.value(), "d1")
    assert_equal(holds[1].scope.value().role.value(), "storage")
    assert_true(Bool(holds[2].scope.value().fleet))
    for i in range(3):
        assert_equal(holds[i].service, "web")
        assert_equal(holds[i].reason, "freeze")
        assert_equal(holds[i].set_by, "alice")
        assert_equal(holds[i].set_unix, 11)


def test_a_service_host_is_installed_unset_only_when_absent_and_a_stopped_one_is_unhealthy() raises:
    """Proves: through `status`, an unhealthy host has its running version installed and the health unhealthy in the view and the beat, an absent one has no installed version whatever the heartbeat's version says, and its beat keeps the version."""
    var unhealthy = beat("0.3.226")
    unhealthy.health = Health.UNHEALTHY
    var out = _plain_host(unhealthy^)
    assert_equal(out.view.value().installed_version.value(), "0.3.226")
    assert_equal(out.view.value().health.value, ProtoHealth.HEALTH_UNHEALTHY)
    assert_equal(out.beat.value().version, "0.3.226")
    var absent = beat("2.0")
    absent.health = Health.ABSENT
    var gone = _plain_host(absent^)
    assert_false(Bool(gone.view.value().installed_version))
    assert_equal(gone.view.value().health.value, ProtoHealth.HEALTH_ABSENT)
    assert_equal(gone.beat.value().health.value, ProtoHealth.HEALTH_ABSENT)
    assert_equal(gone.beat.value().version, "2.0")


def test_the_service_plan_is_carried_to_the_status() raises:
    """Proves: the service's plan passes through to the status as the coordinator made it, and a service with no plan has none."""
    var one = _svc(_one_host(_svc_host("d1", "storage", beat("2.0"))))
    one.plan = Optional[RolloutPlan](_two_stage_plan())
    var out = _mapped(one^, OpsState())
    var plan = out.plan.value().copy()
    assert_equal(plan.version, "2.0")
    assert_equal(len(plan.stages), 2)
    assert_equal(plan.stages[0].number, 1)
    assert_equal(plan.stages[0].percent.value(), 34)
    assert_equal(plan.stages[0].hosts, 1)
    assert_equal(plan.stages[0].advance.value, StageAdvance.STAGE_ADVANCE_AUTO)
    assert_equal(plan.stages[0].members[0].node_id, "d0")
    assert_equal(plan.stages[0].members[0].state.value, PlanHostState.PLAN_HOST_STATE_DONE)
    assert_equal(plan.stages[1].number, 2)
    assert_equal(plan.stages[1].hosts, 3)
    assert_equal(plan.stages[1].advance.value, StageAdvance.STAGE_ADVANCE_MANUAL)
    assert_equal(len(plan.stages[1].members), 2)
    assert_equal(plan.current, 1)
    assert_equal(plan.eligible, 3)
    assert_equal(plan.waiting.value, PlanWait.PLAN_WAIT_MANUAL_ADVANCE)

    var bare = _mapped(_svc(_one_host(_svc_host("d1", "storage", beat("2.0")))), OpsState())
    assert_false(Bool(bare.plan))


def test_a_host_view_carries_the_stage_of_the_plan_that_takes_it() raises:
    """Proves: a host's view has the number of the stage of the service's plan that lists it, a host the plan lists in no stage has none, and a service with no plan gives none."""
    var hosts = List[ServiceHostStatus]()
    hosts.append(_svc_host("d0", "storage", beat("2.0")))
    hosts.append(_svc_host("d1", "storage", beat("1.0")))
    hosts.append(_svc_host("d9", "storage", beat("1.0")))
    var one = _svc(hosts^)
    one.plan = Optional[RolloutPlan](_two_stage_plan())

    var out = _mapped(one^, OpsState())

    assert_equal(len(out.hosts), 3)
    assert_equal(out.hosts[0].node_id, "d0")
    assert_equal(out.hosts[0].view.value().stage.value(), 1)
    assert_equal(out.hosts[1].node_id, "d1")
    assert_equal(out.hosts[1].view.value().stage.value(), 2)
    assert_equal(out.hosts[2].node_id, "d9")
    assert_false(Bool(out.hosts[2].view.value().stage))  # d9 is in no stage
    assert_false(Bool(_plain_host(beat("2.0")).view.value().stage))


# ---- HaltRecord.force_command (report/halt_force_command.rs) ---------------------------------------------------------------


def test_a_legacy_halt_names_the_force_to_the_desired_version() raises:
    """Proves: a halt of a coordinator without host groups names the force command of its service (the desired version, the host and the reason, no `--host-group`), and the convergence's halt of the same host names the same command."""
    var one = _desired_at("3.1")
    one.convergence = _conv(State.HALTED)
    one.convergence.halt = Optional[HaltNote](HaltNote(String("d1"), String("disk_full"), version("3.0")))
    var marks = ServiceOps()
    marks.halt = Optional[Halt](_halt("d1", "disk_full", "3.0"))
    var command = String(
        "printf '%s\\n' '{\"hosts\":{\"nodeIds\":[\"d1\"]}}' | hk releases force --service web --version 3.1 --reason 'repair: disk_full"
        " halt at 3.0' --request -"
    )

    var out = _mapped(one^, _ops_with("web", marks^))

    assert_equal(out.marks.value().halt.value().force_command, command)
    assert_equal(out.convergence.value().halt.value().force_command, command)


def test_a_group_halt_names_the_group_and_its_desired_version() raises:
    """Proves: a halt of a host group names the group's desired version and `--host-group`, and a check that is empty is `unspecified`."""
    var group = GroupName.parse(String("edge"))
    var ops = OpsState()
    var marks = GroupMarks()
    marks.halt = Optional[Halt](_halt("n-1", "", "3.0"))
    var packages = OrderedMap[GroupMarks]()
    _ = packages.insert(String("web"), marks^)
    _ = ops.host_groups.groups.insert(String("edge"), packages^)
    var s = Status(String(COMMIT))
    s.ops = ops^
    var groups = List[GroupStatus]()
    groups.append(GroupStatus(group^, String("web"), _desired_at("3.1")))
    s.groups = Optional[List[GroupStatus]](groups^)

    var out = status(s, String()).services[0].copy()

    assert_equal(
        out.marks.value().halt.value().force_command,
        "printf '%s\\n' '{\"hosts\":{\"nodeIds\":[\"n-1\"]}}' | hk releases force --service web --version 3.1 --host-group edge --reason"
        " 'repair: unspecified halt at 3.0' --request -",
    )
    assert_equal(out.host_group, "edge")


def test_no_desired_version_and_cleared_halts_name_no_command() raises:
    """Proves: a halt with no desired version names no command, and a halt that was acknowledged or seen names none either."""
    var marks = ServiceOps()
    marks.halt = Optional[Halt](_halt("d1", "disk_full", "3.0"))
    var out = _mapped(_svc(List[ServiceHostStatus]()), _ops_with("web", marks^)).marks.value().copy()
    assert_equal(out.halt.value().force_command, "")

    var acked = ServiceOps()
    acked.halt_acked.append(HaltAck(String("d2"), version("3.0"), None))
    acked.halt_seen.append(HaltAck(String("d2"), version("3.0"), None))
    var cleared = _mapped(_desired_at("3.1"), _ops_with("web", acked^)).marks.value().copy()
    assert_equal(cleared.halt_acked[0].force_command, "")
    assert_equal(cleared.halt_seen[0].force_command, "")


def test_an_operators_halt_names_no_command_and_an_empty_word_is_quoted() raises:
    """Proves: an operator's halt, which names no host, has no force command though a version is desired, and an empty word is quoted as '' and a plain word is left as it is."""
    var operator = Halt(String(), String("operator"), version("3.0"), None, HaltOrigin.OPERATOR)
    var marks = ServiceOps()
    marks.halt = Optional[Halt](operator^)
    var out = _mapped(_desired_at("3.1"), _ops_with("web", marks^)).marks.value().copy()
    assert_equal(out.halt.value().force_command, "")
    assert_equal(shell_word(String()), "''")
    assert_equal(shell_word(String("web")), "web")


def test_the_command_is_quoted_for_a_shell_and_its_request_decodes_to_the_host() raises:
    """Proves: a check, a node id and a service that need quoting are single-quoted whole, a single quote inside as '\\'', and the JSON of the request decodes (by the proto3 JSON reader `hk`'s request file goes through) to a `ForceRequest` that targets exactly the host."""
    var marks = ServiceOps()
    marks.halt = Optional[Halt](_halt("it's $1", "a b", "3.0"))

    var command = _mapped(_desired_at("3.1"), _ops_with("web", marks^)).marks.value().halt.value().force_command.copy()

    var json = String("{\"hosts\":{\"nodeIds\":[\"it's $1\"]}}")
    var quoted = String("{\"hosts\":{\"nodeIds\":[\"it'\\''s $1\"]}}")
    assert_equal(
        command,
        String(
            "printf '%s\\n' '", quoted, "' | hk releases force --service web --version 3.1 --reason 'repair: a b halt at 3.0' --request -"
        ),
    )
    var read = decode_json[ForceRequest](json)
    assert_equal(len(read.hosts.value().node_ids), 1)
    assert_equal(read.hosts.value().node_ids[0], "it's $1")
    assert_equal(read.service, "")
    assert_false(read.include_held)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
