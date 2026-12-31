# =============================================================================
# test_testing_builtin_helpers.mojo -- the readers of the built-in steps' rig (testing_builtin.mojo): the exit code and the last
# line of a step exit that has none, and the list of service-manager calls over every kind of event the shared log holds.
# =============================================================================
#
# Not a port of a Rust test: these helpers are the Mojo form of the Rust `Rig::calls` and the `StepExit` pattern matches of
# builtin_tests.rs, which the Rust suite runs through its own asserts. Each test here states what the helper answers for the
# input the built-in tests never give it.
# Not ported: none.
# =============================================================================

from std.testing import TestSuite, assert_equal

from hostkeeper_placed.fakes import Event, FsWrite, UnitCall
from hostkeeper_steps.launcher import StepExit

from hostkeeper_daemon.testing_builtin import BuiltinRig, code, last_line


# Proves `code` is the exit code when the step has one and -1 when it was killed (no code). Catches a helper that reads the
# value of an absent code.
def test_code_is_minus_one_for_an_exit_with_no_code() raises:
    var killed = StepExit(Optional[Int](), Optional[String](), List[String]())
    assert_equal(code(killed), -1)
    var exited = StepExit(Optional[Int](75), Optional[String](), List[String]())
    assert_equal(code(exited), 75)


# Proves `last_line` is the text of the last line, and the empty text when the step printed none. Catches a helper that reads the
# value of an absent line.
def test_last_line_is_empty_for_an_exit_with_none() raises:
    var silent = StepExit(Optional[Int](0), Optional[String](), List[String]())
    assert_equal(last_line(silent), String(""))
    var spoke = StepExit(Optional[Int](0), Optional[String]('{"ok":true}'), List[String]())
    assert_equal(last_line(spoke), String('{"ok":true}'))


# Proves `calls` lists the four kinds of unit call as `stop`, `start`, `ask` and `reload`, in the order they happened, and leaves
# out the file writes and the marks of the shared log. Catches a list that counts a write as a call, or names a reload as a unit.
def test_calls_lists_every_kind_of_unit_call_and_skips_the_other_events() raises:
    var rig = BuiltinRig.new("builtin-helper-calls")
    var log = rig.rig.placed_log.copy()
    log.push(Event.fs(FsWrite.write(String("/somewhere/unit"))))
    log.push(Event.unit(UnitCall.stop(String("a.service"))))
    log.mark(String("a mark of another fake"))
    log.push(Event.unit(UnitCall.start(String("b.service"))))
    log.push(Event.unit(UnitCall.is_active(String("c.service"))))
    log.push(Event.unit(UnitCall.daemon_reload()))
    var got = rig.calls()
    assert_equal(len(got), 4)
    assert_equal(got[0], String("stop a.service"))
    assert_equal(got[1], String("start b.service"))
    assert_equal(got[2], String("ask c.service"))
    assert_equal(got[3], String("reload"))
    assert_equal(rig.asks_of(String("c.service")), 1)
    rig.keep()


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
