# =============================================================================
# test_types_host_groups.mojo -- the host groups the coordinator holds.
# =============================================================================
#
# Ports the tests of crates/hostkeeper-coordinator/src/host_groups_tests.rs that exercise what host_groups.mojo holds:
# a_group_name_is_the_grammar_of_a_role_name, a_package_name_is_one_to_255_bytes_of_its_alphabet,
# a_group_is_checked_against_every_rule_of_its_list_and_body and the_groups_are_written_by_name_and_read_back_checked
# (serde's whole text where the Rust test checks a prefix). The policy tests are in test_types_policy.mojo.
# Skipped: the_marks_of_a_package_in_a_group_are_written_by_name_and_read_back and
# the_groups_marks_leave_out_what_is_at_its_default test `GroupMarks`/`GroupsMarks`, which a later step ports.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire.version import Version

from hostkeeper_coordinator_store._json import parse_document, write_text
from hostkeeper_coordinator_store.host_groups import (
    BadGroupName,
    GroupDesired,
    GroupError,
    GroupName,
    GroupsReadError,
    HostGroup,
    HostGroups,
    ListError,
    MAX_PACKAGES,
    check_packages,
    is_package_name,
)
from hostkeeper_coordinator_store.ordered import OrderedMap
from hostkeeper_coordinator_store.policy import Advance, FailedHosts, Policy, PolicyCanary, PolicyStage, Rollback


def _v(text: String) raises -> Version:
    return Version.parse(text)


def _strings(*items: String) -> List[String]:
    var out = List[String]()
    for item in items:
        out.append(String(item))
    return out^


def _web() raises -> HostGroup:
    """A group of `tierstore` and `hostkeeper` at generation 3, with the default policy."""
    var desired = OrderedMap[GroupDesired]()
    _ = desired.insert(
        "tierstore",
        GroupDesired(_v("2.4.0"), 2, Optional[String]("ci-run-7"), Optional[Version](_v("2.3.0"))),
    )
    return HostGroup(_strings("tierstore", "hostkeeper"), Policy(), 3, "alice", 1800000000, desired^)


def _group_error(group: HostGroup) -> String:
    try:
        group.check()
    except e:
        return String(e)
    return String("ok")


def _list_error(packages: List[String]) -> ListError:
    try:
        check_packages(packages)
    except e:
        return e^
    return ListError(99, 0, String())


def _groups_error(text: String) raises -> String:
    var doc = parse_document(text)
    try:
        _ = HostGroups.read(doc)
    except e:
        return String(e)
    return String("no error")


# Proves a group name is a role name, exactly: 1 to 32 bytes of `a-z`, `0-9` and `-`, a letter first, no `--`, not
# ending in `-`; text that breaks a rule is refused by `parse` and by the JSON reader with the text that says the rule;
# a name reads back as it was written. Catches a group the migration names after a role being refused, or a name the
# database's check refuses being taken.
def test_a_group_name_is_the_grammar_of_a_role_name() raises:
    var longest = String("a") + String("b") * 31
    var goods = _strings("web", "web-canary", "a", "a1-b2", longest)
    for i in range(len(goods)):
        var parsed = GroupName.parse(goods[i])
        assert_equal(parsed.as_str(), goods[i])
        assert_equal(String(parsed), goods[i])
        assert_equal(write_text(parsed.to_json()), '"' + goods[i] + '"')
        assert_true(GroupName.from_json(parse_document('"' + goods[i] + '"')) == parsed)
    var too_long = String("a") + String("b") * 32
    var bads = _strings("", "Web", "1web", "-web", "web-", "we--b", "web_1", "wéb", too_long)
    var text = String("not a host group name: 1 to 32 bytes of a-z, 0-9 and -, starting with a letter")
    for i in range(len(bads)):
        var refused = False
        try:
            _ = GroupName.parse(bads[i])
        except e:
            refused = True
            assert_true(e == BadGroupName())
        assert_true(refused, bads[i])
        var read = String()
        try:
            _ = GroupName.from_json(parse_document('"' + bads[i] + '"'))
        except e:
            read = String(e)
        assert_equal(read, text)
    var wrong = String()
    try:
        _ = GroupName.from_json(parse_document("5"))
    except e:
        wrong = String(e)
    assert_equal(wrong, "invalid type: integer `5`, expected a string")
    assert_equal(write_text(GroupName.parse("web").to_json()), '"web"')
    assert_true(GroupName.parse("web") != GroupName.parse("db"))


# Proves a package name is 1 to 255 bytes of `A-Z`, `a-z`, `0-9`, `.`, `_` and `-`, and nothing else. Catches a package
# with a space, a slash or a byte past 255 stored in a group's list.
def test_a_package_name_is_one_to_255_bytes_of_its_alphabet() raises:
    var goods = _strings("hostkeeper", "tierstore-config-web", "A.b_c-9", String("p") * 255)
    for i in range(len(goods)):
        assert_true(is_package_name(goods[i]), goods[i])
    var bads = _strings("", "a b", "a/b", "a+b", "é", String("p") * 256)
    for i in range(len(bads)):
        assert_false(is_package_name(bads[i]), bads[i])


# Proves a list of packages is checked rule by rule in order: the count (0 and 65 refused, 1 and 64 taken), a package's
# name, a package twice, `hostkeeper` listed; each refusal converts to the group error with its text. Catches a group
# stored that a host could not be placed by.
def test_a_list_of_packages_is_checked_rule_by_rule() raises:
    assert_true(_list_error(_strings("hostkeeper")).kind == 99)
    var full = List[String]()
    for i in range(1, MAX_PACKAGES):
        full.append(String("p") + String(i))
    full.append("hostkeeper")
    assert_true(_list_error(full).kind == 99)
    var empty = _list_error(List[String]())
    assert_true(empty == ListError(ListError.COUNT, 0, String()))
    assert_equal(String(empty.into_group_error()), "lists 0 packages, not 1 to 64")
    full.append("p64")
    assert_equal(String(_list_error(full).into_group_error()), "lists 65 packages, not 1 to 64")
    var named = _list_error(_strings("hostkeeper", "a b"))
    assert_true(named == ListError(ListError.PACKAGE, 0, "a b"))
    assert_equal(String(named.into_group_error()), '"a b" is not a package name')
    var twice = _list_error(_strings("hostkeeper", "x", "x"))
    assert_equal(String(twice.into_group_error()), "lists x twice")
    var missing = _list_error(_strings("x"))
    assert_true(missing == ListError(ListError.HOSTKEEPER_NOT_LISTED, 0, String()))
    assert_equal(String(missing.into_group_error()), "does not list hostkeeper")
    assert_true(missing != twice)


# Proves a group that keeps every rule is taken, at the bounds of its list too (one package, `hostkeeper`; 64 packages);
# each rule broken is refused with its own reason: no package, 65 packages, a bad package name, a package twice, no
# `hostkeeper`, a policy key out of range, generation 0, nobody who changed it, and a desired version of a bad package
# name, of generation 0 or with a bad write id (empty, over 128 bytes, or with a space). Catches a group stored that a
# host could not be placed by, or a group a start refuses for a rule it does not have.
def test_a_group_is_checked_against_every_rule_of_its_list_and_body() raises:
    assert_equal(_group_error(_web()), "ok")
    var alone = _web()
    alone.packages = _strings("hostkeeper")
    alone.desired = OrderedMap[GroupDesired]()
    assert_equal(_group_error(alone), "ok")
    var full = List[String]()
    for i in range(1, MAX_PACKAGES):
        full.append(String("p") + String(i))
    full.append("hostkeeper")
    var most = _web()
    most.packages = full.copy()
    assert_equal(_group_error(most), "ok")
    full.append("p64")

    var g = _web()
    g.packages = List[String]()
    assert_equal(_group_error(g), "lists 0 packages, not 1 to 64")
    g = _web()
    g.packages = full^
    assert_equal(_group_error(g), "lists 65 packages, not 1 to 64")
    g = _web()
    g.packages.append("a b")
    assert_equal(_group_error(g), '"a b" is not a package name')
    g = _web()
    g.packages.append("tierstore")
    assert_equal(_group_error(g), "lists tierstore twice")
    g = _web()
    g.packages = _strings("tierstore")
    assert_equal(_group_error(g), "does not list hostkeeper")
    g = _web()
    g.policy.bake_beats = 101
    assert_equal(_group_error(g), "policy bake_beats: is over 100")
    g = _web()
    g.generation = 0
    assert_equal(_group_error(g), "the group has generation 0")
    g = _web()
    g.by = String()
    assert_equal(_group_error(g), "names nobody who changed it")

    g = _web()
    var one = g.desired.get("tierstore").value().copy()
    one.generation = 0
    _ = g.desired.insert("tierstore", one^)
    assert_equal(_group_error(g), "a desired version has generation 0")
    var bad_ids = _strings("has space", String(), String("x") * 129)
    for i in range(len(bad_ids)):
        g = _web()
        var d = g.desired.get("tierstore").value().copy()
        d.write_id = Optional[String](bad_ids[i])
        _ = g.desired.insert("tierstore", d^)
        assert_equal(_group_error(g), 'the desired version of "tierstore": a bad write id')
    g = _web()
    var ok_id = g.desired.get("tierstore").value().copy()
    ok_id.write_id = Optional[String](String("x") * 128)
    _ = g.desired.insert("tierstore", ok_id^)
    assert_equal(_group_error(g), "ok")
    g = _web()
    var removed = g.desired.remove("tierstore")
    var moved = removed.take()
    _ = g.desired.insert("a/b", moved^)
    assert_equal(_group_error(g), 'the desired version of "a/b": not a package name')
    assert_equal(String(GroupError.by()), "names nobody who changed it")
    assert_true(GroupError.by() != GroupError.generation("the group"))


# Proves the groups are written as a map of name to body in name order, each body's keys by name, a default policy and a
# desired version's absent write id and replaced version left out, and read back equal by `HostGroups`'s `read`, which
# checks each group and names the one it refuses; an unknown key and a misnamed group are refused with serde's text.
# Catches a group that does not survive the state file, or a refusal that does not say which group to look at.
def test_the_groups_are_written_by_name_and_read_back_checked() raises:
    var canary = _web()
    canary.desired = OrderedMap[GroupDesired]()
    _ = canary.desired.insert("hostkeeper", GroupDesired(_v("1.0.0"), 1, Optional[String](), Optional[Version]()))
    canary.policy = Policy()
    canary.policy.stages.append(PolicyStage(20, Advance.MANUAL))
    canary.policy.stages.append(PolicyStage(100))
    canary.policy.canary = Optional[PolicyCanary](PolicyCanary(2))
    canary.policy.rollback = Rollback.AUTOMATIC
    canary.policy.failed_hosts = FailedHosts.STOP
    var groups = HostGroups()
    _ = groups.groups.insert("web", _web())
    _ = groups.groups.insert("canary", canary^)
    var written = write_text(groups.to_json())
    assert_equal(
        written,
        '{"canary":{"packages":["tierstore","hostkeeper"],"policy":{"stages":[{"percent":20,"advance":"manual"},'
        '{"percent":100}],"canary":{"count":2},"rollback":"automatic","failed_hosts":"stop"},"generation":3,'
        '"by":"alice","at_unix":1800000000,"desired":{"hostkeeper":{"version":"1.0.0","generation":1}}},'
        '"web":{"packages":["tierstore","hostkeeper"],"generation":3,"by":"alice","at_unix":1800000000,'
        '"desired":{"tierstore":{"version":"2.4.0","generation":2,"write_id":"ci-run-7",'
        '"replaced_version":"2.3.0"}}}}',
    )
    var doc = parse_document(written)
    assert_true(HostGroups.read(doc) == groups)
    assert_true(HostGroups.from_json(doc, True) == groups)
    assert_false(groups.is_empty())
    assert_true(HostGroups().is_empty())
    assert_equal(write_text(HostGroups().to_json()), "{}")

    var broken = written.replace('"packages":["tierstore","hostkeeper"],"generation":3,"by":"alice"', '"packages":["tierstore"],"generation":3,"by":"alice"')
    assert_equal(_groups_error(broken), "host group web: does not list hostkeeper")
    assert_equal(
        _groups_error('{"web":{"packages":["hostkeeper"],"generation":1,"by":"a","at_unix":0,"members":[]}}'),
        "host_groups: unknown field `members`, expected one of `packages`, `policy`, `generation`, `by`, `at_unix`,"
        " `desired`",
    )
    assert_equal(
        _groups_error('{"Web":{"packages":["hostkeeper"],"generation":1,"by":"a","at_unix":0}}'),
        "host_groups: not a host group name: 1 to 32 bytes of a-z, 0-9 and -, starting with a letter",
    )
    assert_equal(_groups_error("[]"), "host_groups: invalid type: sequence, expected a map")
    assert_equal(
        _groups_error('{"web":{"packages":["hostkeeper"],"generation":1,"by":"a"}}'),
        "host_groups: missing field `at_unix`",
    )
    assert_equal(
        _groups_error('{"web":{"packages":["hostkeeper"],"generation":1,"by":"a","at_unix":0,"desired":5}}'),
        "host_groups: invalid type: integer `5`, expected a map",
    )
    assert_equal(
        _groups_error('{"web":{"packages":["hostkeeper"],"generation":1,"by":"a","at_unix":0,"desired":{"x":{"version":"1","generation":1,"write_id":"a b","extra":1}}}}'),
        "host_groups: unknown field `extra`, expected one of `version`, `generation`, `write_id`, `replaced_version`",
    )
    assert_equal(
        _groups_error('{"web":{"packages":["hostkeeper"],"generation":1,"by":"a","at_unix":0,"desired":{"x":{"version":"1","generation":1,"write_id":"a b"}}}}'),
        'host group web: the desired version of "x": a bad write id',
    )
    assert_true(GroupsReadError("a") == GroupsReadError("a"))
    assert_true(GroupsReadError("a") != GroupsReadError("b"))


# Proves a group's desired version with a null write id and replaced version reads as none, a bad version text is
# refused with the version's own text, and a group's JSON equality sees every field. Catches a null read as a value, and
# a changed group compared equal.
def test_a_desired_version_reads_nulls_as_none_and_groups_compare_by_every_field() raises:
    var d = GroupDesired.from_json(
        parse_document('{"version":"1.0","generation":2,"write_id":null,"replaced_version":null}'), True
    )
    assert_false(Bool(d.write_id))
    assert_false(Bool(d.replaced_version))
    var refused = String()
    try:
        _ = GroupDesired.from_json(parse_document('{"version":"x","generation":2}'), True)
    except e:
        refused = String(e)
    assert_true(refused.byte_length() > 0)
    var base = _web()
    var edits = List[HostGroup]()
    for i in range(6):
        var g = _web()
        if i == 0:
            g.packages.append("x")
        elif i == 1:
            g.policy.min_up = 1
        elif i == 2:
            g.generation = 4
        elif i == 3:
            g.by = "bob"
        elif i == 4:
            g.at_unix = 1
        else:
            g.desired = OrderedMap[GroupDesired]()
        edits.append(g^)
    for i in range(len(edits)):
        assert_true(edits[i] != base)
    assert_true(base == _web())
    var other = _web()
    var one = other.desired.get("tierstore").value().copy()
    one.write_id = Optional[String]()
    _ = other.desired.insert("tierstore", one^)
    assert_true(other != base)
    one = other.desired.get("tierstore").value().copy()
    one.write_id = Optional[String]("ci-run-7")
    one.replaced_version = Optional[Version]()
    _ = other.desired.insert("tierstore", one^)
    assert_true(other != base)
    one = other.desired.get("tierstore").value().copy()
    one.replaced_version = Optional[Version](_v("2.3.0"))
    _ = other.desired.insert("tierstore", one^)
    assert_true(other == base)
    one = other.desired.get("tierstore").value().copy()
    one.version = _v("9.9")
    _ = other.desired.insert("tierstore", one^)
    assert_true(other != base)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
