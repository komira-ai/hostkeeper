# =============================================================================
# test_answer_acks.mojo -- the acks of an answer (`acks`): written only when
# there is one, read by the agent that announced `verdict-acks-v1`, and refused
# by the readers that predate it.
# =============================================================================
#
# The port of crates/hostkeeper-wire/src/wire_acks_tests.rs.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from json import JsonValue, parse_json_value

from hostkeeper_wire._json_read import deny_unknown
from hostkeeper_wire.answer import MAX_ACKS, Answer, VerdictAck
from hostkeeper_wire.reply import Reply, ServiceReply
from hostkeeper_wire.version import Version
from hostkeeper_wire.wire_report import MAX_SERVICES, VERDICT_ACKS_FEATURE, OrderId

comptime ORDER_ID_REFUSAL: StaticString = "not an order id: [A-Za-z0-9._-], 1 to 64 bytes"


def _ack(service: String, order: String, order_try: UInt64) -> VerdictAck:
    return VerdictAck(service.copy(), OrderId.parse(order).value().copy(), order_try)


def _answer(text: String) raises -> Answer:
    return Answer.parse_json(text)


def _refusal(text: String) raises -> String:
    try:
        _ = Answer.parse_json(text)
    except e:
        return e.text.copy()
    raise Error("read as an answer: " + text)


def _featured() -> Answer:
    var answer = Answer.of(ServiceReply.nothing())
    var features = List[String]()
    features.append(String(VERDICT_ACKS_FEATURE))
    answer.features = Optional[List[String]](features^)
    return answer^


def _frozen_reader_reads(text: String) raises -> Bool:
    """Whether the answer reader of an agent that predates `features`, `halts` and `acks` (strict, as shipped: the
    members `reply`, `service` and `version`, no other) reads `text`."""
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


def _service_reply_reads(text: String) -> Bool:
    try:
        _ = ServiceReply.parse_json(text)
    except:
        return False
    return True


def _reply_reads(text: String) -> Bool:
    try:
        _ = Reply.parse_json(text)
    except:
        return False
    return True


def test_an_answer_without_acks_is_written_as_it_was() raises:
    # Catches `acks` written when it is empty, which would change the bytes
    # every agent reads today: an answer that acknowledges nothing is the reply
    # alone, or the reply and `features`, as it was before the field existed.
    assert_equal(Answer.of(ServiceReply.nothing()).write(), '{"reply":"nothing"}')
    assert_equal(_featured().write(), '{"reply":"nothing","features":["verdict-acks-v1"]}')


def test_acks_are_written_last_and_read_back() raises:
    # Catches the acks lost, misplaced or reordered on the way out: they follow
    # `features` and `halts`, in the order the coordinator gave them, each with
    # its service, order id and try, and are read back as written.
    var sent = _featured()
    sent.reply = ServiceReply.update(Optional[String]("web"), Version.parse("2.0"))
    sent.halts.insert("web", UInt64(3))
    sent.acks.append(_ack("web", "update-web-1.0", UInt64(2)))
    sent.acks.append(_ack("db", "force-1", UInt64(1)))
    var text = sent.write()
    assert_equal(
        text,
        String('{"reply":"update","service":"web","version":"2.0",')
        + '"features":["verdict-acks-v1"],"halts":{"web":3},'
        + '"acks":[{"service":"web","order_id":"update-web-1.0","order_try":2},'
        + '{"service":"db","order_id":"force-1","order_try":1}]}',
    )
    assert_true(_answer(text) == sent)


def test_an_answer_without_acks_reads_with_none() raises:
    # Catches a new agent refusing the answer of a coordinator that predates
    # `acks`: an answer without the key reads with none.
    var texts = List[String]()
    texts.append('{"reply":"nothing"}')
    texts.append('{"reply":"nothing","features":["verdict-acks-v1"]}')
    texts.append('{"reply":"nothing","features":["halt-v1"],"halts":{"kbf":1}}')
    for i in range(len(texts)):
        assert_equal(len(_answer(texts[i]).acks), 0, texts[i])


def _one(body: String) -> String:
    return String('{"reply":"nothing","acks":[') + body + "]}"


def test_a_bad_ack_is_refused() raises:
    # Catches an ack the agent could misapply taken into the answer: one whose
    # service is not a service's name, whose order id is not one, whose try is
    # not a number, with a key it does not know or without one it needs, listed
    # twice, or more than one per service a heartbeat lists. Each refuses the
    # whole answer, with the reason.
    var good = '{"service":"web","order_id":"o-1","order_try":1}'
    var read = _answer(_one(good)).acks.copy()
    assert_equal(len(read), 1)
    assert_true(read[0] == _ack("web", "o-1", UInt64(1)))
    assert_equal(
        _refusal(_one('{"service":"Web!","order_id":"o-1","order_try":1}')),
        "an ack's service is not a service name",
    )
    assert_equal(
        _refusal(_one('{"service":"web","order_id":"o 1","order_try":1}')), String(ORDER_ID_REFUSAL)
    )
    assert_equal(
        _refusal(_one('{"service":"web","order_id":"o-1","order_try":"1"}')),
        'invalid type: string "1", expected u64',
    )
    assert_equal(
        _refusal(_one('{"service":"web","order_id":"o-1","order_try":-1}')),
        "invalid value: integer `-1`, expected u64",
    )
    assert_equal(
        _refusal(_one('{"service":"web","order_id":"o-1","order_try":1,"x":1}')),
        "unknown field `x`, expected one of `service`, `order_id`, `order_try`",
    )
    assert_equal(_refusal(_one('{"service":"web","order_id":"o-1"}')), "missing field `order_try`")
    assert_equal(_refusal(_one('{"order_id":"o-1","order_try":1}')), "missing field `service`")
    assert_equal(_refusal(_one('{"service":"web","order_try":1}')), "missing field `order_id`")
    assert_equal(_refusal(_one(good + "," + good)), "an ack is listed twice")
    assert_equal(_refusal(_one("7")), "invalid type: integer `7`, expected struct VerdictAck")
    assert_equal(
        _refusal('{"reply":"nothing","acks":{"a":1}}'),
        "invalid type: map, expected a sequence",
    )
    assert_equal(
        _refusal('{"reply":"nothing","acks":null}'),
        "invalid type: null, expected a sequence",
    )
    assert_equal(
        _refusal(_one('{"service":3,"order_id":"o-1","order_try":1}')),
        "invalid type: integer `3`, expected a string",
    )


def test_acks_up_to_the_most_are_read_and_one_over_is_refused() raises:
    # Catches the cap on acks off by one, or missing: MAX_ACKS acks (one of each
    # service a heartbeat lists and the legacy service's) are read, one more is
    # refused.
    assert_equal(MAX_ACKS, MAX_SERVICES + 1)
    var most = String()
    for n in range(MAX_ACKS):
        if n > 0:
            most += ","
        most += String('{"service":"s') + String(n) + '","order_id":"o-1","order_try":1}'
    assert_equal(len(_answer(_one(most)).acks), MAX_ACKS)
    var over = most + ',{"service":"over","order_id":"o-1","order_try":1}'
    assert_equal(_refusal(_one(over)), "too many acks")


def test_the_readers_that_predate_acks_refuse_it() raises:
    # Catches `acks` sent to an agent that did not announce it: every reader that
    # predates it refuses the answer, so the coordinator must leave the key out
    # for such an agent.
    var text = '{"reply":"nothing","acks":[{"service":"web","order_id":"o-1","order_try":1}]}'
    assert_false(_frozen_reader_reads(text))
    assert_true(_frozen_reader_reads('{"reply":"nothing"}'))
    assert_false(_service_reply_reads(text))
    assert_false(_reply_reads(text))
    assert_true(_service_reply_reads('{"reply":"nothing"}'))
    assert_true(_reply_reads('{"reply":"nothing"}'))


def test_acks_do_not_change_the_reply() raises:
    # Catches acks taken for part of the reply: an answer with acks equals the
    # reply it carries.
    var acked = _featured()
    acked.acks.append(_ack("web", "o-1", UInt64(1)))
    assert_true(acked.same_as_reply(ServiceReply.nothing()))
    assert_true(acked.same_as(Reply.nothing()))
    assert_false(acked.same_as(Reply.update(Version.parse("1.0"))))
    assert_false(acked.same_as_reply(ServiceReply.update(Optional[String](), Version.parse("1.0"))))
    assert_true(acked != _featured())
    assert_false(acked == _featured())


def test_acks_order_by_service_then_order_id_then_try() raises:
    # Catches the derived order of a verdict ack lost: service first, then order
    # id, then try; equal acks are neither less.
    var a = _ack("db", "force-1", UInt64(1))
    assert_true(a < _ack("web", "a-1", UInt64(1)))
    assert_false(_ack("web", "a-1", UInt64(1)) < a)
    assert_true(_ack("web", "a-1", UInt64(9)) < _ack("web", "b-1", UInt64(1)))
    assert_false(_ack("web", "b-1", UInt64(1)) < _ack("web", "a-1", UInt64(9)))
    assert_true(_ack("web", "a-1", UInt64(1)) < _ack("web", "a-1", UInt64(2)))
    assert_false(_ack("web", "a-1", UInt64(2)) < _ack("web", "a-1", UInt64(1)))
    assert_false(a < a)
    assert_true(a == _ack("db", "force-1", UInt64(1)))
    assert_true(a != _ack("web", "force-1", UInt64(1)))
    assert_true(a != _ack("db", "force-2", UInt64(1)))
    assert_true(a != _ack("db", "force-1", UInt64(2)))
    assert_equal(a.to_json().serialize(), '{"service":"db","order_id":"force-1","order_try":1}')


def main() raises:
    test_an_answer_without_acks_is_written_as_it_was()
    test_acks_are_written_last_and_read_back()
    test_an_answer_without_acks_reads_with_none()
    test_a_bad_ack_is_refused()
    test_acks_up_to_the_most_are_read_and_one_over_is_refused()
    test_the_readers_that_predate_acks_refuse_it()
    test_acks_do_not_change_the_reply()
    test_acks_order_by_service_then_order_id_then_try()
    print("test_answer_acks: PASS")
