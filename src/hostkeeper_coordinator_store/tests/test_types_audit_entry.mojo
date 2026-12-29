# =============================================================================
# test_types_audit_entry.mojo -- AuditEntry: its constructors, its ring JSON and its refusals.
# =============================================================================
#
# Ports what the Rust tests assert of `AuditEntry` (ops.rs): `AuditEntry::new` (by a name, by an operator with an API
# token), the ring's serde form (`deny_unknown_fields`; `subject`, `source` and `api_token` are `#[serde(skip)]`, as
# ops_downgrade_tests.rs's
# `the_release_before_reads_an_ops_file_whose_ring_holds_a_subject_and_a_source` needs), and the key order and skip
# rules of the line's detail (audit_file_tests.rs's `an_audit_line_is_five_keys_in_order`, in
# test_types_audit_line.mojo). The ring is not stored in Rust files here; the tests read and write the JSON text.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_store._json import JsonError, parse_document, write_text
from hostkeeper_coordinator_store.audit import AUDIT_RING, AuditEntry


def _read(text: String, strict: Bool = True) raises JsonError -> AuditEntry:
    return AuditEntry.from_json(parse_document(text), strict)


def _refusal(text: String, strict: Bool = True) -> String:
    try:
        _ = _read(text, strict)
    except e:
        return String(e)
    return String("read")


def _full() -> AuditEntry:
    var entry = AuditEntry.new("alice", "exclude")
    entry.seq = 7
    entry.service = Optional[String]("kbf")
    entry.node_id = Optional[String]("s2")
    entry.host_group = Optional[String]("alpha")
    entry.reason = Optional[String]("bad disk")
    return entry^


# Proves: the ring remembers 64 changes. Catches: a ring of another size.
def test_the_ring_holds_sixty_four_changes() raises:
    assert_equal(AUDIT_RING, 64)


# Proves: `AuditEntry::new` by a plain name is numbered 0 (the store numbers it), has no context and no token; by an
# operator it records the API token the operator called with. Catches: an entry that carries a stray key or loses the
# token that `by_token` gives.
def test_a_new_entry_is_by_a_name_and_a_token_when_there_is_one() raises:
    var plain = AuditEntry.new("alice", "exclude")
    assert_equal(plain.seq, 0)
    assert_equal(plain.by, "alice")
    assert_equal(plain.action, "exclude")
    assert_false(Bool(plain.service) or Bool(plain.node_id) or Bool(plain.host_group) or Bool(plain.reason))
    assert_false(Bool(plain.subject) or Bool(plain.source) or Bool(plain.api_token))
    var by_token = AuditEntry.by_operator("alice", Optional[String]("ci-ops"), "hold")
    assert_equal(by_token.by, "alice")
    assert_equal(by_token.api_token.value(), "ci-ops")
    assert_false(by_token == plain)


# Proves: an entry is written as `seq`, `by`, `action`, then the context it has, in that order, and nothing of an
# empty context. Catches: a reordered key, a `null` for a missing context.
def test_an_entry_is_written_in_field_order_and_skips_what_it_has_not() raises:
    var bare = AuditEntry.new("bob", "include")
    bare.seq = 2
    assert_equal(write_text(bare.to_json()), '{"seq":2,"by":"bob","action":"include"}')
    assert_equal(
        write_text(_full().to_json()),
        '{"seq":7,"by":"alice","action":"exclude","service":"kbf","node_id":"s2","host_group":"alpha","reason":"bad'
        ' disk"}',
    )


# Proves: `subject`, `source` and `api_token` stay in memory: the ring's JSON holds none of them (B8: the release
# before refuses a key it does not know), and a read entry has none. Catches: a key written to the ops state that a
# rollback would refuse.
def test_subject_source_and_api_token_are_not_written() raises:
    var entry = AuditEntry.new("admin", "password_reset")
    entry.seq = 3
    entry.subject = Optional[String]("alice")
    entry.source = Optional[String]("192.0.2.7:4000")
    entry.api_token = Optional[String]("ci-ops")
    var text = write_text(entry.to_json())
    assert_equal(text, '{"seq":3,"by":"admin","action":"password_reset"}')
    var back = _read(text)
    assert_false(Bool(back.subject) or Bool(back.source) or Bool(back.api_token))
    assert_false(back == entry)


# Proves: an entry reads back equal to the entry written, and a context absent or `null` is none. Catches: a field
# lost in a round trip.
def test_an_entry_reads_back_whole() raises:
    var entry = _full()
    assert_true(_read(write_text(entry.to_json())) == entry)
    var nulls = _read('{"seq":1,"by":"a","action":"x","service":null,"reason":null}')
    assert_false(Bool(nulls.service) or Bool(nulls.reason))
    assert_equal(nulls.seq, 1)


# Proves: a key the entry does not know is refused with serde's words, `subject`, `source` and `api_token`
# included (a skipped field is not in serde's list). Catches: a reader that accepts what a newer or older build
# would refuse.
def test_an_entry_refuses_a_key_it_does_not_know() raises:
    assert_equal(
        _refusal('{"seq":1,"by":"a","action":"x","extra":true}'),
        "unknown field `extra`, expected one of `seq`, `by`, `action`, `service`, `node_id`, `host_group`, `reason`",
    )
    assert_equal(
        _refusal('{"seq":1,"by":"a","action":"x","subject":"alice"}'),
        "unknown field `subject`, expected one of `seq`, `by`, `action`, `service`, `node_id`, `host_group`, `reason`",
    )


# Proves: the three required fields are named when missing, and a field of the wrong type is refused with serde's
# words. Catches: a default where serde refuses, a wrong-typed field read as another.
def test_an_entry_refuses_a_missing_or_mistyped_field() raises:
    assert_equal(_refusal('{"by":"a","action":"x"}'), "missing field `seq`")
    assert_equal(_refusal('{"seq":1,"action":"x"}'), "missing field `by`")
    assert_equal(_refusal('{"seq":1,"by":"a"}'), "missing field `action`")
    assert_equal(_refusal('{"seq":"1","by":"a","action":"x"}'), 'invalid type: string "1", expected u64')
    assert_equal(_refusal('{"seq":1,"by":"a","action":"x","service":5}'), "invalid type: integer `5`, expected a string")
    assert_equal(_refusal('[1]'), "invalid length 1, expected struct AuditEntry with 7 elements")
    assert_equal(_refusal('"entry"'), 'invalid type: string "entry", expected struct AuditEntry')


# Proves: an entry as a sequence reads as serde reads one (its fields in order, the defaulted ones optional), and a
# key named twice is refused only when serde reads the text itself. Catches: a reader that ignores the array form or
# the duplicate rule.
def test_an_entry_reads_as_a_sequence_and_refuses_a_duplicate_key_when_strict() raises:
    var entry = _read('[5,"alice","hold"]')
    assert_equal(entry.seq, 5)
    assert_equal(entry.action, "hold")
    assert_equal(
        _refusal('[5,"alice","hold",null,null,null,null,1]'),
        "trailing characters",
    )
    var dup = '{"seq":1,"seq":2,"by":"a","action":"x"}'
    assert_equal(_refusal(dup), "duplicate field `seq`")
    assert_equal(_read(dup, False).seq, 2)


# Proves: the text of an entry names its number, who and what, and each context it has (the text a failed assertion
# shows). Catches: a text that hides a field.
def test_an_entry_writes_its_fields() raises:
    var entry = _full()
    entry.subject = Optional[String]("u")
    entry.source = Optional[String]("s")
    entry.api_token = Optional[String]("t")
    assert_equal(
        String(entry),
        "AuditEntry #7 by=alice action=exclude service=kbf node_id=s2 host_group=alpha reason=bad disk subject=u"
        " source=s api_token=t",
    )
    assert_equal(String(AuditEntry.new("a", "b")), "AuditEntry #0 by=a action=b")


# Proves: two entries are equal only when every field, the in-memory three included, is equal. Catches: an equality
# that ignores a field.
def test_entries_are_equal_only_when_every_field_is() raises:
    var base = _full()
    assert_true(base == _full())
    assert_false(base != _full())
    var changed = _full()
    changed.seq = 8
    assert_true(base != changed)
    changed = _full()
    changed.by = "bob"
    assert_true(base != changed)
    changed = _full()
    changed.action = "halt"
    assert_true(base != changed)
    changed = _full()
    changed.service = Optional[String]()
    assert_true(base != changed)
    assert_true(changed != base)
    changed = _full()
    changed.service = Optional[String]("web")
    assert_true(base != changed)
    changed = _full()
    changed.node_id = Optional[String]("s3")
    assert_true(base != changed)
    changed = _full()
    changed.host_group = Optional[String]("beta")
    assert_true(base != changed)
    changed = _full()
    changed.reason = Optional[String]("other")
    assert_true(base != changed)
    changed = _full()
    changed.subject = Optional[String]("u")
    assert_true(base != changed)
    changed = _full()
    changed.source = Optional[String]("s")
    assert_true(base != changed)
    changed = _full()
    changed.api_token = Optional[String]("t")
    assert_true(base != changed)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
