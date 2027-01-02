# =============================================================================
# test_ssh_operators.mojo -- the operators file: what it parses, what it refuses, and the default deny of the match (ssh_operators).
# =============================================================================
#
# Ports of crates/hostkeeper-coordinator/src/ssh_operators_tests.rs, each under its Rust name:
# - an_operator_reaches_what_its_entry_lists_and_nothing_else
# - a_file_that_lists_no_one_permits_no_one
# - a_file_with_a_mistake_in_it_is_refused_with_the_reason: the parser's message is komira's toml words, not the Rust crate's, so the
#   test holds the kind of the error and the prefix the Rust test holds (`does not parse`), not the parser's own text.
# - the_file_is_read_from_its_path_and_a_bad_path_is_refused_naming_it: the reason of a missing file and of a directory is this
#   package's `No such file or directory (os error 2)` and `Is a directory (os error 21)`, the words of the operating system's
#   errors as Rust prints them, pinned here.
# Not ported: none.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_coordinator_ssh.ssh_operators import Class, Operators, OperatorsError, Target
from hostkeeper_coordinator_ssh.ssh_testing import scratch, write_file

comptime FILE: StaticString = """
[[operator]]
name = "alice"
classes = ["fleet", "mac-build"]

[[operator]]
name = "bob"
hosts = ["node-07", "node-08"]

[[operator]]
name = "carol"
classes = ["control-plane"]
"""


def _target(id: String, group: String, class_: Class) -> Target:
    return Target(id.copy(), group.copy(), class_)


def _refused(text: String) raises -> OperatorsError:
    try:
        _ = Operators.parse(text)
    except why:
        return why^
    raise Error("the file was accepted: " + text)


# Proves: an operator may reach a host when its entry lists the host's id in `hosts`, or the host's class or host group in `classes`,
# and no other: the control-plane class is not the fleet, a group is matched by its name only, a host in no group matches no group,
# and an operator the file does not list may reach nothing.
# Catches: a default that allows, a class that reaches the other class, and an empty group name that matches an entry's empty string.
def test_an_operator_reaches_what_its_entry_lists_and_nothing_else() raises:
    var operators = Operators.parse(String(FILE))
    assert_true(operators.permits("alice", _target("node-01", "", Class.FLEET)))
    assert_true(operators.permits("alice", _target("mac-01", "mac-build", Class.FLEET)))
    assert_true(not operators.permits("alice", _target("nuc", "", Class.CONTROL_PLANE)))
    assert_true(operators.permits("bob", _target("node-07", "", Class.FLEET)))
    assert_true(not operators.permits("bob", _target("node-09", "", Class.FLEET)))
    assert_true(operators.permits("carol", _target("nuc", "", Class.CONTROL_PLANE)))
    assert_true(not operators.permits("carol", _target("node-01", "", Class.FLEET)))
    assert_true(not operators.permits("dave", _target("node-07", "", Class.FLEET)))
    assert_true(not operators.permits("bob", _target("node-09", "node-07", Class.FLEET)))
    assert_true(operators.lists("bob") and not operators.lists("dave"))


# Proves: a file that lists no one, or no file content at all, permits no one.
# Catches: an empty file that allows every operator.
def test_a_file_that_lists_no_one_permits_no_one() raises:
    var texts: List[String] = ["", "# nobody\n"]
    for i in range(2):
        var operators = Operators.parse(texts[i])
        assert_true(not operators.permits("alice", _target("node-01", "", Class.FLEET)))
        assert_true(not operators.lists("alice"))
    assert_equal(Class.FLEET.as_str(), "fleet")
    assert_equal(Class.CONTROL_PLANE.as_str(), "control-plane")


# Proves: a file with a key it does not know, a value of the wrong type, a name that is not a token name (capitals, too long, a name
# the audit keeps for itself) or a name twice is refused with the reason.
# Catches: a misspelt key (`host` for `hosts`) that is silently ignored, so an operator gets less or more than the owner wrote.
def test_a_file_with_a_mistake_in_it_is_refused_with_the_reason() raises:
    assert_equal(_refused('[[operator]]\nname = "a"\nhost = ["x"]\n').kind, OperatorsError.PARSE)
    assert_equal(_refused('[[operator]]\nname = "a"\nhosts = "x"\n').kind, OperatorsError.PARSE)
    assert_equal(_refused("[[operator]]\nhosts = []\n").kind, OperatorsError.PARSE)
    assert_equal(_refused('[[operator]]\nname = "a"\nhosts = [1]\n').kind, OperatorsError.PARSE)
    assert_equal(_refused('[[operator]]\nname = 1\n').kind, OperatorsError.PARSE)
    assert_equal(_refused('operator = 1\n').kind, OperatorsError.PARSE)
    assert_equal(_refused('[[operator]]\nname = "a"\n[[other]]\n').kind, OperatorsError.PARSE)
    assert_equal(_refused("[[operator]\n").kind, OperatorsError.PARSE)
    var names: List[String] = ["Alice", "", String("a") * 33, "coordinator"]
    for i in range(len(names)):
        var error = _refused('[[operator]]\nname = "' + names[i] + '"\n')
        assert_true(error == OperatorsError(OperatorsError.BAD_NAME, String(), names[i]))
    var twice = _refused('[[operator]]\nname = "a"\n[[operator]]\nname = "a"\n')
    assert_true(twice == OperatorsError(OperatorsError.DUPLICATE, String(), String("a")))
    assert_true(String(_refused('[[operator]]\nname = "a"\nhost = 1\n')).startswith("the operators file does not parse"))
    assert_equal(String(twice), 'the operators file lists the operator "a" twice')
    assert_equal(
        String(_refused('[[operator]]\nname = "Alice"\n')),
        'the operators file names an operator "Alice" that is not a token name',
    )


# Proves: the file is read from its path, and a file that is missing, is a directory or is over 256 KiB is refused naming the path.
# Catches: a read that follows a huge file into memory.
def test_the_file_is_read_from_its_path_and_a_bad_path_is_refused_naming_it() raises:
    var dir = scratch("operators_read")
    var path = dir + "/operators.toml"
    write_file(path, String(FILE), 0o644)
    assert_true(Operators.read(path).lists("alice"))
    var missing = dir + "/missing.toml"
    var refused = False
    try:
        _ = Operators.read(missing)
    except error:
        refused = True
        assert_equal(error.kind, OperatorsError.READ)
        assert_equal(String(error), missing + ": No such file or directory (os error 2)")
    assert_true(refused)
    var big = dir + "/big.toml"
    write_file(big, String("#") * (256 * 1024 + 1), 0o644)
    refused = False
    try:
        _ = Operators.read(big)
    except error:
        refused = True
        assert_equal(String(error), big + ": longer than 262144 bytes")
    assert_true(refused)
    refused = False
    try:
        _ = Operators.read(dir)
    except error:
        refused = True
        assert_equal(error.kind, OperatorsError.READ)
        assert_equal(String(error), dir + ": Is a directory (os error 21)")
    assert_true(refused)
    var bad = dir + "/bad.toml"
    write_file(bad, "[[operator]]\n", 0o644)
    refused = False
    try:
        _ = Operators.read(bad)
    except error:
        refused = error.kind == OperatorsError.PARSE
    assert_true(refused)


# Proves: an entry that lists a host group in `classes` reaches the hosts of that group and no others, and an `operator` that is not a
# table is refused as a parse error.
# Catches: a group entry that matches every host, and a file with a shape the Rust refuses that is read as if it held no operators.
def test_a_group_in_classes_is_matched_by_its_name_and_an_entry_must_be_a_table() raises:
    var operators = Operators.parse('[[operator]]\nname = "dana"\nclasses = ["mac-build"]\n')
    assert_true(operators.permits("dana", _target("mac-01", "mac-build", Class.FLEET)))
    assert_true(not operators.permits("dana", _target("mac-01", "other", Class.FLEET)))
    assert_true(not operators.permits("dana", _target("mac-01", "", Class.FLEET)))
    var refused = _refused("operator = [1]\n")
    assert_equal(refused.kind, OperatorsError.PARSE)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
