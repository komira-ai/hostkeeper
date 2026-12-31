# =============================================================================
# test_hook_args.mojo -- the hook's command line: `update-hook <step> [<staged release>] --params <file>`.
# =============================================================================
#
# New in the Mojo port: the Rust hook reads its command line with clap (`Invocation`, in the hook's own crate's `cli`), and
# komira has no parser for it, so hook_args.mojo reads it by hand. These tests hold what that parser does: the eight words of
# the steps, the staged release only for `prepare`, `--params` once and with a file, and the words of each refusal.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_hook import Step

from hostkeeper_pxe.hook_args import ArgsError, parse_invocation, step_named
from hostkeeper_pxe.hook_kit import strings


def _refused(args: List[String]) raises -> ArgsError:
    try:
        _ = parse_invocation(args)
    except e:
        return e.copy()
    raise Error("the arguments were taken: " + String(" ").join(args))


def test_every_step_word_names_its_step() raises:
    """Proves the eight words name their steps, exactly, and a word that is not one (or one in another case) is refused naming
    it. Catches a hook that takes the five steps komira's `Step.parse` knows and refuses `uninstall`, `drain` or `resume`."""
    var words = strings("prepare", "cutover", "verify", "rollback", "cleanup", "uninstall", "drain", "resume")
    var steps = List[Step]()
    steps.append(Step.PREPARE)
    steps.append(Step.CUTOVER)
    steps.append(Step.VERIFY)
    steps.append(Step.ROLLBACK)
    steps.append(Step.CLEANUP)
    steps.append(Step.UNINSTALL)
    steps.append(Step.DRAIN)
    steps.append(Step.RESUME)
    for i in range(len(words)):
        assert_true(step_named(words[i]) == steps[i], words[i])
    for word in strings("Prepare", "reconcile", "", "prepare "):
        var error = ArgsError(0, String())
        try:
            _ = step_named(word)
        except e:
            error = e.copy()
        assert_equal(String(error), "unknown step " + '"' + word + '"')


def test_a_command_line_is_read_into_its_step_artifact_and_params() raises:
    """Proves `prepare` takes the staged release directory and `--params <file>` in either order, the other steps take
    `--params` alone or nothing, and the file may be left out. Catches a parser that takes the staged directory for another
    step, or the params file for the staged directory."""
    var one = parse_invocation(strings("prepare", "/staged", "--params", "/p.toml"))
    assert_true(one.step == Step.PREPARE)
    assert_equal(one.artifact.value(), "/staged")
    assert_equal(one.params.value(), "/p.toml")
    var two = parse_invocation(strings("prepare", "--params", "/p.toml", "/staged"))
    assert_equal(two.artifact.value(), "/staged")
    assert_equal(two.params.value(), "/p.toml")
    var three = parse_invocation(strings("verify", "--params", "/p.toml"))
    assert_true(three.step == Step.VERIFY)
    assert_false(Bool(three.artifact))
    var four = parse_invocation(strings("uninstall"))
    assert_true(four.step == Step.UNINSTALL)
    assert_false(Bool(four.params))


def test_each_refused_command_line_says_why() raises:
    """Proves the empty command line, `prepare` without its directory, a second positional, a positional for another step,
    `--params` without a file and twice are refused, each in the words of the Rust. Catches a refusal that names the wrong
    argument."""
    assert_equal(String(_refused(List[String]())), "no step given")
    assert_equal(String(_refused(strings("prepare", "--params", "/p"))), "prepare needs the staged release directory")
    assert_equal(String(_refused(strings("prepare", "/a", "/b"))), 'unexpected argument "/b"')
    assert_equal(String(_refused(strings("verify", "/a"))), 'unexpected argument "/a"')
    assert_equal(String(_refused(strings("verify", "--params"))), "--params needs a file")
    assert_equal(String(_refused(strings("verify", "--params", "/a", "--params", "/b"))), "--params given twice")
    assert_equal(String(_refused(strings("bogus"))), 'unknown step "bogus"')
    assert_true(_refused(strings("verify", "--params", "/a", "--params")) == ArgsError(ArgsError.MISSING_PARAMS_FILE, ""))
    assert_true(_refused(strings("verify", "--other")) != ArgsError(ArgsError.UNEXPECTED, ""))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
