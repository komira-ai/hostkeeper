# =============================================================================
# test_testing_cli_misuse.mojo -- what the command-line helpers of the tests (`refused`, `arguments_in`) answer when a test gives
# them the wrong input.
# =============================================================================
#
# The port of nothing in the Rust: these are the Mojo harness's own failure paths (`testing_cli.mojo`, the helpers of the Rust tests'
# `expect_err` and of serves_nothing.rs' `package_arguments`). A harness that fails silently would let a test pass over a command
# line that parsed or a unit that has no `ExecStart=`; each test here misuses the helper and asserts the text it fails with.
#
# Not ported: nothing.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_steps._sys import join, mkdir_p

from hostkeeper_daemon.testing_cli import arguments_in, refused
from hostkeeper_daemon_health.testing_scratch import Scratch


def _put(path: String, text: String) raises:
    """Writes the file `path` with `text`."""
    with open(path, "w") as f:
        f.write(text)


def _words(*items: String) -> List[String]:
    """The words, as a list."""
    var out = List[String]()
    for i in range(len(items)):
        out.append(items[i].copy())
    return out^


# Proves `refused` fails a test that gives it a command line that parses, with the text "the command line is not a usage error", and
# gives back the usage error of one that does not parse (a command no one knows). Catches a helper that passes over a line that was
# accepted, so a test of a refusal proves nothing.
def test_a_command_line_that_parses_is_not_refused() raises:
    var failed = Optional[String]()
    try:
        _ = refused(_words("daemon"))
    except e:
        failed = Optional[String](String(e))
    assert_true(Bool(failed), "the helper fails")
    assert_equal(failed.value(), "the command line is not a usage error")
    var error = refused(_words("no-such-command"))
    assert_true(String(error).startswith("error: "), String(error))


# Proves `arguments_in` reads the words of the `ExecStart=` line after the program (and after `daemon` when it is the next word),
# and fails with the unit's path when the unit has no such line. Catches a unit with no `ExecStart=` that reads as a unit with no
# arguments, so a test that checks the unit's flags would check none.
def test_a_unit_with_no_exec_start_is_an_error_and_one_with_it_gives_its_words() raises:
    var scratch = Scratch.new("testing_cli_units")
    var dir = scratch.join("units")
    mkdir_p(dir)
    var with_daemon = join(dir, "a.service")
    _put(with_daemon, "[Service]\nExecStart=/usr/bin/hostkeeper daemon --keep 3\n")
    assert_equal(arguments_in(with_daemon), _words("--keep", "3"))
    var bare = join(dir, "b.service")
    _put(bare, "[Service]\nExecStart=/usr/bin/hostkeeper --keep 3\n")
    assert_equal(arguments_in(bare), _words("--keep", "3"))
    var none = join(dir, "c.service")
    _put(none, "[Service]\nRestart=always\n")
    var failed = Optional[String]()
    try:
        _ = arguments_in(none)
    except e:
        failed = Optional[String](String(e))
    assert_true(Bool(failed), "no ExecStart=")
    assert_equal(failed.value(), none + " has no ExecStart=")
    _ = scratch^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
