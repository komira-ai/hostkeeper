# =============================================================================
# test_answer_halts.mojo -- the clear generation of an answer (`halts`): written
# only when there is one, read by the agent that announced `halt-v1`, and
# refused by the readers that predate it.
# =============================================================================
#
# The port of crates/hostkeeper-wire/src/wire_halts_tests.rs, and tests of
# `HaltGenerations`, the map of service names to generations.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from json import JsonValue, parse_json_value

from hostkeeper_wire._json_read import deny_unknown
from hostkeeper_wire.answer import MAX_ACKS, Answer, HaltGenerations
from hostkeeper_wire.reply import Reply, ServiceReply
from hostkeeper_wire.wire_report import MAX_SERVICES


def _answer(text: String) raises -> Answer:
    return Answer.parse_json(text)


def _refusal(text: String) raises -> String:
    try:
        _ = Answer.parse_json(text)
    except e:
        return e.text.copy()
    raise Error("read as an answer: " + text)


def _frozen_reader_reads(text: String) raises -> Bool:
    """Whether the answer reader of an agent that predates `features` and `halts` (strict, as shipped: the members
    `reply`, `service` and `version`, no other) reads `text`."""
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


def _map(count: Int) -> String:
    var out = String('{"reply":"nothing","halts":{')
    for n in range(count):
        if n > 0:
            out += ","
        out += String('"s') + String(n) + '":1'
    return out + "}}"


def test_an_answer_without_halts_is_written_as_it_was() raises:
    # Catches `halts` written when it is empty, which would change the bytes
    # every agent reads today: an answer with no generation is the reply alone,
    # or the reply and `features`, as it was before the field existed.
    var plain = Answer.of(ServiceReply.nothing())
    assert_equal(plain.write(), '{"reply":"nothing"}')
    var features = List[String]()
    features.append("halt-v1")
    plain.features = Optional[List[String]](features^)
    assert_equal(plain.write(), '{"reply":"nothing","features":["halt-v1"]}')


def test_halts_are_written_after_features_and_read_back() raises:
    # Catches the generations lost, misplaced or unsorted on the way out: they
    # follow `features`, by service name, and are read back as written.
    var sent = Answer.of(ServiceReply.nothing())
    var features = List[String]()
    features.append("halt-v1")
    sent.features = Optional[List[String]](features^)
    sent.halts.insert("other", UInt64(2))
    sent.halts.insert("kbf", UInt64(1))
    var text = sent.write()
    assert_equal(text, '{"reply":"nothing","features":["halt-v1"],"halts":{"kbf":1,"other":2}}')
    assert_true(_answer(text) == sent)


def test_an_answer_without_halts_reads_with_none() raises:
    # Catches a new agent refusing the answer of a coordinator that predates
    # `halts`: an answer without the key reads with none, whether it carries
    # `features` or not.
    assert_true(_answer('{"reply":"nothing"}').halts.is_empty())
    assert_true(_answer('{"reply":"nothing","features":["halt-v1"]}').halts.is_empty())
    assert_true(_answer('{"reply":"nothing","halts":{}}').halts.is_empty())


def test_a_bad_halts_map_is_refused() raises:
    # Catches a generation that is not a service's or not a number being taken
    # into the agent's state: a bad name, a negative or fractional or textual
    # generation, a list in place of the map and more entries than a coordinator
    # has services (the legacy service and a full services file) are each
    # refused, and that many are read.
    assert_equal(MAX_ACKS, MAX_SERVICES + 1)
    assert_equal(len(_answer(_map(MAX_SERVICES + 1)).halts), MAX_SERVICES + 1)
    assert_equal(_refusal(_map(MAX_SERVICES + 2)), "too many services in halts")
    assert_equal(_refusal('{"reply":"nothing","halts":{"Kbf":1}}'), "a halts key is not a service name")
    assert_equal(_refusal('{"reply":"nothing","halts":{"":1}}'), "a halts key is not a service name")
    assert_equal(
        _refusal('{"reply":"nothing","halts":{"kbf":-1}}'), "invalid value: integer `-1`, expected u64"
    )
    assert_equal(
        _refusal('{"reply":"nothing","halts":{"kbf":1.5}}'),
        "invalid type: floating point `1.5`, expected u64",
    )
    assert_equal(_refusal('{"reply":"nothing","halts":{"kbf":"1"}}'), 'invalid type: string "1", expected u64')
    assert_equal(_refusal('{"reply":"nothing","halts":["kbf"]}'), "invalid type: sequence, expected a map")
    assert_equal(_refusal('{"reply":"nothing","halts":null}'), "invalid type: null, expected a map")


def test_the_readers_that_predate_halts_refuse_it() raises:
    # Catches the frozen readers being loosened to take the field: an agent that
    # never announced `halt-v1` refuses an answer with `halts`, which is why the
    # coordinator sends it only to one that did.
    var text = '{"reply":"nothing","halts":{"kbf":1}}'
    assert_false(_frozen_reader_reads(text))
    assert_false(_service_reply_reads(text))
    assert_false(_reply_reads(text))


def test_halts_do_not_change_the_reply() raises:
    # Catches the answer's reply being altered by the generations it travels
    # with: the reply of an answer read with `halts` is the reply alone, and
    # comparing with one ignores them.
    var read = _answer('{"reply":"update","service":"other","version":"3.0","halts":{"kbf":1}}')
    var want = ServiceReply.parse_json('{"reply":"update","service":"other","version":"3.0"}')
    assert_true(read.same_as_reply(want))
    assert_false(read.same_as(Reply.nothing()))
    assert_equal(read.halts.get("kbf").value(), UInt64(1))


def test_halt_generations_are_sorted_by_service_name() raises:
    # Catches generations written in the order they were given rather than by
    # service name, a name set twice keeping its first value, and a lookup that
    # finds another service.
    var halts = HaltGenerations()
    assert_true(halts.is_empty())
    halts.insert("web", UInt64(3))
    halts.insert("db", UInt64(1))
    halts.insert("zzz", UInt64(9))
    halts.insert("web", UInt64(4))
    assert_equal(len(halts), 3)
    assert_false(halts.is_empty())
    assert_equal(halts.name_at(0), "db")
    assert_equal(halts.name_at(1), "web")
    assert_equal(halts.name_at(2), "zzz")
    assert_equal(halts.generation_at(0), UInt64(1))
    assert_equal(halts.generation_at(1), UInt64(4))
    assert_equal(halts.generation_at(2), UInt64(9))
    assert_equal(halts.get("web").value(), UInt64(4))
    assert_false(halts.get("absent").__bool__())
    assert_equal(halts.to_json().serialize(), '{"db":1,"web":4,"zzz":9}')


def test_halt_generations_compare_by_every_entry() raises:
    # Catches generations equal to a map with another name, another generation
    # or another count.
    var a = HaltGenerations()
    a.insert("web", UInt64(3))
    var b = HaltGenerations()
    b.insert("web", UInt64(3))
    assert_true(a == b)
    assert_false(a != b)
    b.insert("web", UInt64(4))
    assert_true(a != b)
    var c = HaltGenerations()
    c.insert("db", UInt64(3))
    assert_true(a != c)
    a.insert("zzz", UInt64(1))
    assert_true(a != c)


def test_a_halts_map_names_a_service_twice_with_its_last_value() raises:
    # Catches a key named twice refused or keeping its first value: a map keeps
    # the last value of a key named twice, as serde's BTreeMap does.
    var read = _answer('{"reply":"nothing","halts":{"kbf":1,"kbf":5}}')
    assert_equal(len(read.halts), 1)
    assert_equal(read.halts.get("kbf").value(), UInt64(5))


def main() raises:
    test_an_answer_without_halts_is_written_as_it_was()
    test_halts_are_written_after_features_and_read_back()
    test_an_answer_without_halts_reads_with_none()
    test_a_bad_halts_map_is_refused()
    test_the_readers_that_predate_halts_refuse_it()
    test_halts_do_not_change_the_reply()
    test_halt_generations_are_sorted_by_service_name()
    test_halt_generations_compare_by_every_entry()
    test_a_halts_map_names_a_service_twice_with_its_last_value()
    print("test_answer_halts: PASS")
