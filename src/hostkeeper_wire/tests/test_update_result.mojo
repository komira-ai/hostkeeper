# =============================================================================
# test_update_result.mojo -- the result of the last update: its detail, log
# tail, order, refusals, equality and spelling.
# =============================================================================
#
# The port of crates/hostkeeper-wire/src/wire_detail_tests.rs,
# wire_verdict_tests.rs, the refusal tests of wire_try_tests.rs and
# wire_local_halt_tests.rs, and the update-result part of wire_features_tests.rs,
# with tests of the result written with every field and of the refusals of its
# reader.
#
# A result is equal to another when every field but `detail` and `log_tail` is:
# they are prose for people. `phase`, `class`, `reason`, `order_id`, `order_try`,
# `detail` and `log_tail` read as absent (or empty) when they are bad, so a newer
# agent's verdict never costs the host its heartbeat.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from json import JsonValue, parse_json_value

from hostkeeper_wire.version import Version
from hostkeeper_wire.wire import (
    HALTED_REFUSAL,
    Outcome,
    TRY_REFUSALS,
    UpdateResult,
)
from hostkeeper_wire.wire_report import (
    CUT_MARK,
    Class,
    MAX_DETAIL_BYTES,
    MAX_LOG_TAIL_LINE,
    MAX_LOG_TAIL_LINES,
    MAX_ORDER_ID,
    OrderId,
    Phase,
    StepDeferrals,
    StepRun,
    Token,
    cut_marked,
    cut_text,
)


def _v(text: String) raises -> Version:
    return Version.parse(text)


def _repeat(text: String, count: Int) -> String:
    var out = String()
    for _ in range(count):
        out += text
    return out^


def _read(text: String) raises -> UpdateResult:
    return UpdateResult.from_json(parse_json_value(text))


def _step(text: String) raises -> StepRun:
    return StepRun.from_json(parse_json_value(text))


def _refusal(text: String) raises -> String:
    """The message the JSON `text` is refused with as an update result; raises when it is read."""
    var message = Optional[String]()
    var document = parse_json_value(text)
    try:
        _ = UpdateResult.from_json(document)
    except e:
        message = Optional[String](e.text.copy())
    if not message:
        raise Error(String("read as an update result: ") + text)
    return message.take()


def _result(outcome: Outcome, reason: String) raises -> UpdateResult:
    """A result of `2.0` with the reason `reason`, none when it is no token."""
    var result = UpdateResult(_v("2.0"), outcome)
    result.reason = Token.parse(reason)
    return result^


def test_the_detail_of_a_verdict_is_read_and_written_back() raises:
    # A verdict with a detail is read and written back byte for byte, and one
    # without writes no `detail`. Catches the detail lost on reading or on
    # writing back, and a key written for none.
    var text = (
        '{"target":"2.0","outcome":"failed","phase":"halt","reason":"state_invalid",'
        '"detail":"state_root: owned by uid 501"}'
    )
    var result = _read(text)
    assert_equal(result.detail.value(), "state_root: owned by uid 501")
    assert_equal(result.to_json().serialize(), text)
    var none = '{"target":"2.0","outcome":"failed"}'
    assert_false(Bool(_read(none).detail))
    assert_equal(_read(none).to_json().serialize(), none)


def _detail_of(detail: String) raises -> String:
    var text = String('{"target":"2.0","outcome":"failed","detail":"') + detail + '"}'
    return _read(text).detail.value()


def test_a_long_detail_is_cut_to_the_bound_at_a_character_boundary_with_a_mark() raises:
    # A detail of `MAX_DETAIL_BYTES` is kept, one a byte over is cut to the bound
    # ending in the mark, and one whose last character kept would cross the room
    # left for the mark is cut before that character. Catches a detail kept whole
    # however long it is, one cut inside a character, one of exactly the bound
    # being cut, and a cut a reader cannot tell from a whole text.
    assert_equal(String(CUT_MARK), "…")
    assert_equal(String(CUT_MARK).byte_length(), 3)
    var room = MAX_DETAIL_BYTES - 3
    var exact = _repeat("x", MAX_DETAIL_BYTES)
    assert_equal(_detail_of(exact), exact)
    var over = _detail_of(exact + "y")
    assert_equal(over, _repeat("x", room) + "…")
    assert_equal(over.byte_length(), MAX_DETAIL_BYTES)
    var straddling = _repeat("x", room - 1) + "é" + _repeat("y", 10)
    assert_equal(_detail_of(straddling), _repeat("x", room - 1) + "…")
    assert_equal(_detail_of(""), "")
    assert_equal(cut_text("é", 1), "")
    assert_equal(cut_text("ab", 5), "ab")
    assert_equal(cut_marked("abcdef", 6), "abcdef")
    assert_equal(cut_marked("abcdefg", 6), "abc…")
    assert_equal(cut_marked("abcd", 3), "…")
    assert_equal(cut_marked("abcd", 2), "")
    assert_equal(cut_marked("abc", 3), "abc")


def test_a_detail_that_is_not_text_reads_as_absent() raises:
    # A detail that is a number, `null` or a list reads as absent and the rest of
    # the verdict stands. Catches a detail that is not text refusing the whole
    # verdict, or being kept.
    var cases = List[String]()
    cases.append('{"target":"2.0","outcome":"failed","reason":"bad_unit","detail":7}')
    cases.append('{"target":"2.0","outcome":"failed","reason":"bad_unit","detail":null}')
    cases.append('{"target":"2.0","outcome":"failed","reason":"bad_unit","detail":["a"]}')
    for i in range(len(cases)):
        var result = _read(cases[i])
        assert_false(Bool(result.detail), cases[i])
        assert_true(result.outcome == Outcome.FAILED, cases[i])
        assert_equal(result.reason.value().as_str(), "bad_unit", cases[i])


def test_two_verdicts_that_differ_only_in_their_detail_are_equal() raises:
    # Two verdicts that differ only in their detail are equal, and two that
    # differ in any other field are not. Catches a halt or an acknowledgement that
    # no longer matches its verdict because one copy holds the detail and the
    # other not (one stored before the field existed).
    var stored = _read('{"target":"2.0","outcome":"failed","reason":"state_invalid"}')
    var said = _read('{"target":"2.0","outcome":"failed","reason":"state_invalid","detail":"why"}')
    assert_true(stored == said)
    assert_false(stored != said)
    var others = List[String]()
    others.append('{"target":"2.1","outcome":"failed","reason":"state_invalid","detail":"why"}')
    others.append('{"target":"2.0","outcome":"succeeded","reason":"state_invalid","detail":"why"}')
    others.append('{"target":"2.0","outcome":"failed","phase":"halt","reason":"state_invalid"}')
    others.append('{"target":"2.0","outcome":"failed","class":"release","reason":"state_invalid"}')
    others.append('{"target":"2.0","outcome":"failed","reason":"bad_unit","detail":"why"}')
    others.append('{"target":"2.0","outcome":"failed","reason":"state_invalid","order_id":"o-1"}')
    others.append('{"target":"2.0","outcome":"failed","reason":"state_invalid","order_try":2}')
    for i in range(len(others)):
        assert_true(stored != _read(others[i]), others[i])
        assert_false(stored == _read(others[i]), others[i])


def test_the_deferrals_of_a_step_are_read_and_written_back() raises:
    # A step with deferrals is read and written back byte for byte; a reason that
    # is no token, a detail that is not text and a time that is not a whole number
    # each read as absent; deferrals that are not an object read as none; a long
    # detail is cut with the mark as a verdict's is; a step with no deferrals
    # writes no key. Catches the deferrals of a running `verify` lost on reading
    # or writing back, a bad field of them costing the step, and an agent that
    # predates them read as deferring.
    var text = (
        '{"name":"verify","attempt":3,"deferrals":{"count":2,"reason":"provider_busy","detail":"read refused",'
        '"since_unix":1790000000}}'
    )
    var read = _step(text)
    var want = StepDeferrals(
        UInt32(2), Token.parse("provider_busy"), Optional[String]("read refused"), Optional[UInt64](UInt64(1790000000))
    )
    assert_true(read.deferrals.value() == want)
    assert_equal(read.to_json().serialize(), text)
    var bad = _step(
        '{"name":"verify","attempt":3,"deferrals":{"count":2,"reason":"Not A Token","detail":7,"since_unix":"soon"}}'
    )
    assert_true(bad.deferrals.value() == StepDeferrals(UInt32(2), Optional[Token](), Optional[String](), Optional[UInt64]()))
    assert_false(Bool(_step('{"name":"verify","attempt":3,"deferrals":"many"}').deferrals))
    var long = _repeat("z", MAX_DETAIL_BYTES + 1)
    var long_step = _step(String('{"name":"verify","attempt":1,"deferrals":{"count":1,"detail":"') + long + '"}}')
    assert_equal(long_step.deferrals.value().detail.value(), cut_marked(long, MAX_DETAIL_BYTES))
    var older = '{"name":"verify","attempt":3}'
    assert_false(Bool(_step(older).deferrals))
    assert_equal(_step(older).to_json().serialize(), older)


def test_the_log_tail_of_a_verdict_is_read_and_written_back() raises:
    # A verdict with lines is written back byte for byte, and one without writes
    # no `log_tail`. Catches the end of a hook's standard error lost on reading or
    # on writing back, and a key written for none.
    var text = (
        '{"target":"2.0","outcome":"failed","phase":"gate_release","reason":"not_ready",'
        '"log_tail":["GET /readyz: 503","cache lock held"]}'
    )
    var result = _read(text)
    assert_equal(len(result.log_tail), 2)
    assert_equal(result.log_tail[0], "GET /readyz: 503")
    assert_equal(result.log_tail[1], "cache lock held")
    assert_equal(result.to_json().serialize(), text)
    var none = '{"target":"2.0","outcome":"failed"}'
    assert_equal(len(_read(none).log_tail), 0)
    assert_equal(_read(none).to_json().serialize(), none)


def test_a_long_log_tail_keeps_its_last_lines_each_cut_to_the_bound() raises:
    # Of 25 lines, the last `MAX_LOG_TAIL_LINES` are kept; a line of
    # `MAX_LOG_TAIL_LINE` bytes is kept and one a byte longer is cut to the bound
    # with the mark. Catches a log tail kept whole however long it is, the first
    # lines kept instead of the last, and a long line kept whole.
    assert_equal(MAX_LOG_TAIL_LINES, 20)
    assert_equal(MAX_LOG_TAIL_LINE, 200)
    var lines = List[String]()
    var quoted = List[String]()
    for n in range(25):
        lines.append(String("line ") + String(n))
        quoted.append(String('"line ') + String(n) + '"')
    var text = String('{"target":"2.0","outcome":"failed","log_tail":[') + String(",").join(quoted) + "]}"
    var kept = _read(text).log_tail.copy()
    assert_equal(len(kept), 20)
    for i in range(20):
        assert_equal(kept[i], lines[i + 5])
    var exact = _repeat("x", MAX_LOG_TAIL_LINE)
    var over = exact + "y"
    var long_text = (
        String('{"target":"2.0","outcome":"failed","log_tail":["') + exact + '","' + over + '"]}'
    )
    var long_tail = _read(long_text).log_tail.copy()
    assert_equal(len(long_tail), 2)
    assert_equal(long_tail[0], exact)
    assert_equal(long_tail[1], _repeat("x", MAX_LOG_TAIL_LINE - 3) + "…")


def test_a_log_tail_that_is_not_a_list_of_strings_reads_as_empty() raises:
    # A log tail that is a text, `null` or a list holding a number reads as empty
    # and the rest of the verdict stands. Catches a log tail that is not a list of
    # strings refusing the whole verdict, or being kept.
    var cases = List[String]()
    cases.append('{"target":"2.0","outcome":"failed","reason":"bad_unit","log_tail":"one line"}')
    cases.append('{"target":"2.0","outcome":"failed","reason":"bad_unit","log_tail":null}')
    cases.append('{"target":"2.0","outcome":"failed","reason":"bad_unit","log_tail":["a",7]}')
    for i in range(len(cases)):
        var result = _read(cases[i])
        assert_equal(len(result.log_tail), 0, cases[i])
        assert_equal(result.reason.value().as_str(), "bad_unit", cases[i])


def test_two_verdicts_that_differ_only_in_their_log_tail_are_equal() raises:
    # Two verdicts that differ only in their log tail are equal. Catches a halt or
    # an acknowledgement that no longer matches its verdict because one copy holds
    # the log tail and the other not (one stored before the field existed).
    var stored = _read('{"target":"2.0","outcome":"failed","reason":"not_ready"}')
    var said = _read('{"target":"2.0","outcome":"failed","reason":"not_ready","log_tail":["why"]}')
    assert_true(stored == said)


def test_the_order_of_a_verdict_is_read_and_written_back() raises:
    # The order id and try of a verdict are read and written back byte for byte.
    # Catches the order of a verdict lost on reading or on writing back.
    var text = '{"target":"2.0","outcome":"failed","order_id":"o-17.a_b","order_try":2}'
    var result = _read(text)
    assert_equal(result.order_id.value().as_str(), "o-17.a_b")
    assert_equal(result.order_try.value(), UInt64(2))
    assert_equal(result.to_json().serialize(), text)


def test_a_bad_order_id_or_try_reads_as_absent() raises:
    # An order id that is empty, has a space or is not text, and a try that is
    # negative, a text, `null` or a fraction, each read as absent and the rest of
    # the verdict stands. Catches a bad order id or try refusing the whole
    # verdict, or being kept.
    var cases = List[String]()
    cases.append('{"target":"2.0","outcome":"failed","order_id":"","order_try":-1}')
    cases.append('{"target":"2.0","outcome":"failed","order_id":"a b","order_try":"2"}')
    cases.append('{"target":"2.0","outcome":"failed","order_id":7,"order_try":null}')
    cases.append('{"target":"2.0","outcome":"failed","order_id":null,"order_try":1.5}')
    for i in range(len(cases)):
        var result = _read(cases[i])
        assert_true(result == UpdateResult(_v("2.0"), Outcome.FAILED), cases[i])
        assert_false(Bool(result.order_id), cases[i])
        assert_false(Bool(result.order_try), cases[i])


def test_a_verdict_without_an_order_is_written_as_before() raises:
    # A verdict with no order is written as `{"target":...,"outcome":...}` and
    # nothing more. Catches an absent order written as `null`, which would change
    # the bytes an updater that predates it, and the ops file, hold.
    var result = UpdateResult(_v("2.0"), Outcome.FAILED)
    assert_equal(result.to_json().serialize(), '{"target":"2.0","outcome":"failed"}')


def test_an_order_id_is_one_to_sixty_four_bytes_of_its_characters() raises:
    # The order id's rule at its bounds: 64 bytes are an id, 65 or none are not,
    # and a slash, a space, a plus, a newline and a non-ASCII letter are not
    # characters of one; the refusal says what an order id is. Catches the rule
    # loosened or tightened at its bounds.
    var longest = _repeat("a", MAX_ORDER_ID)
    assert_equal(OrderId.parse(longest).value().as_str(), longest)
    assert_false(Bool(OrderId.parse(longest + "a")))
    assert_false(Bool(OrderId.parse("")))
    var bad = List[String]()
    bad.append("a/b")
    bad.append("a b")
    bad.append("a+b")
    bad.append("a\nb")
    bad.append("é")
    for i in range(len(bad)):
        assert_false(Bool(OrderId.parse(bad[i])), bad[i])
    var message = String()
    try:
        _ = OrderId.from_json(JsonValue.from_string("a:b"))
    except e:
        message = e.text.copy()
    assert_equal(message, "not an order id: [A-Za-z0-9._-], 1 to 64 bytes")
    assert_equal(OrderId.from_json(JsonValue.from_string("Z-9")).as_str(), "Z-9")


def test_only_a_phase_less_failure_for_the_try_is_a_try_refusal() raises:
    # `try_conflict` and `stale_try`, failed with no phase and no class, are try
    # refusals; the same reasons with a phase, with a class, or on a success are
    # not, nor a phase-less failure for another reason or for none. Catches a
    # refusal rule that passes over more than a refusal for the try.
    var reasons = TRY_REFUSALS()
    assert_equal(len(reasons), 2)
    assert_equal(reasons[0], "try_conflict")
    assert_equal(reasons[1], "stale_try")
    for i in range(len(reasons)):
        assert_true(_result(Outcome.FAILED, reasons[i]).is_try_refusal(), reasons[i])
        var phased = _result(Outcome.FAILED, reasons[i])
        phased.phase = Optional[Phase](Phase.BEFORE_COMMIT)
        assert_false(phased.is_try_refusal(), reasons[i] + " in a phase")
        var classed = _result(Outcome.FAILED, reasons[i])
        classed.class_ = Optional[Class](Class.RELEASE)
        assert_false(classed.is_try_refusal(), reasons[i] + " with a class")
        assert_false(_result(Outcome.SUCCEEDED, reasons[i]).is_try_refusal(), reasons[i] + " on a success")
    assert_false(_result(Outcome.FAILED, "busy").is_try_refusal())
    assert_false(_result(Outcome.FAILED, "").is_try_refusal())


def test_only_a_phase_less_classless_halted_failure_is_a_halted_refusal() raises:
    # Only a failure with no phase, no class and the reason `halted` is the
    # halted refusal; a success, a phase, a class, another reason or none is not.
    # Catches a halted refusal that passes over more than the refusal of a halt.
    assert_equal(String(HALTED_REFUSAL), "halted")
    assert_true(_result(Outcome.FAILED, "halted").is_halted_refusal())
    assert_false(_result(Outcome.SUCCEEDED, "halted").is_halted_refusal())
    var phased = _result(Outcome.FAILED, "halted")
    phased.phase = Optional[Phase](Phase.HALT)
    assert_false(phased.is_halted_refusal())
    var classed = _result(Outcome.FAILED, "halted")
    classed.class_ = Optional[Class](Class.RELEASE)
    assert_false(classed.is_halted_refusal())
    assert_false(_result(Outcome.FAILED, "busy").is_halted_refusal())
    assert_false(_result(Outcome.FAILED, "").is_halted_refusal())


def test_a_result_with_every_field_is_written_in_struct_order() raises:
    # A result with every field is written in the order of the Rust struct's
    # fields and reads back equal field for field, including the prose its
    # equality ignores. Catches a field written out of order, skipped, or lost on
    # the way back.
    var text = (
        '{"target":"2.0","outcome":"failed","phase":"after_commit","class":"environment","reason":"bad_unit",'
        '"order_id":"o-1","order_try":3,"detail":"why","log_tail":["a","b"]}'
    )
    var result = _read(text)
    assert_equal(result.to_json().serialize(), text)
    assert_true(result.phase.value() == Phase.AFTER_COMMIT)
    assert_true(result.class_.value() == Class.ENVIRONMENT)
    var again = _read(result.to_json().serialize())
    assert_true(again == result)
    assert_equal(again.detail.value(), "why")
    assert_equal(len(again.log_tail), 2)
    assert_true(result.copy() == result)


def test_the_refusals_of_an_update_result_say_what_was_wrong() raises:
    # A result that is an empty array, one missing `target` or `outcome`, one with an
    # outcome that is none, one with a target that is no version, and one that
    # names a field twice are each refused with serde's text; a field named twice
    # inside a lenient value keeps the last. Catches a refusal that names the
    # wrong field, and a lenient field that refuses a duplicate it must keep.
    assert_equal(_refusal("[]"), "invalid length 0, expected struct UpdateResult with 9 elements")
    assert_equal(_refusal('{"outcome":"failed"}'), "missing field `target`")
    assert_equal(_refusal('{"target":"2.0"}'), "missing field `outcome`")
    assert_equal(
        _refusal('{"target":"2.0","outcome":"done"}'),
        "unknown variant `done`, expected `succeeded` or `failed`",
    )
    assert_equal(_refusal('{"target":"x","outcome":"failed"}'), String(_target_refusal()))
    assert_equal(_refusal('{"target":"2.0","target":"2.1","outcome":"failed"}'), "duplicate field `target`")
    assert_equal(
        _refusal('{"target":"2.0","outcome":"failed","phase":"halt","phase":"after_commit"}'),
        "duplicate field `phase`",
    )
    var nested = UpdateResult.from_json(
        parse_json_value('{"target":"2.0","outcome":"failed","phase":"halt","phase":"after_commit"}'), False
    )
    assert_true(nested.phase.value() == Phase.AFTER_COMMIT)


def _target_refusal() -> String:
    """The text a version that starts with a letter is refused with."""
    try:
        _ = Version.parse("x")
    except e:
        return String(e)
    return String()


def main() raises:
    test_the_detail_of_a_verdict_is_read_and_written_back()
    test_a_long_detail_is_cut_to_the_bound_at_a_character_boundary_with_a_mark()
    test_a_detail_that_is_not_text_reads_as_absent()
    test_two_verdicts_that_differ_only_in_their_detail_are_equal()
    test_the_deferrals_of_a_step_are_read_and_written_back()
    test_the_log_tail_of_a_verdict_is_read_and_written_back()
    test_a_long_log_tail_keeps_its_last_lines_each_cut_to_the_bound()
    test_a_log_tail_that_is_not_a_list_of_strings_reads_as_empty()
    test_two_verdicts_that_differ_only_in_their_log_tail_are_equal()
    test_the_order_of_a_verdict_is_read_and_written_back()
    test_a_bad_order_id_or_try_reads_as_absent()
    test_a_verdict_without_an_order_is_written_as_before()
    test_an_order_id_is_one_to_sixty_four_bytes_of_its_characters()
    test_only_a_phase_less_failure_for_the_try_is_a_try_refusal()
    test_only_a_phase_less_classless_halted_failure_is_a_halted_refusal()
    test_a_result_with_every_field_is_written_in_struct_order()
    test_the_refusals_of_an_update_result_say_what_was_wrong()
    print("test_update_result: PASS")
