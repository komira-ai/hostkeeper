# =============================================================================
# test_runbook.mojo -- the console runbook against the parsers of the three files it shows.
# =============================================================================
#
# Ports (crates/hostkeeper-console/tests/runbook.rs): every_console_file_example_of_the_runbook_is_read_by_its_parser,
# good_examples_and_unmarked_blocks_pass, an_example_its_parser_refuses_is_a_problem_naming_its_flag,
# a_file_with_no_example_is_a_problem, a_marked_block_of_no_known_file_is_a_problem,
# an_indented_block_is_read_and_an_unterminated_one_fails. Every fenced `toml` block of the runbook whose first line is the mark of
# one of the console's files is read by that file's parser, the one the coordinator reads the real file with; the runbook shows an
# example of each of the three; a marked block of no known file fails too.
#
# Differences from the Rust: the runbook is the file `fixtures/console.md`, which `test_data` of the BUCK file stages from the
# runbook of the repository (the Rust test reads it by its path from the crate). A line is cut at `\n` and loses its trailing
# white space (ASCII), as `str::lines` and `trim_end` do for the runbook.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_console.credential import BmcCredential, CredentialError
from hostkeeper_console.operators import Operators, OperatorsError
from hostkeeper_console.read_error import read_text
from hostkeeper_console.targets import Targets, TargetsError

comptime RUNBOOK: StaticString = "fixtures/console.md"
"""The runbook, staged beside the test."""

comptime MARK_PREFIX: StaticString = "# /etc/hostkeeper-coordinator/console-"
"""What every mark begins with: the directory of the coordinator's files and the console's prefix."""

comptime OPERATORS_FILE = 0
comptime TARGETS_FILE = 1
comptime CREDENTIAL_FILE = 2

comptime OPERATORS_MARK: StaticString = "# /etc/hostkeeper-coordinator/console-operators.toml"
comptime TARGETS_MARK: StaticString = "# /etc/hostkeeper-coordinator/console-targets.toml"
comptime CREDENTIAL_MARK: StaticString = "# /etc/hostkeeper-coordinator/console-bmc-credential.toml"

comptime OPERATORS = "# /etc/hostkeeper-coordinator/console-operators.toml\n[[operator]]\nname = \"alice\""
comptime TARGETS = "# /etc/hostkeeper-coordinator/console-targets.toml\n[[target]]\nmac = \"00:00:5e:00:53:02\"\naddress = \"192.0.2.12\""
comptime CREDENTIAL = "# /etc/hostkeeper-coordinator/console-bmc-credential.toml\nuser = \"<bmc-user>\"\npassword = \"<long random>\""


def _mark_of(file: Int) -> String:
    if file == OPERATORS_FILE:
        return String(OPERATORS_MARK)
    if file == TARGETS_FILE:
        return String(TARGETS_MARK)
    return String(CREDENTIAL_MARK)


def _is_space(c: UInt8) -> Bool:
    return c == 32 or c == 9 or c == 10 or c == 13 or c == 11 or c == 12


def _trim_end(text: String) -> String:
    var b = text.as_bytes()
    var end = len(b)
    while end > 0 and _is_space(b[end - 1]):
        end -= 1
    return String(text[byte=0:end])


def _trim_start(text: String) -> String:
    var b = text.as_bytes()
    var start = 0
    while start < len(b) and _is_space(b[start]):
        start += 1
    return String(text[byte=start:])


def _lines(doc: String) -> List[String]:
    """The lines of `doc` as `str::lines` gives them: cut at `\n`, a last empty piece dropped."""
    var out = List[String]()
    var b = doc.as_bytes()
    var start = 0
    for i in range(len(b)):
        if b[i] == 10:
            out.append(String(doc[byte=start:i]))
            start = i + 1
    if start < len(b):
        out.append(String(doc[byte=start:]))
    return out^


def _join(lines: List[String]) -> String:
    var out = String()
    for i in range(len(lines)):
        if i > 0:
            out += "\n"
        out += lines[i]
    return out^


def _first_line(block: String) -> String:
    var lines = _lines(block)
    if len(lines) == 0:
        return String()
    return lines[0].copy()


def toml_blocks(doc: String) -> List[String]:
    """Every fenced `toml` block of `doc`, in order. A fence may be indented (a block inside a list item); the block's lines lose
    the opening fence's indentation, and a line indented less (a blank line) loses all of its own. A block still open at the end
    is returned with a final line `<unterminated>`, which none of the three files parses as."""
    var blocks = List[String]()
    var is_open = False
    var indent = 0
    var held = List[String]()
    var lines = _lines(doc)
    for i in range(len(lines)):
        var text = _trim_end(lines[i])
        var fence = _trim_start(text)
        var here = len(text.as_bytes()) - len(fence.as_bytes())
        if not is_open:
            if fence == "```toml":
                is_open = True
                indent = here
                held = List[String]()
        elif fence == "```":
            blocks.append(_join(held))
            is_open = False
        else:
            var kept = fence.copy()
            var raw = text.as_bytes()
            if indent <= len(raw) and (indent == len(raw) or (Int(raw[indent]) & 0xC0) != 0x80):
                kept = String(text[byte=indent:])
            held.append(kept^)
    if is_open:
        held.append(String("<unterminated>"))
        blocks.append(_join(held))
    return blocks^


def _refusal(file: Int, text: String) -> Optional[String]:
    """Why its parser refuses `text`, if it does: the parser's own error text, which names the file's flag (and, for the
    credential, none of its text)."""
    if file == OPERATORS_FILE:
        try:
            _ = Operators.parse(text)
        except e:
            return Optional[String](String(e))
    elif file == TARGETS_FILE:
        try:
            _ = Targets.parse(text)
        except e:
            return Optional[String](String(e))
    else:
        try:
            _ = BmcCredential.parse(text)
        except e:
            return Optional[String](String(e))
    return Optional[String]()


def problems(doc: String) -> List[String]:
    """Every marked example of `doc` its parser refuses, every marked block of no known file, and every file no example shows."""
    var found = List[String]()
    var shown = List[Int]()
    var blocks = toml_blocks(doc)
    for i in range(len(blocks)):
        var first = _first_line(blocks[i])
        var file = -1
        for f in range(3):
            if first == _mark_of(f):
                file = f
        if file >= 0:
            shown.append(file)
            var why = _refusal(file, blocks[i])
            if why:
                found.append(String(blocks[i], "\n", why.value()))
        elif first.startswith(String(MARK_PREFIX)):
            found.append(String(first, ": no console file has this mark"))
    for f in range(3):
        var present = False
        for k in range(len(shown)):
            if shown[k] == f:
                present = True
        if not present:
            found.append(String("no example shows ", _mark_of(f)))
    return found^


def document(blocks: List[String]) -> String:
    """A document holding `blocks` as fenced `toml` blocks, each after a line of prose."""
    var out = String()
    for i in range(len(blocks)):
        out += String("Text.\n\n```toml\n", blocks[i], "\n```\n")
    return out^


def _three() -> List[String]:
    var out = List[String]()
    out.append(String(OPERATORS))
    out.append(String(TARGETS))
    out.append(String(CREDENTIAL))
    return out^


def _is(found: List[String], *want: String) -> Bool:
    if len(found) != len(want):
        return False
    for i in range(len(want)):
        if found[i] != want[i]:
            return False
    return True


# Proves: the runbook's examples of the operators, targets and BMC credential files are each read by the parser the coordinator
# reads that file with, and it shows an example of each.
# Catches: a runbook whose example the coordinator would refuse at start, or that drops one.
def test_every_console_file_example_of_the_runbook_is_read_by_its_parser() raises:
    var doc = read_text(String(RUNBOOK), String("the runbook"), UInt64(1 << 22))
    var found = problems(doc)
    assert_equal(len(found), 0, _join(found))


# Proves: a document with one good example of each file has no problem, whatever other `toml` blocks and fenced blocks it holds.
# Catches: a check that fails a good runbook, or reads `serve.toml`'s keys as a console file.
def test_good_examples_and_unmarked_blocks_pass() raises:
    var blocks = List[String]()
    blocks.append(String(OPERATORS))
    blocks.append(String('console-targets-file = "/x"'))
    blocks.append(String(TARGETS))
    blocks.append(String(CREDENTIAL))
    var doc = document(blocks) + String("```sh\n", OPERATORS, "\nnot toml\n```\n")
    assert_equal(len(problems(doc)), 0, _join(problems(doc)))


# Proves: an example its parser refuses is a problem holding the block and the parser's error, which names the file's flag: an
# operator name a token cannot have, a MAC that is no MAC, a password over the 20 bytes IPMI 2.0 takes, and a key the file does not
# have.
# Catches: a check that reads an example with the wrong parser, or not at all.
def test_an_example_its_parser_refuses_is_a_problem_naming_its_flag() raises:
    var bads = List[String]()
    var whys = List[String]()
    bads.append(String(OPERATORS).replace("alice", "Alice"))
    whys.append('--console-operators-file: operator 1: the name "Alice" is not 1 to 32 bytes of a-z, 0-9 and -')
    bads.append(String(TARGETS).replace("00:00:5e:00:53:02", "00:00:5e:00:53"))
    whys.append('--console-targets-file: target 1: "00:00:5e:00:53" is not a MAC address')
    bads.append(String(CREDENTIAL).replace("<long random>", "<twenty one bytes!!!>"))
    whys.append("--console-bmc-credential-file: password must be 1 to 20 bytes of printable ASCII")
    bads.append(String(CREDENTIAL, "\nport = 623"))
    whys.append("--console-bmc-credential-file: it is not TOML of exactly user and password")
    for i in range(len(bads)):
        var blocks = _three()
        for k in range(3):
            if _first_line(bads[i]) == _first_line(blocks[k]):
                blocks[k] = bads[i].copy()
        var found = problems(document(blocks))
        assert_true(_is(found, String(bads[i], "\n", whys[i])), _join(found))


# Proves: a runbook that shows no example of a file is a problem naming that file's mark, for each of the three.
# Catches: a check that is satisfied by any one example, or by none.
def test_a_file_with_no_example_is_a_problem() raises:
    for index in range(3):
        var blocks = List[String]()
        var all = _three()
        for k in range(3):
            if k != index:
                blocks.append(all[k].copy())
        var found = problems(document(blocks))
        assert_true(_is(found, String("no example shows ", _mark_of(index))), _join(found))
    assert_equal(len(problems("")), 3)


# Proves: a block marked as a console file the coordinator does not have is a problem, so a misspelled mark is not passed over as
# prose.
# Catches: an example that silently stops being checked because its mark changed.
def test_a_marked_block_of_no_known_file_is_a_problem() raises:
    var stray = '# /etc/hostkeeper-coordinator/console-operator.toml\n[[operator]]\nname = "a"'
    var blocks = _three()
    blocks.append(String(stray))
    var found = problems(document(blocks))
    assert_true(
        _is(found, "# /etc/hostkeeper-coordinator/console-operator.toml: no console file has this mark"), _join(found)
    )


# Proves: a block inside a list item, its fences and lines indented, is read with the indentation taken off and a blank line in it
# kept; a block left open at the end of the text is read with a last line no parser takes, so it fails rather than passing unread.
# Catches: an extraction that skips an example set inside a numbered step, or drops an unterminated one.
def test_an_indented_block_is_read_and_an_unterminated_one_fails() raises:
    var indented = String('1. Write it:\n\n   ```toml\n   [[operator]]\n\n   name = "a"\n   ```\n')
    var read = toml_blocks(indented)
    assert_equal(len(read), 1)
    assert_equal(read[0], '[[operator]]\n\nname = "a"')
    var two = List[String]()
    two.append(String(OPERATORS))
    two.append(String(TARGETS))
    var open = document(two) + String("```toml\n", CREDENTIAL, "\n")
    var last = toml_blocks(open)
    assert_equal(last[len(last) - 1], String(CREDENTIAL, "\n<unterminated>"))
    var found = problems(open)
    assert_true(
        _is(
            found,
            String(
                CREDENTIAL,
                "\n<unterminated>\n--console-bmc-credential-file: it is not TOML of exactly user and password",
            ),
        ),
        _join(found),
    )


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
