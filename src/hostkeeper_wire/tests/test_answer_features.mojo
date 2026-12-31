# =============================================================================
# test_answer_features.mojo -- the features of an answer: what an old reader does
# with them, what a new one refuses, and that an answer equals the reply it
# carries.
# =============================================================================
#
# The port of the answer parts of crates/hostkeeper-wire/src/
# wire_features_tests.rs. The tests of the heartbeat's facts in that file (the
# strict and the loose read of `agent_features`, `step`, `commit`, and the beat's
# size) are ported with the heartbeat; the feature bounds are tested by
# test_wire_report_names.mojo.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from json import JsonValue, parse_json_value

from hostkeeper_wire._json_read import deny_unknown
from hostkeeper_wire.answer import Answer
from hostkeeper_wire.reply import Reply, ServiceReply
from hostkeeper_wire.version import Version
from hostkeeper_wire.wire_report import MAX_FEATURES


def _v(text: String) raises -> Version:
    return Version.parse(text)


def _answers() raises -> List[ServiceReply]:
    var replies = List[ServiceReply]()
    replies.append(ServiceReply.nothing())
    replies.append(ServiceReply.update(Optional[String](), _v("2.0")))
    replies.append(ServiceReply.update(Optional[String]("db"), _v("2.0")))
    return replies^


def _refusal(text: String) raises -> String:
    try:
        _ = Answer.parse_json(text)
    except e:
        return e.text.copy()
    raise Error("read as an answer: " + text)


def _frozen_service_reply_reads(text: String) raises -> Bool:
    """Whether the strict reader of the services agent (`reply`, `service`, `version`, no other) reads `text`."""
    var value = parse_json_value(text)
    var allowed = List[String]()
    allowed.append("reply")
    allowed.append("service")
    allowed.append("version")
    try:
        deny_unknown(value, allowed)
    except:
        return False
    return True


def _frozen_reply_reads(text: String) raises -> Bool:
    """Whether the strict reader of v0.0.18 (`reply` and `version`, no other) reads `text`."""
    var value = parse_json_value(text)
    var allowed = List[String]()
    allowed.append("reply")
    allowed.append("version")
    try:
        deny_unknown(value, allowed)
    except:
        return False
    return True


def _reply_reads(text: String) -> Bool:
    try:
        _ = Reply.parse_json(text)
    except:
        return False
    return True


def _service_reply_reads(text: String) -> Bool:
    try:
        _ = ServiceReply.parse_json(text)
    except:
        return False
    return True


def test_an_answer_without_features_is_the_reply_and_an_old_agents_strict_reader_parses_it() raises:
    # Catches a `features` key reaching an agent that did not ask: an answer
    # without features is the bytes of the reply alone, and each frozen strict
    # reader of the old agents parses it.
    var replies = _answers()
    for i in range(len(replies)):
        var bytes = Answer.of(replies[i].copy()).write()
        assert_equal(bytes, replies[i].write())
        assert_false("features" in bytes)
        assert_true(_frozen_service_reply_reads(bytes), bytes)
        var names_a_service = replies[i].service().__bool__()
        if not names_a_service:
            assert_true(_frozen_reply_reads(bytes), bytes)
            assert_true(_reply_reads(bytes), bytes)


def test_an_old_agents_strict_reader_refuses_a_reply_with_features() raises:
    # Pins why the gate exists: an old agent's strict reader refuses `features`,
    # even empty.
    var texts = List[String]()
    texts.append('{"reply":"nothing","features":[]}')
    texts.append('{"reply":"update","version":"2.0","features":["x"]}')
    for i in range(len(texts)):
        assert_false(_frozen_reply_reads(texts[i]))
        assert_false(_frozen_service_reply_reads(texts[i]))
        assert_false(_reply_reads(texts[i]))
        assert_false(_service_reply_reads(texts[i]))


def test_an_answer_with_features_names_them_after_the_reply_and_reads_back() raises:
    # Catches `features` written under another name or position, or lost on the
    # way back: the reply's keys come first, `features` after them (an empty list
    # is still written), and a new agent's reader returns what was written.
    var empty = Answer.of(ServiceReply.nothing())
    empty.features = Optional[List[String]](List[String]())
    assert_equal(empty.write(), '{"reply":"nothing","features":[]}')
    assert_true(Answer.parse_json('{"reply":"nothing","features":[]}') == empty)

    var one = Answer.of(ServiceReply.update(Optional[String]("db"), _v("2.0")))
    var names = List[String]()
    names.append("deferred-v1")
    one.features = Optional[List[String]](names^)
    var text = '{"reply":"update","service":"db","version":"2.0","features":["deferred-v1"]}'
    assert_equal(one.write(), text)
    assert_true(Answer.parse_json(text) == one)


def test_the_answer_reader_refuses_an_unknown_key_a_bad_feature_and_a_bad_reply() raises:
    # Catches the answer reader accepting what no coordinator sends.
    var texts = List[String]()
    texts.append('{"reply":"nothing","other":1}')
    texts.append('{"reply":"nothing","features":["Upper"]}')
    texts.append('{"reply":"nothing","features":["a","a"]}')
    texts.append('{"reply":"nothing","version":"1.0"}')
    texts.append('{"reply":"update"}')
    for i in range(len(texts)):
        _ = _refusal(texts[i])
    assert_equal(
        _refusal('{"reply":"nothing","other":1}'),
        "unknown field `other`, expected one of `reply`, `service`, `version`, `order_id`, `order_try`,"
        + " `package_digest`, `features`, `halts`, `acks`",
    )
    assert_equal(_refusal('{"reply":"nothing","features":["Upper"]}'), "not a feature name")
    assert_equal(_refusal('{"reply":"nothing","features":["a","a"]}'), "a feature is listed twice")
    assert_equal(_refusal('{"reply":"nothing","version":"1.0"}'), "a reply of nothing carries no service or version")
    assert_equal(_refusal('{"reply":"update"}'), "an update reply carries a version")
    assert_equal(_refusal('{"reply":"nothing","features":"a"}'), 'invalid type: string "a", expected a sequence')
    assert_equal(_refusal('{"reply":"nothing","features":[1]}'), "invalid type: integer `1`, expected a string")


def test_an_answer_reads_the_most_features_and_refuses_one_more() raises:
    # Catches the feature bound of an answer off by one: MAX_FEATURES names are
    # read, one more is refused.
    var most = String('{"reply":"nothing","features":[')
    for i in range(MAX_FEATURES):
        if i > 0:
            most += ","
        most += String('"f') + String(i) + '"'
    var at = Answer.parse_json(most + "]}")
    assert_equal(len(at.features.value()), MAX_FEATURES)
    assert_equal(_refusal(most + ',"over"]}'), "too many features")


def test_an_answer_equals_the_reply_it_carries() raises:
    # Catches an answer compared by its features: equality with a reply is about
    # the reply.
    var answer = Answer.of(ServiceReply.nothing())
    var names = List[String]()
    names.append("x")
    answer.features = Optional[List[String]](names^)
    assert_true(answer.same_as_reply(ServiceReply.nothing()))
    assert_true(answer.same_as(Reply.nothing()))
    assert_false(answer.same_as(Reply.update(_v("1.0"))))


def main() raises:
    test_an_answer_without_features_is_the_reply_and_an_old_agents_strict_reader_parses_it()
    test_an_old_agents_strict_reader_refuses_a_reply_with_features()
    test_an_answer_with_features_names_them_after_the_reply_and_reads_back()
    test_the_answer_reader_refuses_an_unknown_key_a_bad_feature_and_a_bad_reply()
    test_an_answer_reads_the_most_features_and_refuses_one_more()
    test_an_answer_equals_the_reply_it_carries()
    print("test_answer_features: PASS")
