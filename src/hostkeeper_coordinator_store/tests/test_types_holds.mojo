# =============================================================================
# test_types_holds.mojo -- the serde form of holds.rs: HoldScope and HoldMark.
# =============================================================================
#
# The Rust crate has no test of this serde form on its own: crates/hostkeeper-coordinator/src/holds_calls_tests.rs reads a
# hold through the ops file (one hold, a mark with `deny_unknown_fields`). These tests assert what that file relies on:
# the written form, the round trip, and serde's words for each refusal. Also ported, with `HoldScope.covers` and `describe`:
# the scopes' cover and the audit's words for them (`holds_tests.rs`'s `a_fleet_hold_covers_every_host_until_it_is_released`
# and `a_hold_on_a_role_covers_a_host_that_joins_later` are its calls; the scope itself is what these two prove). Not ported, because it tests logic that is not
# ported: the hold calls (`holds_tests.rs`, `holds_calls_tests.rs`: Holds.Set, Holds.Clear, the gate).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_store._json import parse_document, write_text
from hostkeeper_coordinator_store.holds import HoldMark, HoldScope


def _scope_refusal(text: String) raises -> String:
    try:
        _ = HoldScope.from_json(parse_document(text))
    except e:
        return String(e)
    return String("read")


def _mark_refusal(text: String) raises -> String:
    try:
        _ = HoldMark.from_json(parse_document(text))
    except e:
        return String(e)
    return String("read")


# Proves each scope is written as serde writes an externally tagged snake-case enum (`{"host":"d1"}`, `{"role":"storage"}`,
# `"fleet"`) and reads back as itself. Catches a scope written with its Rust name, or a fleet scope written as an object.
def test_a_scope_is_written_and_read_in_serdes_enum_form() raises:
    var scopes = List[HoldScope]()
    scopes.append(HoldScope.host("d1"))
    scopes.append(HoldScope.role("storage"))
    scopes.append(HoldScope.fleet())
    var texts = List[String]()
    texts.append('{"host":"d1"}')
    texts.append('{"role":"storage"}')
    texts.append('"fleet"')
    for i in range(len(scopes)):
        assert_equal(write_text(scopes[i].to_json()), texts[i])
        assert_equal(HoldScope.from_json(parse_document(texts[i])), scopes[i])
    assert_true(HoldScope.host("d1") != HoldScope.role("d1"))
    assert_true(HoldScope.host("d1") != HoldScope.host("d2"))
    assert_equal(String(HoldScope.host("d1")), 'Host("d1")')
    assert_equal(String(HoldScope.role("x")), 'Role("x")')
    assert_equal(String(HoldScope.fleet()), "Fleet")


# Proves the unit variant is also read in its object form, `{"fleet":null}`, as serde_json reads an enum. Catches a reader
# that takes only the string form.
def test_the_fleet_scope_reads_in_its_object_form() raises:
    assert_equal(HoldScope.from_json(parse_document('{"fleet":null}')), HoldScope.fleet())


# Proves every refusal of a scope has serde's words: an unknown variant (string or object), a newtype variant named as a
# bare string, a map of two keys or none, a value that is neither string nor map, a payload of the wrong type, and a unit
# variant with a payload. Catches a scope read leniently, so a typo in a stored hold holds nothing.
def test_a_scope_that_is_not_one_is_refused_with_serdes_words() raises:
    assert_equal(_scope_refusal('"cluster"'), "unknown variant `cluster`, expected one of `host`, `role`, `fleet`")
    assert_equal(_scope_refusal('{"cluster":"a"}'), "unknown variant `cluster`, expected one of `host`, `role`, `fleet`")
    assert_equal(_scope_refusal('"host"'), "invalid type: unit variant, expected newtype variant")
    assert_equal(_scope_refusal('"role"'), "invalid type: unit variant, expected newtype variant")
    assert_equal(_scope_refusal('{"host":"a","role":"b"}'), "invalid value: map, expected map with a single key")
    assert_equal(_scope_refusal("{}"), "invalid value: map, expected map with a single key")
    assert_equal(_scope_refusal("5"), "invalid type: integer `5`, expected string or map")
    assert_equal(_scope_refusal('{"host":5}'), "invalid type: integer `5`, expected a string")
    assert_equal(_scope_refusal('{"role":null}'), "invalid type: null, expected a string")
    assert_equal(_scope_refusal('{"fleet":1}'), "invalid type: integer `1`, expected unit")


# Proves a mark is written with its fields in declaration order and reads back equal, and its text names every field.
# Catches a field dropped from the write or a key order that differs from the Rust struct's.
def test_a_mark_round_trips_in_declaration_order() raises:
    var mark = HoldMark("web", HoldScope.role("storage"), "stuck", "ci-ops", 1_800_000_000)
    var text = write_text(mark.to_json())
    assert_equal(
        text, '{"service":"web","scope":{"role":"storage"},"reason":"stuck","by":"ci-ops","at_unix":1800000000}'
    )
    assert_equal(HoldMark.from_json(parse_document(text)), mark)
    assert_equal(
        String(mark),
        'HoldMark { service: "web", scope: Role("storage"), reason: "stuck", by: "ci-ops", at_unix: 1800000000 }',
    )
    assert_true(mark != HoldMark("web", HoldScope.role("storage"), "stuck", "ci-ops", 1))
    assert_true(mark != HoldMark("web", HoldScope.fleet(), "stuck", "ci-ops", 1_800_000_000))


# Proves a mark that has a member it does not name is refused with every field listed, as `deny_unknown_fields` refuses
# it, and a missing field is named. Catches a mark that skips an unknown key, which the release before refuses.
def test_a_mark_refuses_an_unknown_or_missing_field() raises:
    var ok = String('"service":"web","scope":"fleet","reason":"r","by":"b","at_unix":1')
    assert_equal(_mark_refusal("{" + ok + "}"), "read")
    assert_equal(
        _mark_refusal("{" + ok + ',"window":1}'),
        "unknown field `window`, expected one of `service`, `scope`, `reason`, `by`, `at_unix`",
    )
    assert_equal(_mark_refusal('{"service":"web","scope":"fleet","reason":"r","by":"b"}'), "missing field `at_unix`")
    assert_equal(_mark_refusal('{"service":"web","reason":"r","by":"b","at_unix":1}'), "missing field `scope`")
    assert_equal(_mark_refusal('{"service":"web","scope":"fleet","reason":"r","by":"b","at_unix":-1}'), "invalid value: integer `-1`, expected u64")
    assert_equal(_mark_refusal("7"), "invalid type: integer `7`, expected struct HoldMark")


# Proves a mark is also read from a JSON array of its fields in order, as serde's derived reader does, and a short array
# is refused. Catches a reader that takes only the object form.
def test_a_mark_reads_in_its_array_form() raises:
    var mark = HoldMark.from_json(parse_document('["web",{"host":"d1"},"why","op",5]'))
    assert_equal(mark, HoldMark("web", HoldScope.host("d1"), "why", "op", 5))
    assert_equal(_mark_refusal('["web"]'), "invalid length 1, expected struct HoldMark with 5 elements")


# Proves: a host scope covers the one host named whatever its role, a role scope every host whose role is now that role (a host
# that joins it later included, one that leaves it not), and the fleet scope every host.
# Catches: a role hold that keeps covering a host that moved to another role, and a fleet hold that skips a host.
def test_a_scope_covers_the_hosts_it_names() raises:
    var host = HoldScope.host("d1")
    assert_true(host.covers("d1", "storage"))
    assert_true(host.covers("d1", "frontend"))
    assert_false(host.covers("d2", "storage"))
    var role = HoldScope.role("storage")
    assert_true(role.covers("d1", "storage"))
    assert_true(role.covers("d9", "storage"))
    assert_false(role.covers("d1", "frontend"))
    var fleet = HoldScope.fleet()
    assert_true(fleet.covers("d1", "storage"))
    assert_true(fleet.covers("anything", ""))


# Proves: the scope is described as the audit says it: `host d1`, `role storage` or `fleet`.
# Catches: an audit reason that names a role as a host.
def test_a_scope_is_described_as_the_audit_says_it() raises:
    assert_equal(HoldScope.host("d1").describe(), "host d1")
    assert_equal(HoldScope.role("storage").describe(), "role storage")
    assert_equal(HoldScope.fleet().describe(), "fleet")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
