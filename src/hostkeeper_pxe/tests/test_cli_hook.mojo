# =============================================================================
# test_cli_hook.mojo -- the verb `update-hook` through the command line: each step reaches its code, the boot step `reconcile`,
# the two maintenance words the hook refuses, and the staged release `prepare` is given.
# =============================================================================
#
# The port of crates/hostkeeper-pxe/src/cli_tests.rs (each_update_hook_step_reaches_its_step,
# update_hook_reconcile_reaches_the_boot_step, update_hook_drain_and_resume_are_refused_by_the_hook,
# prepare_must_be_given_the_params_staged_release).
#
# Where this differs from the Rust: the steps are `Step` values of komira's `hostkeeper_hook`, written by their `name`; the
# params file the first test removes at its end is left in the scratch directory, which the next run replaces.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_hook import Step
from hostkeeper_steps._sys import join, symlink

from hostkeeper_pxe.cli_kit import run_step
from hostkeeper_pxe.hook_kit import Setup, none, some, strings


def test_each_update_hook_step_reaches_its_step() raises:
    """Proves that each step reaches its code through `update-hook`: the step's name is on its refusal, `pxe <step>: <text>`;
    `prepare` takes the staged release first; a deferred step exits 75 with its report on standard output; a step that
    succeeds prints nothing. Catches a step wired to another step's code."""
    var setup = Setup.new("verbs")
    var missing = setup.path("missing.toml")
    var steps = List[Step]()
    var lines = List[List[String]]()
    steps.append(Step.PREPARE)
    lines.append(strings("update-hook", "prepare", "/staged", "--params", missing))
    steps.append(Step.CUTOVER)
    lines.append(strings("update-hook", "cutover", "--params", missing))
    steps.append(Step.VERIFY)
    lines.append(strings("update-hook", "verify", "--params", missing))
    steps.append(Step.ROLLBACK)
    lines.append(strings("update-hook", "rollback", "--params", missing))
    steps.append(Step.CLEANUP)
    lines.append(strings("update-hook", "cleanup", "--params", missing))
    steps.append(Step.UNINSTALL)
    lines.append(strings("update-hook", "uninstall", "--params", missing))
    for i in range(len(steps)):
        var ran = run_step(lines[i], setup.owner, List[Int]())
        assert_equal(ran.status, 1, String(" ").join(lines[i]))
        assert_true(ran.err.startswith(String("pxe ", steps[i].name(), ": ", missing, ": ")), ran.err)
        assert_true('"reason":"bad_params"' in ran.out, ran.out)
    var params = setup.params(none(), none(), "")
    var verify = strings("update-hook", "verify", "--params", params)
    var ok = run_step(verify, setup.owner, List[Int]())
    assert_equal(ok.status, 0, String(ok))
    assert_equal(ok.out, "")
    assert_equal(ok.err, "")
    var codes = List[Int]()
    codes.append(3)
    var deferred = run_step(verify, setup.owner, codes)
    assert_equal(deferred.status, 75)
    assert_equal(deferred.err, "pxe verify: pxe.service is not active\n")
    assert_equal(
        deferred.out,
        (
            '{"class":"environment","detail":"pxe.service is not active","promotion_pending":false,'
            '"reason":"not_active","retry_after_secs":2}\n'
        ),
    )


def test_update_hook_reconcile_reaches_the_boot_step() raises:
    """Proves that `update-hook reconcile --params <file>` reaches the boot step, which names itself on its refusal and does
    nothing when `current` already points at the target, and that any other arguments after `reconcile` exit 2 with one line
    and run nothing. Catches a manifest's `hook.boot` that the program refuses as an unknown step, so that no daemon start or
    force could ever run it."""
    var setup = Setup.new("verbs-reconcile")
    var missing = setup.path("missing.toml")
    var ran = run_step(strings("update-hook", "reconcile", "--params", missing), setup.owner, List[Int]())
    assert_equal(ran.status, 1)
    assert_true(ran.err.startswith(String("pxe reconcile: ", missing, ": ")), ran.err)
    assert_true('"reason":"bad_params"' in ran.out, ran.out)
    setup.versions(strings("1.2.3"))
    symlink("1.2.3", join(setup.boot, "current"))
    var params = setup.params(some("1.2.3"), none(), "")
    var done = run_step(strings("update-hook", "reconcile", "--params", params), setup.owner, List[Int]())
    assert_equal(done.status, 0, String(done))
    assert_equal(done.out, "")
    assert_equal(done.err, "")
    var lines = List[List[String]]()
    lines.append(strings("update-hook", "reconcile"))
    lines.append(strings("update-hook", "reconcile", "--params"))
    lines.append(strings("update-hook", "reconcile", "--params", "p", "q"))
    lines.append(strings("update-hook", "reconcile", "/staged", "--params", "p"))
    for line in lines:
        var refused = run_step(line, setup.owner, List[Int]())
        assert_equal(refused.status, 2, String(" ").join(line))
        assert_equal(refused.out, "")
        assert_equal(refused.err, "pxe update-hook: reconcile takes --params <file> and nothing else\n")


def test_update_hook_drain_and_resume_are_refused_by_the_hook() raises:
    """Proves that `update-hook drain` and `update-hook resume` parse and reach the hook, which refuses each with valid
    params: exit 1, `pxe <step>: <detail>` on standard error, and the report of class `environment` and reason
    `unsupported_step` on standard output; pxe's manifest names neither step, so the updater never runs them. Catches either
    word refused by the command line instead of the hook (exit 2), or taken for a step pxe has."""
    var setup = Setup.new("verbs-maintenance")
    setup.versions(strings("1.0.0", "1.2.3"))
    var params = setup.params(some("1.2.3"), none(), "")
    for step in ["drain", "resume"]:
        var ran = run_step(strings("update-hook", step, "--params", params), setup.owner, List[Int]())
        assert_equal(ran.status, 1, step)
        assert_equal(ran.err, String("pxe ", step, ": the pxe hook has no such step\n"), step)
        assert_true('"class":"environment"' in ran.out, ran.out)
        assert_true('"reason":"unsupported_step"' in ran.out, ran.out)
        assert_true(ran.out.endswith("\n") and ran.out.count("\n") == 1, ran.out)


def test_prepare_must_be_given_the_params_staged_release() raises:
    """Proves that `prepare`'s staged release must be the params' `updater.staged_release` byte for byte: one that differs,
    or a params file without the key, is refused as `bad_params` before anything is done, and the one that equals it goes on to
    the step (here to the settings, which are the owner's alone). Catches a prepare that runs from a directory the updater did
    not stage."""
    var setup = Setup.new("staged")
    var staged = "/var/lib/hostkeeper/packages/pxe/1.2.3"
    var named = setup.params(some("1.2.3"), none(), String('"updater.staged_release" = "', staged, '"\n'))
    var other = run_step(
        strings("update-hook", "prepare", "/var/lib/hostkeeper/packages/pxe/9.9.9", "--params", named),
        setup.owner,
        List[Int](),
    )
    assert_equal(other.status, 1)
    assert_equal(
        other.err,
        (
            "pxe prepare: prepare was given /var/lib/hostkeeper/packages/pxe/9.9.9, which is not the params'"
            " updater.staged_release\n"
        ),
    )
    assert_true('"reason":"bad_params"' in other.out, other.out)
    var bare = setup.params(some("1.2.3"), none(), "")
    var without = run_step(strings("update-hook", "prepare", staged, "--params", bare), setup.owner, List[Int]())
    assert_equal(without.status, 1)
    assert_true("which is not the params' updater.staged_release" in without.err, without.err)
    var named_again = setup.params(some("1.2.3"), none(), String('"updater.staged_release" = "', staged, '"\n'))
    var wrong_owner = run_step(
        strings("update-hook", "prepare", staged, "--params", named_again), setup.owner + 1, List[Int]()
    )
    assert_equal(wrong_owner.status, 1)
    assert_true(wrong_owner.err.startswith(String("pxe prepare: ", setup.settings, ": ")), wrong_owner.err)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
