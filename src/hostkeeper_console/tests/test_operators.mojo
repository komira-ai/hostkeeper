# =============================================================================
# test_operators.mojo -- the console operators file: who may open a console and who may also change power (operators.mojo).
# =============================================================================
#
# Ports (crates/hostkeeper-console/src/operators_tests.rs): a_name_not_in_the_operators_file_is_refused,
# no_operators_file_means_nobody, power_calls_need_the_power_flag,
# an_operators_file_that_breaks_a_rule_is_refused_naming_the_flag,
# the_operators_file_is_read_from_disk_and_a_bad_file_is_refused.
#
# Differences from the Rust: komira's toml and the shape check of toml_shape.mojo word a refusal of the document, not the toml
# crate: the tests pin the Mojo text (serde-shaped: `unknown field`, `missing field`, `invalid type`) and what the Rust test
# asserts of every such text, that it names the flag, is one line and quotes none of the file.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_console.operators import Denied, FLAG, MAX_FILE_BYTES, Need, Operators, OperatorsError
from hostkeeper_console.read_error import ReadError
from hostkeeper_console.testing_files import Scratch


def _refused(text: String) -> String:
    try:
        _ = Operators.parse(text)
    except e:
        return String(e)
    return String("<accepted>")


def _refused_read(path: String) -> OperatorsError:
    try:
        _ = Operators.read(path)
    except e:
        return e^
    return OperatorsError.parse(String("<read>"))


def _repeat(c: String, n: Int) -> String:
    var out = String()
    for _ in range(n):
        out += c
    return out^


def _is(denied: Optional[Denied], want: Denied) -> Bool:
    return Bool(denied) and denied.value() == want


# Proves: an operator the file names may open a console, and one whose entry says nothing of power may change it too; a name
# the file does not hold is refused `NO_CONSOLE_ACCESS` for both, however close to a listed name it is.
# Catches: a console opened by a token the file does not name, a name matched by prefix or case, and `power` defaulting to false.
def test_a_name_not_in_the_operators_file_is_refused() raises:
    var operators = Operators.parse(String('[[operator]]\nname = "alice"\n'))
    assert_false(Bool(operators.check("alice", Need.CONSOLE)))
    assert_false(Bool(operators.check("alice", Need.POWER)))
    var names = List[String]()
    names.append("bob")
    names.append("alic")
    names.append("alice2")
    names.append("Alice")
    names.append("")
    for i in range(len(names)):
        assert_true(_is(operators.check(names[i], Need.CONSOLE), Denied.NO_CONSOLE_ACCESS), names[i])
        assert_true(_is(operators.check(names[i], Need.POWER), Denied.NO_CONSOLE_ACCESS), names[i])


# Proves: with no file, and with a file that names nobody, every name is refused `NO_CONSOLE_ACCESS` for every call.
# Catches: a coordinator without the file that lets any operator open a console, and an empty file read as "everyone".
def test_no_operators_file_means_nobody() raises:
    var empty = Operators.parse(String(""))
    assert_true(empty == Operators.nobody())
    assert_true(Operators.parse(String("# only a comment\n")) == Operators.nobody())
    for pass_ in range(2):
        var operators = empty.copy() if pass_ == 0 else Operators.nobody()
        assert_true(_is(operators.check("alice", Need.CONSOLE), Denied.NO_CONSOLE_ACCESS))
        assert_true(_is(operators.check("alice", Need.POWER), Denied.NO_CONSOLE_ACCESS))


# Proves: an operator whose entry says `power = false` may open a console and is refused `POWER_NOT_PERMITTED` for power and the
# boot device, and `power = true` allows both.
# Catches: a power call allowed to an operator the file limits to the console, and a console refused to that operator.
def test_power_calls_need_the_power_flag() raises:
    var operators = Operators.parse(
        String('[[operator]]\nname = "bob"\npower = false\n[[operator]]\nname = "carol"\npower = true\n')
    )
    assert_false(Bool(operators.check("bob", Need.CONSOLE)))
    assert_true(_is(operators.check("bob", Need.POWER), Denied.POWER_NOT_PERMITTED))
    assert_false(Bool(operators.check("carol", Need.POWER)))
    assert_equal(Denied.POWER_NOT_PERMITTED.token(), "power_not_permitted")
    assert_equal(Denied.NO_CONSOLE_ACCESS.token(), "no_console_access")
    assert_equal(String(Need.POWER), "Power")
    assert_equal(String(Need.CONSOLE), "Console")


# Proves: two files that hold the same entries are equal whatever order they write them in, and differ when a power flag does.
# Catches: an equality that reads the order of the file, and one that ignores the flag.
def test_operators_of_the_same_entries_are_equal() raises:
    var a = Operators.parse(String('[[operator]]\nname = "a"\n[[operator]]\nname = "b"\npower = false\n'))
    var b = Operators.parse(String('[[operator]]\nname = "b"\npower = false\n[[operator]]\nname = "a"\n'))
    var c = Operators.parse(String('[[operator]]\nname = "a"\n[[operator]]\nname = "b"\n'))
    assert_true(a == b)
    assert_true(a != c)
    assert_true(a != Operators.nobody())


# Proves: a file that breaks a rule is refused with an error naming the flag and the rule, by exact text: a name outside the
# token grammar (empty, upper case, a space, 33 bytes), a name twice, an unknown key in an entry or at the top, `power` that is
# not a boolean, a missing name, and text that is not TOML. A name of exactly 32 bytes, and one with a dash and a digit, are taken.
# Catches: a file with a typo that is read as granting nobody (or somebody) without a word, and an error that does not say which
# flag or entry is wrong.
def test_an_operators_file_that_breaks_a_rule_is_refused_naming_the_flag() raises:
    var long = _repeat("a", 32)
    _ = Operators.parse(String('[[operator]]\nname = "', long, '"\n'))
    var dashed = Operators.parse(String('[[operator]]\nname = "ops-2"\n'))
    assert_false(Bool(dashed.check("ops-2", Need.CONSOLE)))
    var names = List[String]()
    names.append("")
    names.append("Alice")
    names.append("al ice")
    var shown = List[String]()
    shown.append('""')
    shown.append('"Alice"')
    shown.append('"al ice"')
    for i in range(len(names)):
        assert_equal(
            _refused(String('[[operator]]\nname = "ok"\n[[operator]]\nname = "', names[i], '"\n')),
            String(
                "--console-operators-file: operator 2: the name ",
                shown[i],
                " is not 1 to 32 bytes of a-z, 0-9 and -",
            ),
        )
    assert_true(
        _refused(String('[[operator]]\nname = "', long, 'a"\n')).startswith(
            "--console-operators-file: operator 1: the name"
        )
    )
    assert_equal(
        _refused(String('[[operator]]\nname = "alice"\n[[operator]]\nname = "alice"\npower = false\n')),
        "--console-operators-file: the operator alice is named twice",
    )
    assert_equal(
        _refused(String('[[operator]]\nname = "alice"\nrole = "admin"\n')),
        "--console-operators-file: unknown field `role`, expected `name` or `power`",
    )
    assert_equal(
        _refused(String('[[operators]]\nname = "alice"\n')),
        "--console-operators-file: unknown field `operators`, expected `operator`",
    )
    assert_equal(
        _refused(String('[[operator]]\nname = "alice"\npower = "yes"\n')),
        '--console-operators-file: invalid type: string "yes", expected a boolean',
    )
    assert_equal(
        _refused(String("[[operator]]\npower = true\n")), "--console-operators-file: missing field `name`"
    )
    assert_equal(
        _refused(String("[[operator]]\nname = 5\n")),
        "--console-operators-file: invalid type: integer `5`, expected a string",
    )
    assert_equal(
        _refused(String('operator = "alice"\n')),
        '--console-operators-file: invalid type: string "alice", expected a sequence',
    )
    assert_equal(
        _refused(String("operator = [1]\n")),
        "--console-operators-file: invalid type: integer `1`, expected a map",
    )
    var texts = List[String]()
    texts.append('[[operator]]\nname = "alice"\nrole = "admin"\n')
    texts.append('[[operators]]\nname = "alice"\n')
    texts.append('[[operator]]\nname = "alice"\npower = "yes"\n')
    texts.append("[[operator]]\npower = true\n")
    texts.append("not toml")
    texts.append('[[operator]]\nname = "a"\nname = "b"\n')
    for i in range(len(texts)):
        var text = _refused(texts[i])
        assert_true(text.startswith("--console-operators-file: "), text)
        assert_false("\n" in text, text)


# Proves: the whole document is read before any name is judged: a bad key in a later entry is a parse error even when an earlier
# entry has a bad name.
# Catches: a reader that judges entry by entry and so answers a different refusal than the Rust for the same file.
def test_the_whole_document_is_read_before_a_name_is_judged() raises:
    assert_equal(
        _refused(String('[[operator]]\nname = "Bad"\n[[operator]]\nname = "ok"\nrole = 1\n')),
        "--console-operators-file: unknown field `role`, expected `name` or `power`",
    )


# Proves: the file is read from disk with the rules of the text, and a path that is missing, a directory, over the cap or not
# UTF-8 is refused naming the flag and not the path; a file of exactly the cap is read.
# Catches: a file read without its cap, a directory read as an empty file (nobody, silently), and an error that prints where the
# file is.
def test_the_operators_file_is_read_from_disk_and_a_bad_file_is_refused() raises:
    var dir = Scratch.new("operators-read")
    var good = dir.put_text("good.toml", '[[operator]]\nname = "alice"\n', 0o644)
    var read = Operators.read(good)
    assert_false(Bool(read.check("alice", Need.POWER)))

    var missing = dir.join("missing.toml")
    assert_true(
        _refused_read(missing) == OperatorsError.of_read(ReadError.io(String(FLAG), String("entity not found")))
    )
    assert_true(_refused_read(dir.path) == OperatorsError.of_read(ReadError.not_a_file(String(FLAG))))
    var big_bytes = List[UInt8]()
    for _ in range(Int(MAX_FILE_BYTES) + 1):
        big_bytes.append(35)
    var big = dir.put("big.toml", Span(big_bytes), 0o644)
    var too_long = _refused_read(big)
    assert_equal(String(too_long), "--console-operators-file: it is over 65536 bytes")
    var binary_bytes = List[UInt8]()
    binary_bytes.append(0xFF)
    binary_bytes.append(0xFE)
    var binary = dir.put("binary.toml", Span(binary_bytes), 0o644)
    assert_equal(String(_refused_read(binary)), "--console-operators-file: it is not UTF-8")
    _ = big_bytes.pop()
    var at_cap = dir.put("cap.toml", Span(big_bytes), 0o644)
    assert_true(Operators.read(at_cap) == Operators.nobody())
    for pass_ in range(2):
        var error = String(too_long) if pass_ == 0 else String(_refused_read(missing))
        assert_false(dir.path in error, error)
    _ = dir^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
