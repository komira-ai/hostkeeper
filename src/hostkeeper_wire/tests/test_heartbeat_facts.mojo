# =============================================================================
# test_heartbeat_facts.mojo -- the optional facts of a heartbeat: what the strict
# read refuses, what the coordinator's reader drops, and a bad fact of one
# service entry.
# =============================================================================
#
# The port of the heartbeat parts of crates/hostkeeper-wire/src/wire_features_tests.rs
# and of wire_service_facts_tests.rs. The facts are `agent_features`, `step`,
# `commit`, `step_secs`, `promotion_pending` and `deferred`, on the top level
# and in each service entry. The tests of the answer's `features` are those of
# the answer.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from json import parse_json_value

from hostkeeper_wire.heartbeat_read import HeartbeatRead, read_heartbeat
from hostkeeper_wire.version import Version
from hostkeeper_wire.wire import Heartbeat, Outcome, UpdateResult
from hostkeeper_wire.wire_report import (
    Class,
    CommitState,
    DeferredReport,
    MAX_FEATURES,
    MAX_FEATURES_BEFORE_SSH,
    Phase,
    StepRun,
    StepSecs,
    Token,
)

# The heartbeat of v0.0.18, as its updater writes it.
comptime OLD_BEAT = (
    '{"platform":"linux-x86_64","version":"1.0","health":"healthy","last_update":{"target":"1.1","outcome":"failed"},'
    '"updating":null}'
)

# Every new fact, as the Rust test's `full_beat` has them, in the order `write()` gives them.
comptime FACTS = (
    '"step":{"name":"verify","attempt":2},"commit":"committed","step_secs":{"cutover":41,"prepare":3},'
    '"promotion_pending":true,"deferred":{"target":"1.2","reason":"drain_bound","retry_after_secs":300}'
)


def _full_beat() -> String:
    """A heartbeat with every new fact, on the top level and on one service entry, as `write()` gives it."""
    return (
        String(
            '{"platform":"linux-x86_64","version":"1.0","health":"unhealthy","last_update":{"target":"1.1",'
            '"outcome":"failed","phase":"halt","class":"environment","reason":"state_invalid"},"updating":null,'
            '"services":[{"name":"db","version":"1.0","health":"healthy","last_update":null,"updating":null,'
        )
        + FACTS
        + '}],"agent_features":["deferred-v1","halt-v1"],'
        + FACTS
        + "}"
    )


def _v(text: String) raises -> Version:
    return Version.parse(text)


def _repeat(text: String, count: Int) -> String:
    var out = String()
    for _ in range(count):
        out += text
    return out^


def _bytes_of(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    out.extend(Span(text.as_bytes()))
    return out^


def _joined(items: List[String]) -> String:
    var out = String()
    for i in range(len(items)):
        if i > 0:
            out += ","
        out += items[i]
    return out^


def _features(count: Int) -> List[String]:
    """The feature names `f0`, `f1`, ... as a list of `count`."""
    var out = List[String]()
    for i in range(count):
        out.append(String("f") + String(i))
    return out^


def _features_json(names: List[String]) -> String:
    var quoted = List[String]()
    for i in range(len(names)):
        quoted.append(String('"') + names[i] + '"')
    return String("[") + _joined(quoted) + "]"


def _top_with(key: String, value: String) -> String:
    """The full beat with the top-level fact `key` set to the JSON text `value`; the service entry is the one of
    `FULL_BEAT`."""
    var keys = List[String]()
    var defaults = List[String]()
    keys.append("platform")
    defaults.append('"linux-x86_64"')
    keys.append("version")
    defaults.append('"1.0"')
    keys.append("health")
    defaults.append('"unhealthy"')
    keys.append("last_update")
    defaults.append('{"target":"1.1","outcome":"failed","phase":"halt","class":"environment","reason":"state_invalid"}')
    keys.append("updating")
    defaults.append("null")
    keys.append("agent_features")
    defaults.append('["deferred-v1","halt-v1"]')
    keys.append("step")
    defaults.append('{"name":"verify","attempt":2}')
    keys.append("commit")
    defaults.append('"committed"')
    keys.append("step_secs")
    defaults.append('{"cutover":41,"prepare":3}')
    keys.append("promotion_pending")
    defaults.append("true")
    keys.append("deferred")
    defaults.append('{"target":"1.2","reason":"drain_bound","retry_after_secs":300}')
    keys.append("services")
    defaults.append(
        String('[{"name":"db","version":"1.0","health":"healthy","last_update":null,"updating":null,') + FACTS + "}]"
    )
    var members = List[String]()
    for i in range(len(keys)):
        var text = defaults[i].copy()
        if keys[i] == key:
            text = value.copy()
        members.append(String('"') + keys[i] + '":' + text)
    return String("{") + _joined(members) + "}"


def _service_with(name: String, key: String, value: String) -> String:
    """A service entry with all five new facts, the fact `key` set to the JSON text `value`."""
    var keys = List[String]()
    var defaults = List[String]()
    keys.append("step")
    defaults.append('{"name":"verify","attempt":2}')
    keys.append("commit")
    defaults.append('"committed"')
    keys.append("step_secs")
    defaults.append('{"cutover":41}')
    keys.append("promotion_pending")
    defaults.append("true")
    keys.append("deferred")
    defaults.append('{"target":"1.2","reason":"drain_bound","retry_after_secs":300}')
    var members = List[String]()
    for i in range(len(keys)):
        var text = defaults[i].copy()
        if keys[i] == key:
            text = value.copy()
        members.append(String('"') + keys[i] + '":' + text)
    return (
        String('{"name":"')
        + name
        + '","version":"1.0","health":"healthy",'
        + _joined(members)
        + "}"
    )


def _beat_with(services: List[String]) -> String:
    return (
        String('{"platform":"linux-x86_64","version":"1.0","health":"healthy","services":[')
        + _joined(services)
        + "]}"
    )


def _read(text: String) raises -> HeartbeatRead:
    return read_heartbeat(_bytes_of(text), Optional[String]("kbf"))


def _refused(text: String) -> Bool:
    """Whether the strict read refuses the heartbeat `text`."""
    try:
        _ = Heartbeat.parse_json(text)
    except:
        return True
    return False


def _nine_steps() -> String:
    var members = List[String]()
    for i in range(9):
        members.append(String('"s') + String(i) + '":1')
    return String("{") + _joined(members) + "}"


def test_a_heartbeat_without_the_new_fields_is_read_and_written_as_it_was() raises:
    # The heartbeat of an updater that knows none of the new fields is read as
    # before and written back byte for byte, so the bytes v0.0.18 and the goldens
    # pin do not move. Catches a new field that is required, or written when it
    # is empty.
    var beat = Heartbeat.parse_json(OLD_BEAT)
    assert_equal(len(beat.agent_features), 0)
    assert_false(Bool(beat.step))
    assert_false(Bool(beat.commit))
    assert_true(beat.step_secs.is_empty())
    assert_false(beat.promotion_pending)
    assert_false(Bool(beat.deferred))
    assert_equal(beat.write(), String(OLD_BEAT))


def test_a_heartbeat_with_every_new_field_is_read_and_written_back() raises:
    # Every new field is read from its name, and the heartbeat is written back as
    # it came. Catches a field renamed, a value spelled another way, or one
    # dropped on the way through.
    var beat = Heartbeat.parse_json(_full_beat())
    assert_equal(len(beat.agent_features), 2)
    assert_equal(beat.agent_features[0], "deferred-v1")
    assert_equal(beat.agent_features[1], "halt-v1")
    var step = beat.step.value().copy()
    assert_equal(step.name.as_str(), "verify")
    assert_equal(step.attempt, UInt32(2))
    assert_true(beat.commit.value() == CommitState.COMMITTED)
    assert_equal(len(beat.step_secs), 2)
    assert_true(beat.promotion_pending)
    var deferred = beat.deferred.value().copy()
    assert_true(deferred.target == _v("1.2"))
    assert_equal(deferred.reason.as_str(), "drain_bound")
    assert_equal(deferred.retry_after_secs, UInt64(300))
    var last = beat.last_update.value().copy()
    assert_true(last.phase.value() == Phase.HALT)
    assert_true(last.class_.value() == Class.ENVIRONMENT)
    assert_equal(last.reason.value().as_str(), "state_invalid")
    var service = beat.services.value()[0].copy()
    assert_true(service.promotion_pending)
    assert_true(service.commit.value() == CommitState.COMMITTED)
    assert_equal(beat.write(), _full_beat())


def test_a_heartbeat_with_every_new_field_is_read_by_the_frozen_v0_reader() raises:
    # The heartbeat struct of v0.0.18 knows `platform`, `version`, `health`,
    # `last_update` (`target`, `outcome`), `updating` and `services` (`name`,
    # `version`, `health`) and ignores the rest; here those are read from the
    # document's members. Catches a new field an old coordinator cannot read
    # past.
    var document = parse_json_value(_full_beat())
    assert_equal(document.get("version").as_string(), "1.0")
    assert_equal(document.get("last_update").get("outcome").as_string(), "failed")
    assert_equal(document.get("last_update").get("target").as_string(), "1.1")
    assert_equal(document.get("services").element_at(0).get("name").as_string(), "db")
    assert_equal(document.get("services").element_at(0).get("health").as_string(), "healthy")


def test_the_phase_class_and_reason_are_spelled_as_the_contract_spells_them() raises:
    # Each phase, class and commit state is written as the design's table and the
    # hook contract spell it, and the word reads back as the same value. Catches
    # a phase, class or reason spelled other than the design's and the contract's.
    var phases = List[Phase]()
    phases.append(Phase.BEFORE_COMMIT)
    phases.append(Phase.GATE_RELEASE)
    phases.append(Phase.GATE_ENVIRONMENT)
    phases.append(Phase.AFTER_COMMIT)
    phases.append(Phase.HALT)
    var phase_words = List[String]()
    phase_words.append("before_commit")
    phase_words.append("gate_release")
    phase_words.append("gate_environment")
    phase_words.append("after_commit")
    phase_words.append("halt")
    for i in range(len(phases)):
        assert_equal(phases[i].to_json().serialize(), String('"') + phase_words[i] + '"')
        assert_true(Phase.from_json(parse_json_value(String('"') + phase_words[i] + '"')) == phases[i])
    assert_equal(Class.RELEASE.to_json().serialize(), '"release"')
    assert_equal(Class.ENVIRONMENT.to_json().serialize(), '"environment"')
    assert_true(Class.from_json(parse_json_value('"release"')) == Class.RELEASE)
    assert_true(Class.from_json(parse_json_value('"environment"')) == Class.ENVIRONMENT)
    assert_equal(CommitState.UNCOMMITTED.to_json().serialize(), '"uncommitted"')
    assert_equal(CommitState.COMMITTED.to_json().serialize(), '"committed"')


def test_a_reason_is_a_token_of_one_to_sixty_four_bytes_of_lowercase_digits_and_underscore() raises:
    # A reason token is 1 to 64 bytes of lowercase letters, digits and `_`.
    # Catches a reason token that is longer, shorter or wider than that.
    var good = List[String]()
    good.append("drain_bound")
    good.append("a")
    good.append("x9_")
    good.append(_repeat("a", 64))
    for i in range(len(good)):
        assert_true(Bool(Token.parse(good[i])), good[i])
    var bad = List[String]()
    bad.append("")
    bad.append("Drain")
    bad.append("drain-bound")
    bad.append("drain bound")
    bad.append("dräin")
    bad.append("a\n")
    bad.append(_repeat("a", 65))
    for i in range(len(bad)):
        assert_false(Bool(Token.parse(bad[i])), bad[i])


def test_an_unknown_phase_class_or_reason_reads_as_absent_and_keeps_the_result() raises:
    # A failure whose phase, class and reason a newer agent spelled in a way this
    # reader does not know reads with those three absent and keeps its target and
    # outcome. Catches a failure that costs the host its heartbeat.
    var wire = '{"target":"1.1","outcome":"failed","phase":"later_phase","class":"cosmic","reason":"Not A Token"}'
    var result = UpdateResult.from_json(parse_json_value(wire))
    assert_true(result == UpdateResult(_v("1.1"), Outcome.FAILED))
    assert_false(Bool(result.phase))
    assert_false(Bool(result.class_))
    assert_false(Bool(result.reason))
    assert_equal(result.to_json().serialize(), '{"target":"1.1","outcome":"failed"}')


def test_a_feature_list_up_to_the_bound_is_read_whole_and_one_over_it_is_not() raises:
    # Ten, seventeen and `MAX_FEATURES` names are read as sent by the strict read
    # and by the coordinator's reader, and one more is refused by the one and
    # dropped by the other. Catches a feature list cut at an old bound (8, then
    # 16), which would drop the whole list of an agent that announces more.
    assert_equal(MAX_FEATURES, 32)
    assert_equal(MAX_FEATURES_BEFORE_SSH, 16)
    var counts = List[Int]()
    counts.append(10)
    counts.append(17)
    counts.append(MAX_FEATURES)
    for c in range(len(counts)):
        var names = _features(counts[c])
        var text = _top_with("agent_features", _features_json(names))
        var strict = Heartbeat.parse_json(text)
        assert_true(strict.agent_features == names, String(counts[c]))
        var got = _read(text)
        assert_false(Bool(got.extras_dropped), String(counts[c]))
        assert_true(got.beat.agent_features == names, String(counts[c]))
    var over = _top_with("agent_features", _features_json(_features(MAX_FEATURES + 1)))
    assert_true(_refused(over))
    var got = _read(over)
    assert_equal(got.extras_dropped.value(), "agent_features: too many features")
    assert_equal(len(got.beat.agent_features), 0)


def test_the_strict_read_refuses_each_bad_new_field() raises:
    # Each bad new field is refused by the strict read, one case at a time.
    # Catches a bad new field accepted by the strict read.
    var keys = List[String]()
    var values = List[String]()
    keys.append("agent_features")
    values.append(_features_json(_features(MAX_FEATURES + 1)))
    keys.append("agent_features")
    values.append('["a","a"]')
    keys.append("agent_features")
    values.append(String('["') + _repeat("a", 33) + '"]')
    keys.append("agent_features")
    values.append('["Upper"]')
    keys.append("agent_features")
    values.append('[""]')
    keys.append("step")
    values.append('{"name":"Verify","attempt":1}')
    keys.append("step")
    values.append(String('{"name":"') + _repeat("a", 17) + '","attempt":1}')
    keys.append("step")
    values.append('{"name":"verify"}')
    keys.append("commit")
    values.append('"maybe"')
    keys.append("step_secs")
    values.append(_nine_steps())
    keys.append("step_secs")
    values.append(String('{"') + _repeat("a", 17) + '":1}')
    keys.append("promotion_pending")
    values.append('"yes"')
    keys.append("deferred")
    values.append('{"target":"1.2","reason":"Busy","retry_after_secs":1}')
    keys.append("deferred")
    values.append(String('{"target":"1.2","reason":"') + _repeat("x", 65) + '","retry_after_secs":1}')
    keys.append("deferred")
    values.append('{"target":"1.2","reason":"busy"}')
    assert_false(_refused(_top_with("commit", '"committed"')))
    for i in range(len(keys)):
        assert_true(_refused(_top_with(keys[i], values[i])), keys[i] + ": " + values[i])


def _cleared(var beat: Heartbeat, key: String) -> Heartbeat:
    """`beat` with the fact `key` dropped, as the coordinator's reader drops a bad one."""
    if key == "agent_features":
        beat.agent_features = List[String]()
    elif key == "deferred":
        beat.deferred = Optional[DeferredReport]()
    elif key == "step":
        beat.step = Optional[StepRun]()
    elif key == "commit":
        beat.commit = Optional[CommitState]()
    elif key == "step_secs":
        beat.step_secs = StepSecs()
    else:
        beat.promotion_pending = False
    return beat^


def test_a_bad_optional_field_is_dropped_alone_and_the_host_is_still_read() raises:
    # The coordinator's reader drops a bad optional field alone, says so, and
    # keeps the others. Catches a host losing its kbf updates, or the rest of
    # its facts, to one bad optional field.
    var keys = List[String]()
    var values = List[String]()
    keys.append("agent_features")
    values.append(_features_json(_features(MAX_FEATURES + 1)))
    keys.append("agent_features")
    values.append('["a","a"]')
    keys.append("agent_features")
    values.append(String('["') + _repeat("a", 33) + '"]')
    keys.append("agent_features")
    values.append('["Upper"]')
    keys.append("agent_features")
    values.append('[""]')
    keys.append("deferred")
    values.append('{"target":"1.2","reason":"Busy","retry_after_secs":1}')
    keys.append("step")
    values.append('{"name":"Verify","attempt":1}')
    keys.append("commit")
    values.append("7")
    keys.append("step_secs")
    values.append('{"A":1}')
    keys.append("promotion_pending")
    values.append('"yes"')
    var good = Heartbeat.parse_json(_full_beat())
    for i in range(len(keys)):
        var got = _read(_top_with(keys[i], values[i]))
        assert_true(got.extras_dropped.value().startswith(keys[i]), keys[i])
        assert_false(Bool(got.services_dropped), keys[i])
        assert_true(got.beat == _cleared(good.copy(), keys[i]), keys[i])


def test_a_bad_services_list_and_a_bad_new_field_are_both_dropped() raises:
    # A bad `services` list and a bad new field in one heartbeat are both
    # dropped, each reported on its own, and kbf's own facts stay. Catches the
    # two droppable parts hiding each other.
    var text = _top_with("services", '[{"name":"kbf","version":"1.0","health":"healthy"}]')
    text = text.replace('"agent_features":["deferred-v1","halt-v1"]', '"agent_features":["Upper"]')
    var got = _read(text)
    assert_true(Bool(got.services_dropped))
    assert_true(got.extras_dropped.value().startswith("agent_features"))
    assert_false(Bool(got.beat.services))
    assert_true(got.beat.promotion_pending)
    assert_true(got.beat.last_update.value().phase.value() == Phase.HALT)


def test_a_heartbeat_that_is_wrong_beyond_its_new_fields_is_still_refused() raises:
    # The lenient read excuses a bad new field, not what is wrong with the
    # heartbeat itself. Catches the lenient read excusing a health that is no
    # health.
    var text = _top_with("agent_features", '["Upper"]').replace('"health":"unhealthy"', '"health":"sick"')
    var failed = False
    try:
        _ = _read(text)
    except:
        failed = True
    assert_true(failed)


def test_a_good_heartbeat_drops_nothing() raises:
    # A good heartbeat is reported as having dropped nothing. Catches a good
    # heartbeat reported as having dropped something.
    var got = _read(_full_beat())
    assert_false(Bool(got.services_dropped))
    assert_false(Bool(got.extras_dropped))
    assert_true(got.beat == Heartbeat.parse_json(_full_beat()))


def test_a_bad_new_fact_in_one_service_beat_loses_only_that_fact() raises:
    # A bad new fact in one service entry is dropped alone and reported with the
    # service and the fact; the service stays, with its other facts, and so do
    # the other services. Catches a bad new fact dropping the host's whole
    # services list, which the coordinator would read as every service gone.
    var keys = List[String]()
    var values = List[String]()
    keys.append("step")
    values.append(String('{"name":"') + _repeat("a", 17) + '","attempt":1}')
    keys.append("step")
    values.append('{"name":"verify"}')
    keys.append("commit")
    values.append('"maybe"')
    keys.append("step_secs")
    values.append(_nine_steps())
    keys.append("step_secs")
    values.append('{"A":1}')
    keys.append("promotion_pending")
    values.append('"yes"')
    keys.append("deferred")
    values.append('{"target":"1.2","reason":"Busy","retry_after_secs":1}')
    keys.append("deferred")
    values.append(String('{"target":"1.2","reason":"') + _repeat("x", 65) + '","retry_after_secs":1}')
    var good_services = List[String]()
    good_services.append(_service_with("db", "none", ""))
    good_services.append(_service_with("web", "none", ""))
    var good = _read(_beat_with(good_services)).beat.copy()
    for i in range(len(keys)):
        var broken = List[String]()
        broken.append(_service_with("db", keys[i], values[i]))
        broken.append(_service_with("web", "none", ""))
        var got = _read(_beat_with(broken))
        assert_false(Bool(got.services_dropped), keys[i] + ": " + values[i])
        var why = got.extras_dropped.value()
        assert_true(why.startswith("services[db]." + keys[i] + ": "), why)
        var entries = good.services.value().copy()
        var key = keys[i]
        if key == "step":
            entries[0].step = Optional[StepRun]()
        elif key == "commit":
            entries[0].commit = Optional[CommitState]()
        elif key == "step_secs":
            entries[0].step_secs = StepSecs()
        elif key == "promotion_pending":
            entries[0].promotion_pending = False
        else:
            entries[0].deferred = Optional[DeferredReport]()
        assert_true(got.beat.services.value()[0] == entries[0], keys[i])
        assert_true(got.beat.services.value()[1] == entries[1], keys[i])
        assert_equal(len(got.beat.services.value()), 2)


def test_an_old_structural_fault_still_drops_the_whole_list() raises:
    # A name that is no service name, a name listed twice, kbf as a service and
    # too many entries still drop the list and say so as `services_dropped`, even
    # when a fact is also bad. Catches the structural rules loosened along with
    # the facts.
    var cases = List[List[String]]()
    var upper = List[String]()
    upper.append(_service_with("Db", "none", ""))
    cases.append(upper^)
    var twice = List[String]()
    twice.append(_service_with("db", "none", ""))
    twice.append(_service_with("db", "none", ""))
    cases.append(twice^)
    var kbf = List[String]()
    kbf.append(_service_with("kbf", "none", ""))
    cases.append(kbf^)
    var many = List[String]()
    for i in range(17):
        many.append(_service_with(String("s") + String(i), "none", ""))
    cases.append(many^)
    var mixed = List[String]()
    mixed.append(_service_with("db", "commit", '"maybe"'))
    mixed.append(_service_with("kbf", "none", ""))
    cases.append(mixed^)
    for i in range(len(cases)):
        var got = _read(_beat_with(cases[i]))
        assert_true(Bool(got.services_dropped), String(i))
        assert_false(Bool(got.beat.services), String(i))


def main() raises:
    test_a_heartbeat_without_the_new_fields_is_read_and_written_as_it_was()
    test_a_heartbeat_with_every_new_field_is_read_and_written_back()
    test_a_heartbeat_with_every_new_field_is_read_by_the_frozen_v0_reader()
    test_the_phase_class_and_reason_are_spelled_as_the_contract_spells_them()
    test_a_reason_is_a_token_of_one_to_sixty_four_bytes_of_lowercase_digits_and_underscore()
    test_an_unknown_phase_class_or_reason_reads_as_absent_and_keeps_the_result()
    test_a_feature_list_up_to_the_bound_is_read_whole_and_one_over_it_is_not()
    test_the_strict_read_refuses_each_bad_new_field()
    test_a_bad_optional_field_is_dropped_alone_and_the_host_is_still_read()
    test_a_bad_services_list_and_a_bad_new_field_are_both_dropped()
    test_a_heartbeat_that_is_wrong_beyond_its_new_fields_is_still_refused()
    test_a_good_heartbeat_drops_nothing()
    test_a_bad_new_fact_in_one_service_beat_loses_only_that_fact()
    test_an_old_structural_fault_still_drops_the_whole_list()
    print("test_heartbeat_facts: PASS")
