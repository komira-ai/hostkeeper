# =============================================================================
# test_types_policy.mojo -- the rollout policy of a host group.
# =============================================================================
#
# Ports the policy tests of crates/hostkeeper-coordinator/src/host_groups_tests.rs:
# the_default_policy_is_written_as_nothing_and_read_back_from_nothing, a_policy_with_every_key_is_written_by_name_and_read_back,
# every_policy_key_is_checked_at_its_bounds, a_maintenance_key_out_of_range_is_refused_and_an_absent_table_is_the_default
# and a_policy_key_this_build_does_not_know_is_refused (with serde's whole text where the Rust test checks a prefix).
# Differences: `Policy::plan`, `Plan`, `StageDef`, `Share` are not ported (the store never reads a plan), so the
# assertions that compare plans (`policy.plan()` equal to `Plan::read(50, 100)`, and the stages the canary makes) are
# not ported; the stage refusals `check` takes from `plan` are tested through `check`. Skipped Rust tests:
# defer_tests.rs's the_backoff_is_a_definition_field_with_checked_values reads a rollout TOML file (its values are
# tested here through `DeferBackoff.check` and `from_json`), the_wait_is_bounded_whatever_the_inputs tests `wait`;
# failed_hosts_tests.rs and reconcile's tests test logic the store does not call.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_store._json import parse_document, write_text
from hostkeeper_coordinator_store.policy import (
    Advance,
    DeferBackoff,
    FailThreshold,
    FailedHosts,
    GROUP_DEFAULT_STAGES,
    Policy,
    PolicyCanary,
    PolicyError,
    PolicyStage,
    Rollback,
)
from hostkeeper_coordinator_store.policy_maintenance import LinuxScope, Maintenance, XcodeDefault


def _read(text: String, strict: Bool) raises -> Policy:
    var doc = parse_document(text)
    return Policy.from_json(doc, strict)


def _read_error(text: String, strict: Bool) raises -> String:
    var doc = parse_document(text)
    try:
        _ = Policy.from_json(doc, strict)
    except e:
        return String(e)
    return String("no error")


def _checked(policy: Policy) -> String:
    try:
        policy.check()
    except e:
        return String(e)
    return String("ok")


def _stage(percent: UInt32) -> PolicyStage:
    return PolicyStage(percent)


def _rising(first: UInt32, count: Int) -> List[PolicyStage]:
    """`count` stages from `first` up by one."""
    var out = List[PolicyStage]()
    for i in range(count):
        out.append(_stage(first + UInt32(i)))
    return out^


def _every_key() -> Policy:
    var p = Policy()
    p.stages.append(PolicyStage(20, Advance.MANUAL))
    p.stages.append(PolicyStage(100, Advance.AUTO))
    p.canary = Optional[PolicyCanary](PolicyCanary(2))
    p.bake_beats = 4
    p.rollback = Rollback.AUTOMATIC
    p.rollback_after_failed = FailThreshold(10, 3)
    p.failed_hosts = FailedHosts.STOP
    p.defer_backoff = DeferBackoff(60, 3, 7200)
    p.max_updating = 0
    p.min_up = 5
    p.live_rollouts = Optional[UInt32](2)
    p.maintenance = Maintenance(2, XcodeDefault.of_version_text("26.1"), True, LinuxScope.ALL, 3, 0, 900, 1800)
    p.self_heal_paused = True
    return p^


# Proves the default policy is the default of every key (no stage, no canary, 0 bake beats, manual rollback, 25 percent
# and 2 hosts, failed hosts continue, 300/2/3600 seconds, `max_updating` the whole stage, `min_up` 0, no
# `live_rollouts`), it is written `{}`, `{}` reads as it; an explicit `max_updating` of 1 is written, the default is
# not; `failed_hosts` is written only when `stop`; a maintenance table and `self_heal_paused` are written only when not
# at their default; and the default passes the check. Catches a default written into every group's file, or a key read
# with another default than the rollout file's.
def test_the_default_policy_is_written_as_nothing_and_read_back_from_nothing() raises:
    var policy = Policy()
    assert_equal(len(policy.stages), 0)
    assert_false(Bool(policy.canary))
    assert_equal(policy.bake_beats, 0)
    assert_true(policy.rollback == Rollback.MANUAL)
    assert_true(policy.rollback_after_failed == FailThreshold(25, 2))
    assert_true(policy.failed_hosts == FailedHosts.CONTINUE)
    assert_true(policy.defer_backoff == DeferBackoff(300, 2, 3600))
    assert_equal(policy.max_updating, 10000)
    assert_equal(policy.min_up, 0)
    assert_false(Bool(policy.live_rollouts))
    assert_true(policy.maintenance == Maintenance())
    assert_false(policy.self_heal_paused)
    assert_equal(write_text(policy.to_json()), "{}")
    var capped = Policy()
    capped.max_updating = 1
    assert_equal(write_text(capped.to_json()), '{"max_updating":1}')
    assert_true(_read('{"max_updating":1}', False) == capped)
    var stops = Policy()
    stops.failed_hosts = FailedHosts.STOP
    assert_equal(write_text(stops.to_json()), '{"failed_hosts":"stop"}')
    assert_true(_read('{"failed_hosts":"stop"}', False) == stops)
    assert_true(_read('{"failed_hosts":"continue"}', False) == policy)
    assert_true(_read("{}", False) == policy)
    assert_true(_read('{"maintenance":{}}', False) == policy)
    var tabled = Policy()
    tabled.maintenance.batch = 2
    assert_equal(write_text(tabled.to_json()), '{"maintenance":{"batch":2}}')
    var paused = Policy()
    paused.self_heal_paused = True
    assert_equal(write_text(paused.to_json()), '{"self_heal_paused":true}')
    assert_true(_read('{"self_heal_paused":true}', False) == paused)
    assert_true(_read('{"self_heal_paused":false}', False) == policy)
    assert_equal(_checked(policy), "ok")
    var halves = GROUP_DEFAULT_STAGES()
    assert_equal(len(halves), 2)
    assert_equal(halves[0], 50)
    assert_equal(halves[1], 100)


# Proves a policy with every key set is written with each key under its name in the struct's order (an automatic
# stage's `advance` left out), read back equal by both readers, and passes the check. Catches a key that does not
# survive the file or the database's `jsonb`.
def test_a_policy_with_every_key_is_written_by_name_and_read_back() raises:
    var policy = _every_key()
    var written = write_text(policy.to_json())
    assert_equal(
        written,
        '{"stages":[{"percent":20,"advance":"manual"},{"percent":100}],"canary":{"count":2},"bake_beats":4,'
        '"rollback":"automatic","rollback_after_failed":{"percent":10,"min_hosts":3},"failed_hosts":"stop",'
        '"defer_backoff":{"initial_secs":60,"factor":3,"max_secs":7200},"max_updating":0,"min_up":5,'
        '"live_rollouts":2,"maintenance":{"xcode_keep":2,"xcode_default":"26.1","macos_major":true,'
        '"linux_scope":"all","batch":3,"min_serving":0,"drain_deadline_secs":900,"return_secs":1800},'
        '"self_heal_paused":true}',
    )
    assert_true(_read(written, True) == policy)
    assert_true(_read(written, False) == policy)
    assert_equal(_checked(policy), "ok")


# Proves each key's range is checked at its bounds: the last value inside is taken and the first outside is refused,
# naming the key with the exact reason; the first key out of range, in the policy's order, is the one named; the
# `PolicyError` carries the key. Catches an off-by-one at a bound (a canary of 0, 101 bake beats, a `max_updating`
# over 10000, 17 live rollouts) stored and acted on.
def test_every_policy_key_is_checked_at_its_bounds() raises:
    var p = Policy()
    p.stages = _rising(85, 16)
    assert_equal(_checked(p), "ok")
    p = Policy()
    p.canary = Optional[PolicyCanary](PolicyCanary(10000))
    assert_equal(_checked(p), "ok")
    p = Policy()
    p.bake_beats = 100
    assert_equal(_checked(p), "ok")
    p = Policy()
    p.rollback_after_failed.percent = 100
    assert_equal(_checked(p), "ok")
    p = Policy()
    p.rollback_after_failed.min_hosts = 10000
    assert_equal(_checked(p), "ok")
    p = Policy()
    p.max_updating = 10000
    assert_equal(_checked(p), "ok")
    p = Policy()
    p.min_up = 10000
    assert_equal(_checked(p), "ok")
    p = Policy()
    p.live_rollouts = Optional[UInt32](1)
    assert_equal(_checked(p), "ok")
    p = Policy()
    p.live_rollouts = Optional[UInt32](16)
    assert_equal(_checked(p), "ok")

    p = Policy()
    p.stages = _rising(84, 17)
    assert_equal(_checked(p), "stages: stages lists 1 to 16 stages")
    p = Policy()
    p.stages = List[PolicyStage]()
    p.stages.append(_stage(0))
    p.stages.append(_stage(100))
    assert_equal(_checked(p), "stages: stages are percents from 1 to 100 that rise")
    p.stages = List[PolicyStage]()
    p.stages.append(_stage(50))
    p.stages.append(_stage(50))
    p.stages.append(_stage(100))
    assert_equal(_checked(p), "stages: stages are percents from 1 to 100 that rise")
    p.stages = List[PolicyStage]()
    p.stages.append(_stage(101))
    assert_equal(_checked(p), "stages: stages are percents from 1 to 100 that rise")
    p.stages = List[PolicyStage]()
    p.stages.append(_stage(50))
    assert_equal(_checked(p), "stages: the last stage is 100")
    p = Policy()
    p.canary = Optional[PolicyCanary](PolicyCanary(0))
    assert_equal(_checked(p), "canary: the count is not 1 to 10000")
    p.canary = Optional[PolicyCanary](PolicyCanary(10001))
    assert_equal(_checked(p), "canary: the count is not 1 to 10000")
    p = Policy()
    p.bake_beats = 101
    assert_equal(_checked(p), "bake_beats: is over 100")
    p = Policy()
    p.rollback_after_failed.percent = 0
    assert_equal(_checked(p), "rollback_after_failed: percent is not 1 to 100")
    p.rollback_after_failed.percent = 101
    assert_equal(_checked(p), "rollback_after_failed: percent is not 1 to 100")
    p = Policy()
    p.rollback_after_failed.min_hosts = 10001
    assert_equal(_checked(p), "rollback_after_failed: min_hosts is not 1 to 10000")
    p.rollback_after_failed.min_hosts = 0
    assert_equal(_checked(p), "rollback_after_failed: min_hosts is not 1 to 10000")
    p = Policy()
    p.defer_backoff.initial_secs = 0
    assert_equal(_checked(p), "defer_backoff: initial_secs is 0")
    p = Policy()
    p.max_updating = 10001
    assert_equal(_checked(p), "max_updating: is over 10000")
    p = Policy()
    p.min_up = 10001
    assert_equal(_checked(p), "min_up: is over 10000")
    p = Policy()
    p.live_rollouts = Optional[UInt32](0)
    assert_equal(_checked(p), "live_rollouts: is not 1 to 16")
    p.live_rollouts = Optional[UInt32](17)
    assert_equal(_checked(p), "live_rollouts: is not 1 to 16")

    p = Policy()
    p.bake_beats = 101
    p.min_up = 10001
    assert_equal(_checked(p), "bake_beats: is over 100")
    p = Policy()
    p.min_up = 10001
    var key = String()
    try:
        p.check()
    except e:
        key = e.key.copy()
    assert_equal(key, "min_up")


# Proves the backoff's values are checked as the rollout file checked them: a zero initial wait, a factor of 0 or over
# 16, a cap under the initial wait or over a week are refused with the field named; the largest values are taken; the
# table reads with each key optional and refuses an unknown key and a wrong type. Catches a backoff that would not
# wait, or a typo of a factor stored.
def test_the_backoff_is_checked_and_read_with_every_key_optional() raises:
    assert_true(DeferBackoff() == DeferBackoff(300, 2, 3600))
    var cases = List[DeferBackoff]()
    var texts = List[String]()
    cases.append(DeferBackoff(0, 2, 3600))
    texts.append("initial_secs is 0")
    cases.append(DeferBackoff(300, 0, 3600))
    texts.append("factor is not 1 to 16")
    cases.append(DeferBackoff(300, 17, 3600))
    texts.append("factor is not 1 to 16")
    cases.append(DeferBackoff(300, 2, 299))
    texts.append("max_secs is under initial_secs")
    cases.append(DeferBackoff(300, 2, 604801))
    texts.append("max_secs is over 604800")
    for i in range(len(cases)):
        var text = String()
        try:
            cases[i].check()
        except e:
            text = String(e)
        assert_equal(text, texts[i])
    DeferBackoff(1, 16, 604800).check()
    DeferBackoff(300, 1, 300).check()
    var doc = parse_document('{"initial_secs":10}')
    assert_true(DeferBackoff.from_json(doc, True) == DeferBackoff(10, 2, 3600))
    doc = parse_document('{"factor":1,"max_secs":604800}')
    assert_true(DeferBackoff.from_json(doc, True) == DeferBackoff(300, 1, 604800))
    assert_equal(write_text(DeferBackoff(60, 4, 7200).to_json()), '{"initial_secs":60,"factor":4,"max_secs":7200}')
    var refused = String()
    try:
        _ = DeferBackoff.from_json(parse_document('{"cap":5}'), True)
    except e:
        refused = String(e)
    assert_equal(refused, "unknown field `cap`, expected one of `initial_secs`, `factor`, `max_secs`")
    try:
        _ = DeferBackoff.from_json(parse_document('{"factor":-2}'), True)
    except e:
        refused = String(e)
    assert_equal(refused, "invalid value: integer `-2`, expected u32")
    try:
        _ = DeferBackoff.from_json(parse_document("300"), True)
    except e:
        refused = String(e)
    assert_equal(refused, "invalid type: integer `300`, expected struct DeferBackoff")


# Proves a maintenance key out of range is refused as `maintenance: <why>`, the policy's earlier keys are named before
# it, and a policy written by the release before, with no `maintenance` key, reads as the default table. Catches a
# table out of range stored because the policy's check skips it.
def test_a_maintenance_key_out_of_range_is_refused_and_an_absent_table_is_the_default() raises:
    var p = Policy()
    p.maintenance.batch = 0
    assert_equal(_checked(p), "maintenance: batch is not 1 to 10000")
    p = Policy()
    p.maintenance.xcode_keep = 5
    assert_equal(_checked(p), "maintenance: xcode_keep is over 4")
    p = Policy()
    p.maintenance.xcode_keep = 4
    assert_equal(_checked(p), "ok")
    p = Policy()
    p.min_up = 10001
    p.maintenance.batch = 0
    assert_equal(_checked(p), "min_up: is over 10000")
    var before = _read('{"bake_beats":3,"min_up":1}', False)
    assert_true(before.maintenance == Maintenance())
    assert_equal(_checked(before), "ok")


# Proves a policy key this build does not know is refused, as is a stage's and a canary's, naming what is known. Catches
# a key a newer release added read as absent, its group rolled by a default.
def test_a_policy_key_this_build_does_not_know_is_refused() raises:
    assert_equal(
        _read_error('{"selector":"web"}', False),
        "unknown field `selector`, expected one of `stages`, `canary`, `bake_beats`, `rollback`,"
        " `rollback_after_failed`, `failed_hosts`, `defer_backoff`, `max_updating`, `min_up`, `live_rollouts`,"
        " `maintenance`, `self_heal_paused`",
    )
    assert_equal(
        _read_error('{"stages":[{"percent":100,"wait":3}]}', False),
        "unknown field `wait`, expected `percent` or `advance`",
    )
    assert_equal(
        _read_error('{"canary":{"count":1,"roles":["web"]}}', False), "unknown field `roles`, expected `count`"
    )
    assert_equal(
        _read_error('{"rollback_after_failed":{"min":1}}', False),
        "unknown field `min`, expected `percent` or `min_hosts`",
    )


# Proves the wrong shapes and words are refused with serde's text: a stage missing its percent, a mode that is no
# mode, a null where a list or number is wanted, a key named twice in text, and the array form of a canary. Catches a
# silent default for a wrong value.
def test_wrong_shapes_and_words_are_refused_with_serdes_text() raises:
    assert_equal(_read_error('{"stages":[{}]}', False), "missing field `percent`")
    assert_equal(_read_error('{"stages":[{"percent":5,"advance":"later"}]}', False), "unknown variant `later`, expected `auto` or `manual`")
    assert_equal(_read_error('{"rollback":"sometimes"}', False), "unknown variant `sometimes`, expected `manual` or `automatic`")
    assert_equal(_read_error('{"failed_hosts":"halt"}', False), "unknown variant `halt`, expected `stop` or `continue`")
    assert_equal(_read_error('{"stages":null}', False), "invalid type: null, expected a sequence")
    assert_equal(_read_error('{"min_up":null}', False), "invalid type: null, expected u32")
    assert_equal(_read_error('{"canary":null}', False), "no error")
    assert_equal(_read_error('{"live_rollouts":"2"}', False), 'invalid type: string "2", expected u32')
    assert_equal(_read_error('{"min_up":1,"min_up":2}', True), "duplicate field `min_up`")
    assert_equal(_read_error('{"min_up":1,"min_up":2}', False), "no error")
    assert_equal(_read_error("true", False), "invalid type: boolean `true`, expected struct Policy")
    assert_equal(_read_error("[]", False), "no error")
    var by_position = _read('[[{"percent":100}],[4],7]', False)
    assert_equal(len(by_position.stages), 1)
    assert_equal(by_position.canary.value().count, 4)
    assert_equal(by_position.bake_beats, 7)
    assert_true(_read('{"canary":null}', False) == Policy())


# Proves the small values compare and print as they are written, and the policy's equality sees every key. Catches an
# equality that ignores a key, which would keep a changed policy from being written.
def test_policies_compare_by_every_key() raises:
    assert_equal(String(Advance.MANUAL), "manual")
    assert_equal(String(Rollback.AUTOMATIC), "automatic")
    assert_equal(String(FailedHosts.STOP), "stop")
    assert_true(PolicyStage(5) == PolicyStage(5, Advance.AUTO))
    assert_true(PolicyStage(5) != PolicyStage(5, Advance.MANUAL))
    assert_true(PolicyStage(5) != PolicyStage(6))
    assert_true(PolicyCanary(1) != PolicyCanary(2))
    assert_true(PolicyError("k", "w") == PolicyError("k", "w"))
    assert_true(PolicyError("k", "w") != PolicyError("k", "x"))
    assert_true(FailThreshold(1, 2) != FailThreshold(1, 3))
    assert_true(DeferBackoff(1, 2, 3) != DeferBackoff(1, 3, 3))
    var base = Policy()
    var count = 0
    for i in range(12):
        var p = Policy()
        if i == 0:
            p.stages.append(_stage(100))
        elif i == 1:
            p.canary = Optional[PolicyCanary](PolicyCanary(1))
        elif i == 2:
            p.bake_beats = 1
        elif i == 3:
            p.rollback = Rollback.AUTOMATIC
        elif i == 4:
            p.rollback_after_failed = FailThreshold(1, 1)
        elif i == 5:
            p.failed_hosts = FailedHosts.STOP
        elif i == 6:
            p.defer_backoff = DeferBackoff(1, 1, 1)
        elif i == 7:
            p.max_updating = 1
        elif i == 8:
            p.min_up = 1
        elif i == 9:
            p.live_rollouts = Optional[UInt32](1)
        elif i == 10:
            p.maintenance.batch = 2
        else:
            p.self_heal_paused = True
        assert_true(p != base)
        assert_true(base != p)
        assert_true(p == p.copy())
        count += 1
    assert_equal(count, 12)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
