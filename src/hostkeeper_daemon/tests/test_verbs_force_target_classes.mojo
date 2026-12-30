# =============================================================================
# test_verbs_force_target_classes.mojo -- whom a force that failed before it changed anything blames: the class of a manifest's
# refusal, the class of a package error, and the verdict `failed_before` answers with.
# =============================================================================
#
# The port of the helpers `package_class`, `failed_before` and `force_reply` and of `Class` -> `manifest::Class` of
# crates/hostkeeper-daemon/src/verbs/force/mod.rs (lines 362-394). The Rust has no test of its own for them: they are reached
# through the force tests that fail a stage or a manifest (tests/force.rs), which the Mojo ports (test_force_a, test_force_b) run
# with a refusal of the environment; the tests here give each helper both classes, the half of them the force tests never
# reach (a refusal that blames the release).
#
# Deviations from the Rust: `manifest::Class` is the struct `ManifestClass` (an Int `kind`), compared by its `kind`.
# Not ported: none.
# =============================================================================

from std.testing import TestSuite, assert_equal

from hostkeeper_config.manifest import Class
from hostkeeper_hook import Class as HookClass, Outcome, Phase, Verdict

from hostkeeper_daemon.packages import PackageError, PackageRefusal
from hostkeeper_daemon.refusal import Refusal
from hostkeeper_daemon.reply import Reply
from hostkeeper_daemon.verbs_force_target import ManifestClass, failed_before, force_reply, package_class


def _failed(class_: HookClass, reason: String) -> Reply:
    """The reply of a force that failed before the commit, blamed on `class_`, with `reason`."""
    return Reply.finished(Verdict.failed(Phase.BEFORE_COMMIT, class_), Optional[String](reason.copy()), False)


# Proves the class of a manifest's refusal is carried over as it is: a refusal that blames the release is `RELEASE`, any other is
# `ENVIRONMENT`. Catches a class that is swapped, or one that is always the environment.
def test_the_class_of_a_manifest_refusal_names_whom_it_blames() raises:
    assert_equal(ManifestClass.of(Class.RELEASE).kind, ManifestClass.RELEASE)
    assert_equal(ManifestClass.of(Class.ENVIRONMENT).kind, ManifestClass.ENVIRONMENT)


# Proves a force that failed before anything changed is `Failed` before the commit, blamed on the release when the class says so
# and on the environment otherwise, with the reason given. Catches a failed force that always blames the host.
def test_a_force_that_failed_before_anything_changed_blames_the_class_it_is_given() raises:
    assert_equal(
        failed_before(ManifestClass(ManifestClass.RELEASE), "bad_manifest"), _failed(HookClass.RELEASE, "bad_manifest")
    )
    assert_equal(
        failed_before(ManifestClass(ManifestClass.ENVIRONMENT), "no_space"), _failed(HookClass.ENVIRONMENT, "no_space")
    )


# Proves the class of a package error follows the class the error carries: a package the store has not, or whose bytes are not
# the digest, blames the release; a full disk and any other failure blame the host; a refusal of the real store carries its own
# class, either one. Catches a package error blamed on the wrong side.
def test_a_package_error_is_blamed_on_the_class_it_carries() raises:
    assert_equal(package_class(PackageError.not_found("no such package")).kind, ManifestClass.RELEASE)
    assert_equal(package_class(PackageError.digest_mismatch("other bytes")).kind, ManifestClass.RELEASE)
    assert_equal(package_class(PackageError.no_space("disk full")).kind, ManifestClass.ENVIRONMENT)
    assert_equal(package_class(PackageError.other("network")).kind, ManifestClass.ENVIRONMENT)
    var bad = PackageRefusal(Refusal.DIGEST_MISMATCH, Outcome.FAILURE, HookClass.RELEASE, "bad package")
    assert_equal(package_class(PackageError.refused(bad^)).kind, ManifestClass.RELEASE)
    var busy = PackageRefusal(Refusal.PACKAGE_FAILED, Outcome.DEFERRED, HookClass.ENVIRONMENT, "host busy")
    assert_equal(package_class(PackageError.refused(busy^)).kind, ManifestClass.ENVIRONMENT)


# Proves a stage that ended in a refusal or an interruption is a force `Failed` before the commit with the refusal's token, blamed on
# the environment, and any other answer is left as it is. Catches a refusal of the stage that reaches the coordinator as a refusal
# of the order.
def test_a_refused_stage_is_a_force_failed_before_the_commit() raises:
    assert_equal(
        force_reply(Reply.refused(Refusal.NO_SPACE, "disk full")), _failed(HookClass.ENVIRONMENT, Refusal.NO_SPACE.token())
    )
    assert_equal(
        force_reply(Reply.interrupted(Refusal.PACKAGE_FAILED, "cut")),
        _failed(HookClass.ENVIRONMENT, Refusal.PACKAGE_FAILED.token()),
    )
    var done = Reply.finished(Verdict.succeeded(False), Optional[String](), False)
    assert_equal(force_reply(done), Reply.finished(Verdict.succeeded(False), Optional[String](), False))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
