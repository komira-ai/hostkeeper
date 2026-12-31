# =============================================================================
# test_types_groups_marks.mojo -- the serde form and the checks of host_groups.rs lines 445-520: GroupMarks and GroupsMarks.
# =============================================================================
#
# Ports `the_marks_of_a_package_in_a_group_are_written_by_name_and_read_back` and
# `the_groups_marks_leave_out_what_is_at_its_default` of crates/hostkeeper-coordinator/src/host_groups_tests.rs (with
# `every_mark`), with the same assertions; the Rust test compares serde_json values, this one the text in field order.
# Not ported, because they test logic that is not ported: the Rust tests of the per-group accessors of `OpsState`
# (`group_marks`, `drop_group_packages`, `marks_in`, `edit_marks_in` ...: group_halt_*, group_force_tests,
# group_incident_tests, group_uninstall_tests, group_alerts) and of `HostGroups`/`HostGroup`, which are in
# test_types_host_groups.mojo.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire.version import Version
from hostkeeper_wire.wire import UpdateResult

from hostkeeper_coordinator_store._json import parse_document, write_text
from hostkeeper_coordinator_store.force import ForceRecord, ForceTargets
from hostkeeper_coordinator_store.groups_marks import GroupMarks, GroupsMarks, GroupsMarksError, distinct_keys
from hostkeeper_coordinator_store.halts import Halt, HaltAck, HaltOrigin
from hostkeeper_coordinator_store.host_groups import GroupName
from hostkeeper_coordinator_store.ordered import OrderedMap, OrderedSet
from hostkeeper_coordinator_store.registry import Digest, IndexRecord
from hostkeeper_coordinator_store.rollouts import Pause, Rollout


def _v(text: String) raises -> Version:
    return Version.parse(text)


def _hex(pair: String) -> String:
    var out = String()
    for _ in range(32):
        out += pair
    return out^


def _every_mark() raises -> GroupMarks:
    """The marks of a package in a group, every field set (host_groups_tests `every_mark`)."""
    var acked = List[HaltAck]()
    acked.append(HaltAck(String("web-02"), _v("2.4.0"), Optional[UpdateResult]()))
    var seen = List[HaltAck]()
    seen.append(HaltAck(String("web-03"), _v("2.4.0"), Optional[UpdateResult]()))
    var hosts = List[String]()
    hosts.append("web-01")
    hosts.append("web-02")
    var ordered = List[String]()
    ordered.append("web-01")
    var done = OrderedSet()
    _ = done.insert("web-01")
    return GroupMarks(
        Optional[Version](_v("2.0.0")),
        Optional[Version](_v("2.3.0")),
        Optional[Halt](
            Halt(String("web-01"), String("health"), _v("2.4.0"), Optional[UpdateResult](), HaltOrigin.OPERATOR)
        ),
        acked^,
        seen^,
        2,
        Optional[ForceRecord](
            ForceRecord(
                _v("2.3.1"),
                1,
                String("fix forward"),
                String("alice"),
                Digest.parse(_hex("ab")),
                Optional[IndexRecord](),
                2,
                ForceTargets.of_hosts(hosts^),
                True,
                ordered^,
            )
        ),
        1,
        Rollout(Optional[Version](_v("2.4.0")), 2, done^, Optional[Pause](Pause(String("alice"), String("looking")))),
    )


def _every_mark_text() -> String:
    return (
        '{"min_version":"2.0.0","last_good":"2.3.0","halt":{"node_id":"web-01","check":"health","target":"2.4.0",'
        '"origin":"operator"},"halt_acked":[{"node_id":"web-02","target":"2.4.0"}],'
        '"halt_seen":[{"node_id":"web-03","target":"2.4.0"}],"halt_generation":2,'
        '"force":{"version":"2.3.1","generation":1,"reason":"fix forward","by":"alice","digest":"' + _hex("ab")
        + '","halt_generation":2,"targets":{"hosts":["web-01","web-02"]},"include_held":true,"hosts":["web-01"]},'
        '"force_generation":1,"rollout":{"version":"2.4.0","entered":2,"done":["web-01"],'
        '"paused":{"by":"alice","reason":"looking"}}}'
    )


def _marks_text(text: String) raises -> String:
    try:
        return write_text(GroupMarks.from_json(parse_document(text)).to_json())
    except e:
        return String("refused: ") + String(e)


def _groups_text(text: String) raises -> String:
    try:
        return write_text(GroupsMarks.from_json(parse_document(text)).to_json())
    except e:
        return String("refused: ") + String(e)


def _group(name: String) raises -> String:
    return GroupName.parse(name).as_str()


# Proves a (group, package)'s marks are written each under its name in field order, every one at its default left out
# (marks at their default are written `{}`), and read back equal; a key this build does not know is refused. Catches a
# mark lost in the ops state (a halt of a group gone after a restart), or a group's halt read without its reports.
def test_the_marks_of_a_package_in_a_group_are_written_by_name_and_read_back() raises:
    var marks = _every_mark()
    assert_equal(write_text(marks.to_json()), _every_mark_text())
    assert_equal(GroupMarks.from_json(parse_document(_every_mark_text())), marks)
    assert_equal(write_text(GroupMarks().to_json()), "{}")
    assert_equal(
        _marks_text('{"bad":["1.0.0"]}'),
        "refused: unknown field `bad`, expected one of `min_version`, `last_good`, `halt`, `halt_acked`, `halt_seen`,"
        " `halt_generation`, `force`, `force_generation`, `rollout`",
    )


# Proves a mark that is `null` where it is an `Option` reads as none, a missing mark as its default, and a `null` where
# a list, a count or the plan position is refused as serde does. Catches a null read as a default where the Rust
# refuses it, or the reverse.
def test_null_and_missing_marks_read_as_serde_reads_them() raises:
    assert_equal(
        _marks_text('{"min_version":null,"last_good":null,"halt":null,"force":null}'),
        "{}",
    )
    assert_equal(_marks_text("{}"), "{}")
    assert_equal(_marks_text('{"halt_acked":null}'), "refused: invalid type: null, expected a sequence")
    assert_equal(_marks_text('{"halt_seen":null}'), "refused: invalid type: null, expected a sequence")
    assert_equal(_marks_text('{"halt_generation":null}'), "refused: invalid type: null, expected u64")
    assert_equal(_marks_text('{"force_generation":"1"}'), 'refused: invalid type: string "1", expected u64')
    assert_equal(_marks_text('{"rollout":null}'), "refused: invalid type: null, expected struct Rollout")
    assert_equal(_marks_text('{"rollout":{}}'), "{}")
    assert_equal(_marks_text('{"min_version":"x"}').startswith("refused: "), True)
    assert_equal(_marks_text('{"halt_generation":1,"halt_generation":2}'), "refused: duplicate field `halt_generation`")
    assert_equal(_marks_text("[null,null,null,[],[],3,null,4,{}]"), '{"halt_generation":3,"force_generation":4}')
    assert_equal(_marks_text('"x"'), 'refused: invalid type: string "x", expected struct GroupMarks')


# Proves the plan position is left out of the JSON only while it holds nothing, and every other mark alone is
# written, is not the default, and round trips. Catches a mark left out of the JSON (and so lost) or a default written.
def test_each_mark_alone_makes_marks_that_are_written_and_not_the_default() raises:
    var texts = List[String]()
    texts.append('{"min_version":"1.0"}')
    texts.append('{"last_good":"1.0"}')
    texts.append('{"halt":{"node_id":"n","check":"c","target":"1.0"}}')
    texts.append('{"halt_acked":[{"node_id":"n","target":"1.0"}]}')
    texts.append('{"halt_seen":[{"node_id":"n","target":"1.0"}]}')
    texts.append('{"halt_generation":1}')
    texts.append(
        '{"force":{"version":"1.0","generation":1,"reason":"r","by":"b","digest":"' + _hex("11")
        + '","halt_generation":0,"targets":"fleet","include_held":false,"hosts":[]}}'
    )
    texts.append('{"force_generation":1}')
    texts.append('{"rollout":{"entered":1}}')
    for i in range(len(texts)):
        var marks = GroupMarks.from_json(parse_document(texts[i]))
        assert_false(marks.is_default())
        assert_true(marks != GroupMarks())
        assert_equal(write_text(marks.to_json()), texts[i])
    assert_true(GroupMarks().is_default())
    assert_equal(String(_every_mark()), "GroupMarks { halt_acked: 1, halt_seen: 1, halt_generation: 2, force_generation: 1 }")


# Proves the groups' marks are empty when no (group, package) has one other than its default, a group with no package
# among them included, and are then written `{}`; `without_defaults` leaves out every package whose marks are at their
# default and every group left with none; `check` names a (group, package) whose package is no package name. Catches
# an ops state that grows a `host_groups` key for nothing (the release before then refuses it), or a load that gives
# back a different state than the one written.
def test_the_groups_marks_leave_out_what_is_at_its_default() raises:
    var marks = GroupsMarks()
    assert_true(marks.is_empty())
    _ = marks.groups.insert(_group("web"), OrderedMap[GroupMarks]())
    assert_true(marks.is_empty())
    var tier = OrderedMap[GroupMarks]()
    _ = tier.insert("tierstore", GroupMarks())
    _ = marks.groups.insert(_group("db"), tier^)
    assert_true(marks.is_empty())  # marks at their default are none
    assert_equal(write_text(marks.to_json()), "{}")
    assert_equal(marks.without_defaults(), GroupsMarks())
    var web = OrderedMap[GroupMarks]()
    _ = web.insert("tierstore", _every_mark())
    _ = marks.groups.insert(_group("web"), web^)
    assert_false(marks.is_empty())
    var kept = marks.without_defaults()
    assert_equal(len(kept.groups), 1)
    assert_equal(kept.groups.key_at(0), "web")
    marks.check()
    var odd = marks.groups.get("web").value().copy()
    _ = odd.insert("a b", _every_mark())
    _ = marks.groups.insert(_group("web"), odd^)
    var refused = False
    try:
        marks.check()
    except e:
        refused = True
        assert_equal(String(e), 'host group web: "a b" is not a package name')
    assert_true(refused)
    assert_equal(String(marks), "GroupsMarks { groups: 2 }")
    assert_equal(String(GroupsMarksError(String("x"))), "x")
    assert_true(GroupsMarksError(String("x")) != GroupsMarksError(String("y")))


# Proves the groups' marks are written by group and package in name order, with the entries at their default left out, and
# read back equal, a repeated group or package taking its last value. Catches a group written out of order, or a
# default entry written.
def test_the_groups_marks_are_written_in_name_order_without_defaults_and_read_back() raises:
    var text = String('{"db":{"tierstore":{"halt_generation":1}},"web":{"hostkeeper":{"last_good":"1.0"},"tierstore":') + _every_mark_text() + "}}"
    var marks = GroupsMarks.from_json(parse_document(text))
    assert_equal(write_text(marks.to_json()), text)
    assert_equal(len(marks.groups), 2)
    assert_equal(marks.groups.key_at(0), "db")
    assert_equal(marks.groups.get("web").value().copy().get("tierstore").value().copy(), _every_mark())
    assert_equal(
        _groups_text('{"web":{"a":{"halt_generation":1},"a":{"halt_generation":2}},"web":{"a":{"halt_generation":3}}}'),
        '{"web":{"a":{"halt_generation":3}}}',
    )
    assert_equal(_groups_text('{"web":{"a":{}},"db":{}}'), "{}")
    assert_equal(_groups_text("{}"), "{}")


# Proves a group name that is no group name, a map of the wrong type and marks of the wrong type are refused with the
# words serde gives. Catches a group named `Web` read, which the host groups themselves refuse.
def test_the_groups_marks_refuse_a_bad_group_name_and_a_wrong_shape() raises:
    assert_true(_groups_text('{"Web":{}}').startswith("refused: "))
    assert_equal(_groups_text("[]"), "refused: invalid type: sequence, expected a map")
    assert_equal(_groups_text('{"web":[]}'), "refused: invalid type: sequence, expected a map")
    assert_equal(
        _groups_text('{"web":{"a":{"nope":1}}}'),
        "refused: unknown field `nope`, expected one of `min_version`, `last_good`, `halt`, `halt_acked`, `halt_seen`,"
        " `halt_generation`, `force`, `force_generation`, `rollout`",
    )
    assert_equal(_groups_text('{"web":{"a":5}}'), "refused: invalid type: integer `5`, expected struct GroupMarks")


# Proves the distinct keys of an object come in key byte order, each once. Catches a map read in file order, which
# would make the order of what is read depend on the file.
def test_the_distinct_keys_of_an_object_are_in_key_order() raises:
    var keys = distinct_keys(parse_document('{"b":1,"a":2,"b":3,"A":4}'))
    assert_equal(len(keys), 3)
    assert_equal(keys[0], "A")
    assert_equal(keys[1], "a")
    assert_equal(keys[2], "b")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
