# =============================================================================
# test_types_role_limits.mojo -- RoleLimits: its serde forms, the format's roles and the checks of a state's limits.
# =============================================================================
#
# Ports the Rust tests of crates/hostkeeper-coordinator/src/desired_tests.rs that exercise the limits:
# `a_desired_state_reads_every_limit_and_defaults_the_rest` (the limits half: FULL, the short body, the partial body),
# `the_format_role_names_are_the_ones_of_the_file_format`, `a_desired_state_that_is_not_one_is_refused` (the count
# cap, a negative count), `a_malformed_role_name_in_a_body_is_refused`,
# `a_body_with_min_up_missing_or_short_is_accepted_and_written_with_both_keys` (the written `min_up`) and
# `every_earlier_desired_body_reads_to_the_same_limits` (the written `max_updating` order).
# Skipped, as tests of logic that is not ported: `a_limits_key_no_service_names_is_refused_with_the_key_named`,
# `an_unknown_role_key_from_deploy_farm_is_dropped` (`RoleLimits::retain` and the service definitions), and every other
# test of that file (the Desired state, its files and its requests: other modules).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_store._json import parse_document, write_text
from hostkeeper_coordinator_store.errors import MAX_COUNT, DesiredError
from hostkeeper_coordinator_store.role_limits import (
    FORMAT_MIN_UP,
    FORMAT_ROLES,
    RoleLimits,
    check_limits,
    default_max_updating,
    is_role_name,
    object_keys,
)


def _rep(text: String, n: Int) -> String:
    var out = String()
    for _ in range(n):
        out += text
    return out^


def _limits(text: String) raises -> RoleLimits:
    return RoleLimits.from_json(parse_document(text))


def _max(text: String) raises -> RoleLimits:
    return RoleLimits.read_max_updating(parse_document(text))


def _refused(text: String) raises -> String:
    try:
        _ = RoleLimits.from_json(parse_document(text))
    except e:
        return e.text
    return String("accepted")


def _checked(max_updating: RoleLimits, min_up: RoleLimits) -> String:
    try:
        check_limits(max_updating, min_up)
    except e:
        return String(e)
    return String("accepted")


def _roles(limits: RoleLimits) -> List[UInt32]:
    var out = List[UInt32]()
    var names = FORMAT_ROLES()
    for i in range(len(names)):
        out.append(limits.max_updating_of(names[i]))
    return out^


# Proves the format's role names and their order are the file format's. Catches a spelling (`mac-daemon`) or an order
# that drifts, which the last coordinator that reads the file requires.
def test_the_format_role_names_are_the_ones_of_the_file_format() raises:
    var roles = FORMAT_ROLES()
    assert_equal(len(roles), 4)
    assert_equal(roles[0], "frontend")
    assert_equal(roles[1], "storage")
    assert_equal(roles[2], "daemon")
    assert_equal(roles[3], "mac-daemon")
    var min_up = FORMAT_MIN_UP()
    assert_equal(len(min_up), 2)
    assert_equal(min_up[0], "storage")
    assert_equal(min_up[1], "frontend")


# Proves a `max_updating` read gives every limit as written and fills the format's roles that are not named with
# their defaults (1, 1, 2, 2). Catches a limit read as another, a default lost, or a named role overwritten by its
# default.
def test_max_updating_reads_every_limit_and_defaults_the_rest() raises:
    var full = _max('{"frontend":1,"storage":2,"daemon":3,"mac-daemon":4}')
    assert_equal(_roles(full)[0], UInt32(1))
    assert_equal(_roles(full)[1], UInt32(2))
    assert_equal(_roles(full)[2], UInt32(3))
    assert_equal(_roles(full)[3], UInt32(4))
    assert_equal(len(full), 4)
    var empty = _max("{}")
    assert_equal(write_text(empty.write_max_updating()), '{"frontend":1,"storage":1,"daemon":2,"mac-daemon":2}')
    var partial = _max('{"daemon":7}')
    assert_equal(write_text(partial.write_max_updating()), '{"frontend":1,"storage":1,"daemon":7,"mac-daemon":2}')
    assert_true(empty == RoleLimits.max_updating_default())
    var plain = _limits('{"daemon":7}')
    assert_equal(len(plain), 1)


# Proves a role the map does not name has the default of the question asked: 2 for the daemon roles and 1 for any
# other of `max_updating_of`, 0 of `min_up_of`; a named role has its number. Catches a default applied over a number.
def test_a_role_not_named_has_the_default_of_the_question() raises:
    var limits = RoleLimits()
    assert_equal(limits.max_updating_of("daemon"), UInt32(2))
    assert_equal(limits.max_updating_of("mac-daemon"), UInt32(2))
    assert_equal(limits.max_updating_of("storage"), UInt32(1))
    assert_equal(limits.max_updating_of("cache"), UInt32(1))
    assert_equal(limits.min_up_of("storage"), UInt32(0))
    limits.set("daemon", 7)
    limits.set("cache", 0)
    assert_equal(limits.max_updating_of("daemon"), UInt32(7))
    assert_equal(limits.max_updating_of("cache"), UInt32(0))
    assert_equal(limits.min_up_of("daemon"), UInt32(7))
    assert_equal(default_max_updating("daemon"), UInt32(2))
    assert_equal(default_max_updating("other"), UInt32(1))
    var found = limits.get("daemon")
    assert_true(Bool(found))
    assert_equal(found.value(), UInt32(7))
    assert_false(Bool(limits.get("none")))
    assert_equal(limits.roles()[0], "cache")
    assert_equal(limits.roles()[1], "daemon")


# Proves the written `max_updating` has the format's roles first in their order, then the other roles by name, and
# names only the roles the state has. Catches a key order that differs from the earlier writer's bytes.
def test_max_updating_is_written_in_the_formats_order() raises:
    var limits = _max('{"zeta":3,"alpha":1,"daemon":7}')
    assert_equal(
        write_text(limits.write_max_updating()),
        '{"frontend":1,"storage":1,"daemon":7,"mac-daemon":2,"alpha":1,"zeta":3}',
    )
    var some = _limits('{"mac-daemon":4,"beta":2,"storage":9}')
    assert_equal(write_text(some.write_max_updating()), '{"storage":9,"mac-daemon":4,"beta":2}')
    assert_equal(write_text(RoleLimits().write_max_updating()), "{}")


# Proves the written `min_up` names `storage` and `frontend` first in that order, 0 when the state sets none, then the
# other roles by name; the limits themselves are not changed. Catches a body without `min_up` written without both
# keys, which the last coordinator needs.
def test_min_up_is_written_with_both_format_keys() raises:
    assert_equal(write_text(RoleLimits().write_min_up()), '{"storage":0,"frontend":0}')
    assert_equal(write_text(_limits("{}").write_min_up()), '{"storage":0,"frontend":0}')
    assert_equal(write_text(_limits('{"storage":1}').write_min_up()), '{"storage":1,"frontend":0}')
    assert_equal(write_text(_limits('{"frontend":1}').write_min_up()), '{"storage":0,"frontend":1}')
    assert_equal(
        write_text(_limits('{"frontend":2,"cache":5,"storage":3,"batch":1}').write_min_up()),
        '{"storage":3,"frontend":2,"batch":1,"cache":5}',
    )
    var kept = _limits('{"frontend":1}')
    _ = kept.min_up_written()
    assert_equal(len(kept), 1)
    assert_equal(len(kept.min_up_written()), 2)


# Proves plain limits are written as an object in key order whatever the order they were read in. Catches a map
# written in file order.
def test_limits_are_written_in_key_order() raises:
    assert_equal(write_text(_limits('{"b":2,"a":1,"c":3}').to_json()), '{"a":1,"b":2,"c":3}')
    assert_equal(write_text(RoleLimits().to_json()), "{}")


# Proves a name written twice is its last count, as a map reads it, and that `object_keys` lists a repeated name each
# time. Catches the first count taken, or a repeated name refused as a duplicate field.
def test_a_repeated_name_is_its_last_count() raises:
    var limits = _limits('{"a":1,"b":2,"a":3}')
    assert_equal(len(limits), 2)
    assert_equal(limits.max_updating_of("a"), UInt32(3))
    var keys = object_keys(parse_document('{"a":1,"b":2,"a":3}'))
    assert_equal(len(keys), 3)
    assert_equal(keys[2], "a")


# Proves limits that are not a map of counts are refused with serde's words: another kind of value, a negative count, a
# fraction, a count over u32, a string, null. Catches a count read as a float or wrapped.
def test_limits_that_are_not_counts_are_refused_with_serdes_words() raises:
    assert_equal(_refused("[1]"), "invalid type: sequence, expected a map")
    assert_equal(_refused("null"), "invalid type: null, expected a map")
    assert_equal(_refused('"x"'), 'invalid type: string "x", expected a map')
    assert_equal(_refused('{"storage":-1}'), "invalid value: integer `-1`, expected u32")
    assert_equal(_refused('{"storage":4294967296}'), "invalid value: integer `4294967296`, expected u32")
    assert_equal(_refused('{"storage":1.5}'), "invalid type: floating point `1.5`, expected u32")
    assert_equal(_refused('{"storage":"1"}'), 'invalid type: string "1", expected u32')
    assert_equal(_refused('{"storage":null}'), "invalid type: null, expected u32")
    assert_equal(_refused('{"storage":4294967295}'), "accepted")
    var failed = False
    try:
        _ = RoleLimits.read_max_updating(parse_document('{"daemon":-1}'))
    except e:
        failed = True
        assert_equal(e.text, "invalid value: integer `-1`, expected u32")
    assert_true(failed)


# Proves the role name rule is the grammar of a role name: lower case, a leading letter, no trailing or doubled
# hyphen, at most 32 bytes. Catches `is_role_name` accepting a name the host-side rule refuses.
def test_is_role_name_is_the_grammar_of_a_role_name() raises:
    assert_true(is_role_name("daemon"))
    assert_true(is_role_name("mac-daemon"))
    assert_true(is_role_name(_rep("a", 32)))
    assert_false(is_role_name("Cache"))
    assert_false(is_role_name("a b"))
    assert_false(is_role_name("-x"))
    assert_false(is_role_name(""))
    assert_false(is_role_name(_rep("a", 33)))


# Proves a limits key that is no role name is refused in either map, with the key quoted as Rust quotes it, and that
# `unnamed_role` finds the first in key order. Catches a malformed key accepted into the state.
def test_a_malformed_role_name_is_refused_in_either_map() raises:
    var long = _rep("a", 33)
    var names = List[String]()
    names.append("Cache")
    names.append("a b")
    names.append("-x")
    names.append("")
    names.append(long)
    for i in range(len(names)):
        var name = names[i]
        var bad = RoleLimits()
        bad.set(name, 1)
        var good = _limits('{"storage":1,"frontend":1}')
        var text = String('the desired state is malformed: "') + name + '" is not a role name'
        assert_equal(_checked(bad, good), text)
        assert_equal(_checked(good, bad), text)
    var two = RoleLimits()
    two.set("b B", 1)
    two.set("A", 1)
    assert_equal(two.unnamed_role().value(), "A")
    assert_false(Bool(_limits('{"ok":1}').unnamed_role()))


# Proves a count is within `MAX_COUNT` in either map (at the cap is taken, one over is `Count`), that the text of the
# refusal names 10000, and that a bad key is refused before a count over the cap. Catches a cap off by one or checked
# in one map only.
def test_a_count_over_the_cap_is_refused_in_either_map() raises:
    var at_cap = RoleLimits()
    at_cap.set("storage", MAX_COUNT)
    var ok = _limits('{"storage":1,"frontend":1}')
    assert_equal(_checked(ok, at_cap), "accepted")
    assert_equal(_checked(at_cap, ok), "accepted")
    assert_false(at_cap.over_cap())
    var over = RoleLimits()
    over.set("mac-daemon", MAX_COUNT + 1)
    assert_true(over.over_cap())
    assert_equal(_checked(over, ok), "a count is over 10000")
    assert_equal(_checked(ok, over), "a count is over 10000")
    var unnamed = RoleLimits()
    unnamed.set("Bad", 1)
    assert_equal(_checked(over, unnamed), 'the desired state is malformed: "Bad" is not a role name')
    var failed = False
    try:
        check_limits(over, ok)
    except e:
        failed = True
        assert_true(e.kind == DesiredError.COUNT)
    assert_true(failed)


# Proves limits compare by their entries and print as a map. Catches an equality that ignores a count.
def test_limits_compare_by_their_entries() raises:
    var a = _limits('{"a":1,"b":2}')
    var b = _limits('{"b":2,"a":1}')
    assert_true(a == b)
    assert_false(a != b)
    b.set("b", 3)
    assert_true(a != b)
    assert_equal(String(a), '{"a": 1, "b": 2}')
    assert_equal(String(RoleLimits()), "{}")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
