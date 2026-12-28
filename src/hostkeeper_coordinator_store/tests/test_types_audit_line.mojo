# =============================================================================
# test_types_audit_line.mojo -- AuditLine and Detail: the line of an entry, its JSON, its way back to an entry.
# =============================================================================
#
# Ports audit_file_tests.rs's `an_audit_line_is_five_keys_in_order` (the key order and the skip rules: the file
# itself is not ported, so the text of each line is asserted instead of the bytes of the file) and
# `an_audit_line_is_read_back_whole` (the round trip, and a key a later build adds is passed over), and the
# `AuditLine::of` / `into_logged` pair that store/conformance_tests.rs and store/files_host_groups_tests.rs rely on (a
# line made of an entry gives that entry back, with the time of the line). Not ported: the tests of the audit file's
# append, torn lines, rotation and readers (the files backend is not ported, Decision D5).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_store._json import JsonError, parse_document, write_text
from hostkeeper_coordinator_store.audit import AuditEntry, AuditLine, Detail, Logged

comptime AT: UInt64 = 1800000000


def _read(text: String, strict: Bool = True) raises JsonError -> AuditLine:
    return AuditLine.from_json(parse_document(text), strict)


def _refusal(text: String) -> String:
    try:
        _ = _read(text)
    except e:
        return String(e)
    return String("read")


def _entry() -> AuditEntry:
    var entry = AuditEntry.new("alice", "exclude")
    entry.seq = 7
    entry.service = Optional[String]("kbf")
    entry.reason = Optional[String]("bad disk")
    return entry^


# Proves: a line is five keys in order, `detail` holding the keys it has in its own order and `{}` when none. Catches:
# a reordered or renamed key, a `null` for a missing context.
def test_an_audit_line_is_five_keys_in_order() raises:
    var full = AuditEntry.new("alice", "exclude")
    full.seq = 1
    full.service = Optional[String]("kbf")
    full.node_id = Optional[String]("s2")
    full.reason = Optional[String]("bad disk")
    assert_equal(
        write_text(AuditLine.of(full, AT).to_json()),
        '{"seq":1,"at_unix":1800000000,"by":"alice","action":"exclude","detail":'
        '{"service":"kbf","node_id":"s2","reason":"bad disk"}}',
    )
    var bare = AuditEntry.new("bob", "include")
    bare.seq = 2
    assert_equal(
        write_text(AuditLine.of(bare, AT).to_json()),
        '{"seq":2,"at_unix":1800000000,"by":"bob","action":"include","detail":{}}',
    )
    var reason_only = AuditEntry.new("bob", "clear_halt")
    reason_only.seq = 3
    reason_only.reason = Optional[String]("replaced")
    assert_equal(
        write_text(AuditLine.of(reason_only, AT).to_json()),
        '{"seq":3,"at_unix":1800000000,"by":"bob","action":"clear_halt","detail":{"reason":"replaced"}}',
    )


# Proves: unlike the ring, the line keeps `host_group`, `subject`, `source` and `api_token`, in the order the file's
# header gives. Catches: a context lost on its way to the file.
def test_a_line_keeps_the_context_the_ring_does_not() raises:
    var entry = AuditEntry.by_operator("admin", Optional[String]("ci-ops"), "password_reset")
    entry.seq = 9
    entry.host_group = Optional[String]("alpha")
    entry.subject = Optional[String]("alice")
    entry.source = Optional[String]("192.0.2.7:4000")
    assert_equal(
        write_text(AuditLine.of(entry, AT).to_json()),
        '{"seq":9,"at_unix":1800000000,"by":"admin","action":"password_reset","detail":{"host_group":"alpha",'
        '"subject":"alice","source":"192.0.2.7:4000","api_token":"ci-ops"}}',
    )


# Proves: a line reads back equal to the line it was made from, and a key a later build adds does not make a line
# unreadable. Catches: a line that does not round-trip, or a reader that refuses a newer file.
def test_an_audit_line_is_read_back_whole() raises:
    var line = AuditLine.of(_entry(), AT)
    var back = _read(write_text(line.to_json()))
    assert_true(back == line)
    var newer = _read('{"seq":1,"at_unix":1,"by":"a","action":"x","detail":{},"extra":true}')
    assert_equal(newer.seq, 1)
    assert_equal(newer.by, "a")
    var detail = _read('{"seq":1,"at_unix":1,"by":"a","action":"x","detail":{"service":"s","later":1}}')
    assert_equal(detail.detail.service.value(), "s")


# Proves: a line missing a key, with a key of the wrong type, or whose detail is no object, is refused with serde's
# words. Catches: a default where serde refuses.
def test_an_audit_line_refuses_what_serde_refuses() raises:
    assert_equal(_refusal('{"at_unix":1,"by":"a","action":"x","detail":{}}'), "missing field `seq`")
    assert_equal(_refusal('{"seq":1,"by":"a","action":"x","detail":{}}'), "missing field `at_unix`")
    assert_equal(_refusal('{"seq":1,"at_unix":1,"action":"x","detail":{}}'), "missing field `by`")
    assert_equal(_refusal('{"seq":1,"at_unix":1,"by":"a","detail":{}}'), "missing field `action`")
    assert_equal(_refusal('{"seq":1,"at_unix":1,"by":"a","action":"x"}'), "missing field `detail`")
    assert_equal(
        _refusal('{"seq":1,"at_unix":1,"by":"a","action":"x","detail":null}'),
        "invalid type: null, expected struct Detail",
    )
    assert_equal(
        _refusal('{"seq":1,"at_unix":-1,"by":"a","action":"x","detail":{}}'),
        "invalid value: integer `-1`, expected u64",
    )
    assert_equal(
        _refusal('{"seq":1,"at_unix":1,"by":"a","action":"x","detail":{"service":1}}'),
        "invalid type: integer `1`, expected a string",
    )
    assert_equal(_refusal('"line"'), 'invalid type: string "line", expected struct AuditLine')


# Proves: `into_logged` gives back the entry the line was made of, the in-memory three included, with the line's
# time; the line of that is the line again. Catches: a field dropped or crossed between the line and the entry.
def test_a_line_gives_back_its_entry_with_its_time() raises:
    var entry = _entry()
    entry.host_group = Optional[String]("alpha")
    entry.node_id = Optional[String]("s2")
    entry.subject = Optional[String]("u")
    entry.source = Optional[String]("s")
    entry.api_token = Optional[String]("t")
    var line = AuditLine.of(entry, AT)
    assert_equal(line.seq, 7)
    assert_equal(line.at_unix, AT)
    assert_equal(line.by, "alice")
    assert_equal(line.action, "exclude")
    assert_equal(line.detail.host_group.value(), "alpha")
    var logged = line.copy().into_logged()
    assert_true(logged.entry == entry)
    assert_equal(logged.at_unix.value(), AT)
    assert_true(AuditLine.of(logged.entry, logged.at_unix.value()) == line)


# Proves: two lines are equal only when every part, the detail's too, is equal; and so are two Logged. Catches: an
# equality that ignores a part.
def test_lines_and_logged_are_equal_only_when_every_part_is() raises:
    var line = AuditLine.of(_entry(), AT)
    assert_true(line == AuditLine.of(_entry(), AT))
    assert_false(line != AuditLine.of(_entry(), AT))
    assert_true(line != AuditLine.of(_entry(), AT + 1))
    var other = _entry()
    other.seq = 8
    assert_true(line != AuditLine.of(other, AT))
    other = _entry()
    other.by = "bob"
    assert_true(line != AuditLine.of(other, AT))
    other = _entry()
    other.action = "halt"
    assert_true(line != AuditLine.of(other, AT))
    other = _entry()
    other.reason = Optional[String]("other")
    assert_true(line != AuditLine.of(other, AT))
    var same = Logged(_entry(), Optional[UInt64](AT))
    assert_true(same == Logged(_entry(), Optional[UInt64](AT)))
    assert_false(same != Logged(_entry(), Optional[UInt64](AT)))
    assert_true(same != Logged(_entry(), Optional[UInt64](AT + 1)))
    assert_true(same != Logged(_entry(), Optional[UInt64]()))
    assert_true(Logged(_entry(), Optional[UInt64]()) != same)
    assert_true(Logged(_entry(), Optional[UInt64]()) == Logged(_entry(), Optional[UInt64]()))
    assert_true(same != Logged(other^, Optional[UInt64](AT)))


# Proves: a Detail is empty by default, equal to another only when each key is, and writes the keys it has. Catches:
# a default that carries a key, an equality that skips one.
def test_a_detail_is_empty_by_default_and_compares_by_key() raises:
    var empty = Detail()
    assert_equal(write_text(empty.to_json()), "{}")
    assert_equal(String(empty), "Detail")
    var d = Detail()
    d.service = Optional[String]("a")
    d.node_id = Optional[String]("b")
    d.host_group = Optional[String]("c")
    d.reason = Optional[String]("d")
    d.subject = Optional[String]("e")
    d.source = Optional[String]("f")
    d.api_token = Optional[String]("g")
    assert_equal(String(d), "Detail service=a node_id=b host_group=c reason=d subject=e source=f api_token=g")
    assert_true(d == d.copy())
    assert_false(d == empty)
    assert_true(d != empty)
    var e = d.copy()
    e.service = Optional[String]("x")
    assert_true(d != e)
    e = d.copy()
    e.node_id = Optional[String]("x")
    assert_true(d != e)
    e = d.copy()
    e.host_group = Optional[String]("x")
    assert_true(d != e)
    e = d.copy()
    e.reason = Optional[String]("x")
    assert_true(d != e)
    e = d.copy()
    e.subject = Optional[String]("x")
    assert_true(d != e)
    e = d.copy()
    e.source = Optional[String]("x")
    assert_true(d != e)
    e = d.copy()
    e.api_token = Optional[String]("x")
    assert_true(d != e)
    var read = Detail.from_json(parse_document('[null,"n"]'), True)
    assert_equal(read.node_id.value(), "n")


# Proves: the text of a line and of a Logged name their parts (what a failed assertion shows). Catches: a text that
# hides a field or the time.
def test_a_line_and_a_logged_write_their_parts() raises:
    var line = AuditLine.of(_entry(), AT)
    assert_equal(
        String(line),
        "AuditLine #7 at_unix=1800000000 by=alice action=exclude Detail service=kbf reason=bad disk",
    )
    assert_equal(
        String(line.copy().into_logged()),
        "Logged(AuditEntry #7 by=alice action=exclude service=kbf reason=bad disk at_unix=1800000000)",
    )
    assert_equal(
        String(Logged(AuditEntry.new("a", "b"), Optional[UInt64]())), "Logged(AuditEntry #0 by=a action=b)"
    )


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
