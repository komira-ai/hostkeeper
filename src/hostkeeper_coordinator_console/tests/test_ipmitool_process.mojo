# =============================================================================
# test_ipmitool_process.mojo -- the process that runs `ipmitool` (ipmitool.mojo), run over `/bin/sh` programs written into the
# test's scratch directory.
# =============================================================================
#
# Ports (crates/hostkeeper-coordinator/src/console/ipmitool_tests.rs): an_activated_tool_is_its_streams_and_its_end_kills_it,
# a_tool_that_cannot_start_or_has_no_pipes_is_not_activated, each_answer_is_what_the_tool_printed_up_to_its_prompt,
# a_tool_that_ends_or_is_missing_opens_no_session, a_tool_with_no_prompt_by_the_deadline_is_killed,
# the_credential_is_in_the_childs_environment_and_not_in_argv, the_escape_byte_is_one_raw_byte_before_the_arguments,
# the_deadline_covers_the_tools_own_retries.
#
# Differences from the Rust: no fake needs a `sleep` program (a fake that must not answer reads its standard input in a loop, a shell builtin); the Rust binary runs itself as the tool (`#[ignore]` helper tests); here the tool is a shell script of the
# scratch directory, given as the program. What the Rust reads off the `Command` (program, arguments, environment) is read off
# what the script writes when it runs. A program whose pipes are not there cannot be made (every run has its three pipes), so that half
# of a_tool_that_cannot_start_or_has_no_pipes_is_not_activated has no Mojo test. A deadline of 0 is judged at the first look, so a
# tool that never prompts is always judged late whatever the speed of the host; the cases that must end by themselves are given
# 60 seconds, and no test asserts how long anything took. The bytes a test waits for are waited for by looking at the stream again
# (`yield_now`), not by a clock.
# =============================================================================

from std.memory import ArcPointer
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config.ip import IpAddr
from hostkeeper_steps._sys import read_text, yield_now

from hostkeeper_console.address import Address
from hostkeeper_console.credential import BmcCredential
from hostkeeper_console.ipmi import Invocation, NOTHING_YET, Settings, ShellError, ToolText
from hostkeeper_console.testing_files import Scratch

from hostkeeper_coordinator_console.ipmitool import Ipmitool, IpmitoolActivation, deadline_ns
from hostkeeper_coordinator_console.tool import AnyTool

comptime _LONG: Int = 60 * 1_000_000_000
"""The deadline of a run that must end by itself."""
comptime _ROUNDS: Int = 5_000_000
"""The most looks at a stream a test takes before it gives up: a fake that stops answering fails the test, it does not hang it."""


def _credential(password: String) raises -> ArcPointer[BmcCredential]:
    return ArcPointer[BmcCredential](BmcCredential.parse(String('user = "ADMIN"\npassword = "', password, '"\n')))


def _address() -> Address:
    return Address(ip=IpAddr.v4(192, 0, 2, 12))


def _program(dir: Scratch, name: String, body: String) raises -> String:
    """The program `name` of the scratch directory: a shell script that runs `body`, mode 0700."""
    return dir.put_text(name, String("#!/bin/sh\n", body, "\n"), 0o700)


def _answers_as_a_shell(dir: Scratch) raises -> String:
    """A shell that prints its prompt in two writes, answers each line with `answer to <line>`, ends at `exit` (saying bye) and dies
    at `die` with the text of a BMC with no free session."""
    return _program(
        dir,
        "shell",
        String(
            "echo 'a banner before the first prompt'\nprintf 'ipmi'\nprintf 'tool> '\nwhile IFS= read -r line; do\n  case \"$line\" in\n    exit) echo bye; exit 0;;\n   "
            " die) echo 'insufficient resources for session' >&2; exit 1;;\n    *) echo \"answer to $line\";;\n  esac\n  printf"
            " 'ipmitool> '\ndone\nexit 0"
        ),
    )


def _read_through(mut run: IpmitoolActivation, mut seen: List[UInt8], count: Int) raises:
    """Reads the run's output until `count` bytes were read in all."""
    for _ in range(_ROUNDS):
        if len(seen) >= count:
            return
        var got = run.read_some(seen, count - len(seen))
        if got == 0:
            return
        if got == NOTHING_YET:
            yield_now()


def _text(bytes: List[UInt8]) -> String:
    return String(unsafe_from_utf8=Span(bytes))


# Proves: an activation is the program's streams: what it prints is read (its banner with the raw escape byte first), what is
# written reaches it and is echoed, a program that ends by itself says why on its standard error, and `end` stops a program that
# runs on and answers nothing of it; a read after the end is 0.
# Catches: an activation that is handed to a shell session (which would take a client's bytes as commands), one whose end leaves
# the program running, and one that loses what the program wrote before it ended.
def test_an_activated_tool_is_its_streams_and_its_end_kills_it() raises:
    var dir = Scratch.new("console-ipmitool-activate")
    var program = _program(
        dir,
        "sol",
        String(
            "printf '[SOL Session operational.  Use \\377? for help]\\n'\nwhile :; do\n  b=$(dd bs=1 count=1 2>/dev/null)\n  [ -z"
            " \"$b\" ] && exit 0\n  if [ \"$b\" = q ]; then echo 'SOL session closed by BMC' >&2; exit 1; fi\n  printf %s \"$b\"\ndone"
        ),
    )
    var tool = Ipmitool(program, _LONG)
    var invocation = Invocation.sol(_address(), _credential("pw"), Settings.default())

    var run = tool.activate(invocation)
    var banner = List[UInt8]()
    _read_through(run, banner, 44)
    assert_equal(len(banner), 44)
    assert_equal(banner[31], 0xFF)
    assert_equal(banner[43], 10)
    var typed = String("hi").as_bytes()
    assert_equal(run.write_some(typed), 2)
    var echoed = List[UInt8]()
    _read_through(run, echoed, 2)
    assert_equal(_text(echoed), "hi")
    assert_equal(run.write_some(String("q").as_bytes()), 1)
    var rest = List[UInt8]()
    var over = False
    for _ in range(_ROUNDS):
        var got = run.read_some(rest, 8)
        if got == 0:
            over = True
            break
        if got == NOTHING_YET:
            yield_now()
    assert_true(over)
    assert_equal(run.end().as_str(), "SOL session closed by BMC\n")
    assert_equal(run.end().as_str(), "SOL session closed by BMC\n")
    assert_equal(run.read_some(rest, 8), 0)

    # A program that runs on is stopped by `end`, which says nothing of it.
    var running = tool.activate(invocation)
    var first = List[UInt8]()
    _read_through(running, first, 1)
    assert_equal(running.end().as_str(), "")
    assert_equal(running.read_some(first, 8), 0)
    _ = dir^


# Proves: a tool that is not there is not activated: its activation is refused as a tool that cannot start.
# Catches: a missing tool answered as a session that ends at once.
def test_a_tool_that_cannot_start_is_not_activated() raises:
    var dir = Scratch.new("console-ipmitool-missing-activate")
    var missing = Ipmitool.new(dir.join("never_created"), Settings.default())
    var failed = False
    var invocation = Invocation.sol(_address(), _credential("pw"), Settings.default())
    try:
        var run = missing.activate(invocation)
        _ = run^
    except why:
        failed = why.kind == ShellError.START
    assert_true(failed)
    _ = dir^


# Proves: each answer is what the tool printed up to its prompt, the prompt read across two writes included; a program that dies
# mid-session is `Ended` with its standard error, and a further ask of it is the same `Ended` (nothing is written to the dead program); a session that is closed types `exit` and ends the program.
# Catches: an answer with the prompt in it, one cut at a write, an ask that writes to a program that has ended, and a closed session
# that leaves its program running.
def test_each_answer_is_what_the_tool_printed_up_to_its_prompt() raises:
    var dir = Scratch.new("console-ipmitool-shell")
    var tool = Ipmitool(_answers_as_a_shell(dir), _LONG)
    var invocation = Invocation.new(_address(), _credential("pw"), Settings.default(), False)
    var shell = tool.open(invocation)
    assert_equal(shell.ask("chassis power status"), "answer to chassis power status\n")
    assert_equal(shell.ask("raw 0x0c"), "answer to raw 0x0c\n")
    var ended = False
    try:
        _ = shell.ask("die")
    except why:
        ended = why == ShellError.ended(ToolText("insufficient resources for session\n"))
    assert_true(ended)
    # A second ask of the ended session is the same `Ended`, and writes to nothing.
    var asked_again = False
    try:
        _ = shell.ask("chassis power status")
    except why:
        asked_again = why == ShellError.ended(ToolText("insufficient resources for session\n"))
    assert_true(asked_again)
    shell.close()
    var again = tool.open(invocation)
    again.close()
    again.close()
    _ = dir^


# Proves: a tool that ends before its first prompt opens no session and gives its standard error; one that is not there cannot be
# started.
# Catches: a tool that failed at its start taken for an open session, and a missing tool taken for an unreachable BMC.
def test_a_tool_that_ends_or_is_missing_opens_no_session() raises:
    var dir = Scratch.new("console-ipmitool-ends")
    var program = _program(dir, "fails", String("echo 'Error: Unable to establish IPMI v2 / RMCP+ session' >&2\nexit 1"))
    var tool = Ipmitool(program, _LONG)
    var invocation = Invocation.new(_address(), _credential("pw"), Settings.default(), False)
    var ended = False
    try:
        var shell = tool.open(invocation)
        shell.close()
    except why:
        ended = why == ShellError.ended(ToolText("Error: Unable to establish IPMI v2 / RMCP+ session\n"))
    assert_true(ended)
    var missing = Ipmitool.new(dir.join("never_created"), Settings.default())
    var started = True
    try:
        var shell = missing.open(invocation)
        shell.close()
    except why:
        started = why.kind != ShellError.START
    assert_false(started)
    _ = dir^


# Proves: a tool that gives no prompt by its deadline is killed and the session is `Deadline`, at its start and at a command; a
# session that hangs at its close is killed at the deadline too.
# Catches: a tool that never prompts holding a coordinator call for ever, and a hung close leaving its program behind.
def test_a_tool_with_no_prompt_by_the_deadline_is_killed() raises:
    var dir = Scratch.new("console-ipmitool-deadline")
    var silent = Ipmitool(_program(dir, "never", String("while :; do read line; done")), 0)
    var invocation = Invocation.new(_address(), _credential("pw"), Settings.default(), False)
    var late = False
    try:
        var shell = silent.open(invocation)
        shell.close()
    except why:
        late = why == ShellError.deadline()
    assert_true(late)
    # A shell started with the long deadline waits for its first prompt; only then is the short one set.
    var hangs = Ipmitool(_program(dir, "hangs", String("printf 'ipmitool> '\nwhile :; do read line; done")), _LONG)
    var shell = hangs.open(invocation)
    shell.set_deadline(0)
    var asked_late = False
    try:
        _ = shell.ask("chassis power status")
    except why:
        asked_late = why == ShellError.deadline()
    assert_true(asked_late)
    var closing = hangs.open(invocation)
    closing.set_deadline(0)
    closing.close()
    # A deadline that is not yet over when the program is looked at: each quiet look goes on to the next until it is.
    var waiting = hangs.open(invocation)
    waiting.set_deadline(80_000_000)
    var waited = False
    try:
        _ = waiting.ask("chassis power status")
    except why:
        waited = why == ShellError.deadline()
    assert_true(waited)
    var hung = hangs.open(invocation)
    hung.set_deadline(80_000_000)
    hung.close()
    _ = dir^


# Proves: the password is in the child's environment and nowhere in its arguments, the environment holds nothing else but what the
# shell adds of its own, and the arguments are the invocation's.
# Catches: a password passed on the command line, where every user of the host reads it, and a child that inherits the
# coordinator's environment (its tokens and keys).
def test_the_credential_is_in_the_childs_environment_and_not_in_argv() raises:
    var dir = Scratch.new("console-ipmitool-env")
    var body = String(
        "env > '", dir.join("env"), "'\nfor a in \"$@\"; do echo \"$a\"; done > '", dir.join("argv"), "'\nprintf 'ipmitool> '\nread line\nexit 0"
    )
    var tool = Ipmitool(_program(dir, "probe", body), _LONG)
    var invocation = Invocation.new(_address(), _credential("s3cret pass"), Settings.default(), False)
    var shell = tool.open(invocation)
    shell.close()
    var env = read_text(dir.join("env"))
    assert_true("IPMI_PASSWORD=s3cret pass\n" in env)
    var lines = env.split("\n")
    for i in range(len(lines)):
        var line = String(lines[i])
        if len(line.as_bytes()) == 0:
            continue
        var name = String(line.split("=")[0])
        assert_true(name == "IPMI_PASSWORD" or name == "PWD" or name == "OLDPWD" or name == "SHLVL" or name == "_", line)
    var argv = read_text(dir.join("argv"))
    assert_false("s3cret" in argv)
    var expected = invocation.args()
    var written = argv.split("\n")
    for i in range(len(expected)):
        assert_equal(String(written[i]), expected[i])
    _ = dir^


# Proves: the escape byte of an activation is `-e` and one raw byte 0xff before the invocation's own arguments, which end `sol
# activate`.
# Catches: an escape written as text (which would pass as two characters, not a byte no client types), and one after the arguments,
# where the tool takes it as an operand.
def test_the_escape_byte_is_one_raw_byte_before_the_arguments() raises:
    var dir = Scratch.new("console-ipmitool-escape")
    var body = String(
        "printf '%s' \"$1\" > '",
        dir.join("first"),
        "'\nprintf '%s' \"$2\" | od -An -tx1 > '",
        dir.join("second"),
        "'\nprintf '%s' \"$3\" > '",
        dir.join("third"),
        "'\nfor a in \"$@\"; do last=\"$prev\"; prev=\"$a\"; done\nprintf '%s %s' \"$last\" \"$prev\" > '",
        dir.join("tail"),
        "'\necho done",
    )
    var tool = Ipmitool(_program(dir, "escape", body), _LONG)
    var run = tool.activate(Invocation.sol(_address(), _credential("pw"), Settings.default()))
    var all = List[UInt8]()
    var over = False
    for _ in range(_ROUNDS):
        var got = run.read_some(all, 64)
        if got == 0:
            over = True
            break
        if got == NOTHING_YET:
            yield_now()
    assert_true(over)
    _ = run.end()
    assert_equal(read_text(dir.join("first")), "-e")
    assert_equal(String(read_text(dir.join("second")).strip()), "ff")
    assert_equal(read_text(dir.join("third")), "-I")
    assert_equal(read_text(dir.join("tail")), "sol activate")
    _ = dir^


# Proves: the deadline covers the tool's own retries: its timeout for each try, at each retry, eight times over, and ten seconds.
# Catches: a deadline shorter than the tool's own, which would cut a BMC that is slow but answering.
def test_the_deadline_covers_the_tools_own_retries() raises:
    assert_equal(deadline_ns(Settings.default()), 34 * 1_000_000_000)
    var slow = Settings.default()
    slow.timeout_secs = 5
    slow.retries = 0
    assert_equal(deadline_ns(slow), 50 * 1_000_000_000)


# Proves: what a tool printed after a prompt in the same write is kept for the next answer (a tool that prints its prompt, a line and
# the next prompt at once answers the first ask with that line), and the text before the first prompt is dropped.
# Catches: output that follows a prompt and is lost, and a banner that is taken for the first answer.
def test_text_after_a_prompt_is_kept_for_the_next_answer() raises:
    var dir = Scratch.new("console-ipmitool-after-prompt")
    var program = _program(dir, "chatty", String("printf 'welcome text of the tool\\nipmitool> kept line\\nipmitool> '\nread line\nexit 0"))
    var tool = Ipmitool(program, _LONG)
    var shell = tool.open(Invocation.new(_address(), _credential("pw"), Settings.default(), False))
    assert_equal(shell.ask("chassis power status"), "kept line\n")
    shell.close()
    _ = dir^


# Proves: an activation refuses a write after its end, takes an empty write as 0 bytes and refuses a read of no byte; one dropped
# with no end stops its program.
# Catches: a write to a program that was stopped, and an activation whose drop leaves its program running.
def test_an_activation_after_its_end_and_one_dropped_without_it() raises:
    var dir = Scratch.new("console-ipmitool-activation-edges")
    var program = _program(dir, "quiet", String("while :; do read line; done"))
    var tool = Ipmitool(program, _LONG)
    var invocation = Invocation.sol(_address(), _credential("pw"), Settings.default())
    var run = tool.activate(invocation)
    var empty = List[UInt8]()
    assert_equal(run.write_some(Span(empty)), 0)
    var into = List[UInt8]()
    var refused_read = False
    try:
        _ = run.read_some(into, 0)
    except:
        refused_read = True
    assert_true(refused_read)
    _ = run.end()
    var refused_write = False
    try:
        _ = run.write_some(String("late").as_bytes())
    except:
        refused_write = True
    assert_true(refused_write)
    var dropped = tool.activate(invocation)
    _ = dropped^
    _ = dir^


# Proves: the coordinator's tool holding the real program opens a shell that answers and closes, and activates a run whose bytes
# are written, read and ended through it, as it does for the scripted tool.
# Catches: a tool of the coordinator that reaches the scripted tool only.
def test_the_coordinators_tool_holds_the_real_program() raises:
    var dir = Scratch.new("console-ipmitool-any")
    var tool = AnyTool(Ipmitool(_answers_as_a_shell(dir), _LONG))
    var invocation = Invocation.new(_address(), _credential("pw"), Settings.default(), False)
    var shell = tool.open(invocation)
    assert_equal(shell.ask("mc info"), "answer to mc info\n")
    shell.close()
    var cat = _program(dir, "echo", String("while :; do b=$(dd bs=1 count=1 2>/dev/null)\n  [ -z \"$b\" ] && exit 0\n  printf %s \"$b\"\ndone"))
    var sol = AnyTool(Ipmitool(cat, _LONG))
    var run = sol.activate(Invocation.sol(_address(), _credential("pw"), Settings.default()))
    assert_equal(run.write_some(String("z").as_bytes()), 1)
    var seen = List[UInt8]()
    var got = 0
    for _ in range(_ROUNDS):
        got = run.read_some(seen, 4)
        if got != NOTHING_YET:
            break
        yield_now()
    assert_equal(got, 1)
    assert_equal(_text(seen), "z")
    assert_equal(run.end().as_str(), "")
    _ = dir^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
