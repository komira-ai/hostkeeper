# =============================================================================
# hello tests: the command line (port of the tests of examples/hello/src/cli.rs).
# =============================================================================
#
# What hello is asked to be: serve (on 9310, or `--port`, with or without
# `--fail-ready`), or run the update hook (after `update-hook`, or from a bare
# step word); and the command lines it refuses with exit status 2.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hello.cli import CallKind, is_step_word, parse


def _refusal(args: List[String]) raises -> String:
    """The text of the refusal of `args`, whose exit status must be 2."""
    try:
        _ = parse(args)
    except e:
        assert_equal(e.exit_status, 2)
        return e.text
    raise Error("the command line was taken")


def test_no_arguments_serve_on_9310() raises:
    var call = parse(List[String]())
    assert_true(call.kind == CallKind.SERVE)
    assert_equal(call.port, 9310)
    assert_false(call.fail_ready)


def test_port_and_fail_ready_are_read() raises:
    var call = parse(["--port", "8080", "--fail-ready"])
    assert_true(call.kind == CallKind.SERVE)
    assert_equal(call.port, 8080)
    assert_true(call.fail_ready)
    assert_equal(parse(["--port=65535"]).port, 65535)
    assert_equal(parse(["--port", "1"]).port, 1)


def test_update_hook_takes_the_rest_of_the_line() raises:
    var call = parse(["update-hook", "prepare", "/x", "--params", "/p", "--port", "1"])
    assert_true(call.kind == CallKind.HOOK)
    assert_equal(len(call.hook_args), 6)
    assert_equal(call.hook_args[0], "prepare")
    assert_equal(call.hook_args[5], "1")
    # Even what the hook will refuse: the hook writes its own report.
    var bare = parse(["update-hook"])
    assert_true(bare.kind == CallKind.HOOK)
    assert_equal(len(bare.hook_args), 0)


def test_a_step_word_first_runs_the_hook() raises:
    var words: List[String] = ["prepare", "cutover", "verify", "rollback", "cleanup", "uninstall"]
    for i in range(len(words)):
        assert_true(is_step_word(words[i]))
        var call = parse([words[i], "--params", "/p"])
        assert_true(call.kind == CallKind.HOOK)
        assert_equal(call.hook_args[0], words[i])
        assert_equal(len(call.hook_args), 3)
    assert_false(is_step_word("drain"))
    assert_false(is_step_word("serve"))


def test_a_port_out_of_range_is_refused() raises:
    assert_equal(
        _refusal(["--port", "0"]),
        "error: invalid value '0' for '--port <PORT>': a port is a number from 1 to 65535\n\n"
        "For more information, try '--help'.\n",
    )
    assert_true(_refusal(["--port", "65536"]).startswith("error: invalid value '65536'"))


def test_a_port_that_is_not_a_number_is_refused() raises:
    assert_true(_refusal(["--port", "-1"]).startswith("error: "))
    assert_true(_refusal(["--port", "80x"]).startswith("error: invalid value '80x'"))
    assert_true(_refusal(["--port"]).startswith("error: "))


def test_an_unknown_argument_is_refused() raises:
    assert_true(_refusal(["--fail-redy"]).startswith("error: unexpected argument '--fail-redy'"))
    assert_true(_refusal(["serve"]).startswith("error: "))


def test_the_version_is_printed_with_status_0() raises:
    try:
        _ = parse(["--version"])
    except e:
        assert_equal(e.exit_status, 0)
        assert_equal(e.text, "hello 0.1.0\n")
        return
    raise Error("--version did not stop the parse")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
