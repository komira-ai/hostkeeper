# =============================================================================
# test_runbook.mojo -- `docs/operations/network-install.md`, the operator runbook, against the settings code: every example
# settings file in it is a fenced block with the info string `toml` whose first line is exactly `# /etc/pxe/pxe.toml`, and each
# is read by the code `serve --settings` and `prepare` read the real file with (`settings.parse`, then the parser of `serve`
# with a `--dir`, and that of `[prepare]`).
# =============================================================================
#
# The port of crates/hostkeeper-pxe/src/runbook_tests.rs (the_runbook_settings_files_read, only_marked_toml_blocks_are_examples,
# an_indented_block_is_read_without_its_indentation, a_document_with_each_kind_has_no_problem,
# a_block_the_parsers_refuse_is_a_problem, the_farm_install_configuration_sets_ttyS1,
# a_block_without_the_fleet_serial_console_is_a_problem, a_missing_kind_is_a_problem). Every block must read, and among the
# blocks there must be one in proxy mode, one in router mode, one with `reinstall`, and one with a `[prepare]` table that names
# `platform`. Every block also sets `serial-console = "ttyS1"`: the fleet's serial console is the board's second port, COM2, on
# every Linux server (docs/design/console-broker.md, section 5.2), so an example a farm copies installs it. The runbook shows no
# `pxe serve` or `pxe prepare` command line to type: the unit and the daemon run them. A renamed or misspelled key, a value a
# flag does not take, a required flag the runbook leaves out, or a serial console on another port fails here.
#
# Where this differs from the Rust: the sets of kinds are lists in the order they are found, each kind once; the TOML syntax
# error of an unclosed table is komira `toml`'s ("expected ] to end the table header"), not the `toml` crate's; the test is named
# `the_farm_install_configuration_sets_tty_s1` in lower case, as Mojo's names are.
#
# Files read, staged from //:docs/operations/network-install.md under golden/:
#   golden/network-install.md
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_pxe_packets.dhcp import Mode
from hostkeeper_steps._sys import read_text

from hostkeeper_pxe.hook_flags import PrepareFlags
from hostkeeper_pxe.serve_flags import serve_flags
from hostkeeper_pxe.settings import parse as parse_settings

comptime RUNBOOK = "golden/network-install.md"
comptime MARK = "# /etc/pxe/pxe.toml"
"""The first line of an example settings file."""
comptime FLEET_SERIAL_CONSOLE = "ttyS1"
"""The serial console every example settings file sets: COM2, which Linux names `ttyS1`."""


def kinds() -> List[String]:
    """The kinds of settings file the runbook must show."""
    var out = List[String]()
    out.append("proxy")
    out.append("router")
    out.append("reinstall")
    out.append("prepare platform")
    return out^


def _lines(doc: String) -> List[String]:
    """The lines of `doc`, as `str::lines` has them: no last empty line, and no `\\r` at an end."""
    var out = List[String]()
    var parts = doc.split("\n")
    for i in range(len(parts)):
        if i == len(parts) - 1 and parts[i].byte_length() == 0:
            break
        var line = String(parts[i])
        if line.endswith("\r"):
            out.append(String(line[byte=: line.byte_length() - 1]))
        else:
            out.append(line^)
    return out^


def _joined(lines: List[String]) -> String:
    return String("\n").join(lines)


def examples(doc: String) -> List[String]:
    """The example settings files of `doc`, in order. A fence may be indented (a block inside a list item); the block's lines
    lose the opening fence's indentation, and a line indented less (a blank line) loses all of its own. A block still open at
    the end is returned with a final line `<unterminated>`, which no settings file parses as."""
    var blocks = List[String]()
    var is_open = False
    var indent = 0
    var held = List[String]()
    var all_lines = _lines(doc)
    for raw in all_lines:
        var text = String(raw.rstrip())
        var fence = String(text.lstrip())
        var width = text.byte_length() - fence.byte_length()
        if not is_open:
            if fence == "```toml":
                is_open = True
                indent = width
                held = List[String]()
        elif fence == "```":
            if len(held) > 0 and held[0] == MARK:
                blocks.append(_joined(held))
            is_open = False
        else:
            if indent <= text.byte_length():
                held.append(String(text[byte=indent:]))
            else:
                held.append(fence.copy())
    if is_open and len(held) > 0 and held[0] == MARK:
        held.append("<unterminated>")
        blocks.append(_joined(held))
    return blocks^


def _insert(mut found: List[String], kind: String):
    for have in found:
        if have == kind:
            return
    found.append(kind)


def kinds_of(block: String) raises -> List[String]:
    """The kinds `block` is, or why it does not read or does not set the fleet's serial console."""
    var file = parse_settings(block)
    var serve = serve_flags("/etc/pxe/pxe.toml", file.serve, "/var/lib/pxe/current")
    var prepare: PrepareFlags
    try:
        prepare = PrepareFlags.parse(file.prepare)
    except e:
        raise Error(String("[prepare]: ", e))
    if not serve.serial_console or serve.serial_console.value().as_str() != FLEET_SERIAL_CONSOLE:
        var shown = String("not set")
        if serve.serial_console:
            shown = String('"', serve.serial_console.value().as_str(), '"')
        raise Error(String("serial-console is ", shown, '; the fleet\'s is "', FLEET_SERIAL_CONSOLE, '"'))
    var found = List[String]()
    if serve.mode == Mode.PROXY:
        _insert(found, "proxy")
    else:
        _insert(found, "router")
    if len(serve.reinstall) > 0:
        _insert(found, "reinstall")
    if len(prepare.platforms) > 0:
        _insert(found, "prepare platform")
    return found^


def problems(doc: String) -> List[String]:
    """Every block of `doc` that does not read, and every kind of `kinds` no block shows."""
    var out = List[String]()
    var shown = List[String]()
    var blocks = examples(doc)
    for block in blocks:
        try:
            var kinds_here = kinds_of(block)
            for kind in kinds_here:
                _insert(shown, kind)
        except e:
            out.append(String(block, "\n", e))
    var wanted = kinds()
    for kind in wanted:
        var seen = False
        for have in shown:
            if have == kind:
                seen = True
        if not seen:
            out.append(String("no example settings file shows ", kind))
    return out^


def settings_file(mode: String, extra: String, prepare: String) -> String:
    """A settings file of `mode` with `extra` lines in `[serve]` and `prepare` as its `[prepare]` table."""
    return String(
        MARK,
        '\n[serve]\nmode = "',
        mode,
        '"\naddress = "192.0.2.10"\ncoordinator = "https://192.0.2.1:8444"\nca-file = "/etc/pxe/ca.pem"\n',
        'token-file = "/etc/pxe/token"\ndaemon-config = "/etc/hostkeeper/hostkeeper.toml"\n',
        'ssh-authorized-keys = "/etc/pxe/authorized_keys"\nuser-id = 65534\ngroup-id = 65534\n',
        'serial-console = "ttyS1"\n',
        extra,
        prepare,
    )


def document(blocks: List[String]) -> String:
    """A document holding `blocks` as fenced `toml` blocks."""
    var out = String()
    for block in blocks:
        out += String("Text.\n\n```toml\n", block, "\n```\n")
    return out^


def every_kind() -> List[String]:
    """A document's blocks with a block of each kind."""
    var out = List[String]()
    out.append(settings_file("proxy", "", ""))
    out.append(settings_file("router", 'reinstall = ["web-17"]\n', '\n[prepare]\nplatform = ["linux-arm64"]\n'))
    return out^


def _plus(blocks: List[String], block: String) -> List[String]:
    var out = blocks.copy()
    out.append(block)
    return out^


def _one(text: String) -> List[String]:
    var out = List[String]()
    out.append(text)
    return out^


def _same(got: List[String], want: List[String], what: String) raises:
    assert_equal(String(" | ").join(got), String(" | ").join(want), what)
    assert_equal(len(got), len(want), what)


def test_the_runbook_settings_files_read() raises:
    """Proves that the runbook's example settings files all read, and that it shows each kind of file. Catches a runbook that
    shows a key `pxe` would refuse, or leaves out an example it promises."""
    var found = problems(read_text(RUNBOOK))
    assert_equal(len(found), 0, String(RUNBOOK, ":\n", String("\n").join(found)))


def test_only_marked_toml_blocks_are_examples() raises:
    """Proves that blocks with the mark are read and the rest are not: a block of another info string, one that does not begin
    with the mark, and prose that mentions the mark. Catches an extraction that reads a command or another file's example as a
    settings file."""
    var marked = settings_file("proxy", "", "")
    var doc = String(
        MARK, "\n```\n", MARK, "\nnot toml\n```\n```toml\nmode = 3\n```\n```toml\n", MARK, '\nmode = "x"\n```\n', document(_one(marked))
    )
    var want = List[String]()
    want.append(String(MARK, '\nmode = "x"'))
    want.append(marked)
    _same(examples(doc), want, "the examples")
    assert_equal(len(examples(String("```toml\n", marked, "\n"))), 1)
    _same(kinds_of(marked), _one("proxy"), "the kinds of the marked block")


def test_an_indented_block_is_read_without_its_indentation() raises:
    """Proves that a block inside a list item, its fences and lines indented, is read with the indentation taken off, a blank
    line in it kept blank. Catches an extraction that skips the runbook's examples set inside a numbered step."""
    var doc = String(
        "1. Write the file:\n\n   ```toml\n   ", MARK, '\n   [serve]\n\n   mode = "router"\n   ```\n'
    )
    _same(examples(doc), _one(String(MARK, '\n[serve]\n\nmode = "router"')), "the indented example")


def test_a_document_with_each_kind_has_no_problem() raises:
    """Proves that a document with a block of each kind has no problem. Catches a check that fails a good runbook."""
    _same(problems(document(every_kind())), List[String](), "the problems")


def _check_refused(block: String, why: String) raises:
    var found = problems(document(_plus(every_kind(), block)))
    assert_equal(len(found), 1, String(" | ").join(found))
    var expected = String(block, "\n")
    assert_true(found[0].startswith(expected), found[0])
    assert_true(why in String(found[0][byte=expected.byte_length() :]), String(found[0], ": ", why))


def test_a_block_the_parsers_refuse_is_a_problem() raises:
    """Proves that a block the parsers refuse is a problem that names the block and the reason: a key `serve` does not take, a
    mode it does not know, a file that is not TOML, a flag it needs left out, a value of a type no flag takes, a `[prepare]`
    key that is not a flag, a block never closed. Catches the check passing a misspelled key or a value a flag does not
    take."""
    _check_refused(settings_file("proxy", 'reinstal = ["web-17"]\n', ""), "unexpected argument '--reinstal' found")
    _check_refused(
        settings_file("both", "", ""), "invalid value 'both' for '--mode <MODE>' [possible values: proxy, router]"
    )
    _check_refused(String(MARK, "\n[serve\n"), "expected ] to end the table header")
    _check_refused(
        String(MARK, '\n[serve]\nmode = "proxy"\n'),
        (
            "the following required arguments were not provided: --address <ADDRESS> --coordinator <COORDINATOR> --ca-file"
            " <CA_FILE> --token-file <TOKEN_FILE> --daemon-config <DAEMON_CONFIG> --ssh-authorized-keys"
            " <SSH_AUTHORIZED_KEYS> --user-id <USER_ID> --group-id <GROUP_ID>"
        ),
    )
    _check_refused(
        settings_file("proxy", "interface = true\n", ""),
        '[serve] "interface": a value is a string or an integer, or an array of them',
    )
    _check_refused(
        settings_file("proxy", "", '\n[prepare]\nplatforms = ["linux-arm64"]\n'),
        "[prepare]: unexpected argument '--platforms' found",
    )
    var cut = problems(String(document(every_kind()), "```toml\n", MARK, "\n[serve]\n"))
    assert_equal(len(cut), 1, String("\n").join(cut))


def test_the_farm_install_configuration_sets_tty_s1() raises:
    """Proves that the runbook's example settings files, the farm's install configuration, each set the serial console to
    `ttyS1`. Catches a runbook example that installs a farm machine with its console on another port, or with none, so the
    BMC's serial console shows nothing."""
    var blocks = examples(read_text(RUNBOOK))
    assert_true(len(blocks) > 0, String(RUNBOOK, " shows no settings file"))
    for block in blocks:
        var file = parse_settings(block)
        var serve = serve_flags("/etc/pxe/pxe.toml", file.serve, "/var/lib/pxe/current")
        assert_true(Bool(serve.serial_console), block)
        assert_equal(serve.serial_console.value().as_str(), FLEET_SERIAL_CONSOLE, block)


def test_a_block_without_the_fleet_serial_console_is_a_problem() raises:
    """Proves that a block that sets no serial console, or one on another port, is a problem that names the block and the port
    it sets. Catches the check passing an example that installs the console on `ttyS0`, the port the lab nodes had before, or
    on no serial port at all."""
    var base = settings_file("proxy", "", "")
    var blocks = List[String]()
    var whys = List[String]()
    blocks.append(base.replace('serial-console = "ttyS1"\n', ""))
    whys.append('serial-console is not set; the fleet\'s is "ttyS1"')
    blocks.append(base.replace('"ttyS1"', '"ttyS0"'))
    whys.append('serial-console is "ttyS0"; the fleet\'s is "ttyS1"')
    blocks.append(base.replace('"ttyS1"', '"ttyAMA0"'))
    whys.append('serial-console is "ttyAMA0"; the fleet\'s is "ttyS1"')
    for i in range(len(blocks)):
        assert_true(blocks[i] != base, whys[i])
        _same(problems(document(_plus(every_kind(), blocks[i]))), _one(String(blocks[i], "\n", whys[i])), whys[i])


def test_a_missing_kind_is_a_problem() raises:
    """Proves that a runbook that leaves out a kind of settings file has a problem that names it. Catches a runbook that stops
    showing proxy mode, router mode, `reinstall` or a `[prepare]` platform."""
    var all = List[String]()
    all.append(settings_file("proxy", "", ""))
    all.append(settings_file("router", "", ""))
    all.append(settings_file("proxy", 'reinstall = ["web-17"]\n', ""))
    all.append(settings_file("proxy", "", '\n[prepare]\nplatform = ["linux-x86_64"]\n'))
    var left_out = List[Int]()
    left_out.append(1)
    left_out.append(2)
    left_out.append(3)
    var names = List[String]()
    names.append("router")
    names.append("reinstall")
    names.append("prepare platform")
    for n in range(len(left_out)):
        var blocks = List[String]()
        for i in range(len(all)):
            if i != left_out[n]:
                blocks.append(all[i])
        _same(problems(document(blocks)), _one(String("no example settings file shows ", names[n])), names[n])
    var none = List[String]()
    var wanted = kinds()
    for kind in wanted:
        none.append(String("no example settings file shows ", kind))
    _same(problems("no blocks"), none, "no blocks")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
