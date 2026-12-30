# =============================================================================
# test_tool_runner_locale.mojo -- the environment a program of the maintenance look runs in: `ProcessToolRunner.in_c_locale()`, and
# `FakeToolRunner`, which the tests of the look scripts its tools with.
# =============================================================================
#
# New in the Mojo port (the lead's ruling R2): the Rust runner gave every program an empty environment, so the parsers only ever saw
# English output. komira reads an empty environment as "inherit", so the runner every program of the look, the stage, the upgraders
# and the rebooters runs on sets `LC_ALL=C` and drops `LANGUAGE` from the daemon's own environment instead. A /bin/sh script
# in the scratch directory prints the two variables as the child sees them; the test process sets them first and puts back what it
# found, in the test and not after it. No test asserts how long anything took.
#
# Tests:
#   * test_the_c_locale_runner_sets_lc_all_and_drops_language -- the child of `in_c_locale()` sees `LC_ALL=C` and no `LANGUAGE`, whatever
#     the daemon's environment held. Catches a tool run in the host's language, whose output no parser reads.
#   * test_the_c_locale_runner_replaces_an_inherited_lc_all_once -- an inherited `LC_ALL` is replaced, not joined by a second one.
#     Catches a child whose `LC_ALL` is the inherited value because the first entry won.
#   * test_the_plain_runner_leaves_the_locale_variables_as_they_are -- `ProcessToolRunner()` passes both through. Catches a plain runner
#     that changed the environment of the programs that are not the look's.
#   * test_the_c_locale_runner_keeps_the_rest_of_the_environment -- another variable of the daemon reaches the child. Catches an
#     environment cut to the two variables.
#   * test_a_fake_runner_answers_in_order_then_steadily_and_keeps_its_calls -- queued answers, the steady answer, both failure kinds and
#     the list of calls (every method of `FakeToolRunner`), as a handle shared by its copies. Catches a fake whose copy has its own
#     script, or whose steady answer is used before the queue is empty.
#   * test_a_fake_runner_without_an_answer_fails_to_spawn -- no answer is the spawn failure `the fake has no answer`. Catches a fake
#     that returns an empty success for a call nobody scripted.
# =============================================================================

from std.os import getenv, setenv, unsetenv
from std.testing import TestSuite, assert_equal, assert_true

from runtime_paths import test_tmpdir

from hostkeeper_steps._sys import chmod, join, remove_tree, write_atomic
from hostkeeper_steps.fakes import scratch as make_scratch

from hostkeeper_daemon_maintenance.tool_runner import (
    FakeToolRunner,
    ProcessToolRunner,
    ToolCall,
    ToolFailure,
    ToolOutput,
)

comptime _SECS: UInt64 = 60
"""The deadline of a run that must end by itself."""

comptime _KEPT: String = "HOSTKEEPER_TEST_LOCALE_KEPT"
"""A variable of the daemon the child must still see."""


def _args() -> List[String]:
    return List[String]()


def _printer(name: String) raises -> String:
    """A script of the scratch directory `name` that prints `LC_ALL`, `LANGUAGE` and the kept variable as the child sees them."""
    var dir = make_scratch(test_tmpdir(), name)
    var body = (
        "#!/bin/sh\n"
        + 'echo "LC_ALL=${LC_ALL-unset}"\n'
        + 'echo "LANGUAGE=${LANGUAGE-unset}"\n'
        + 'echo "KEPT=${HOSTKEEPER_TEST_LOCALE_KEPT-unset}"\n'
        + "env | grep -c '^LC_ALL=' | sed 's/^/LC_ALL_ENTRIES=/'\n"
    )
    write_atomic(dir, "print", body.as_bytes())
    var path = join(dir, "print")
    chmod(path, 448)
    return path


def _put_back(name: String, before: String):
    if before == "":
        _ = unsetenv(name)
    else:
        _ = setenv(name, before, True)


def _lines_of(output: ToolOutput) -> List[String]:
    var lines = List[String]()
    for piece in output.stdout_text().split("\n"):
        var line = String(piece)
        if line.byte_length() > 0:
            lines.append(line^)
    return lines^


def _run_printed(runner: ProcessToolRunner, name: String, lc_all: String, language: String) raises -> List[String]:
    """What the child of `runner` prints when the daemon's environment holds `lc_all`, `language` and the kept variable."""
    var path = _printer(name)
    var before_lc = getenv("LC_ALL", "")
    var before_lang = getenv("LANGUAGE", "")
    var before_kept = getenv(_KEPT, "")
    _ = setenv("LC_ALL", lc_all, True)
    _ = setenv("LANGUAGE", language, True)
    _ = setenv(_KEPT, "kept", True)
    var failure = String()
    var out = ToolOutput(Optional[Int](), List[UInt8](), List[UInt8]())
    try:
        out = runner.run(path, _args(), _SECS)
    except f:
        failure = String(f)
    _put_back("LC_ALL", before_lc)
    _put_back("LANGUAGE", before_lang)
    _put_back(_KEPT, before_kept)
    assert_equal(failure, "")
    assert_equal(out.code.value(), 0)
    remove_tree(join(test_tmpdir(), name))
    return _lines_of(out)


# Proves the child of the C-locale runner sees LC_ALL=C and no LANGUAGE, though the daemon's environment held `de_DE.UTF-8` and
# `de:en`. Catches a tool run in the host's language, whose output no parser reads.
def test_the_c_locale_runner_sets_lc_all_and_drops_language() raises:
    var seen = _run_printed(ProcessToolRunner.in_c_locale(), "tool_runner_locale_c", "de_DE.UTF-8", "de:en")
    assert_equal(seen[0], "LC_ALL=C")
    assert_equal(seen[1], "LANGUAGE=unset")


# Proves an inherited LC_ALL is replaced and the child holds exactly one LC_ALL entry. Catches a runner that appends LC_ALL=C after the
# inherited entry and leaves the first to win.
def test_the_c_locale_runner_replaces_an_inherited_lc_all_once() raises:
    var seen = _run_printed(ProcessToolRunner.in_c_locale(), "tool_runner_locale_once", "fr_FR.UTF-8", "fr")
    assert_equal(seen[0], "LC_ALL=C")
    assert_equal(seen[3], "LC_ALL_ENTRIES=1")


# Proves the plain runner passes the daemon's LC_ALL and LANGUAGE through. Catches a plain runner whose environment was changed for
# the programs that are not the look's.
def test_the_plain_runner_leaves_the_locale_variables_as_they_are() raises:
    var seen = _run_printed(ProcessToolRunner(), "tool_runner_locale_plain", "de_DE.UTF-8", "de:en")
    assert_equal(seen[0], "LC_ALL=de_DE.UTF-8")
    assert_equal(seen[1], "LANGUAGE=de:en")


# Proves the C-locale runner keeps the rest of the daemon's environment: a variable the test set reaches the child. Catches an
# environment cut down to the two locale variables.
def test_the_c_locale_runner_keeps_the_rest_of_the_environment() raises:
    var seen = _run_printed(ProcessToolRunner.in_c_locale(), "tool_runner_locale_kept", "de_DE.UTF-8", "de")
    assert_equal(seen[2], "KEPT=kept")


# Proves the fake answers the queued answers in order, then the steady one, as a failure when told so, and that a copy shares the
# script and the calls. Catches a copy with a script of its own, and a steady answer used while the queue still holds one.
def test_a_fake_runner_answers_in_order_then_steadily_and_keeps_its_calls() raises:
    var fake = FakeToolRunner()
    var copy = fake.copy()
    fake.then(ToolOutput.success("first"))
    copy.then_failure(ToolFailure.timed_out())
    fake.always(ToolOutput.exit(7, "steady"))
    var list = List[String]()
    list.append("-a")
    assert_equal(copy.run("/bin/one", list, 5).stdout_text(), "first")
    var kind = -1
    try:
        _ = fake.run("/bin/two", _args(), 6)
    except f:
        kind = f.kind
    assert_equal(kind, ToolFailure.TIMED_OUT)
    var third = fake.run("/bin/three", _args(), 7)
    assert_equal(third.code.value(), 7)
    assert_equal(third.stderr_text(), "steady")
    fake.always_failure(ToolFailure.spawn("gone"))
    var why = String()
    try:
        _ = copy.run("/bin/four", _args(), 8)
    except f:
        why = f.why.copy()
    assert_equal(why, "gone")
    var calls = fake.calls()
    assert_equal(len(calls), 4)
    assert_true(calls[0] == ToolCall("/bin/one", list.copy(), 5))
    assert_equal(calls[1].program, "/bin/two")
    assert_equal(calls[3].deadline_secs, 8)


# Proves a call with no answer is the spawn failure `the fake has no answer`. Catches a fake that returns an empty success for a call
# nobody scripted, which would hide a parser given no input.
def test_a_fake_runner_without_an_answer_fails_to_spawn() raises:
    var kind = -1
    var why = String()
    try:
        _ = FakeToolRunner().run("/bin/none", _args(), 1)
    except f:
        kind = f.kind
        why = f.why.copy()
    assert_equal(kind, ToolFailure.SPAWN)
    assert_equal(why, "the fake has no answer")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
