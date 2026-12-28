# =============================================================================
# test_types_desired.mojo -- Desired (its serde form, `parse` and `checked`), Held and the numbers of `Held::seqs`.
# =============================================================================
#
# Ports the tests of crates/hostkeeper-coordinator/src/desired_tests.rs that exercise what desired.mojo holds:
# a_desired_state_reads_every_limit_and_defaults_the_rest, a_desired_state_that_is_not_one_is_refused,
# the_format_role_names_are_the_ones_of_the_file_format, every_earlier_desired_body_reads_to_the_same_limits (the old
# structs' text is written out in full, since the frozen structs of the Rust test are not ported),
# a_body_with_min_up_missing_or_short_is_accepted_and_written_with_both_keys (the bodies that have a `min_up`: a body
# with none is the request's, `parse_request_noting`, which is not ported) and
# a_malformed_role_name_in_a_body_is_refused (read as a state, not as a request).
# Skipped, as tests of logic that is not ported (`DesiredStore` and the files backend, `parse_request_for` and
# `parse_request_noting`): the_desired_state_survives_a_restart, the_state_file_is_replaced_whole_and_leaves_nothing_behind,
# a_symlink_at_the_temporary_name_is_not_followed, a_temporary_name_that_cannot_be_cleared_fails_the_set,
# a_state_that_cannot_be_written_is_not_set, the_directory_of_a_bare_file_name_is_the_working_directory,
# a_request_names_its_service_and_only_defined_services_are_known, a_request_without_service_needs_a_legacy_service,
# a_kbf_only_write_is_byte_identical_and_read_by_the_frozen_reader (its file text is in test_types_desired_file.mojo),
# an_unknown_role_key_from_deploy_farm_is_dropped, a_limits_key_no_service_names_is_refused_with_the_key_named and the
# tests that follow `rig_with_other`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_store._json import parse_document, write_text
from hostkeeper_coordinator_store.desired import Desired, Held, SeqKey, SeqMap
from hostkeeper_coordinator_store.errors import MAX_COUNT, DesiredError
from hostkeeper_coordinator_store.registry import Registry
from hostkeeper_coordinator_store.role_limits import FORMAT_MIN_UP, FORMAT_ROLES
from hostkeeper_coordinator_store.write_record import Replaced, WriteId, WriteRecord

comptime FULL = '{"version":"0.1.9+gabcdefabcdef-2",' '"max_updating":{"frontend":1,"storage":2,"daemon":3,"mac-daemon":4},' '"min_up":{"storage":3,"frontend":2}}'
comptime SMALL = '{"version":"1.0","min_up":{"storage":1,"frontend":1}}'
comptime PARTIAL = '{"version":"1.0","max_updating":{"daemon":7},"min_up":{"storage":1,"frontend":1}}'


def _rep(text: String, n: Int) -> String:
    var out = String()
    for _ in range(n):
        out += text
    return out^


def _hex() -> String:
    return _rep("a", 64)


def _d(text: String) raises -> Desired:
    return Desired.parse(text)


def _compact(d: Desired) -> String:
    return write_text(d.to_json())


def _error(text: String) -> String:
    """The refusal of `Desired.parse(text)`, or `accepted`."""
    try:
        _ = Desired.parse(text)
        return String("accepted")
    except e:
        return String(e)


def _limits(d: Desired) -> List[UInt32]:
    var out = List[UInt32]()
    var roles = FORMAT_ROLES()
    for i in range(len(roles)):
        out.append(d.max_updating.max_updating_of(roles[i]))
    return out^


def _list(a: UInt32, b: UInt32, c: UInt32, d: UInt32) -> List[UInt32]:
    var out = List[UInt32]()
    out.append(a)
    out.append(b)
    out.append(c)
    out.append(d)
    return out^


# Proves a desired state reads every limit of its four roles, `mac-daemon` with its hyphen, and that limits left out
# fall back to the defaults 1, 1, 2, 2 whether the map is whole, absent or partial. Catches a state read with other
# values than it was written with and a default lost.
def test_a_desired_state_reads_every_limit_and_defaults_the_rest() raises:
    var d = _d(FULL)
    assert_equal(_limits(d), _list(1, 2, 3, 4))
    assert_equal(d.min_up.min_up_of("storage"), 3)
    assert_equal(d.min_up.min_up_of("frontend"), 2)
    assert_equal(d.version.as_str(), "0.1.9+gabcdefabcdef-2")
    assert_equal(_limits(_d(SMALL)), _list(1, 1, 2, 2))
    assert_equal(_limits(_d(PARTIAL)), _list(1, 1, 7, 2))
    assert_false(Bool(d.release_digest))
    assert_false(Bool(d.release_index))


# Proves a desired state the host-side rule or the schema refuses is refused: a version with a shell word or an option,
# a missing minimum or version, an unknown field, a count over the cap (accepted at the cap, in either map), a negative
# count, and text that is no JSON. Catches a state accepted that the schema refuses, and the count text.
def test_a_desired_state_that_is_not_one_is_refused() raises:
    var at_cap = '{"version":"1.0","min_up":{"storage":' + String(MAX_COUNT) + ',"frontend":1}}'
    _ = _d(at_cap)
    var over = '{"version":"1.0","min_up":{"storage":' + String(MAX_COUNT + 1) + ',"frontend":1}}'
    assert_equal(_error(over), "a count is over 10000")
    var max_over = (
        '{"version":"1.0","max_updating":{"mac-daemon":'
        + String(MAX_COUNT + 1)
        + '},"min_up":{"storage":1,"frontend":1}}'
    )
    assert_equal(_error(max_over), "a count is over 10000")
    var bads = List[String]()
    bads.append('{"version":"-1","min_up":{"storage":1,"frontend":1}}')
    bads.append('{"version":"1.0;id","min_up":{"storage":1,"frontend":1}}')
    bads.append('{"version":"1.0"}')
    bads.append('{"min_up":{"storage":1,"frontend":1}}')
    bads.append('{"version":"1.0","min_up":{"storage":1,"frontend":1},"url":"https://x.example"}')
    bads.append('{"version":"1.0","min_up":{"storage":-1,"frontend":1}}')
    bads.append("not json")
    bads.append("")
    for i in range(len(bads)):
        var why = _error(bads[i])
        assert_true(why.startswith("the desired state is malformed: "), bads[i] + " -> " + why)
    assert_equal(String(DesiredError.count()), "a count is over 10000")


# Proves the serde words of each refusal: a field that is missing, an unknown one with the list of the known, a field
# named twice, a value of the wrong type, null for a map, and the array form of a struct. Catches a refusal worded
# otherwise than serde words it (the store's error texts are compared whole).
def test_a_desired_state_is_refused_in_serde_words() raises:
    var head = "the desired state is malformed: "
    assert_equal(_error('{"version":"1.0"}'), head + "missing field `min_up`")
    assert_equal(_error('{"min_up":{}}'), head + "missing field `version`")
    assert_equal(
        _error('{"version":"1.0","min_up":{},"url":"x"}'),
        head + "unknown field `url`, expected one of `version`, `max_updating`, `min_up`, `release_digest`, `release_index`",
    )
    assert_equal(_error('{"version":"1.0","version":"2.0","min_up":{}}'), head + "duplicate field `version`")
    assert_equal(_error('{"version":5,"min_up":{}}'), head + "invalid type: integer `5`, expected a string")
    assert_equal(_error('{"version":"1.0","min_up":null}'), head + "invalid type: null, expected a map")
    assert_equal(_error('{"version":"1.0","max_updating":null,"min_up":{}}'), head + "invalid type: null, expected a map")
    assert_equal(_error('{"version":"1.0","min_up":{"storage":"1"}}'), head + 'invalid type: string "1", expected u32')
    assert_equal(_error('"x"'), head + 'invalid type: string "x", expected struct Desired')
    # The fields in order, as a sequence: a short one misses the first required field after it.
    assert_equal(_error('["1.0"]'), head + "invalid length 1, expected struct Desired with 5 elements")
    var by_position = _d('["1.0",{"daemon":5},{"storage":1}]')
    assert_equal(by_position.max_updating.max_updating_of("daemon"), 5)
    assert_equal(by_position.min_up.min_up_of("storage"), 1)
    # A field named twice is its last value when the text is read as a `serde_json::Value` first.
    var doc = parse_document('{"version":"1.0","version":"2.0","min_up":{}}')
    assert_equal(Desired.from_json(doc, False).version.as_str(), "2.0")


# Proves a release_digest beside a release_index is refused as exclusive, either alone is kept, and both are written
# only when there is one, after the limits, in the order digest then index; a null is none. Catches a state holding
# both (it would order a host two releases), and a key written when it is none (an earlier build refuses it).
def test_a_release_digest_and_a_release_index_are_exclusive_and_written_only_when_held() raises:
    var min_up = '"min_up":{"storage":1,"frontend":1}'
    var both = (
        '{"version":"1.0",' + min_up + ',"release_digest":"' + _hex() + '","release_index":{"digest":"' + _hex() + '","packages":{}}}'
    )
    assert_equal(
        _error(both),
        "the desired state is malformed: release_digest and release_index are exclusive",
    )
    var with_digest = _d('{"version":"1.0",' + min_up + ',"release_digest":"' + _hex() + '"}')
    assert_true(Bool(with_digest.release_digest))
    assert_equal(
        _compact(with_digest),
        '{"version":"1.0","max_updating":{"frontend":1,"storage":1,"daemon":2,"mac-daemon":2},'
        '"min_up":{"storage":1,"frontend":1},"release_digest":"' + _hex() + '"}',
    )
    var with_index = _d('{"version":"1.0",' + min_up + ',"release_index":{"digest":"' + _hex() + '","packages":{}}}')
    assert_true(Bool(with_index.release_index))
    assert_equal(
        _compact(with_index),
        '{"version":"1.0","max_updating":{"frontend":1,"storage":1,"daemon":2,"mac-daemon":2},'
        '"min_up":{"storage":1,"frontend":1},"release_index":{"digest":"' + _hex() + '","packages":{}}}',
    )
    var nulls = _d('{"version":"1.0",' + min_up + ',"release_digest":null,"release_index":null}')
    assert_false(Bool(nulls.release_digest))
    assert_false(Bool(nulls.release_index))
    assert_equal(
        _error('{"version":"1.0",' + min_up + ',"release_digest":"AB"}'),
        "the desired state is malformed: a digest is 64 lowercase hex characters",
    )
    assert_true(with_digest != with_index)
    assert_true(with_digest != nulls)
    assert_true(with_index != nulls)
    assert_true(with_digest == _d(_compact(with_digest)))
    assert_true(with_index == _d(_compact(with_index)))


# Proves the text of each body of an earlier build: read, then written, it is the text the old structs gave it (the
# limits in the order of the four roles with the defaults filled in, the two minimums, storage first). Catches a default
# of 1, 1, 2, 2 lost, `mac-daemon` spelled another way, the minimums swapped, or a body echoed in another key order.
def test_every_earlier_desired_body_reads_to_the_same_limits() raises:
    assert_equal(
        _compact(_d(FULL)),
        '{"version":"0.1.9+gabcdefabcdef-2","max_updating":{"frontend":1,"storage":2,"daemon":3,"mac-daemon":4},'
        '"min_up":{"storage":3,"frontend":2}}',
    )
    assert_equal(
        _compact(_d(SMALL)),
        '{"version":"1.0","max_updating":{"frontend":1,"storage":1,"daemon":2,"mac-daemon":2},'
        '"min_up":{"storage":1,"frontend":1}}',
    )
    assert_equal(
        _compact(_d(PARTIAL)),
        '{"version":"1.0","max_updating":{"frontend":1,"storage":1,"daemon":7,"mac-daemon":2},'
        '"min_up":{"storage":1,"frontend":1}}',
    )


# Proves a body whose minimums are short is accepted and written with both format keys (0 when unset), the format's
# keys first and the others by name. Catches a written state an earlier coordinator cannot read (it requires both
# keys), and a role written out of order.
def test_a_body_with_a_short_min_up_is_written_with_both_keys() raises:
    var bodies = List[String]()
    var storage = List[UInt32]()
    var frontend = List[UInt32]()
    bodies.append('{"version":"1.0","min_up":{}}')
    storage.append(0)
    frontend.append(0)
    bodies.append('{"version":"1.0","min_up":{"storage":1}}')
    storage.append(1)
    frontend.append(0)
    bodies.append('{"version":"1.0","min_up":{"frontend":1}}')
    storage.append(0)
    frontend.append(1)
    for i in range(len(bodies)):
        var d = _d(bodies[i])
        assert_equal(d.min_up.min_up_of("storage"), storage[i])
        assert_equal(d.min_up.min_up_of("frontend"), frontend[i])
        var want = '"min_up":{"storage":' + String(storage[i]) + ',"frontend":' + String(frontend[i]) + "}}"
        assert_true(_compact(d).endswith(want), bodies[i])
    var other = _d('{"version":"1.0","max_updating":{"builder":3},"min_up":{"builder":2,"frontend":1}}')
    assert_equal(
        _compact(other),
        '{"version":"1.0","max_updating":{"frontend":1,"storage":1,"daemon":2,"mac-daemon":2,"builder":3},'
        '"min_up":{"storage":0,"frontend":1,"builder":2}}',
    )


# Proves a role name that is no role name is refused as a key of either limits map, with the key named as Rust's `{:?}`
# writes it: upper case, a space, a leading hyphen, the empty name and 33 bytes. Catches a typo or a shell word taken
# as a role.
def test_a_malformed_role_name_in_a_body_is_refused() raises:
    var names = List[String]()
    names.append("Cache")
    names.append("a b")
    names.append("-x")
    names.append("")
    names.append(_rep("a", 33))
    for i in range(len(names)):
        var in_max = '{"version":"1.0","max_updating":{"' + names[i] + '":1},"min_up":{"storage":1,"frontend":1}}'
        var in_min = '{"version":"1.0","min_up":{"storage":1,"frontend":1,"' + names[i] + '":1}}'
        var want = 'the desired state is malformed: "' + names[i] + '" is not a role name'
        assert_equal(_error(in_max), want)
        assert_equal(_error(in_min), want)


# Proves the spelling and order of the role names of the file format. Catches the names drifting: every list the
# coordinator writes follows `FORMAT_ROLES`, and `min_up` names `FORMAT_MIN_UP` first.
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


# Proves `Held::seqs` is kept in the order of `(Option<String>, String)`: the ungrouped services first, then the groups
# and services by the bytes of their names; a number put twice is the last, a removed one is gone. Catches the order of
# the `set_seq` rows (they are written in key order) and a key found by only one of its parts.
def test_the_seqs_are_kept_in_the_order_of_their_keys() raises:
    var seqs = SeqMap()
    assert_true(seqs.is_empty())
    assert_false(Bool(seqs.insert(Optional[String]("b"), "web", 5)))
    assert_false(Bool(seqs.insert(Optional[String](), "zeta", 1)))
    assert_false(Bool(seqs.insert(Optional[String]("a"), "web", 3)))
    assert_false(Bool(seqs.insert(Optional[String]("b"), "api", 4)))
    assert_false(Bool(seqs.insert(Optional[String](), "alpha", 2)))
    var old = seqs.insert(Optional[String]("a"), "web", 30)
    assert_equal(old.value(), 3)
    assert_equal(len(seqs), 5)
    var order = String()
    for i in range(len(seqs)):
        var key = seqs.key_at(i)
        order += (key.group.value() if key.group else String("-")) + "/" + key.service + "=" + String(seqs.value_at(i)) + " "
    assert_equal(order, "-/alpha=2 -/zeta=1 a/web=30 b/api=4 b/web=5 ")
    assert_equal(seqs.get(Optional[String]("b"), "api").value(), 4)
    assert_false(Bool(seqs.get(Optional[String](), "api")))
    assert_false(Bool(seqs.get(Optional[String]("c"), "api")))
    var gone = seqs.remove(Optional[String]("b"), "api")
    assert_equal(gone.value(), 4)
    assert_false(Bool(seqs.remove(Optional[String]("b"), "api")))
    assert_equal(len(seqs), 4)
    var other = SeqMap()
    assert_true(other != seqs)
    assert_true(seqs == seqs.copy())
    assert_true(SeqKey(Optional[String](), "x") == SeqKey(Optional[String](), "x"))
    assert_true(SeqKey(Optional[String](), "x") != SeqKey(Optional[String]("g"), "x"))
    assert_true(SeqKey(Optional[String]("g"), "x") != SeqKey(Optional[String](), "x"))
    assert_true(SeqKey(Optional[String]("g"), "x") != SeqKey(Optional[String]("h"), "x"))
    assert_true(SeqKey(Optional[String]("g"), "x") != SeqKey(Optional[String]("g"), "y"))
    assert_true(SeqKey(Optional[String]("g"), "x") == SeqKey(Optional[String]("g"), "x"))


# Proves `Held` holds nothing by default, `insert` keeps the registry only when it holds a version, the entry of a
# service is its state then its `digests` when it has any, and two holds are equal part by part. Catches a registry
# written empty (an earlier build refuses the key), a lost part in the equality, and the entry's key order.
def test_a_held_keeps_a_registry_only_when_it_holds_a_version() raises:
    var held = Held()
    assert_true(held.desired.is_empty())
    assert_true(held.seqs.is_empty())
    assert_true(held.host_groups.is_empty())
    assert_true(held == Held())
    held.insert("kbf", _d(SMALL), Registry())
    assert_true(held.digests.is_empty())
    assert_equal(
        write_text(held.entry_json("kbf", _d(SMALL))),
        '{"version":"1.0","max_updating":{"frontend":1,"storage":1,"daemon":2,"mac-daemon":2},'
        '"min_up":{"storage":1,"frontend":1}}',
    )
    var registry = Registry.read(parse_document('{"1.0":"' + _hex() + '"}'))
    held.insert("pool", _d(FULL), registry.copy())
    assert_equal(len(held.digests), 1)
    assert_equal(len(held.desired), 2)
    assert_true(
        write_text(held.entry_json("pool", _d(FULL))).endswith(
            '"min_up":{"storage":3,"frontend":2},"digests":{"1.0":"' + _hex() + '"}}'
        )
    )
    var again = held.copy()
    assert_true(again == held)
    var changed = held.copy()
    _ = changed.seqs.insert(Optional[String](), "kbf", 1)
    assert_true(changed != held)
    changed = held.copy()
    _ = changed.digests.remove("pool")
    assert_true(changed != held)
    changed = held.copy()
    _ = changed.desired.remove("pool")
    assert_true(changed != held)
    changed = held.copy()
    _ = changed.records.insert("kbf", WriteRecord(5, Optional[Replaced](), Optional[WriteId]()))
    assert_true(changed != held)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
