# =============================================================================
# test_scripted.mojo -- the scripted double itself: what it answers and records (scripted.mojo).
# =============================================================================
#
# Ports (crates/hostkeeper-console/src/scripted_tests.rs): a_held_session_opens_only_when_released.
#
# Differences from the Rust: the Rust test opens the held session on a thread and waits for `entered` on a channel. The double
# here is single-threaded, so the test releases the session before it opens it: the open then sets `entered` and returns at once;
# a held open on a thread of its own is the coordinator's test (its console package), which imports this module.
# =============================================================================

from std.memory import ArcPointer
from std.os import abort
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config.ip import IpAddr

from hostkeeper_console.address import Address
from hostkeeper_console.credential import BmcCredential
from hostkeeper_console.ipmi import Invocation, NOTHING_YET, Settings, ShellError, ToolText
from hostkeeper_console.scripted import Answer, Scripted, Seen, one, two


def _credential() -> ArcPointer[BmcCredential]:
    try:
        return ArcPointer[BmcCredential](BmcCredential.parse(String('user = "u"\npassword = "p"\n')))
    except e:
        abort(String(e))


def _bytes(count: Int) -> List[UInt8]:
    var out = List[UInt8]()
    for i in range(count):
        out.append(UInt8(i + 1))
    return out^


def _invocation() -> Invocation:
    var credential = _credential()
    return Invocation.new(Address(ip=IpAddr.v4(192, 0, 2, 1)), credential, Settings.default(), False)


def _refusal(tool: Scripted) -> ShellError:
    try:
        var shell = tool.open(_invocation())
        _ = shell^
    except e:
        return e^
    return ShellError.deadline()


# Proves: a held session's open reports that it began and waits for its release; its commands are answered in turn and recorded
# with the open and the close, and an open with nothing scripted is a tool that cannot start.
# Catches: a double that lets a held open through, which would make the coordinator's test of commands to one BMC pass whether or
# not they wait for each other.
def test_a_held_session_opens_only_when_released() raises:
    var tool = Scripted()
    var held = tool.held_session(one("first\n"))
    assert_false(held.entered())
    held.release()
    assert_true(held.released())
    var shell = tool.open(_invocation())
    assert_true(held.entered())
    assert_equal(shell.ask("one"), "first\n")
    shell.close()
    shell.close()
    var seen = tool.seen()
    assert_equal(len(seen), 3)
    assert_true(seen[1] == Seen.ask("one"))
    assert_true(seen[2] == Seen.closed())
    assert_equal(String(seen[2]), "Closed")
    assert_equal(String(seen[1]), "Ask(one)")
    assert_true(_refusal(tool) == ShellError.start())


# Proves: a session's commands are answered in turn, an error among them ends the program at that command, and past the script
# the program ends with nothing on its standard error; a session dropped without `close` is recorded as closed.
# Catches: a double that repeats an answer, or one that lets a dropped session go unrecorded, so that the tests of the BMC calls
# could not tell a session left open.
def test_answers_come_in_turn_and_a_dropped_session_is_closed() raises:
    var tool = Scripted()
    var script = List[Answer]()
    script.append(Answer.said(String("a")))
    script.append(Answer.error_of(ShellError.deadline()))
    tool.session_with(script^)
    tool.session(two("b", "c"))
    assert_equal(tool.unused(), 2)
    var first = tool.open(_invocation())
    assert_equal(first.ask("1"), "a")
    var failed = False
    try:
        _ = first.ask("2")
    except e:
        failed = e == ShellError.deadline()
    assert_true(failed)
    first.close()
    var second = tool.open(_invocation())
    assert_equal(second.ask("3"), "b")
    assert_equal(second.ask("4"), "c")
    var ended = False
    try:
        _ = second.ask("5")
    except e:
        ended = e == ShellError.ended(ToolText(String()))
    assert_true(ended)
    _ = second^
    var seen = tool.seen()
    assert_true(seen[len(seen) - 1] == Seen.closed())
    assert_equal(tool.unused(), 0)


# Proves: an open records the arguments, the escape and the password it was given, before it is answered, a refused one included;
# a session refused with a reason gives that reason, and one that ends at its start gives the tool's text.
# Catches: a refusal that leaves no record, so that a test could not tell whether the call reached the tool.
def test_opens_are_recorded_and_refusals_are_given() raises:
    var tool = Scripted()
    tool.refuse(ShellError.deadline())
    tool.end_at_start("boom\n")
    assert_true(_refusal(tool) == ShellError.deadline())
    assert_true(_refusal(tool) == ShellError.ended(ToolText(String("boom\n"))))
    var seen = tool.seen()
    assert_equal(len(seen), 2)
    assert_equal(seen[0].kind, Seen.OPEN)
    assert_equal(seen[0].password, "p")
    assert_false(Bool(seen[0].escape))
    assert_equal(seen[0].args[len(seen[0].args) - 1], "shell")
    assert_true(seen[0] == seen[1])
    assert_true(seen[0] != Seen.closed())
    assert_equal(String(seen[0]), "Open { args: 16 args, escape: None }")


# Proves: the double's clones share what was scripted and seen, and the activation of a scripted serial port is refused as a tool
# that cannot start when what was scripted is a shell (and a shell when it is an activation).
# Catches: a double whose clone keeps its own script, which would hide the calls of the tool the coordinator holds.
def test_a_clone_shares_its_scripts_and_a_script_of_the_other_kind_is_refused() raises:
    var tool = Scripted()
    var copy = tool.copy()
    tool.session(one("x"))
    assert_equal(copy.unused(), 1)
    var refused = False
    try:
        _ = copy.activate(_invocation())
    except e:
        refused = e == ShellError.start()
    assert_true(refused)
    assert_equal(len(tool.seen()), 1)
    var host = tool.sol_session(List[String]())
    var shell = tool.open(_invocation())
    _ = shell^
    var streams = tool.activate(_invocation())
    var got = List[UInt8]()
    assert_equal(streams.read_some(got, 8), NOTHING_YET)
    assert_true(Bool(host.say(_bytes(3))))
    assert_equal(streams.read_some(got, 8), 3)
    assert_false(host.say(_bytes(1)) and host.say(_bytes(1)))


# Proves: the host's end of a scripted port refuses what the tool cannot take: a write when the queue holds its capacity is taken
# as 0 bytes until the test takes one, a read for no bytes is an error, a port with nothing typed gives nothing, and a script of
# an activation is no shell.
# Catches: a double that grows without bound behind a client that types faster than the test reads, and one that hands a shell to
# an activation's script.
def test_the_scripted_port_is_bounded_and_of_its_own_kind() raises:
    var tool = Scripted()
    var first = tool.sol_session(List[String]())
    _ = first^
    var checks = tool.open(_invocation())
    _ = checks^
    var refused = False
    try:
        var shell = tool.open(_invocation())
        _ = shell^
    except e:
        refused = e == ShellError.start()
    assert_true(refused)
    var host = tool.sol_session(List[String]())
    var again = tool.open(_invocation())
    _ = again^
    var streams = tool.activate(_invocation())
    assert_false(Bool(host.take_typed()))
    assert_equal(streams.write_some(_bytes(2)), 2)
    assert_equal(streams.write_some(_bytes(2)), 0)
    assert_equal(host.typed_count(), 1)
    var taken = host.take_typed()
    assert_true(Bool(taken) and len(taken.value()) == 2)
    assert_equal(streams.write_some(_bytes(1)), 1)
    var got = List[UInt8]()
    var invalid = False
    try:
        _ = streams.read_some(got, 0)
    except e:
        invalid = True
    assert_true(invalid)
    host.close_typed()
    var closed = False
    try:
        _ = streams.write_some(_bytes(1))
    except e:
        closed = True
    assert_true(closed)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
