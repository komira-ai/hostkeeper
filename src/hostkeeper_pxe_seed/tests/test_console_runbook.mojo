# =============================================================================
# test_console_runbook.mojo -- `docs/operations/console.md`'s move of an installed
# server to the serial baseline, against the seed: the files the runbook writes
# by hand are exactly the files a `ttyS1` console adds to a seed, byte for byte,
# and its commands run the `runcmd` lines that console adds, in the seed's order
# (docs/design/console-broker.md, section 5.3: a server moved by hand ends as one
# installed with the console).
# =============================================================================
#
# The port of crates/hostkeeper-pxe-seed/tests/seed/console_runbook.rs (the_baseline_is_the_grub_file_and_the_getty_drop_in_and_their_three_commands,
# the_runbooks_hand_step_writes_and_runs_what_the_seed_does, a_runbook_with_the_seeds_files_and_commands_passes,
# a_runbook_whose_block_is_sh_no_run_passes, a_hand_step_that_differs_from_the_seed_is_a_problem,
# a_heredoc_or_block_the_check_cannot_read_is_a_problem).
#
# The runbook writes a file in a fenced `sh` block as a heredoc of exactly the shape
# `sudo tee <path> >/dev/null <<'EOF'`, its lines, then `EOF`; the quoted delimiter keeps the
# shell from expanding `$GRUB_CMDLINE_LINUX`, `$TERM` and `\\u`, so the file holds the lines as
# written. A heredoc's lines lose only the indentation of their block's opening fence (a block
# inside a list item), so a space added or dropped inside a line, or at its end, is a difference.
# Any other line whose first two words are `sudo tee` is refused rather than read, so a file
# written another way does not escape the check, and a file written twice is a problem. A
# command is a line of a fenced `sh` block outside a heredoc, trimmed; the seed's `runcmd` line
# `[a, b]` is the command `sudo a b`.
#
# Files read, staged from //:docs/operations/console.md under docs/operations/console.md. White space at the start of a
# line is read as spaces and tabs, the only kind a Markdown fence is indented with.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_config import debug_str
from hostkeeper_pxe_seed._text import lines, tail, trim
from hostkeeper_pxe_seed.inputs import LinuxPlatform, SerialConsole
from hostkeeper_pxe_seed.rig import Build, WrittenFile, files_and_runcmd

comptime _RUNBOOK = "docs/operations/console.md"
"""The runbook, as the test's data stages it."""

comptime _PORT = "ttyS1"
"""The fleet's serial console, COM2."""

comptime _TEE = "sudo tee "
"""The start of a heredoc line the check reads, before the path."""

comptime _TEE_END = " >/dev/null <<'EOF'"
"""The end of a heredoc line the check reads, after the path."""


struct Steps(Copyable, Movable):
    """What the runbook's `sh` blocks write and run."""

    var files: List[WrittenFile]
    """Each heredoc's path and content, in order; the content ends with a newline."""
    var commands: List[String]
    """Every other line, trimmed, in order."""

    def __init__(out self):
        self.files = List[WrittenFile]()
        self.commands = List[String]()


def _is_blank_byte(byte: UInt8) -> Bool:
    """Whether `byte` is an ASCII white-space byte."""
    return byte == 32 or byte == 9 or byte == 10 or byte == 13


def _indent_of(line: String) -> Int:
    """The number of spaces and tabs a line starts with."""
    var bytes = line.as_bytes()
    var at = 0
    while at < len(bytes) and (bytes[at] == 32 or bytes[at] == 9):
        at += 1
    return at


def _words(line: String) -> List[String]:
    """The words of `line` between runs of ASCII white space."""
    var out = List[String]()
    var bytes = line.as_bytes()
    var start = -1
    for i in range(len(bytes)):
        if _is_blank_byte(bytes[i]):
            if start >= 0:
                out.append(String(line[byte=start:i]))
                start = -1
        elif start < 0:
            start = i
    if start >= 0:
        out.append(String(line[byte=start : len(bytes)]))
    return out^


def _replacen(text: String, old: String, new: String) -> String:
    """`text` with the first `old` in it replaced by `new`, and `text` itself when there is none."""
    var at = text.find(old).or_else(-1)
    if at < 0:
        return text.copy()
    return String(text[byte=0:at], new, tail(text, at + old.byte_length()))


def _sh_lines(doc: String) raises -> List[String]:
    """The lines of every fenced `sh` block of `doc` (`sh` or `sh no_run`: the docs site parses a `sh no_run` block and
    never runs it), in order, each without the indentation of its block's opening fence (a block inside a list item)
    and nothing more; a line indented less (a blank line) loses all of its own. A block still open at the end of `doc`
    is an error."""
    var out = List[String]()
    var is_open = False
    var open_at = 0
    var all_lines = lines(doc)
    for i in range(len(all_lines)):
        var line = all_lines[i].copy()
        var fence = trim(line)
        var indent = _indent_of(line)
        if not is_open:
            if fence == "```sh" or fence == "```sh no_run":
                is_open = True
                open_at = indent
        elif fence == "```":
            is_open = False
        elif indent >= open_at:
            out.append(tail(line, open_at))
        else:
            out.append(fence^)
    if is_open:
        raise Error("a sh block is not closed")
    return out^


def _is_tee(line: String) -> Bool:
    """Whether `line`'s first two words are `sudo tee`, however they are spaced."""
    var words = _words(line)
    return len(words) >= 2 and words[0] == "sudo" and words[1] == "tee"


def _not_tee_shape(line: String) -> String:
    """The refusal of a `sudo tee` line that is not of the shape the check reads."""
    return String(debug_str(line), " is not `", _TEE, "<path>", _TEE_END, "`")


def _steps(doc: String) raises -> Steps:
    """The files and commands of `doc`'s `sh` blocks, or why they cannot be read."""
    var found = Steps()
    var all_lines = _sh_lines(doc)
    var at = 0
    while at < len(all_lines):
        var line = all_lines[at].copy()
        at += 1
        if not _is_tee(line):
            found.commands.append(trim(line))
            continue
        line = trim(line)
        var path = String()
        var shaped = line.startswith(_TEE) and line.endswith(_TEE_END)
        if shaped and line.byte_length() >= String(_TEE).byte_length() + String(_TEE_END).byte_length():
            path = String(line[byte=String(_TEE).byte_length() : line.byte_length() - String(_TEE_END).byte_length()])
        else:
            shaped = False
        if shaped:
            var words = _words(path)
            shaped = path.startswith("/") and len(words) == 1 and words[0] == path
        if not shaped:
            raise Error(_not_tee_shape(line))
        var content = String()
        var ended = False
        while at < len(all_lines):
            var text = all_lines[at].copy()
            at += 1
            if text == "EOF":
                ended = True
                break
            content += text
            content += "\n"
        if not ended:
            raise Error(String("the heredoc of ", path, " has no EOF in its block"))
        found.files.append(WrittenFile(path, content))
    return found^


def _baseline() raises -> Steps:
    """What a `ttyS1` console adds to an x86_64 seed: its files and its `runcmd` lines, each line as the command the
    runbook types (`sudo` and the words)."""
    var plain = files_and_runcmd(Build(LinuxPlatform.X86_64).seed().user_data)
    var build = Build(LinuxPlatform.X86_64)
    build.console = Optional[SerialConsole](SerialConsole.parse(_PORT))
    var console = files_and_runcmd(build.seed().user_data)
    var added = Steps()
    for i in range(len(console.files)):
        var seen = False
        for j in range(len(plain.files)):
            if plain.files[j] == console.files[i]:
                seen = True
        if not seen:
            added.files.append(console.files[i].copy())
    for i in range(len(console.runcmd)):
        var seen = False
        for j in range(len(plain.runcmd)):
            if plain.runcmd[j] == console.runcmd[i]:
                seen = True
        if not seen:
            var command = String("sudo")
            for w in range(len(console.runcmd[i])):
                command += " "
                command += console.runcmd[i][w]
            added.commands.append(command^)
    return added^


def _problems(doc: String, want: Steps) raises -> List[String]:
    """Where `doc`'s hand step differs from `want`: a file of `want` it does not write or writes otherwise, a file it
    writes that `want` does not have or writes more than once, and a command of `want` it does not run after the one
    before."""
    var out = List[String]()
    var have = Steps()
    try:
        have = _steps(doc)
    except e:
        out.append(String(e))
        return out^
    for i in range(len(want.files)):
        var path = want.files[i].path.copy()
        var content = want.files[i].content.copy()
        var found = False
        for j in range(len(have.files)):
            if not found and have.files[j].path == path:
                found = True
                if have.files[j].content != content:
                    out.append(
                        String(
                            "the runbook writes ",
                            path,
                            " as ",
                            debug_str(have.files[j].content),
                            "; the seed writes ",
                            debug_str(content),
                        )
                    )
        if not found:
            out.append(String("the runbook does not write ", path))
    for index in range(len(have.files)):
        var path = have.files[index].path.copy()
        var earlier = False
        for j in range(index):
            if have.files[j].path == path:
                earlier = True
        if earlier:
            out.append(String("the runbook writes ", path, " more than once"))
        else:
            var wanted = False
            for j in range(len(want.files)):
                if want.files[j].path == path:
                    wanted = True
            if not wanted:
                out.append(String("the runbook writes ", path, ", which the seed does not"))
    var after = 0
    for i in range(len(want.commands)):
        var found = False
        while after < len(have.commands) and not found:
            if have.commands[after] == want.commands[i]:
                found = True
            after += 1
        if not found:
            out.append(
                String("the runbook does not run `", want.commands[i], "` after the commands before it")
            )
            after = 0
    return out^


def _expect_problems(got: List[String], want: List[String]) raises:
    """That `got` and `want` are the same list of problems."""
    assert_equal(len(got), len(want), String(len(got), " problems: ", _joined(got)))
    for i in range(len(want)):
        assert_equal(got[i], want[i])


def _joined(items: List[String]) -> String:
    """`items` on one line, for a failure message."""
    var out = String()
    for i in range(len(items)):
        out += items[i]
        out += " | "
    return out^


def _none() -> List[String]:
    """No problem."""
    return List[String]()


def _one(text: String) -> List[String]:
    """The one problem `text`."""
    var out = List[String]()
    out.append(text.copy())
    return out^


def test_the_baseline_is_the_grub_file_and_the_getty_drop_in_and_their_three_commands() raises:
    """Proves the seed's own baseline is the two files and three commands a `ttyS1` console adds. Catches a baseline read from the wrong seed, which would make the runbook's check vacuous."""
    var want = _baseline()
    assert_equal(len(want.files), 2)
    assert_equal(want.files[0].path, "/etc/default/grub.d/99_hostkeeper.cfg")
    assert_equal(want.files[1].path, "/etc/systemd/system/serial-getty@ttyS1.service.d/99_hostkeeper.conf")
    assert_equal(len(want.commands), 3)
    assert_equal(want.commands[0], "sudo update-grub")
    assert_equal(want.commands[1], "sudo systemctl daemon-reload")
    assert_equal(want.commands[2], "sudo systemctl enable --now serial-getty@ttyS1.service")


def test_the_runbooks_hand_step_writes_and_runs_what_the_seed_does() raises:
    """Proves the runbook's move to the baseline writes the GRUB file and the getty's drop-in byte for byte as the seed does, and runs the seed's three commands in its order. Catches a runbook whose hand step leaves a server different from one installed with `serial-console = "ttyS1"`: a GRUB line or the getty's speed edited in one and not the other, a file of the seed's not written by hand, or `daemon-reload` after the getty is started."""
    var doc = String()
    with open(_RUNBOOK, "r") as f:
        doc = f.read()
    _expect_problems(_problems(doc, _baseline()), _none())


def _good() raises -> String:
    """A runbook of the baseline's own files and commands, as the runbook writes them."""
    var want = _baseline()
    var doc = String("Text.\n\n1. Step:\n\n   ```sh\n   sudo rm /x\n")
    for i in range(len(want.files)):
        doc += String("   ", _TEE, want.files[i].path, _TEE_END, "\n")
        var content_lines = lines(want.files[i].content)
        for j in range(len(content_lines)):
            doc += String("   ", content_lines[j], "\n")
        doc += "   EOF\n"
    for i in range(len(want.commands)):
        doc += String("   ", want.commands[i], "\n   echo between\n")
    doc += "   ```\n\n```text\nsudo tee /y\n```\n"
    return doc^


def test_a_runbook_with_the_seeds_files_and_commands_passes() raises:
    """Proves an indented `sh` block with the baseline's heredocs and commands, other commands between them, and a `sudo tee` line outside any `sh` block, has no problem. Catches a check that fails a good runbook, or reads a block of another kind."""
    _expect_problems(_problems(_good(), _baseline()), _none())


def test_a_runbook_whose_block_is_sh_no_run_passes() raises:
    """Proves the same runbook with its block fenced `sh no_run`, as the docs site needs a block that runs `sudo`, has no problem either. Catches a check that reads only a fence of `sh` alone, and so finds no file and no command."""
    var doc = _replacen(_good(), "   ```sh\n", "   ```sh no_run\n")
    assert_true(doc.find("```sh no_run\n").or_else(-1) >= 0)
    _expect_problems(_problems(doc, _baseline()), _none())


def test_a_hand_step_that_differs_from_the_seed_is_a_problem() raises:
    """Proves a file written with one byte changed (a digit, a space at a line's end, a line indented more than its fence), a file not written, a file the seed does not write, a file written twice, a command left out, and the commands out of the seed's order are each a problem. Catches a check that compares paths alone or trims a file's lines, ignores a missing file or command or a second write of one, or does not hold the order."""
    var want = _baseline()
    var drop_in = want.files[1].path.copy()
    var grub = want.files[0].path.copy()
    var speed = _replacen(_good(), "' 115200 - $TERM", "' 9600 - $TERM")
    _expect_problems(
        _problems(speed, want),
        _one(
            String(
                "the runbook writes ",
                drop_in,
                " as \"[Service]\\nExecStart=\\nExecStart=-/sbin/agetty -o '-p -- \\\\\\\\u' 9600 - $TERM\\n\"; the seed"
                " writes \"[Service]\\nExecStart=\\nExecStart=-/sbin/agetty -o '-p -- \\\\\\\\u' 115200 -"
                " $TERM\\n\"",
            )
        ),
    )
    var renamed = _replacen(_good(), "99_hostkeeper.cfg", "90_console.cfg")
    var renamed_want = _one(String("the runbook does not write ", grub))
    renamed_want.append("the runbook writes /etc/default/grub.d/90_console.cfg, which the seed does not")
    _expect_problems(_problems(renamed, want), renamed_want)
    var missing = _replacen(_good(), "   sudo systemctl daemon-reload\n", "")
    var no_reload = "the runbook does not run `sudo systemctl daemon-reload` after the commands before it"
    _expect_problems(_problems(missing, want), _one(no_reload))
    var spaced = _replacen(_good(), '--speed=115200"', '--speed=115200" ')
    assert_equal(len(_problems(spaced, want)), 1, "a space at a line's end is a difference")
    var indented = _replacen(_good(), "   ExecStart=\n", "     ExecStart=\n")
    assert_equal(len(_problems(indented, want)), 1, "a line indented more than its fence is a difference")
    var again = String()
    var grub_lines = lines(want.files[0].content)
    for i in range(len(grub_lines)):
        again += String("   ", grub_lines[i], "\n")
    var twice = _replacen(
        _good(),
        "   sudo update-grub\n",
        String("   ", _TEE, grub, _TEE_END, "\n", again, "   EOF\n   sudo update-grub\n"),
    )
    _expect_problems(_problems(twice, want), _one(String("the runbook writes ", grub, " more than once")))
    var swapped = _replacen(_good(), "sudo update-grub", "<first>")
    swapped = _replacen(swapped, "sudo systemctl daemon-reload", "sudo update-grub")
    swapped = _replacen(swapped, "<first>", "sudo systemctl daemon-reload")
    _expect_problems(_problems(swapped, want), _one(no_reload))


def test_a_heredoc_or_block_the_check_cannot_read_is_a_problem() raises:
    """Proves a `sudo tee` line of another shape (no quoted delimiter, so the shell would expand `$TERM`; appending; no path; the two words spaced otherwise; a path with a space), a heredoc with no `EOF` in its block, and a `sh` block that is not closed are each refused rather than read. Catches a file written in a way the check would pass over, or one whose end it cannot see."""
    var want = _baseline()
    var unquoted = _replacen(_good(), _TEE_END, " >/dev/null <<EOF")
    var line = String(_TEE, want.files[0].path, " >/dev/null <<EOF")
    _expect_problems(_problems(unquoted, want), _one(_not_tee_shape(line)))
    var shapes = List[String]()
    shapes.append("sudo tee -a /x >/dev/null <<'EOF'")
    shapes.append("sudo tee  >/dev/null <<'EOF'")
    shapes.append("sudo  tee /x >/dev/null <<'EOF'")
    shapes.append("sudo tee /a b >/dev/null <<'EOF'")
    for i in range(len(shapes)):
        _expect_problems(
            _problems(String("```sh\n", shapes[i], "\nEOF\n```\n"), want), _one(_not_tee_shape(shapes[i]))
        )
    var no_end = String("```sh\n", _TEE, "/x", _TEE_END, "\nline\n```\n")
    _expect_problems(_problems(no_end, want), _one("the heredoc of /x has no EOF in its block"))
    _expect_problems(_problems("```sh\nsudo update-grub\n", want), _one("a sh block is not closed"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
