# =============================================================================
# test_wire_report_facts.mojo -- the optional facts of a heartbeat: the step an
# update is in and its deferrals, a deferred update, a halt the host holds, the
# duration of each step, and the log tail of a verdict.
# =============================================================================
#
# The port of the tests of crates/hostkeeper-wire/src/{wire_detail_tests,
# wire_local_halt_tests,wire_try_tests,wire_features_tests}.rs that test these
# types by themselves: the deferrals of a step, the reading of a local halt, the
# log tail, the step durations. The tests that read them through a heartbeat
# (the loose read that drops a bad fact, the size of a beat) are ported with the
# heartbeat (test_heartbeat_*.mojo).
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from json import JsonValue, parse_json_value

from hostkeeper_wire.version import Version
from hostkeeper_wire.wire_report import (
    CUT_MARK,
    MAX_DETAIL_BYTES,
    MAX_LOG_TAIL_LINE,
    MAX_LOG_TAIL_LINES,
    MAX_STEP_SECS,
    DeferredReport,
    LocalHalt,
    StepDeferrals,
    StepName,
    StepRun,
    StepSecs,
    Token,
    cut_marked,
    lenient_token,
    lenient_u64,
    read_log_tail,
)


def _repeat(text: String, count: Int) -> String:
    var out = String()
    for _ in range(count):
        out += text
    return out^


def _json(text: String) raises -> JsonValue:
    return parse_json_value(text)


def _step(text: String) raises -> StepRun:
    return StepRun.from_json(_json(text))


def _token(text: String) -> Optional[Token]:
    return Token.parse(text)


def _name(text: String) raises -> StepName:
    var parsed = StepName.parse(text)
    if not parsed:
        raise Error("not a step name: " + text)
    return parsed.take()


def _halt(text: String) raises -> LocalHalt:
    return LocalHalt.from_json(_json(text))


def _tail(text: String) raises -> List[String]:
    return read_log_tail(Optional[JsonValue](_json(text)))


def _refusal_step(document: String) raises -> String:
    var value = _json(document)
    try:
        _ = StepRun.from_json(value)
    except e:
        return e.text.copy()
    raise Error("read as a step: " + document)


def _refusal_halt(document: String) raises -> String:
    var value = _json(document)
    try:
        _ = LocalHalt.from_json(value)
    except e:
        return e.text.copy()
    raise Error("read as a halt: " + document)


def _refusal_deferred(document: String) raises -> String:
    var value = _json(document)
    try:
        _ = DeferredReport.from_json(value)
    except e:
        return e.text.copy()
    raise Error("read as a deferred report: " + document)


def _refusal_secs(document: String) raises -> String:
    var value = Optional[JsonValue](_json(document))
    try:
        _ = StepSecs.from_json(value, True)
    except e:
        return e.text.copy()
    raise Error("read as step durations: " + document)


def test_the_deferrals_of_a_step_are_read_and_written_back() raises:
    # Catches the deferrals of a running verify lost on reading or writing back,
    # a bad field of them costing the step, and an agent that predates them read
    # as deferring: a step with deferrals is read and written back byte for
    # byte, a reason that is no token, a detail that is not text and a time that
    # is not a whole number each read as absent, deferrals that are not an
    # object read as none, a long detail is cut with the mark as a verdict's is,
    # and a step with no deferrals writes no key.
    var text = '{"name":"verify","attempt":3,"deferrals":{"count":2,"reason":"provider_busy","detail":"read refused","since_unix":1790000000}}'
    var read = _step(text)
    assert_equal(String(read.name.as_str()), "verify")
    assert_equal(read.attempt, UInt32(3))
    var want = StepDeferrals(
        UInt32(2),
        _token("provider_busy"),
        Optional[String]("read refused"),
        Optional[UInt64](UInt64(1790000000)),
    )
    assert_true(read.deferrals.value() == want)
    assert_equal(read.to_json().serialize(), text)

    var bad = _step(
        '{"name":"verify","attempt":3,"deferrals":{"count":2,"reason":"Not A Token","detail":7,"since_unix":"soon"}}'
    )
    var bare = StepDeferrals(UInt32(2), Optional[Token](), Optional[String](), Optional[UInt64]())
    assert_true(bad.deferrals.value() == bare)
    assert_true(want != bare)
    assert_false(want == bare)
    assert_equal(bad.deferrals.value().to_json().serialize(), '{"count":2}')

    assert_false(_step('{"name":"verify","attempt":3,"deferrals":"many"}').deferrals.__bool__())
    assert_false(_step('{"name":"verify","attempt":3,"deferrals":null}').deferrals.__bool__())
    assert_false(_step('{"name":"verify","attempt":3,"deferrals":{"reason":"busy"}}').deferrals.__bool__())

    var long = _step(
        String('{"name":"verify","attempt":1,"deferrals":{"count":1,"detail":"')
        + _repeat("z", MAX_DETAIL_BYTES + 1)
        + '"}}'
    )
    assert_equal(
        long.deferrals.value().detail.value(), cut_marked(_repeat("z", MAX_DETAIL_BYTES + 1), MAX_DETAIL_BYTES)
    )

    var older = '{"name":"verify","attempt":3}'
    assert_false(_step(older).deferrals.__bool__())
    assert_equal(_step(older).to_json().serialize(), older)


def test_a_step_that_is_wrong_beyond_its_deferrals_is_refused() raises:
    # Catches a step accepted with a bad name or try, or with a field missing, a
    # step that is no object, or a field named twice (the strict read refuses it
    # and the lenient read keeps its last).
    assert_equal(
        _refusal_step('{"name":"Verify","attempt":1}'),
        "not a step name: [a-z0-9_], 1 to 16 bytes",
    )
    assert_equal(_refusal_step('{"name":"verify"}'), "missing field `attempt`")
    assert_equal(_refusal_step('{"attempt":1}'), "missing field `name`")
    assert_equal(
        _refusal_step('{"name":"verify","attempt":4294967296}'),
        "invalid value: integer `4294967296`, expected u32",
    )
    assert_equal(_refusal_step('{"name":"verify","attempt":"1"}'), 'invalid type: string "1", expected u32')
    assert_equal(_refusal_step('["verify"]'), "invalid length 1, expected struct StepRun with 3 elements")
    assert_equal(
        _refusal_step('{"name":"verify","attempt":1,"attempt":2}'),
        "duplicate field `attempt`",
    )
    assert_equal(
        _refusal_step('{"name":"verify","attempt":1,"deferrals":null,"deferrals":null}'),
        "duplicate field `deferrals`",
    )
    var loose = StepRun.from_json(_json('{"name":"verify","attempt":1,"attempt":2}'), False)
    assert_equal(loose.attempt, UInt32(2))


def test_step_runs_compare_by_every_field() raises:
    # Catches a step run equal to one that differs in name, try or deferrals.
    var a = _step('{"name":"verify","attempt":1}')
    assert_true(a == _step('{"name":"verify","attempt":1}'))
    assert_true(a != _step('{"name":"prepare","attempt":1}'))
    assert_true(a != _step('{"name":"verify","attempt":2}'))
    assert_true(a != _step('{"name":"verify","attempt":1,"deferrals":{"count":1}}'))
    var b = _step('{"name":"verify","attempt":1,"deferrals":{"count":1}}')
    assert_true(b != _step('{"name":"verify","attempt":1,"deferrals":{"count":2}}'))
    assert_true(b != _step('{"name":"verify","attempt":1,"deferrals":{"count":1,"reason":"busy"}}'))
    assert_true(b != _step('{"name":"verify","attempt":1,"deferrals":{"count":1,"detail":"d"}}'))
    assert_true(b != _step('{"name":"verify","attempt":1,"deferrals":{"count":1,"since_unix":5}}'))
    assert_true(b == _step('{"name":"verify","attempt":1,"deferrals":{"count":1}}'))
    assert_false(b == a)


def test_a_deferred_report_is_read_and_written_back() raises:
    # Catches a deferred report with a field renamed, dropped or loosened: all
    # three fields are required, the reason is a token, and it is written back
    # as read.
    var text = '{"target":"1.2","reason":"drain_bound","retry_after_secs":300}'
    var read = DeferredReport.from_json(_json(text))
    assert_true(read.target == Version.parse("1.2"))
    assert_equal(read.reason.as_str(), "drain_bound")
    assert_equal(read.retry_after_secs, UInt64(300))
    assert_equal(read.to_json().serialize(), text)
    assert_equal(
        _refusal_deferred('{"target":"1.2","reason":"Busy","retry_after_secs":1}'),
        "not a token: [a-z0-9_], 1 to 64 bytes",
    )
    assert_equal(
        _refusal_deferred('{"target":"1.2","reason":"busy"}'),
        "missing field `retry_after_secs`",
    )
    assert_equal(_refusal_deferred('{"reason":"busy","retry_after_secs":1}'), "missing field `target`")
    assert_equal(_refusal_deferred('{"target":"1.2","retry_after_secs":1}'), "missing field `reason`")
    assert_equal(_refusal_deferred("3"), "invalid type: integer `3`, expected struct DeferredReport")
    assert_true(read == DeferredReport.from_json(_json(text)))
    var later = DeferredReport.from_json(_json('{"target":"1.3","reason":"drain_bound","retry_after_secs":300}'))
    assert_true(read != later)
    var other_reason = DeferredReport.from_json(_json('{"target":"1.2","reason":"busy","retry_after_secs":300}'))
    assert_true(read != other_reason)
    var other_secs = DeferredReport.from_json(_json('{"target":"1.2","reason":"drain_bound","retry_after_secs":301}'))
    assert_true(read != other_secs)


def test_a_full_local_halt_is_read_and_written_back() raises:
    # A full local halt is read with its reason, generation and age, and written
    # back as it was read. Catches a halt field lost or renamed.
    var text = '{"reason":"disk_bad","generation":3,"age_secs":90}'
    var one = _halt(text)
    var want = LocalHalt(_token("disk_bad"), UInt64(3), Optional[UInt64](UInt64(90)))
    assert_true(one == want)
    assert_equal(one.to_json().serialize(), text)


def test_a_local_halt_without_a_usable_reason_keeps_the_halt() raises:
    # A local halt whose reason is absent, null or no token is still a halt: the
    # reason reads as none, the generation and age are kept. Catches a bad reason
    # that costs the halt.
    var cases = List[String]()
    cases.append('{"generation":2,"age_secs":5}')
    cases.append('{"reason":null,"generation":2,"age_secs":5}')
    cases.append('{"reason":"Disk Bad","generation":2,"age_secs":5}')
    cases.append('{"reason":7,"generation":2,"age_secs":5}')
    for i in range(len(cases)):
        var want = LocalHalt(Optional[Token](), UInt64(2), Optional[UInt64](UInt64(5)))
        assert_true(_halt(cases[i]) == want, cases[i])
    assert_equal(_halt('{"generation":2}').to_json().serialize(), '{"generation":2}')


def test_a_local_halt_without_a_usable_age_keeps_the_halt() raises:
    # An age that is absent or no whole number reads as none while the halt and
    # its generation are kept. Catches a bad age that costs the halt.
    var cases = List[String]()
    cases.append('{"generation":4}')
    cases.append('{"generation":4,"age_secs":-1}')
    cases.append('{"generation":4,"age_secs":"soon"}')
    cases.append('{"generation":4,"age_secs":1.5}')
    for i in range(len(cases)):
        var want = LocalHalt(Optional[Token](), UInt64(4), Optional[UInt64]())
        assert_true(_halt(cases[i]) == want, cases[i])


def test_a_bad_local_halt_is_refused_by_its_own_reader() raises:
    # A local halt that is no object (an array too short to hold its generation), or whose generation is a text, a negative
    # or missing, is refused by the reader of the type (the heartbeat that reads
    # it leniently turns the refusal into none). Catches a halt accepted without
    # its generation.
    assert_equal(_refusal_halt('"halted"'), 'invalid type: string "halted", expected struct LocalHalt')
    assert_equal(_refusal_halt("7"), "invalid type: integer `7`, expected struct LocalHalt")
    assert_equal(_refusal_halt("[1]"), "invalid length 1, expected struct LocalHalt with 3 elements")
    assert_equal(_refusal_halt('{"generation":"3"}'), 'invalid type: string "3", expected u64')
    assert_equal(_refusal_halt('{"generation":-3}'), "invalid value: integer `-3`, expected u64")
    assert_equal(_refusal_halt('{"reason":"disk_bad"}'), "missing field `generation`")
    assert_equal(_refusal_halt('{"generation":1,"generation":2}'), "duplicate field `generation`")
    assert_equal(_refusal_halt('{"generation":1,"reason":"a","reason":"b"}'), "duplicate field `reason`")


def test_local_halts_compare_by_every_field() raises:
    # Catches a halt equal to one that differs in reason, generation or age.
    var a = _halt('{"reason":"a","generation":1,"age_secs":2}')
    assert_true(a == _halt('{"reason":"a","generation":1,"age_secs":2}'))
    assert_true(a != _halt('{"reason":"b","generation":1,"age_secs":2}'))
    assert_true(a != _halt('{"reason":"a","generation":2,"age_secs":2}'))
    assert_true(a != _halt('{"reason":"a","generation":1,"age_secs":3}'))
    assert_false(a == _halt('{"generation":1,"age_secs":2}'))


def test_a_lenient_field_is_none_when_it_is_not_its_type() raises:
    # lenient_token and lenient_u64 read a member as serde's lenient does: none
    # when absent or not of the type; a member named twice is its last value when
    # read leniently and refused when read strictly. Catches a lenient field that
    # refuses its struct, or one that keeps the first of two.
    var obj = _json('{"a":"tok","b":7,"c":"Bad","d":"x","a2":null}')
    assert_equal(lenient_token(obj, "a", True).value().as_str(), "tok")
    assert_false(lenient_token(obj, "c", True).__bool__())
    assert_false(lenient_token(obj, "b", True).__bool__())
    assert_false(lenient_token(obj, "missing", True).__bool__())
    assert_false(lenient_token(obj, "a2", True).__bool__())
    assert_equal(lenient_u64(obj, "b", True).value(), UInt64(7))
    assert_false(lenient_u64(obj, "d", True).__bool__())
    assert_false(lenient_u64(obj, "missing", True).__bool__())
    var twice = _json('{"b":1,"b":2,"a":"x","a":"y"}')
    assert_equal(lenient_u64(twice, "b", False).value(), UInt64(2))
    assert_equal(lenient_token(twice, "a", False).value().as_str(), "y")
    var refused = String()
    try:
        _ = lenient_u64(twice, "b", True)
    except e:
        refused = e.text.copy()
    assert_equal(refused, "duplicate field `b`")
    refused = String()
    try:
        _ = lenient_token(twice, "a", True)
    except e:
        refused = e.text.copy()
    assert_equal(refused, "duplicate field `a`")


def test_the_log_tail_is_read_as_a_verdict_reads_it() raises:
    # Catches the end of a hook's standard error lost on reading, and a key
    # read for none: lines are read as written, and an absent tail is empty.
    var lines = _tail('["GET /readyz: 503","cache lock held"]')
    assert_equal(len(lines), 2)
    assert_equal(lines[0], "GET /readyz: 503")
    assert_equal(lines[1], "cache lock held")
    assert_equal(len(read_log_tail(Optional[JsonValue]())), 0)
    assert_equal(len(_tail("[]")), 0)


def test_a_long_log_tail_keeps_its_last_lines_each_cut_to_the_bound() raises:
    # Catches a log tail kept whole however long it is, the first lines kept
    # instead of the last, and a long line kept whole: of 25 lines, the last
    # MAX_LOG_TAIL_LINES are kept; a line of MAX_LOG_TAIL_LINE bytes is kept and
    # one a byte longer is cut to the bound with the mark.
    assert_equal(MAX_LOG_TAIL_LINES, 20)
    assert_equal(MAX_LOG_TAIL_LINE, 200)
    var document = String("[")
    for n in range(25):
        if n > 0:
            document += ","
        document += String('"line ') + String(n) + '"'
    document += "]"
    var kept = _tail(document)
    assert_equal(len(kept), 20)
    for i in range(20):
        assert_equal(kept[i], String("line ") + String(i + 5))
    var exact = _repeat("x", MAX_LOG_TAIL_LINE)
    var over = exact + "y"
    var cut = _repeat("x", MAX_LOG_TAIL_LINE - CUT_MARK.byte_length()) + "…"
    var two = _tail(String('["') + exact + '","' + over + '"]')
    assert_equal(len(two), 2)
    assert_equal(two[0], exact)
    assert_equal(two[1], cut)


def test_a_log_tail_that_is_not_a_list_of_strings_reads_as_empty() raises:
    # Catches a log tail that is not a list of strings refusing the whole
    # verdict, or being kept: each reads as empty.
    var bad = List[String]()
    bad.append('"one line"')
    bad.append("null")
    bad.append('["a",7]')
    bad.append('{"a":"b"}')
    for i in range(len(bad)):
        assert_equal(len(_tail(bad[i])), 0, bad[i])


def test_step_durations_are_sorted_by_step_name() raises:
    # Catches durations written in the order they were given rather than by step
    # name, a name given twice keeping its first value, and a lookup that finds
    # another step.
    var secs = StepSecs()
    assert_true(secs.is_empty())
    assert_equal(len(secs), 0)
    secs.insert(_name("prepare"), UInt64(3))
    secs.insert(_name("cutover"), UInt64(41))
    secs.insert(_name("verify"), UInt64(5))
    secs.insert(_name("prepare"), UInt64(4))
    assert_equal(len(secs), 3)
    assert_false(secs.is_empty())
    assert_equal(secs.name_at(0).as_str(), "cutover")
    assert_equal(secs.name_at(1).as_str(), "prepare")
    assert_equal(secs.name_at(2).as_str(), "verify")
    assert_equal(secs.secs_at(0), UInt64(41))
    assert_equal(secs.secs_at(1), UInt64(4))
    assert_equal(secs.secs_at(2), UInt64(5))
    assert_equal(secs.get(_name("prepare")).value(), UInt64(4))
    assert_false(secs.get(_name("absent")).__bool__())
    assert_equal(secs.to_json().serialize(), '{"cutover":41,"prepare":4,"verify":5}')
    secs.clear()
    assert_true(secs.is_empty())
    assert_equal(secs.to_json().serialize(), "{}")


def test_step_durations_compare_by_every_entry() raises:
    # Catches durations equal to a map with another name, another duration or
    # another count.
    var a = StepSecs()
    a.insert(_name("prepare"), UInt64(3))
    var b = StepSecs()
    b.insert(_name("prepare"), UInt64(3))
    assert_true(a == b)
    assert_false(a != b)
    b.insert(_name("prepare"), UInt64(4))
    assert_true(a != b)
    var c = StepSecs()
    c.insert(_name("cutover"), UInt64(3))
    assert_true(a != c)
    a.insert(_name("verify"), UInt64(1))
    assert_true(a != c)
    assert_true(a != StepSecs())


def test_step_durations_are_read_from_an_object_of_numbers() raises:
    # Absent and null are the empty map; an object of step names to whole
    # numbers is read in name order, the last value of a name given twice wins
    # (strict or not); more than MAX_STEP_SECS steps are refused. Catches the
    # bound off by one, a key that is no step name accepted, and a duplicate
    # key refused.
    assert_true(StepSecs.from_json(Optional[JsonValue](), True).is_empty())
    assert_true(StepSecs.from_json(Optional[JsonValue](_json("null")), True).is_empty())
    var two = StepSecs.from_json(Optional[JsonValue](_json('{"prepare":3,"cutover":41}')), True)
    assert_equal(two.to_json().serialize(), '{"cutover":41,"prepare":3}')
    var twice = StepSecs.from_json(Optional[JsonValue](_json('{"prepare":3,"prepare":9}')), True)
    assert_equal(twice.to_json().serialize(), '{"prepare":9}')
    var lenient = StepSecs.from_json(Optional[JsonValue](_json('{"prepare":3,"prepare":9}')), False)
    assert_equal(lenient.to_json().serialize(), '{"prepare":9}')

    var most = String("{")
    for i in range(MAX_STEP_SECS):
        if i > 0:
            most += ","
        most += String('"s') + String(i) + '":1'
    assert_equal(len(StepSecs.from_json(Optional[JsonValue](_json(most + "}")), True)), MAX_STEP_SECS)
    assert_equal(_refusal_secs(most + ',"s8":1}'), "too many steps")
    assert_equal(_refusal_secs('{"A":1}'), "not a step name: [a-z0-9_], 1 to 16 bytes")
    assert_equal(
        _refusal_secs(String('{"') + _repeat("a", 17) + '":1}'), "not a step name: [a-z0-9_], 1 to 16 bytes"
    )
    assert_equal(_refusal_secs('{"a":-1}'), "invalid value: integer `-1`, expected u64")
    assert_equal(_refusal_secs('{"a":"1"}'), 'invalid type: string "1", expected u64')
    assert_equal(_refusal_secs("[1]"), "invalid type: sequence, expected a map")


def main() raises:
    test_the_deferrals_of_a_step_are_read_and_written_back()
    test_a_step_that_is_wrong_beyond_its_deferrals_is_refused()
    test_step_runs_compare_by_every_field()
    test_a_deferred_report_is_read_and_written_back()
    test_a_full_local_halt_is_read_and_written_back()
    test_a_local_halt_without_a_usable_reason_keeps_the_halt()
    test_a_local_halt_without_a_usable_age_keeps_the_halt()
    test_a_bad_local_halt_is_refused_by_its_own_reader()
    test_local_halts_compare_by_every_field()
    test_a_lenient_field_is_none_when_it_is_not_its_type()
    test_the_log_tail_is_read_as_a_verdict_reads_it()
    test_a_long_log_tail_keeps_its_last_lines_each_cut_to_the_bound()
    test_a_log_tail_that_is_not_a_list_of_strings_reads_as_empty()
    test_step_durations_are_sorted_by_step_name()
    test_step_durations_compare_by_every_entry()
    test_step_durations_are_read_from_an_object_of_numbers()
    print("test_wire_report_facts: PASS")
