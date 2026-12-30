# =============================================================================
# test_keyed_tool_runner.mojo -- the tool fakes of the tests of the look (`testing_tool`): `KeyedToolRunner`, `RecordedWaits`,
# `BoundedWaits` and the makers `args`, `success` and `exited`.
# =============================================================================
#
# New in the Mojo port. The fakes are test support that counts toward the package's coverage, and every test of the look leans on what
# they say, so each rule is pinned here: the Rust `FakeLaunchctl` they port (crates/hostkeeper-launchd/src/fake.rs) answers by argument
# list in order, and a fake that answered the wrong key would make a test pass for the wrong reason.
#
# Tests:
#   * test_answers_are_kept_per_program_and_exact_argument_list -- the same arguments of two programs, and two argument lists of one
#     program, each have their own answers; an argument list not scripted has none. Catches a key on the program alone or on a prefix
#     of the arguments.
#   * test_the_answers_of_a_key_come_in_order_then_the_steady_one -- queued answers first in first out, then the steady answer for
#     every call after; a later steady answer replaces the first. Catches a steady answer used while the queue still holds one.
#   * test_failures_are_answered_as_queued_and_as_steady -- `then_failure` and `always_failure`. Catches a failure answered as output.
#   * test_a_call_with_no_answer_fails_to_spawn -- the failure `the fake has no answer`, and the call is still recorded. Catches a fake
#     that answers an empty success.
#   * test_calls_are_kept_in_order_with_their_deadline_and_by_program -- `calls` has every call in order, `calls_of` those of one program.
#     Catches a lost deadline or a list that is not in call order.
#   * test_copies_of_a_runner_share_its_script_and_its_calls -- an answer scripted through a copy is used through another, and the calls
#     are seen from both. Catches a copy with a script of its own.
#   * test_recorded_waits_record_in_order_and_never_sleep -- the seconds asked, in order, shared by copies. Catches a record that is
#     lost with its copy.
#   * test_bounded_waits_hold_the_bound_and_one_record -- the lock's bound is the one given and its waiter is the record handed back.
#     Catches a waiter that is not the record the test reads.
#   * test_the_makers_make_what_they_say -- `args` in order (also none), `success` exit 0 with the text, `exited` the code and both
#     streams. Catches an `exited` that swaps the streams.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_daemon_maintenance.testing_tool import BoundedWaits, KeyedToolRunner, RecordedWaits, args, exited, success
from hostkeeper_daemon_maintenance.tool_runner import ToolCall, ToolFailure, ToolOutput


def _out(tool: KeyedToolRunner, program: String, call: List[String]) raises -> String:
    """The standard output of a call that was answered, or why it was not."""
    try:
        return tool.run(program, call, 5).stdout_text()
    except f:
        return "failed:" + String(f)


# Proves the answers are kept per program and exact argument list: the same arguments of two programs, and two lists of one program,
# each have their own; a list not scripted has none. Catches a key on the program alone or on a prefix of the arguments.
def test_answers_are_kept_per_program_and_exact_argument_list() raises:
    var tool = KeyedToolRunner()
    tool.then("/bin/a", args("x"), success("a-x"))
    tool.then("/bin/b", args("x"), success("b-x"))
    tool.then("/bin/a", args("x", "y"), success("a-x-y"))
    tool.then("/bin/a", args(), success("a-none"))
    assert_equal(_out(tool, "/bin/b", args("x")), "b-x")
    assert_equal(_out(tool, "/bin/a", args("x", "y")), "a-x-y")
    assert_equal(_out(tool, "/bin/a", args()), "a-none")
    assert_equal(_out(tool, "/bin/a", args("x")), "a-x")
    assert_equal(_out(tool, "/bin/a", args("y")), "failed:the fake has no answer")
    assert_equal(_out(tool, "/bin/c", args("x")), "failed:the fake has no answer")


# Proves the answers of a key come first in first out and then the steady one, and a later steady answer replaces the first. Catches a
# steady answer used while the queue still holds one.
def test_the_answers_of_a_key_come_in_order_then_the_steady_one() raises:
    var tool = KeyedToolRunner()
    var call = args("u")
    tool.always("/bin/a", call, success("steady-1"))
    tool.then("/bin/a", call, success("one"))
    tool.then("/bin/a", call, success("two"))
    assert_equal(_out(tool, "/bin/a", call), "one")
    assert_equal(_out(tool, "/bin/a", call), "two")
    assert_equal(_out(tool, "/bin/a", call), "steady-1")
    assert_equal(_out(tool, "/bin/a", call), "steady-1")
    tool.always("/bin/a", call, success("steady-2"))
    assert_equal(_out(tool, "/bin/a", call), "steady-2")


# Proves a queued failure and a steady failure are raised as failures, in their place in the order, and the failure kinds are kept.
# Catches a failure answered as output.
def test_failures_are_answered_as_queued_and_as_steady() raises:
    var tool = KeyedToolRunner()
    var call = args("u")
    tool.then_failure("/bin/a", call, ToolFailure.timed_out())
    tool.then("/bin/a", call, success("fine"))
    tool.always_failure("/bin/a", call, ToolFailure.spawn("gone"))
    var kind = -1
    try:
        _ = tool.run("/bin/a", call, 5)
    except f:
        kind = f.kind
    assert_equal(kind, ToolFailure.TIMED_OUT)
    assert_equal(_out(tool, "/bin/a", call), "fine")
    var why = String()
    try:
        _ = tool.run("/bin/a", call, 5)
    except f:
        why = f.why.copy()
    assert_equal(why, "gone")


# Proves a call with no answer is the spawn failure `the fake has no answer` and is still recorded. Catches a fake that answers an
# empty success.
def test_a_call_with_no_answer_fails_to_spawn() raises:
    var tool = KeyedToolRunner()
    var kind = -1
    var why = String()
    try:
        _ = tool.run("/bin/none", args("z"), 9)
    except f:
        kind = f.kind
        why = f.why.copy()
    assert_equal(kind, ToolFailure.SPAWN)
    assert_equal(why, "the fake has no answer")
    assert_equal(len(tool.calls()), 1)


# Proves `calls` holds every call in order with its program, arguments and deadline, and `calls_of` those of one program. Catches a
# lost deadline or a list that is not in call order.
def test_calls_are_kept_in_order_with_their_deadline_and_by_program() raises:
    var tool = KeyedToolRunner()
    tool.always("/bin/a", args("1"), success(""))
    tool.always("/bin/b", args("2"), success(""))
    _ = _out(tool, "/bin/b", args("2"))
    _ = tool.run("/bin/a", args("1"), 11)
    _ = tool.run("/bin/b", args("2"), 12)
    var calls = tool.calls()
    assert_equal(len(calls), 3)
    assert_true(calls[0] == ToolCall("/bin/b", args("2"), 5))
    assert_true(calls[1] == ToolCall("/bin/a", args("1"), 11))
    assert_true(calls[2] == ToolCall("/bin/b", args("2"), 12))
    var of_b = tool.calls_of("/bin/b")
    assert_equal(len(of_b), 2)
    assert_equal(of_b[1].deadline_secs, 12)
    assert_equal(len(tool.calls_of("/bin/a")), 1)
    assert_equal(len(tool.calls_of("/bin/none")), 0)


# Proves a copy of a runner shares its script and its calls. Catches a copy with a script of its own.
def test_copies_of_a_runner_share_its_script_and_its_calls() raises:
    var tool = KeyedToolRunner()
    var copy = tool.copy()
    copy.then("/bin/a", args("x"), success("scripted by the copy"))
    assert_equal(_out(tool, "/bin/a", args("x")), "scripted by the copy")
    assert_equal(len(copy.calls()), 1)
    assert_equal(len(tool.calls()), 1)


# Proves the waits recorded are the seconds asked for, in order, and a copy shares the record. Catches a record lost with its copy.
def test_recorded_waits_record_in_order_and_never_sleep() raises:
    var waits = RecordedWaits()
    var copy = waits.copy()
    assert_equal(len(waits.waits()), 0)
    waits.wait(2)
    copy.wait(1)
    waits.wait(0)
    var seen = copy.waits()
    assert_equal(len(seen), 3)
    assert_equal(seen[0], 2)
    assert_equal(seen[1], 1)
    assert_equal(seen[2], 0)


# Proves the bounded waits hold the bound given and the record the lock waits through. Catches a waiter that is not the record the
# test reads.
def test_bounded_waits_hold_the_bound_and_one_record() raises:
    var bounded = BoundedWaits(5)
    assert_equal(bounded.lock.bound_secs, 5)
    bounded.lock.waiter.wait(3)
    var seen = bounded.waits.waits()
    assert_equal(len(seen), 1)
    assert_equal(seen[0], 3)


# Proves `args` keeps the words in order (and may be empty), `success` is exit 0 with the text, and `exited` has the code and the two
# streams each in its own. Catches an `exited` that swaps the streams.
def test_the_makers_make_what_they_say() raises:
    var words = args("a", "b", "c")
    assert_equal(len(words), 3)
    assert_equal(words[0], "a")
    assert_equal(words[2], "c")
    assert_equal(len(args()), 0)
    var ok = success("text")
    assert_equal(ok.code.value(), 0)
    assert_equal(ok.stdout_text(), "text")
    assert_equal(ok.stderr_text(), "")
    var bad = exited(100, "out", "err")
    assert_equal(bad.code.value(), 100)
    assert_equal(bad.stdout_text(), "out")
    assert_equal(bad.stderr_text(), "err")
    assert_false(Bool(ToolOutput.signaled().code))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
