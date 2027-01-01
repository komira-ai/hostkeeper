# =============================================================================
# test_host_group_put_policy.mojo -- the keys of a group's rollout policy at their bounds, through `HostGroups.Put`.
# =============================================================================
#
# Ports the two tests of crates/hostkeeper-coordinator/src/host_group_put_policy_tests.rs: each key's last good value is taken and
# the first value past it is `invalid_policy`, a refusal changes nothing, and a policy is read back whole. The table of the Rust
# test (closures that change a policy) is a list of cases built by one function each.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.hostgroups import (
    Canary,
    DeferBackoff,
    FailThreshold,
    FailedHosts,
    HostGroupsRefusal,
    LinuxScope,
    MaintenancePolicy,
    PolicyStage,
    RollbackMode,
    RolloutPolicy,
)
from hostkeeper_proto.rollouts import StageAdvance
from proto_codec import encode_json

from hostkeeper_coordinator_fleet.caller import Caller

from hostkeeper_coordinator_groups.operator_host_groups import host_groups_get, host_groups_remove
from hostkeeper_coordinator_groups.testing import caller
from hostkeeper_coordinator_groups.testing_host_groups import (
    NONE,
    SELF,
    World,
    empty_policy,
    get_of,
    packages_of,
    remove_of,
)


struct Case(Copyable, Movable):
    var label: String
    var policy: RolloutPolicy
    var accepted: Bool

    def __init__(out self, label: String, var policy: RolloutPolicy, accepted: Bool):
        self.label = label.copy()
        self.policy = policy^
        self.accepted = accepted


def _stages(*percents: Int) -> List[PolicyStage]:
    var out = List[PolicyStage]()
    for p in percents:
        out.append(PolicyStage(UInt32(p), StageAdvance(StageAdvance.STAGE_ADVANCE_AUTO)))
    return out^


def _staged(label: String, var stages: List[PolicyStage], accepted: Bool) -> Case:
    var policy = empty_policy()
    policy.stages = stages^
    return Case(label, policy^, accepted)


def _canary(count: UInt32, accepted: Bool) -> Case:
    var policy = empty_policy()
    policy.canary = Optional[Canary](Canary(count))
    return Case("canary of " + String(count), policy^, accepted)


def _threshold(label: String, percent: Optional[UInt32], hosts: Optional[UInt32], accepted: Bool) -> Case:
    var policy = empty_policy()
    policy.rollback_after_failed = Optional[FailThreshold](FailThreshold(percent, hosts))
    return Case(label, policy^, accepted)


def _backoff(label: String, initial: Optional[UInt64], factor: Optional[UInt32], cap: Optional[UInt64], accepted: Bool) -> Case:
    var policy = empty_policy()
    policy.defer_backoff = Optional[DeferBackoff](DeferBackoff(initial, factor, cap))
    return Case(label, policy^, accepted)


def _cases() -> List[Case]:
    var cases = List[Case]()
    cases.append(_staged("16 stages", _stages(1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 100), True))
    cases.append(_staged("one stage of 100", _stages(100), True))
    cases.append(_staged("17 stages", _stages(1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 100), False))
    cases.append(_staged("stage of 0", _stages(0, 100), False))
    cases.append(_staged("stage of 101", _stages(101), False))
    cases.append(_staged("stages that do not rise", _stages(50, 50, 100), False))
    cases.append(_staged("stages that do not reach 100", _stages(50), False))
    cases.append(_canary(1, True))
    cases.append(_canary(10000, True))
    cases.append(_canary(0, False))
    cases.append(_canary(10001, False))
    var bake = empty_policy()
    bake.bake_beats = 100
    cases.append(Case("100 bake beats", bake^, True))
    var baked = empty_policy()
    baked.bake_beats = 101
    cases.append(Case("101 bake beats", baked^, False))
    cases.append(_threshold("threshold of 100 percent", Optional[UInt32](100), Optional[UInt32](10000), True))
    cases.append(_threshold("threshold of 0 percent", Optional[UInt32](0), Optional[UInt32](), False))
    cases.append(_threshold("threshold of 101 percent", Optional[UInt32](101), Optional[UInt32](), False))
    cases.append(_threshold("threshold of 0 hosts", Optional[UInt32](), Optional[UInt32](0), False))
    cases.append(_threshold("threshold of 10001 hosts", Optional[UInt32](), Optional[UInt32](10001), False))
    cases.append(_backoff("backoff to the week", Optional[UInt64](1), Optional[UInt32](16), Optional[UInt64](604800), True))
    cases.append(_backoff("backoff with no wait", Optional[UInt64](0), Optional[UInt32](), Optional[UInt64](), False))
    cases.append(_backoff("backoff factor 0", Optional[UInt64](), Optional[UInt32](0), Optional[UInt64](), False))
    cases.append(_backoff("backoff factor 17", Optional[UInt64](), Optional[UInt32](17), Optional[UInt64](), False))
    cases.append(_backoff("backoff cap under the wait", Optional[UInt64](400), Optional[UInt32](), Optional[UInt64](399), False))
    cases.append(_backoff("backoff cap past a week", Optional[UInt64](), Optional[UInt32](), Optional[UInt64](604801), False))
    var max_10000 = empty_policy()
    max_10000.max_updating = Optional[UInt32](10000)
    cases.append(Case("max_updating 10000", max_10000^, True))
    var max_0 = empty_policy()
    max_0.max_updating = Optional[UInt32](0)
    cases.append(Case("max_updating 0", max_0^, True))
    var max_over = empty_policy()
    max_over.max_updating = Optional[UInt32](10001)
    cases.append(Case("max_updating 10001", max_over^, False))
    var up = empty_policy()
    up.min_up = 10000
    cases.append(Case("min_up 10000", up^, True))
    var up_over = empty_policy()
    up_over.min_up = 10001
    cases.append(Case("min_up 10001", up_over^, False))
    for n in [1, 16, 0, 17]:
        var live = empty_policy()
        live.live_rollouts = Optional[UInt32](UInt32(n))
        cases.append(Case(String(n) + " live rollouts", live^, n == 1 or n == 16))
    var advance = empty_policy()
    advance.stages.append(PolicyStage(100, StageAdvance(9)))
    cases.append(Case("a stage advance the proto lacks", advance^, False))
    var mode = empty_policy()
    mode.rollback = RollbackMode(9)
    cases.append(Case("a rollback mode the proto lacks", mode^, False))
    var automatic = empty_policy()
    automatic.rollback = RollbackMode(RollbackMode.ROLLBACK_MODE_AUTOMATIC)
    cases.append(Case("automatic rollback", automatic^, True))
    var hosts = empty_policy()
    hosts.failed_hosts = FailedHosts(9)
    cases.append(Case("a failed-hosts mode the proto lacks", hosts^, False))
    var stop = empty_policy()
    stop.failed_hosts = FailedHosts(FailedHosts.FAILED_HOSTS_STOP)
    cases.append(Case("failed hosts stop", stop^, True))
    var keep_going = empty_policy()
    keep_going.failed_hosts = FailedHosts(FailedHosts.FAILED_HOSTS_CONTINUE)
    cases.append(Case("failed hosts continue", keep_going^, True))
    return cases^


# Proves: every key of the policy is held to its range: a stage list of 1 to 16 percents from 1 to 100 that rise to 100, a canary of
# 1 to 10000 hosts, 0 to 100 bake beats, a failure threshold of 1 to 100 percent and 1 to 10000 hosts, a deferral backoff of an
# initial wait of at least 1, a factor of 1 to 16 and a cap from the initial wait to 604800 seconds, 0 to 10000 for `max_updating`
# and for `min_up`, 1 to 16 live rollouts; the last good value of each is taken and the first past it is `invalid_policy`, and an
# enum value the proto does not define is too.
# Catches: a bound that is off by one in either direction, or a key that is not checked at all.
def test_every_key_of_the_policy_is_held_to_its_range() raises:
    var cases = _cases()
    var world = World()
    var before = world.state()
    for i in range(len(cases)):
        var made = NONE
        try:
            _ = world.put_with("alpha", packages_of(SELF), Optional[RolloutPolicy](cases[i].policy.copy()))
        except refused:
            made = refused.number
        if cases[i].accepted:
            assert_equal(made, NONE, cases[i].label)
            _ = host_groups_remove(world.rig.c, world.seams, world.enrolled, caller(), remove_of("alpha"))
        else:
            assert_equal(made, HostGroupsRefusal.HOST_GROUPS_REFUSAL_INVALID_POLICY, cases[i].label)
    assert_true(world.state().desired == before.desired)


def _read_back(mut world: World, group: String) raises -> RolloutPolicy:
    var got = host_groups_get(world.rig.c, world.seams, world.enrolled, caller(), get_of(group, 0, ""))
    return got.host_group.value().group.value().policy.value().copy()


# Proves: a policy put reads back whole: `Get` answers every key as it was put, and a group put with no policy answers every key at
# its default.
# Catches: a key that is stored and not answered, or a default the answer does not name.
def test_a_policy_is_read_back_as_it_was_put() raises:
    var world = World()
    var policy = empty_policy()
    policy.stages.append(PolicyStage(20, StageAdvance(StageAdvance.STAGE_ADVANCE_MANUAL)))
    policy.stages.append(PolicyStage(100, StageAdvance(StageAdvance.STAGE_ADVANCE_AUTO)))
    policy.canary = Optional[Canary](Canary(2))
    policy.bake_beats = 4
    policy.rollback = RollbackMode(RollbackMode.ROLLBACK_MODE_AUTOMATIC)
    policy.rollback_after_failed = Optional[FailThreshold](FailThreshold(Optional[UInt32](30), Optional[UInt32](3)))
    policy.failed_hosts = FailedHosts(FailedHosts.FAILED_HOSTS_STOP)
    policy.defer_backoff = Optional[DeferBackoff](DeferBackoff(Optional[UInt64](10), Optional[UInt32](5), Optional[UInt64](5000)))
    policy.max_updating = Optional[UInt32](0)
    policy.min_up = 2
    policy.live_rollouts = Optional[UInt32](4)
    policy.maintenance = Optional[MaintenancePolicy](
        MaintenancePolicy(
            3,
            Optional[String](String("26.1")),
            True,
            LinuxScope(LinuxScope.LINUX_SCOPE_ALL),
            Optional[UInt32](2),
            Optional[UInt32](0),
            600,
            1800,
        )
    )
    policy.self_heal_paused = True
    _ = world.put_with("alpha", packages_of(SELF), Optional[RolloutPolicy](policy.copy()))
    _ = world.put("beta", packages_of(SELF))
    assert_equal(encode_json(_read_back(world, "alpha")), encode_json(policy))
    var default = _read_back(world, "beta")
    assert_false(Bool(default.max_updating))
    assert_equal(len(default.stages), 0)
    assert_false(Bool(default.live_rollouts))
    assert_false(default.self_heal_paused)
    var maintenance = default.maintenance.value().copy()
    assert_equal(encode_json(maintenance), encode_json(MaintenancePolicy(
        0,
        Optional[String](String("latest")),
        False,
        LinuxScope(LinuxScope.LINUX_SCOPE_SECURITY),
        Optional[UInt32](1),
        Optional[UInt32](1),
        0,
        0,
    )))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
