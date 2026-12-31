# =============================================================================
# test_reply.mojo -- the coordinator's reply to a heartbeat: `Reply` (nothing, or
# an update to a version) and `ServiceReply` (an update that may name a service).
# =============================================================================
#
# The port of the `Reply` and `ServiceReply` tests of
# crates/hostkeeper-wire/src/wire_tests.rs. The tests of `Answer`, which carries
# a `ServiceReply`, are test_answer_*.mojo.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from json import JsonValue, parse_json_value

from hostkeeper_wire.reply import Reply, ServiceReply
from hostkeeper_wire.version import Version


def _v(text: String) raises -> Version:
    return Version.parse(text)


def _reply_refusal(text: String) raises -> String:
    try:
        _ = Reply.parse_json(text)
    except e:
        return e.text.copy()
    raise Error("read as a reply: " + text)


def _service_refusal(text: String) raises -> String:
    try:
        _ = ServiceReply.parse_json(text)
    except e:
        return e.text.copy()
    raise Error("read as a service reply: " + text)


def test_a_reply_is_nothing_or_a_version_and_no_more() raises:
    # Catches a reply that carries anything but a version: the two replies are
    # written with exactly the keys `reply` and (for an update) `version`, read
    # back unchanged, and a reply with a URL, a path or any other field is
    # refused by the reader.
    assert_equal(Reply.nothing().write(), '{"reply":"nothing"}')
    var update = Reply.update(_v("1.2.3-1"))
    assert_equal(update.write(), '{"reply":"update","version":"1.2.3-1"}')
    assert_equal(update.to_json().serialize(), update.write())
    assert_true(Reply.parse_json(Reply.nothing().write()) == Reply.nothing())
    assert_true(Reply.parse_json(update.write()) == update)
    var bad = List[String]()
    bad.append('{"reply":"update","version":"1.0","url":"https://x.example/kbf"}')
    bad.append('{"reply":"update","version":"1.0","path":"/tmp/kbf"}')
    bad.append('{"reply":"nothing","version":"1.0"}')
    bad.append('{"reply":"update"}')
    bad.append('{"reply":"update","version":"https://x.example/kbf"}')
    bad.append('{"reply":"update","version":"../1.0"}')
    bad.append('{"reply":"reboot"}')
    bad.append("{}")
    for i in range(len(bad)):
        _ = _reply_refusal(bad[i])


def test_a_reply_is_refused_with_the_reason() raises:
    # Catches a refusal that loses its words: each way a reply is wrong has the
    # text of the Rust reader (or serde's, for a document of the wrong shape).
    assert_equal(
        _reply_refusal('{"reply":"update","version":"1.0","url":"https://x.example/kbf"}'),
        "unknown field `url`, expected `reply` or `version`",
    )
    assert_equal(
        _reply_refusal('{"reply":"nothing","version":"1.0"}'),
        "a reply of nothing carries no version",
    )
    assert_equal(_reply_refusal('{"reply":"update"}'), "an update reply carries a version")
    assert_equal(_reply_refusal('{"reply":"update","version":null}'), "an update reply carries a version")
    assert_equal(_reply_refusal('{"reply":"reboot"}'), "not a reply: nothing or update")
    assert_equal(_reply_refusal("{}"), "missing field `reply`")
    assert_equal(_reply_refusal('{"reply":5}'), "invalid type: integer `5`, expected a string")
    assert_equal(_reply_refusal('["reply"]'), "invalid length 1, expected struct RawReply with 2 elements")
    assert_equal(
        _reply_refusal('{"reply":"nothing","reply":"nothing"}'),
        "duplicate field `reply`",
    )
    assert_true(_reply_refusal("nope").startswith("JsonError:"))
    assert_true(_reply_refusal('{"reply":"update","version":7}').byte_length() > 0)
    var twice = parse_json_value('{"reply":"nothing","reply":"update","version":"1.0"}')
    assert_true(Reply.from_json(twice, False).is_update())


def test_a_reply_says_what_it_orders() raises:
    # Catches the accessors reading the wrong field: nothing orders no update and
    # has no version; an update has its version.
    assert_false(Reply.nothing().is_update())
    assert_false(Reply.nothing().version().__bool__())
    var update = Reply.update(_v("2.0"))
    assert_true(update.is_update())
    assert_true(update.version().value() == _v("2.0"))
    assert_true(update != Reply.nothing())
    assert_true(update != Reply.update(_v("2.1")))
    assert_true(update == Reply.update(_v("2.0")))
    assert_false(update == Reply.nothing())


def test_a_service_reply_is_a_reply_that_may_name_a_service() raises:
    # Behaviour: the reply of an updater that announced services. It is written
    # as `Reply` writes it when it names no service, with `service` when it does,
    # and read back; the reader refuses a bad service name, a service on
    # `nothing`, a missing version and unknown fields.
    var cases = List[ServiceReply]()
    var texts = List[String]()
    cases.append(ServiceReply.nothing())
    texts.append('{"reply":"nothing"}')
    cases.append(ServiceReply.update(Optional[String](), _v("1.0")))
    texts.append('{"reply":"update","version":"1.0"}')
    cases.append(ServiceReply.update(Optional[String]("other"), _v("1.0")))
    texts.append('{"reply":"update","service":"other","version":"1.0"}')
    for i in range(len(cases)):
        assert_equal(cases[i].write(), texts[i])
        assert_equal(cases[i].to_json().serialize(), texts[i])
        assert_true(ServiceReply.parse_json(texts[i]) == cases[i], texts[i])
    var bad = List[String]()
    bad.append('{"reply":"update","service":"Other","version":"1.0"}')
    bad.append('{"reply":"nothing","service":"other"}')
    bad.append('{"reply":"nothing","version":"1.0"}')
    bad.append('{"reply":"update","service":"other"}')
    bad.append('{"reply":"update","version":"1.0","url":"https://x.example"}')
    bad.append('{"reply":"reboot"}')
    for i in range(len(bad)):
        _ = _service_refusal(bad[i])
    var old = Reply.update(_v("1.0"))
    assert_true(ServiceReply.of(old.copy()).same_as(old))
    assert_true(ServiceReply.of(old.copy()) == ServiceReply.update(Optional[String](), _v("1.0")))
    assert_true(ServiceReply.of(Reply.nothing()) == ServiceReply.nothing())
    assert_false(ServiceReply.nothing().same_as(old))


def test_a_service_reply_is_refused_with_the_reason() raises:
    # Catches a refusal that loses its words: each way a service reply is wrong
    # has the text of the Rust reader.
    assert_equal(
        _service_refusal('{"reply":"update","service":"Other","version":"1.0"}'), "not a service name"
    )
    assert_equal(
        _service_refusal('{"reply":"nothing","service":"other"}'),
        "a reply of nothing carries no service or version",
    )
    assert_equal(
        _service_refusal('{"reply":"nothing","version":"1.0"}'),
        "a reply of nothing carries no service or version",
    )
    assert_equal(
        _service_refusal('{"reply":"update","service":"other"}'), "an update reply carries a version"
    )
    assert_equal(
        _service_refusal('{"reply":"update","version":"1.0","url":"https://x.example"}'),
        "unknown field `url`, expected one of `reply`, `service`, `version`",
    )
    assert_equal(_service_refusal('{"reply":"reboot"}'), "not a reply: nothing or update")
    assert_equal(_service_refusal("{}"), "missing field `reply`")
    assert_equal(
        _service_refusal('{"reply":"update","service":3,"version":"1.0"}'),
        "invalid type: integer `3`, expected a string",
    )
    assert_equal(_service_refusal("1"), "invalid type: integer `1`, expected struct RawServiceReply")
    assert_equal(
        _service_refusal('{"reply":"update","service":"a","service":"b","version":"1.0"}'),
        "duplicate field `service`",
    )
    assert_true(_service_refusal("nope").startswith("JsonError:"))
    var null_service = ServiceReply.parse_json('{"reply":"update","service":null,"version":"1.0"}')
    assert_false(null_service.service().__bool__())
    assert_equal(null_service.write(), '{"reply":"update","version":"1.0"}')


def test_a_service_reply_says_what_it_orders() raises:
    # Catches the accessors reading the wrong field, and `same_as` taking a
    # reply for a service's: an update that names a service is no `Reply`, a
    # different version or a nothing is not the update.
    var named = ServiceReply.update(Optional[String]("other"), _v("1.0"))
    assert_true(named.is_update())
    assert_equal(named.service().value(), "other")
    assert_true(named.version().value() == _v("1.0"))
    assert_false(named.same_as(Reply.update(_v("1.0"))))
    assert_false(named.same_as(Reply.nothing()))
    var plain = ServiceReply.update(Optional[String](), _v("1.0"))
    assert_true(plain.same_as(Reply.update(_v("1.0"))))
    assert_false(plain.same_as(Reply.update(_v("1.1"))))
    assert_false(plain.same_as(Reply.nothing()))
    assert_true(ServiceReply.nothing().same_as(Reply.nothing()))
    assert_false(ServiceReply.nothing().is_update())
    assert_false(ServiceReply.nothing().service().__bool__())
    assert_false(ServiceReply.nothing().version().__bool__())
    assert_true(named != plain)
    assert_true(plain != ServiceReply.nothing())
    assert_true(plain != ServiceReply.update(Optional[String](), _v("1.1")))
    assert_false(named == ServiceReply.update(Optional[String]("third"), _v("1.0")))


def test_the_old_reply_reader_refuses_a_service_reply() raises:
    # Behaviour (the safety rule): the reader of today, `Reply`, refuses a reply
    # that names a service, so the coordinator must never send one to an updater
    # that did not announce services; and it still reads the old shape that
    # `ServiceReply` writes for the legacy service.
    var named = '{"reply":"update","service":"other","version":"1.0"}'
    _ = _reply_refusal(named)
    _ = ServiceReply.parse_json(named)
    var legacy = ServiceReply.of(Reply.update(_v("1.0"))).write()
    assert_true(Reply.parse_json(legacy) == Reply.update(_v("1.0")))


def main() raises:
    test_a_reply_is_nothing_or_a_version_and_no_more()
    test_a_reply_is_refused_with_the_reason()
    test_a_reply_says_what_it_orders()
    test_a_service_reply_is_a_reply_that_may_name_a_service()
    test_a_service_reply_is_refused_with_the_reason()
    test_a_service_reply_says_what_it_orders()
    test_the_old_reply_reader_refuses_a_service_reply()
    print("test_reply: PASS")
