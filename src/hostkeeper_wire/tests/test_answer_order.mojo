# =============================================================================
# test_answer_order.mojo -- the order terms of an update answer (`order_id`,
# `order_try`, `package_digest`) and the `order-v1` feature that sends them, the
# two golden answers of the coordinator, and that an answer for an agent that
# announced nothing is the bytes of its reply.
# =============================================================================
#
# The port of the answer parts of crates/hostkeeper-wire/src/wire_order_tests.rs
# (the heartbeat part, `an_order_v1_heartbeat_keeps_a_list_naming_the_legacy_
# service`, is ported with the heartbeat), and of the two goldens of
# crates/hostkeeper-coordinator/tests/fixtures/api that
# crates/hostkeeper-coordinator/tests/api_compat.rs reads with the wire's
# `Answer`. The bytes of the goldens are copied into this file as literals.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from hostkeeper_wire.answer import Answer
from hostkeeper_wire.reply import Reply, ServiceReply
from hostkeeper_wire.version import Version
from hostkeeper_wire.wire_report import ORDER_FEATURE, OrderId, PackageDigest

comptime DIGEST: StaticString = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
comptime ORDER: StaticString = "update-33e0fe2c5f9ee4b0e0ab882467d70d38"
comptime TOGETHER: StaticString = "order_id, order_try and package_digest come together or not at all"

# crates/hostkeeper-coordinator/tests/fixtures/api/answer-update-plain.json, without its trailing newline.
comptime GOLDEN_PLAIN: StaticString = '{"reply":"update","service":"web","version":"2.0"}'
# crates/hostkeeper-coordinator/tests/fixtures/api/answer-update-order-v1.json, without its trailing newline.
comptime GOLDEN_ORDER_V1: StaticString = '{"reply":"update","service":"web","version":"2.0","order_id":"update-33e0fe2c5f9ee4b0e0ab882467d70d38","order_try":1,"package_digest":"abababababababababababababababababababababababababababababababab","features":["order-v1"]}'


def _repeat(text: String, count: Int) -> String:
    var out = String()
    for _ in range(count):
        out += text
    return out^


def _answer(text: String) raises -> Answer:
    return Answer.parse_json(text)


def _refusal(text: String) raises -> String:
    try:
        _ = Answer.parse_json(text)
    except e:
        return e.text.copy()
    raise Error("read as an answer: " + text)


def _update_terms() raises -> Answer:
    var answer = Answer.of(ServiceReply.update(Optional[String]("web"), Version.parse("2.0")))
    answer.order_id = OrderId.parse(String(ORDER))
    answer.order_try = Optional[UInt64](UInt64(2))
    answer.package_digest = PackageDigest.parse(String(DIGEST))
    var features = List[String]()
    features.append(String(ORDER_FEATURE))
    answer.features = Optional[List[String]](features^)
    return answer^


def _terms(order_id: String, order_try: String, digest: String) -> String:
    """An update answer for `web` with the given members (an empty text leaves that member out)."""
    var text = String('{"reply":"update","service":"web","version":"2.0"')
    if order_id != "":
        text += String(',"order_id":') + order_id
    if order_try != "":
        text += String(',"order_try":') + order_try
    if digest != "":
        text += String(',"package_digest":') + digest
    return text + "}"


def test_an_answer_with_terms_writes_them_after_the_reply_and_reads_back() raises:
    # Catches terms written in another place or spelling, lost on the way back,
    # or an answer without them gaining a key: they follow the reply's keys and
    # come before `features`, and the reader returns what was written.
    var sent = _update_terms()
    var text = sent.write()
    assert_equal(
        text,
        String('{"reply":"update","service":"web","version":"2.0","order_id":"')
        + String(ORDER)
        + '","order_try":2,"package_digest":"'
        + String(DIGEST)
        + '","features":["order-v1"]}',
    )
    var back = _answer(text)
    assert_true(back == sent)
    assert_equal(back.order_try.value(), UInt64(2))
    assert_equal(back.order_id.value().as_str(), String(ORDER))
    assert_equal(back.package_digest.value().as_str(), String(DIGEST))
    assert_equal(Answer.of(ServiceReply.nothing()).write(), '{"reply":"nothing"}')


def test_the_reader_refuses_partial_terms() raises:
    # Catches terms that are half there accepted (a host would act on an order it
    # cannot identify): each of the three alone, and each pair, is refused.
    var id = '"update-abc"'
    var digest = String('"') + String(DIGEST) + '"'
    _ = _answer(_terms(id, "1", digest))
    assert_equal(_refusal(_terms("", "1", digest)), String(TOGETHER))
    assert_equal(_refusal(_terms(id, "", digest)), String(TOGETHER))
    assert_equal(_refusal(_terms(id, "1", "")), String(TOGETHER))
    assert_equal(_refusal(_terms(id, "", "")), String(TOGETHER))
    assert_equal(_refusal(_terms("", "1", "")), String(TOGETHER))
    assert_equal(_refusal(_terms("", "", digest)), String(TOGETHER))


def test_the_reader_refuses_terms_on_nothing() raises:
    # Catches terms on an answer that orders nothing taken: an answer of nothing
    # with all three terms is refused with its own reason.
    var digest = String(DIGEST)
    assert_equal(
        _refusal(
            String('{"reply":"nothing","order_id":"update-abc","order_try":1,"package_digest":"') + digest + '"}'
        ),
        "a reply of nothing carries no order terms",
    )
    assert_equal(
        _refusal('{"reply":"nothing","order_id":"update-abc"}'),
        String(TOGETHER),
    )


def test_the_reader_refuses_a_bad_digest_id_or_try() raises:
    # Catches a digest or id that is no such thing, or a try that is no whole
    # number, being read.
    var id = '"update-abc"'
    var digest = String('"') + String(DIGEST) + '"'
    assert_equal(
        _refusal(_terms(id, "1", String('"') + String(DIGEST).upper() + '"')),
        "not a package digest: 64 lowercase hex characters",
    )
    assert_equal(
        _refusal(_terms(id, "1", '"abc"')), "not a package digest: 64 lowercase hex characters"
    )
    assert_equal(
        _refusal(_terms(id, "1", String('"') + String(String(DIGEST)[byte=1 : 64]) + 'g"')),
        "not a package digest: 64 lowercase hex characters",
    )
    assert_equal(
        _refusal(_terms('"has space"', "1", digest)), "not an order id: [A-Za-z0-9._-], 1 to 64 bytes"
    )
    assert_equal(_refusal(_terms('""', "1", digest)), "not an order id: [A-Za-z0-9._-], 1 to 64 bytes")
    assert_equal(_refusal(_terms(id, '"one"', digest)), 'invalid type: string "one", expected u64')
    assert_equal(_refusal(_terms(id, "-1", digest)), "invalid value: integer `-1`, expected u64")
    assert_equal(_refusal(_terms(id, "1.5", digest)), "invalid type: floating point `1.5`, expected u64")


def test_the_reader_refuses_an_unknown_key() raises:
    # Catches an unknown member of an answer let through: the reader names the
    # members it knows.
    assert_equal(
        _refusal(
            String('{"reply":"update","service":"web","version":"2.0","order_extra":1}')
        ),
        "unknown field `order_extra`, expected one of `reply`, `service`, `version`, `order_id`, `order_try`,"
        + " `package_digest`, `features`, `halts`, `acks`",
    )


def test_null_terms_are_no_terms() raises:
    # Catches a null term taken for a value: null is an absent Option, as serde
    # reads it, so an update with all three null reads as one with none.
    var read = _answer(
        String('{"reply":"update","service":"web","version":"2.0","order_id":null,"order_try":null,')
        + '"package_digest":null,"features":null}'
    )
    assert_false(read.order_id.__bool__())
    assert_false(read.order_try.__bool__())
    assert_false(read.package_digest.__bool__())
    assert_false(read.features.__bool__())
    assert_equal(read.write(), String(GOLDEN_PLAIN))


def test_the_checks_run_in_the_order_of_the_rust_reader() raises:
    # The Rust reader checks the features, then the halts, then the acks, then
    # the reply, then the order terms. Catches a different order, which would
    # give another reason for an answer wrong in two ways.
    assert_equal(_refusal('{"reply":"reboot","features":["Upper"]}'), "not a feature name")
    assert_equal(
        _refusal('{"reply":"reboot","halts":{"Kbf":1}}'), "a halts key is not a service name"
    )
    assert_equal(
        _refusal('{"reply":"reboot","acks":[{"service":"Web","order_id":"o-1","order_try":1}]}'),
        "an ack's service is not a service name",
    )
    assert_equal(_refusal('{"reply":"reboot","order_id":"o-1"}'), "not a reply: nothing or update")
    assert_equal(_refusal('{"reply":5}'), "invalid type: integer `5`, expected a string")
    assert_equal(_refusal("[]"), "invalid length 0, expected struct RawAnswer with 9 elements")
    assert_equal(_refusal("{}"), "missing field `reply`")
    assert_equal(_refusal('{"reply":"update","service":"Web","version":"1.0"}'), "not a service name")
    assert_true(_refusal("not json").startswith("JsonError:"))
    assert_equal(
        _refusal('{"reply":"update","version":"1.0","version":"1.0"}'),
        "duplicate field `version`",
    )


def test_a_package_digest_is_64_lowercase_hex_characters() raises:
    # Catches a digest grammar that lets uppercase, a wrong length or a non-hex
    # character through, or refuses a good one.
    var digest = String(DIGEST)
    assert_equal(PackageDigest.parse(digest).value().as_str(), digest)
    assert_false(PackageDigest.parse(String(digest[byte=1 : 64])).__bool__())
    assert_false(PackageDigest.parse(digest + "0").__bool__())
    assert_false(PackageDigest.parse(digest.upper()).__bool__())


def test_the_golden_answer_for_an_agent_that_announced_nothing_is_read_and_written_back() raises:
    # The bytes the route has always written to kbf's agent
    # (fixtures/api/answer-update-plain.json): read and written back byte for
    # byte. Catches a change of the plain answer, which every agent in the field
    # reads.
    var read = _answer(String(GOLDEN_PLAIN))
    assert_equal(read.write(), String(GOLDEN_PLAIN))
    assert_true(read.reply.is_update())
    assert_equal(read.reply.service().value(), "web")
    assert_true(read.reply.version().value() == Version.parse("2.0"))
    assert_false(read.order_id.__bool__())
    assert_false(read.order_try.__bool__())
    assert_false(read.package_digest.__bool__())
    assert_false(read.features.__bool__())
    assert_true(read.halts.is_empty())
    assert_equal(len(read.acks), 0)


def test_the_golden_answer_for_an_order_v1_agent_is_read_and_written_back() raises:
    # The bytes the route writes to an agent that announced `order-v1`
    # (fixtures/api/answer-update-order-v1.json): the order's terms come right
    # after the reply's keys, then `features`. Read and written back byte for
    # byte. Catches terms in another place or spelling, or another digest form.
    var read = _answer(String(GOLDEN_ORDER_V1))
    assert_equal(read.write(), String(GOLDEN_ORDER_V1))
    assert_equal(read.order_id.value().as_str(), String(ORDER))
    assert_equal(read.order_try.value(), UInt64(1))
    var digest = String()
    for _ in range(32):
        digest += "ab"
    assert_equal(read.package_digest.value().as_str(), digest)
    assert_equal(len(read.features.value()), 1)
    assert_equal(read.features.value()[0], String(ORDER_FEATURE))


def test_an_answer_for_an_agent_that_announced_nothing_is_the_bytes_of_its_reply() raises:
    # The gated fields of an answer (order terms, features, halts, acks) are left
    # out when absent, so `Answer.of(reply)` writes exactly the reply's bytes: the
    # bytes an agent that announced nothing reads, whose strict reader refuses any
    # other key. Catches a gated key written for an agent that did not ask: a
    # `null`, an empty list or an empty map.
    var replies = List[ServiceReply]()
    replies.append(ServiceReply.nothing())
    replies.append(ServiceReply.update(Optional[String](), Version.parse("2.0")))
    replies.append(ServiceReply.update(Optional[String]("db"), Version.parse("2.0")))
    for i in range(len(replies)):
        var bytes = Answer.of(replies[i].copy()).write()
        assert_equal(bytes, replies[i].write())
        assert_false("order_id" in bytes)
        assert_false("order_try" in bytes)
        assert_false("package_digest" in bytes)
        assert_false("features" in bytes)
        assert_false("halts" in bytes)
        assert_false("acks" in bytes)
        assert_true(ServiceReply.parse_json(bytes) == replies[i])
        assert_true(Answer.parse_json(bytes) == Answer.of(replies[i].copy()))
    assert_equal(Answer.of(ServiceReply.nothing()).write(), Reply.nothing().write())
    assert_equal(
        Answer.of(ServiceReply.of(Reply.update(Version.parse("2.0")))).write(),
        Reply.update(Version.parse("2.0")).write(),
    )


def test_answers_compare_by_every_field() raises:
    # Catches an answer equal to one that differs in its reply, any order term,
    # features, halts or acks (equality with a reply, `same_as`, is the reply's
    # alone).
    var base = _update_terms()
    assert_true(base == _update_terms())
    assert_false(base != _update_terms())
    var other = _update_terms()
    other.reply = ServiceReply.nothing()
    assert_true(base != other)
    other = _update_terms()
    other.order_id = OrderId.parse("other")
    assert_true(base != other)
    other = _update_terms()
    other.order_try = Optional[UInt64](UInt64(3))
    assert_true(base != other)
    other = _update_terms()
    other.package_digest = PackageDigest.parse(_repeat("f", 64))
    assert_true(base != other)
    other = _update_terms()
    other.features = Optional[List[String]]()
    assert_true(base != other)
    other = _update_terms()
    other.halts.insert("web", UInt64(1))
    assert_true(base != other)
    assert_true(base.same_as_reply(other.reply))


def main() raises:
    test_an_answer_with_terms_writes_them_after_the_reply_and_reads_back()
    test_the_reader_refuses_partial_terms()
    test_the_reader_refuses_terms_on_nothing()
    test_the_reader_refuses_a_bad_digest_id_or_try()
    test_the_reader_refuses_an_unknown_key()
    test_null_terms_are_no_terms()
    test_the_checks_run_in_the_order_of_the_rust_reader()
    test_a_package_digest_is_64_lowercase_hex_characters()
    test_the_golden_answer_for_an_agent_that_announced_nothing_is_read_and_written_back()
    test_the_golden_answer_for_an_order_v1_agent_is_read_and_written_back()
    test_an_answer_for_an_agent_that_announced_nothing_is_the_bytes_of_its_reply()
    test_answers_compare_by_every_field()
    print("test_answer_order: PASS")
