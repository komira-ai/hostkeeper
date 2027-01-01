# =============================================================================
# test_types_assignment.mojo -- the serde form of assignment.rs: Entry and ServiceAssignments.
# =============================================================================
#
# The Rust crate has no serde test of these types on their own; its tests (assignment_tests.rs, assign_calls_tests.rs,
# assign_edge_tests.rs) test `apply`, `assigned` and the calls, which are service logic and are not ported. These tests
# assert what the ops file and the Postgres rows rely on: what is left out when empty, key order of the maps, the
# round trip, and the refusals of `deny_unknown_fields`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire.version import Version

from hostkeeper_coordinator_store._json import parse_document, write_text
from hostkeeper_coordinator_store.assignment import Entry, ServiceAssignments, read_version
from hostkeeper_coordinator_store.ordered import OrderedMap


def _refusal(text: String) raises -> String:
    try:
        _ = ServiceAssignments.from_json(parse_document(text))
    except e:
        return String(e)
    return String("read")


def _entry_refusal(text: String) raises -> String:
    try:
        _ = Entry.from_json(parse_document(text))
    except e:
        return String(e)
    return String("read")


def _version(text: String) raises -> Version:
    return Version.parse(text)


# Proves an entry is written as `include` or `exclude` and read back, in the string form and the object form, and that
# any other word is refused with serde's words. Catches an entry written with its Rust name.
def test_an_entry_is_snake_case_text() raises:
    assert_equal(write_text(Entry.INCLUDE.to_json()), '"include"')
    assert_equal(write_text(Entry.EXCLUDE.to_json()), '"exclude"')
    assert_equal(Entry.from_json(parse_document('"include"')), Entry.INCLUDE)
    assert_equal(Entry.from_json(parse_document('{"exclude":null}')), Entry.EXCLUDE)
    assert_equal(Entry.INCLUDE.as_str(), "include")
    assert_true(Entry.INCLUDE != Entry.EXCLUDE)
    assert_equal(String(Entry.INCLUDE), "Include")
    assert_equal(String(Entry.EXCLUDE), "Exclude")
    assert_equal(_entry_refusal('"Include"'), "unknown variant `Include`, expected `include` or `exclude`")
    assert_equal(_entry_refusal("3"), "invalid type: integer `3`, expected a string")


# Proves an assignment that holds nothing is empty, is written as `{}` and reads back from `{}`, and that setting any one
# field makes it non-empty. Catches a default written as a key per service, or a field no longer counted by is_empty.
def test_an_empty_assignment_is_written_as_nothing() raises:
    var empty = ServiceAssignments()
    assert_true(empty.is_empty())
    assert_equal(write_text(empty.to_json()), "{}")
    assert_equal(ServiceAssignments.from_json(parse_document("{}")), empty)
    var each = List[ServiceAssignments]()
    var a = ServiceAssignments()
    _ = a.roles.insert("r", Entry.INCLUDE)
    each.append(a^)
    var b = ServiceAssignments()
    _ = b.hosts.insert("h", Entry.EXCLUDE)
    each.append(b^)
    var c = ServiceAssignments()
    _ = c.role_min_versions.insert("r", _version("1.0"))
    each.append(c^)
    var d = ServiceAssignments()
    _ = d.host_min_versions.insert("h", _version("1.0"))
    each.append(d^)
    var e = ServiceAssignments()
    _ = e.uninstall.insert("h", 1)
    each.append(e^)
    var f = ServiceAssignments()
    f.uninstall_generation = 1
    each.append(f^)
    for i in range(len(each)):
        assert_false(each[i].is_empty())
        assert_equal(ServiceAssignments.from_json(parse_document(write_text(each[i].to_json()))), each[i])


# Proves a full assignment is written with its fields in declaration order and each map in key order, and reads back equal;
# `uninstall_generation` is written only when it is not zero. Catches a map written in insertion order or a field moved.
def test_a_full_assignment_round_trips_in_key_order() raises:
    var a = ServiceAssignments()
    _ = a.roles.insert("storage", Entry.EXCLUDE)
    _ = a.roles.insert("db", Entry.INCLUDE)
    _ = a.hosts.insert("d2", Entry.INCLUDE)
    _ = a.hosts.insert("d1", Entry.EXCLUDE)
    _ = a.role_min_versions.insert("db", _version("2.0"))
    _ = a.host_min_versions.insert("d1", _version("1.5"))
    _ = a.uninstall.insert("d9", 4)
    _ = a.uninstall.insert("d3", 3)
    a.uninstall_generation = 4
    var text = write_text(a.to_json())
    assert_equal(
        text,
        '{"roles":{"db":"include","storage":"exclude"},"hosts":{"d1":"exclude","d2":"include"},'
        + '"role_min_versions":{"db":"2.0"},"host_min_versions":{"d1":"1.5"},'
        + '"uninstall":{"d3":3,"d9":4},"uninstall_generation":4}',
    )
    assert_equal(ServiceAssignments.from_json(parse_document(text)), a)
    assert_equal(
        String(a),
        "ServiceAssignments { roles: 2, hosts: 2, role_min_versions: 1, host_min_versions: 1, uninstall: 2,"
        " uninstall_generation: 4 }",
    )
    var other = a.copy()
    other.uninstall_generation = 5
    assert_true(a != other)


# Proves a repeated key of a map is its last value (a BTreeMap insert), where the field itself named twice is refused
# (duplicate field) when the text is read as serde reads text. Catches a map that keeps the first value.
def test_a_map_key_repeated_is_its_last_value() raises:
    var read = ServiceAssignments.from_json(parse_document('{"roles":{"a":"include","a":"exclude"}}'))
    assert_equal(read.roles.get("a").value(), Entry.EXCLUDE)
    assert_equal(len(read.roles), 1)
    assert_equal(_refusal('{"roles":{},"roles":{}}'), "duplicate field `roles`")


# Proves the refusals have serde's words: an unknown member with every field listed, a map field of the wrong type (null
# too), an entry that is no variant, a version that breaks the rule, a generation that is not a u64. Catches a lenient read.
def test_an_assignment_that_is_not_one_is_refused() raises:
    assert_equal(
        _refusal('{"colour":1}'),
        "unknown field `colour`, expected one of `roles`, `hosts`, `role_min_versions`, `host_min_versions`,"
        " `uninstall`, `uninstall_generation`",
    )
    assert_equal(_refusal('{"roles":[]}'), "invalid type: sequence, expected a map")
    assert_equal(_refusal('{"hosts":null}'), "invalid type: null, expected a map")
    assert_equal(
        _refusal('{"roles":{"a":"maybe"}}'), "unknown variant `maybe`, expected `include` or `exclude`"
    )
    assert_equal(_refusal('{"role_min_versions":{"a":5}}'), "invalid type: integer `5`, expected a string")
    assert_equal(_refusal('{"host_min_versions":{"a":"x1"}}'), String(_bad_version("x1")))
    assert_equal(_refusal('{"uninstall":{"a":-1}}'), "invalid value: integer `-1`, expected u64")
    assert_equal(_refusal('{"uninstall_generation":"1"}'), 'invalid type: string "1", expected u64')
    assert_equal(_refusal("[]"), "read")
    assert_equal(_refusal("null"), "invalid type: null, expected struct ServiceAssignments")


def _bad_version(text: String) raises -> String:
    try:
        _ = Version.parse(text)
    except e:
        return String(e)
    return String("parsed")


# Proves read_version reads a JSON string that is a version, and refuses anything else with the words of the wire crate.
# Catches a version read from a non-string value.
def test_a_version_is_read_from_a_json_string() raises:
    assert_equal(read_version(parse_document('"1.2"')), _version("1.2"))
    var refused = String()
    try:
        _ = read_version(parse_document("1"))
    except e:
        refused = String(e)
    assert_equal(refused, "invalid type: integer `1`, expected a string")


# Proves the entries of an assignment are counted as the ops file caps them (roles, hosts, both kinds of minimum version and the
# uninstall intents, not the generation), a host's own entries are forgotten and a role's stay, and the order id of an uninstall
# is `uninstall-` and its generation.
# Catches a retired host whose minimum version or uninstall is left behind, a role entry dropped with a host, and an order id
# that does not carry the generation of its `Unassign`.
def test_the_entries_of_a_host_are_counted_forgotten_and_ordered_by_generation() raises:
    var held = ServiceAssignments()
    for node in ["s1", "s2"]:
        _ = held.hosts.insert(String(node), Entry.INCLUDE)
        _ = held.host_min_versions.insert(String(node), _version("1.0"))
        _ = held.uninstall.insert(String(node), 2)
    _ = held.roles.insert(String("storage"), Entry.INCLUDE)
    _ = held.role_min_versions.insert(String("storage"), _version("1.5"))
    held.uninstall_generation = 2
    assert_equal(held.entry_count(), 8)
    assert_equal(held.uninstall_order("s1").value(), "uninstall-2")
    assert_false(Bool(held.uninstall_order("s3")))
    held.forget_host("s1")
    assert_equal(held.entry_count(), 5)
    assert_false(held.hosts.contains("s1"))
    assert_false(held.host_min_versions.contains("s1"))
    assert_false(held.uninstall.contains("s1"))
    assert_true(held.hosts.contains("s2"))
    assert_true(held.roles.contains("storage"))
    assert_true(held.role_min_versions.contains("storage"))
    assert_equal(held.uninstall_generation, UInt64(2))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
