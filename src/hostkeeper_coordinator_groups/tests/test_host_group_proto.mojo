# =============================================================================
# test_host_group_proto.mojo -- a host group's body and policy between the proto and the stored form.
# =============================================================================
#
# Ports all five tests of crates/hostkeeper-coordinator/src/host_group_proto_tests.rs: a_key_left_out_takes_its_default,
# a_policy_reads_back_as_it_was_put_with_every_key_named, an_enum_value_the_proto_does_not_define_is_refused_for_its_key,
# an_xcode_default_that_is_no_version_is_refused_for_its_key and a_body_names_the_group_its_packages_in_order_and_its_policy.
# A message is compared as its JSON text (the generated messages have no equality).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.hostgroups import (
    Canary,
    DeferBackoff,
    FailThreshold,
    FailedHosts as ProtoFailedHosts,
    HostGroup as ProtoHostGroup,
    LinuxScope as ProtoLinuxScope,
    MaintenancePolicy,
    PolicyStage as ProtoStage,
    RollbackMode as ProtoRollbackMode,
    RolloutPolicy,
)
from hostkeeper_proto.rollouts import StageAdvance
from proto_codec import encode_json

from hostkeeper_coordinator_store.host_groups import GroupName, HostGroup
from hostkeeper_coordinator_store.ordered import OrderedMap
from hostkeeper_coordinator_store.host_groups import GroupDesired
from hostkeeper_coordinator_store.policy import (
    Advance,
    DeferBackoff as StoreBackoff,
    FailThreshold as StoreThreshold,
    FailedHosts,
    Policy,
    PolicyCanary,
    PolicyError,
    PolicyStage,
    Rollback,
)
from hostkeeper_coordinator_store.policy_maintenance import BadXcodeDefault, LinuxScope, Maintenance, XcodeDefault

from hostkeeper_coordinator_groups.host_group_proto import body_proto, policy_of, policy_proto


def _every_key() -> Policy:
    """A policy with every key set to something other than its default."""
    var policy = Policy()
    policy.stages.append(PolicyStage(10, Advance.MANUAL))
    policy.stages.append(PolicyStage(100, Advance.AUTO))
    policy.canary = Optional[PolicyCanary](PolicyCanary(2))
    policy.bake_beats = 3
    policy.rollback = Rollback.AUTOMATIC
    policy.rollback_after_failed = StoreThreshold(40, 5)
    policy.failed_hosts = FailedHosts.STOP
    policy.defer_backoff = StoreBackoff(60, 3, 7200)
    policy.max_updating = 4
    policy.min_up = 6
    policy.live_rollouts = Optional[UInt32](7)
    policy.maintenance = Maintenance(
        2, XcodeDefault.of_version_text("26.1"), True, LinuxScope.ALL, 3, 0, 7200, 900
    )
    policy.self_heal_paused = True
    return policy^


def _default_table() -> MaintenancePolicy:
    """The proto table every key of which is named at its default."""
    return MaintenancePolicy(
        0,
        Optional[String](String("latest")),
        False,
        ProtoLinuxScope(ProtoLinuxScope.LINUX_SCOPE_SECURITY),
        Optional[UInt32](1),
        Optional[UInt32](1),
        0,
        0,
    )


def _empty_policy() -> RolloutPolicy:
    """A policy that names nothing (`RolloutPolicy::default()`)."""
    return RolloutPolicy(
        List[ProtoStage](),
        Optional[Canary](),
        0,
        ProtoRollbackMode(0),
        Optional[FailThreshold](),
        Optional[DeferBackoff](),
        Optional[UInt32](),
        0,
        Optional[UInt32](),
        Optional[MaintenancePolicy](),
        ProtoFailedHosts(0),
        False,
    )


def _empty_table() -> MaintenancePolicy:
    """A maintenance table that names nothing (`MaintenancePolicy::default()`)."""
    return MaintenancePolicy(
        0,
        Optional[String](),
        False,
        ProtoLinuxScope(0),
        Optional[UInt32](),
        Optional[UInt32](),
        0,
        0,
    )


def _refusal(policy: RolloutPolicy) -> String:
    """What `policy_of` refuses `policy` with, as `key: why`, or `ok` when it does not."""
    try:
        _ = policy_of(Optional[RolloutPolicy](policy.copy()))
    except e:
        return e.key + ": " + e.why
    return "ok"


def _json(policy: RolloutPolicy) raises -> String:
    return encode_json(policy)


def _stage(advance: Int) -> RolloutPolicy:
    var out = _empty_policy()
    out.stages.append(ProtoStage(100, StageAdvance(advance)))
    return out^


def _rollback(mode: Int) -> RolloutPolicy:
    var out = _empty_policy()
    out.rollback = ProtoRollbackMode(mode)
    return out^


def _failed_hosts(mode: Int) -> RolloutPolicy:
    var out = _empty_policy()
    out.failed_hosts = ProtoFailedHosts(mode)
    return out^


def _scope(number: Int) -> RolloutPolicy:
    var out = _empty_policy()
    var table = _empty_table()
    table.linux_scope = ProtoLinuxScope(number)
    out.maintenance = Optional[MaintenancePolicy](table^)
    return out^


# Proves: no policy, and a policy that names nothing, read as the default policy; each key left out of a policy that names
# others takes its default, and the keys it names are kept.
# Catches: a key that reads as 0 when left out (`max_updating` 0 holds the group), or a default that is not the one the design
# names.
def test_a_key_left_out_takes_its_default() raises:
    assert_true(policy_of(Optional[RolloutPolicy]()) == Policy())
    assert_true(policy_of(Optional[RolloutPolicy](_empty_policy())) == Policy())
    var only_min_up = _empty_policy()
    only_min_up.min_up = 2
    only_min_up.rollback_after_failed = Optional[FailThreshold](
        FailThreshold(Optional[UInt32](50), Optional[UInt32]())
    )
    only_min_up.defer_backoff = Optional[DeferBackoff](
        DeferBackoff(Optional[UInt64](), Optional[UInt32](4), Optional[UInt64]())
    )
    var want = Policy()
    want.min_up = 2
    want.rollback_after_failed = StoreThreshold(50, 2)
    want.defer_backoff = StoreBackoff(300, 4, 3600)
    assert_true(policy_of(Optional[RolloutPolicy](only_min_up^)) == want)

    var only_some_keys = _empty_policy()
    var table = _empty_table()
    table.xcode_keep = 1
    table.drain_deadline_secs = 30
    only_some_keys.maintenance = Optional[MaintenancePolicy](table^)
    var maintained = Policy()
    maintained.maintenance = Maintenance(1, XcodeDefault(), False, LinuxScope.SECURITY, 1, 1, 30, 0)
    assert_true(policy_of(Optional[RolloutPolicy](only_some_keys^)) == maintained)

    var named_empty = _empty_policy()
    named_empty.maintenance = Optional[MaintenancePolicy](_empty_table())
    assert_true(policy_of(Optional[RolloutPolicy](named_empty^)) == Policy())


# Proves: a policy with every key set is answered with every key named, and the answer reads back as the same policy; the
# default policy is answered with every key at its default, not left out, and reads back as the default.
# Catches: a key lost in either direction, or an answer that leaves a caller guessing a default.
def test_a_policy_reads_back_as_it_was_put_with_every_key_named() raises:
    var said = policy_proto(_every_key())
    var stages = List[ProtoStage]()
    stages.append(ProtoStage(10, StageAdvance(StageAdvance.STAGE_ADVANCE_MANUAL)))
    stages.append(ProtoStage(100, StageAdvance(StageAdvance.STAGE_ADVANCE_AUTO)))
    var want = RolloutPolicy(
        stages^,
        Optional[Canary](Canary(2)),
        3,
        ProtoRollbackMode(ProtoRollbackMode.ROLLBACK_MODE_AUTOMATIC),
        Optional[FailThreshold](FailThreshold(Optional[UInt32](40), Optional[UInt32](5))),
        Optional[DeferBackoff](DeferBackoff(Optional[UInt64](60), Optional[UInt32](3), Optional[UInt64](7200))),
        Optional[UInt32](4),
        6,
        Optional[UInt32](7),
        Optional[MaintenancePolicy](
            MaintenancePolicy(
                2,
                Optional[String](String("26.1")),
                True,
                ProtoLinuxScope(ProtoLinuxScope.LINUX_SCOPE_ALL),
                Optional[UInt32](3),
                Optional[UInt32](0),
                7200,
                900,
            )
        ),
        ProtoFailedHosts(ProtoFailedHosts.FAILED_HOSTS_STOP),
        True,
    )
    assert_equal(_json(said), _json(want))
    assert_true(policy_of(Optional[RolloutPolicy](said^)) == _every_key())

    var default = policy_proto(Policy())
    assert_false(Bool(default.max_updating))
    var named = _empty_policy()
    named.rollback = ProtoRollbackMode(ProtoRollbackMode.ROLLBACK_MODE_MANUAL)
    named.failed_hosts = ProtoFailedHosts(ProtoFailedHosts.FAILED_HOSTS_CONTINUE)
    named.rollback_after_failed = Optional[FailThreshold](FailThreshold(Optional[UInt32](25), Optional[UInt32](2)))
    named.defer_backoff = Optional[DeferBackoff](
        DeferBackoff(Optional[UInt64](300), Optional[UInt32](2), Optional[UInt64](3600))
    )
    named.maintenance = Optional[MaintenancePolicy](_default_table())
    assert_equal(_json(default), _json(named))
    assert_true(policy_of(Optional[RolloutPolicy](default^)) == Policy())


# Proves: an unspecified stage `advance`, `rollback` and `failed_hosts` read as the automatic advance, the manual rollback and
# `continue`; a number the proto does not define is refused for its key, `stages`, `rollback` or `failed_hosts`.
# Catches: a number outside the enum read as a mode, which would make a typo an unattended rollback.
def test_an_enum_value_the_proto_does_not_define_is_refused_for_its_key() raises:
    var read = policy_of(Optional[RolloutPolicy](_stage(0)))
    assert_true(read.stages[0].advance == Advance.AUTO)
    assert_equal(_refusal(_stage(9)), "stages: advance 9 is not a way to enter a stage")

    assert_true(policy_of(Optional[RolloutPolicy](_rollback(0))).rollback == Rollback.MANUAL)
    assert_equal(_refusal(_rollback(9)), "rollback: 9 is not a rollback mode")

    assert_true(policy_of(Optional[RolloutPolicy](_failed_hosts(0))).failed_hosts == FailedHosts.CONTINUE)
    assert_true(policy_of(Optional[RolloutPolicy](_failed_hosts(1))).failed_hosts == FailedHosts.STOP)
    assert_equal(_refusal(_failed_hosts(9)), "failed_hosts: 9 is not a failed-hosts mode")

    assert_true(
        policy_of(Optional[RolloutPolicy](_scope(0))).maintenance.linux_scope == LinuxScope.SECURITY
    )
    assert_true(
        policy_of(Optional[RolloutPolicy](_scope(2))).maintenance.linux_scope == LinuxScope.ALL
    )
    assert_equal(_refusal(_scope(9)), "maintenance: linux_scope 9 is not a Linux scope")


# Proves: an `xcode_default` that is neither `latest` nor a version is refused for the key `maintenance`, with the reason the
# parse gives.
# Catches: text that is no version taken as one, or a refusal that names no key.
def test_an_xcode_default_that_is_no_version_is_refused_for_its_key() raises:
    var texts = List[String]()
    texts.append("")
    texts.append("26.x")
    texts.append("27.2.1.9999")
    texts.append("12345")
    texts.append("Latest")
    for i in range(len(texts)):
        var policy = _empty_policy()
        var table = _empty_table()
        table.xcode_default = Optional[String](texts[i].copy())
        policy.maintenance = Optional[MaintenancePolicy](table^)
        assert_equal(_refusal(policy), "maintenance: " + String(BadXcodeDefault(texts[i].copy())), texts[i])


# Proves: the body of a group is answered with its name, its packages in order and its policy.
def test_a_body_names_the_group_its_packages_in_order_and_its_policy() raises:
    var packages = List[String]()
    packages.append("svc")
    packages.append("hostkeeper")
    var group = HostGroup(packages.copy(), _every_key(), 2, "alice", 5, OrderedMap[GroupDesired]())
    var name = GroupName.parse("web")
    var body = body_proto(name, group)
    var want = ProtoHostGroup(String("web"), packages^, Optional[RolloutPolicy](policy_proto(_every_key())))
    assert_equal(encode_json(body), encode_json(want))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
