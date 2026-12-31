# =============================================================================
# test_wire_fixtures.mojo -- the heartbeat JSON fixtures, both ways: this
# package reads and writes the same bytes as the Rust crate.
# =============================================================================
#
# The port of crates/hostkeeper-wire/tests/json_fixtures.rs. The fixture is
# crates/hostkeeper-wire/tests/fixtures/wire_json.txt (its format is in the
# README beside it), which the Rust test holds the crate to in CI: an expected
# line is what serde_json writes for the Rust type after it reads the input.
# Every entry of a kind is held here through the public readers and writers of
# the package:
#
#   - heartbeat: `read_heartbeat` (with the entry's legacy service) refuses the
#     input, or reads it to a heartbeat written as the entry says, with the
#     services and the facts it dropped, and the strict read (`Heartbeat`) takes
#     it or refuses it as the entry says;
#   - answer, reply, service_reply: `Answer`, `Reply` or `ServiceReply` refuses
#     the input, or reads it to a value written as the entry says.
#
# The output of a read entry read again is written as the same bytes.
# The test reads the fixture as fixtures/wire_json.txt (its `test_data`).
# =============================================================================

from std.pathlib import Path
from std.testing import assert_equal, assert_false, assert_true

from hostkeeper_wire.answer import Answer
from hostkeeper_wire.heartbeat_read import HeartbeatRead, read_heartbeat
from hostkeeper_wire.reply import Reply, ServiceReply
from hostkeeper_wire.wire import Heartbeat

comptime FIXTURE = "fixtures/wire_json.txt"
"""Where the test finds the fixture."""


@fieldwise_init
struct Entry(Copyable, Movable):
    """One entry of the fixture."""

    var name: String
    var kind: String
    var legacy: Optional[String]
    var input: String
    var output: Optional[String]
    """The compact JSON the type writes after reading the input; none when the read refuses it."""
    var strict: Bool
    var services_dropped: Bool
    var dropped: List[String]


def _bytes(text: String) -> List[UInt8]:
    """The bytes of `text`, as the body of a request."""
    var out = List[UInt8]()
    out.extend(Span(text.as_bytes()))
    return out^


def _some(value: Optional[String]) -> Bool:
    """Whether `value` holds a text."""
    if value:
        return True
    return False


def _join(parts: List[String], separator: String) -> String:
    var out = String()
    for i in range(len(parts)):
        if i > 0:
            out += separator
        out += parts[i]
    return out^


def _get(keys: List[String], values: List[String], key: String) -> Optional[String]:
    """The value of the line `key` of an entry, none when it has none."""
    for i in range(len(keys)):
        if keys[i] == key:
            return Optional[String](values[i].copy())
    return Optional[String]()


def _need(keys: List[String], values: List[String], name: String, key: String) raises -> String:
    var found = _get(keys, values, key)
    if not found:
        raise Error(String("entry ") + name + ": no `" + key + "` line")
    return found.take()


def _flag(keys: List[String], values: List[String], name: String, key: String) raises -> Bool:
    var text = _need(keys, values, name, key)
    if text == "yes":
        return True
    if text == "no":
        return False
    raise Error(String("entry ") + name + ": `" + key + "` is yes or no, not " + text)


def _entry(keys: List[String], values: List[String]) raises -> Entry:
    """The entry the `key: value` lines of one block make."""
    var name = _need(keys, values, String("?"), "entry")
    var kind = _need(keys, values, name, "kind")
    var input = _need(keys, values, name, "input")
    var output_text = _need(keys, values, name, "output")
    var kept = output_text != "refused"
    var heartbeat = kind == "heartbeat"
    var output = Optional[String]()
    if kept:
        output = Optional[String](output_text^)
    var strict = False
    var services_dropped = False
    var dropped = List[String]()
    if kept and heartbeat:
        strict = _flag(keys, values, name, "strict")
        services_dropped = _flag(keys, values, name, "services_dropped")
        var facts = _need(keys, values, name, "dropped")
        if facts != "none":
            var pieces = facts.split(",")
            for i in range(len(pieces)):
                dropped.append(String(pieces[i]))
    return Entry(
        name^,
        kind^,
        _get(keys, values, "legacy"),
        input^,
        output^,
        strict,
        services_dropped,
        dropped^,
    )


def _entries() raises -> List[Entry]:
    """Every entry of the fixture, in file order."""
    var text = Path(FIXTURE).read_text()
    var all = List[Entry]()
    var keys = List[String]()
    var values = List[String]()
    var lines = text.split("\n")
    for i in range(len(lines) + 1):
        var line = String()
        if i < len(lines):
            line = String(lines[i])
        if line.startswith("#"):
            continue
        if line.byte_length() == 0:
            if len(keys) > 0:
                all.append(_entry(keys, values))
                keys = List[String]()
                values = List[String]()
            continue
        var at = line.find(": ").or_else(-1)
        if at < 0:
            raise Error(String("a line of the fixture is no `key: value`: ") + line)
        keys.append(String(line[byte=0:at]))
        values.append(String(line[byte = at + 2 : line.byte_length()]))
    return all^


def _of_kind(kind: String) raises -> List[Entry]:
    var out = List[Entry]()
    var all = _entries()
    for i in range(len(all)):
        if all[i].kind == kind:
            out.append(all[i].copy())
    return out^


def _count_read(entries: List[Entry], kept: Bool) -> Int:
    """How many entries are read (`kept`) or refused."""
    var count = 0
    for i in range(len(entries)):
        if _some(entries[i].output) == kept:
            count += 1
    return count


def _check_kind_has_both(all: List[Entry], kind: String) raises:
    var of = List[Entry]()
    for i in range(len(all)):
        if all[i].kind == kind:
            of.append(all[i].copy())
    assert_true(_count_read(of, True) > 0, kind + ": none is read")
    assert_true(_count_read(of, False) > 0, kind + ": none is refused")


def test_the_fixture_holds_every_kind_and_each_name_once() raises:
    # Proves: the fixture is read whole, each kind has entries that are read
    # and entries that are refused, and no entry name is used twice. Catches a
    # fixture that stopped being read whole (an entry lost to the reader), a
    # kind with no case, and two entries of one name (a test reports an entry
    # by its name).
    var all = _entries()
    assert_true(len(all) >= 40, String(len(all)) + " entries")
    _check_kind_has_both(all, "heartbeat")
    _check_kind_has_both(all, "answer")
    _check_kind_has_both(all, "reply")
    _check_kind_has_both(all, "service_reply")
    for i in range(len(all)):
        var kind = all[i].kind.copy()
        assert_true(
            kind == "heartbeat" or kind == "answer" or kind == "reply" or kind == "service_reply",
            all[i].name + ": the kind " + kind,
        )
        for j in range(i):
            assert_true(all[i].name != all[j].name, all[i].name + ": the name is used twice")


def _hold_heartbeat(e: Entry) raises:
    """`e` holds: read_heartbeat and the strict read agree with the entry."""
    var legacy = Optional[String]()
    if e.legacy:
        legacy = Optional[String](e.legacy.value().copy())
    var taken = False
    var read = Optional[HeartbeatRead]()
    try:
        read = Optional[HeartbeatRead](read_heartbeat(_bytes(e.input), legacy))
        taken = True
    except:
        pass
    var strict = False
    try:
        _ = Heartbeat.parse_json(e.input)
        strict = True
    except:
        pass
    if not e.output:
        assert_false(taken, e.name + ": read_heartbeat takes an input it must refuse")
        assert_false(strict, e.name + ": the strict read takes an input it must refuse")
        return
    if not taken:
        raise Error(e.name + ": read_heartbeat refuses its input")
    var got = read.take()
    var want = e.output.value().copy()
    assert_equal(got.beat.write(), want, e.name + ": the bytes written")
    assert_equal(strict, e.strict, e.name + ": the strict read")
    assert_equal(_some(got.services_dropped), e.services_dropped, e.name + ": services dropped")
    assert_equal(_join(got.extras_dropped_facts, ","), _join(e.dropped, ","), e.name + ": the facts dropped")
    assert_equal(_some(got.extras_dropped), len(e.dropped) > 0, e.name + ": the why of the facts dropped")
    var again: Heartbeat
    try:
        again = Heartbeat.parse_json(want)
    except why:
        raise Error(e.name + ": the output does not read back: " + String(why))
    assert_equal(again.write(), want, e.name + ": the output read again")


def test_every_heartbeat_is_read_and_written_as_the_fixture_says() raises:
    # Proves: each heartbeat entry is read, dropped from and written as the
    # fixture says, and refused where it says so. Catches a heartbeat read,
    # written or refused differently from the Rust crate: the fields and their
    # order, the cuts of a detail, a log tail and a renew error, the escapes,
    # the lenient fields, the bounds of the services and facts, the legacy
    # service's list, and the facts read_heartbeat drops, by name.
    var beats = _of_kind("heartbeat")
    assert_true(len(beats) >= 40, String(len(beats)) + " heartbeats")
    for i in range(len(beats)):
        _hold_heartbeat(beats[i])


def _hold_answer(e: Entry) raises:
    var taken = False
    var read = Optional[Answer]()
    try:
        read = Optional[Answer](Answer.parse_json(e.input))
        taken = True
    except:
        pass
    if not e.output:
        assert_false(taken, e.name + ": the read takes an input it must refuse")
        return
    if not taken:
        raise Error(e.name + ": the read refuses its input")
    var want = e.output.value().copy()
    assert_equal(read.take().write(), want, e.name + ": the bytes written")
    var again: Answer
    try:
        again = Answer.parse_json(want)
    except why:
        raise Error(e.name + ": the output does not read back: " + String(why))
    assert_equal(again.write(), want, e.name + ": the output read again")


def test_every_answer_is_read_and_written_as_the_fixture_says() raises:
    # Proves: each answer entry is read and written as the fixture says and
    # refused where it says so. Catches an answer read or written differently
    # from the Rust crate: the flat key order (the reply, the order terms, the
    # features, the halts by service name, the acks), what is skipped when
    # empty, and every refusal (the gated fields that must come together, the
    # bounds, the names, the unknown members and a key named twice).
    var answers = _of_kind("answer")
    assert_true(len(answers) >= 20, String(len(answers)) + " answers")
    for i in range(len(answers)):
        _hold_answer(answers[i])


def _hold_reply(e: Entry) raises:
    var taken = False
    var read = Optional[Reply]()
    try:
        read = Optional[Reply](Reply.parse_json(e.input))
        taken = True
    except:
        pass
    if not e.output:
        assert_false(taken, e.name + ": the read takes an input it must refuse")
        return
    if not taken:
        raise Error(e.name + ": the read refuses its input")
    var want = e.output.value().copy()
    assert_equal(read.take().write(), want, e.name + ": the bytes written")
    var again: Reply
    try:
        again = Reply.parse_json(want)
    except why:
        raise Error(e.name + ": the output does not read back: " + String(why))
    assert_equal(again.write(), want, e.name + ": the output read again")


def test_every_reply_is_read_and_written_as_the_fixture_says() raises:
    # Proves: each reply entry is read and written as the fixture says and
    # refused where it says so. Catches a reply read or written differently
    # from the Rust crate, or one that takes a field only a service reply or an
    # answer carries.
    var replies = _of_kind("reply")
    assert_true(len(replies) > 0)
    for i in range(len(replies)):
        _hold_reply(replies[i])


def _hold_service_reply(e: Entry) raises:
    var taken = False
    var read = Optional[ServiceReply]()
    try:
        read = Optional[ServiceReply](ServiceReply.parse_json(e.input))
        taken = True
    except:
        pass
    if not e.output:
        assert_false(taken, e.name + ": the read takes an input it must refuse")
        return
    if not taken:
        raise Error(e.name + ": the read refuses its input")
    var want = e.output.value().copy()
    assert_equal(read.take().write(), want, e.name + ": the bytes written")
    var again: ServiceReply
    try:
        again = ServiceReply.parse_json(want)
    except why:
        raise Error(e.name + ": the output does not read back: " + String(why))
    assert_equal(again.write(), want, e.name + ": the output read again")


def test_every_service_reply_is_read_and_written_as_the_fixture_says() raises:
    # Proves: each service reply entry is read and written as the fixture says
    # and refused where it says so. Catches a service reply read or written
    # differently from the Rust crate: an update without a service written with
    # none, a service that is no service name, a nothing that carries a service
    # or a version.
    var replies = _of_kind("service_reply")
    assert_true(len(replies) > 0)
    for i in range(len(replies)):
        _hold_service_reply(replies[i])


def main() raises:
    test_the_fixture_holds_every_kind_and_each_name_once()
    test_every_heartbeat_is_read_and_written_as_the_fixture_says()
    test_every_answer_is_read_and_written_as_the_fixture_says()
    test_every_reply_is_read_and_written_as_the_fixture_says()
    test_every_service_reply_is_read_and_written_as_the_fixture_says()
    print("test_wire_fixtures: PASS")
