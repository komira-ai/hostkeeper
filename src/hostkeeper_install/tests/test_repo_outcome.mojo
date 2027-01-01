# =============================================================================
# test_repo_outcome.mojo -- how a step of the repository installer fails: its reasons, their
# classes and outcomes, and the failure's text.
# =============================================================================
#
# The port of the last three tests of crates/hostkeeper-install/tests/apt_parse.rs:
# `every_reason_has_its_token_class_and_outcome`, `a_class_has_its_verdict_token` and
# `a_failure_displays_its_token_and_detail`, under the same names. They are the tests of
# `hostkeeper_install.repository_outcome` (the Rust `repository::outcome`, whose `Reason` has 21
# reasons), which is not `hostkeeper_install.outcome` (the `macos-pkg` installer's nine). The
# Rust test's `place` function, whose `match` has no arm to forget, is the check here that
# `Reason.all()` holds each reason once, by `==` and its place in the list.
#
# New in the Mojo port: the `From` of the other installer's failure (`Failure.from_pkg`) maps
# each of its nine reasons to the reason of the same token and keeps the detail, and reasons,
# classes and outcomes compare by value.
#
# No fixture file is read.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_install.outcome import Class as PkgClass, Failure as PkgFailure, Outcome as PkgOutcome, Reason as PkgReason
from hostkeeper_install.repository_outcome import Class, DRIFT_REPAIRED, Failure, Outcome, Reason


def _row(
    index: Int, reason: Reason, token: String, class_: Class, outcome: Outcome, all: List[Reason]
) raises:
    """The row `index` of the table of packages-repositories.md section 4.5 (and of 2.3, packages-native.md 10.2 and section 4.7's two of `macos-pkg`)."""
    assert_true(all[index] == reason, "ALL is in the table's order at " + String(index))
    assert_equal(reason.token(), token)
    assert_true(reason.class_of() == class_, token + ": class")
    assert_true(reason.outcome() == outcome, token + ": outcome")


# Proves `Reason.all()` holds every reason once, in token order, each token is unique and of
# `[a-z_]`, and each reason's class and outcome are those of section 4.5's table.
# Catches a reason added without a row, a token that is respelled (tokens are only ever added),
# a reason of the wrong class, and a retryable reason that is failed.
def test_every_reason_has_its_token_class_and_outcome() raises:
    var all = Reason.all()
    assert_equal(len(all), 21)
    _row(0, Reason.COORDINATOR_TOO_OLD, "coordinator_too_old", Class.ENVIRONMENT, Outcome.DEFERRED, all)
    _row(1, Reason.DEPENDENCY_CHANGES, "dependency_changes", Class.ENVIRONMENT, Outcome.FAILED, all)
    _row(2, Reason.DEPENDENCY_MISSING, "dependency_missing", Class.ENVIRONMENT, Outcome.FAILED, all)
    _row(3, Reason.DPKG_ERROR, "dpkg_error", Class.RELEASE, Outcome.FAILED, all)
    _row(4, Reason.DPKG_INTERRUPTED, "dpkg_interrupted", Class.ENVIRONMENT, Outcome.FAILED, all)
    _row(5, Reason.FETCH_FAILED, "fetch_failed", Class.ENVIRONMENT, Outcome.DEFERRED, all)
    _row(6, Reason.INSTALLER_ERROR, "installer_error", Class.RELEASE, Outcome.FAILED, all)
    _row(7, Reason.IO_ERROR, "io_error", Class.ENVIRONMENT, Outcome.FAILED, all)
    _row(8, Reason.MANIFEST_INVALID, "manifest_invalid", Class.RELEASE, Outcome.FAILED, all)
    _row(9, Reason.NOT_IN_REPOSITORY, "not_in_repository", Class.ENVIRONMENT, Outcome.DEFERRED, all)
    _row(10, Reason.ORDER_INVALID, "order_invalid", Class.RELEASE, Outcome.FAILED, all)
    _row(11, Reason.PACKAGE_CONFLICT, "package_conflict", Class.RELEASE, Outcome.FAILED, all)
    _row(12, Reason.PACKAGE_DIGEST_MISMATCH, "package_digest_mismatch", Class.RELEASE, Outcome.FAILED, all)
    _row(13, Reason.PACKAGE_MANAGER_BUSY, "package_manager_busy", Class.ENVIRONMENT, Outcome.DEFERRED, all)
    _row(14, Reason.PACKAGE_SCRIPTS, "package_scripts", Class.RELEASE, Outcome.FAILED, all)
    _row(15, Reason.PACKAGE_TOO_LARGE, "package_too_large", Class.RELEASE, Outcome.FAILED, all)
    _row(16, Reason.REPOSITORY_UNKNOWN, "repository_unknown", Class.ENVIRONMENT, Outcome.FAILED, all)
    _row(17, Reason.SIGNATURE, "signature", Class.ENVIRONMENT, Outcome.FAILED, all)
    _row(18, Reason.STORE_DIGEST_MISMATCH, "store_digest_mismatch", Class.ENVIRONMENT, Outcome.DEFERRED, all)
    _row(19, Reason.UNIT_NOT_LOADED, "unit_not_loaded", Class.ENVIRONMENT, Outcome.FAILED, all)
    _row(20, Reason.UNSAFE_DIRECTORY, "unsafe_directory", Class.ENVIRONMENT, Outcome.FAILED, all)
    for i in range(len(all)):
        var token = all[i].token()
        for b in token.as_bytes():
            assert_true((b >= UInt8(ord("a")) and b <= UInt8(ord("z"))) or b == UInt8(ord("_")), token)
        if i > 0:
            assert_true(all[i - 1].token() < token, "ALL is sorted by token, with no token twice")
        for j in range(i):
            assert_true(all[i] != all[j], token + " is listed once")


# Proves the class tokens are the verdict's spellings, and the drift token is `drift_repaired`.
# Catches a respelled token, which a report of an older daemon would no longer match.
def test_a_class_has_its_verdict_token() raises:
    assert_equal(Class.RELEASE.token(), "release")
    assert_equal(Class.ENVIRONMENT.token(), "environment")
    assert_equal(DRIFT_REPAIRED, "drift_repaired")


# Proves a failure shows its reason's token and its detail, and answers both separately.
# Catches a report whose text differs from the one the verdict carries.
def test_a_failure_displays_its_token_and_detail() raises:
    var failure = Failure(Reason.DPKG_ERROR, "apt-get install: E: broke")
    assert_true(failure.reason() == Reason.DPKG_ERROR)
    assert_equal(failure.detail(), "apt-get install: E: broke")
    assert_equal(String(failure), "dpkg_error: apt-get install: E: broke")
    assert_equal(String(Failure(Reason.SIGNATURE, String("x"))), "signature: x")


# New in the Mojo port. Proves the failure of the `macos-pkg` installer is this installer's with
# the reason of the same token, class and outcome and the same detail, for each of its nine reasons. Catches a reason
# mapped to another, which the daemon would then report with another class and outcome.
def test_a_pkg_failure_is_this_installers_with_the_same_token_and_detail() raises:
    for reason in PkgReason.all():
        var converted = Failure.from_pkg(PkgFailure(reason, "the detail of " + reason.token()))
        assert_equal(converted.reason().token(), reason.token())
        assert_equal(converted.detail(), "the detail of " + reason.token())
        assert_equal(
            converted.reason().class_of() == Class.RELEASE,
            reason.class_of() == PkgClass.RELEASE,
            reason.token() + ": class",
        )
        assert_equal(
            converted.reason().outcome() == Outcome.DEFERRED,
            reason.outcome() == PkgOutcome.DEFERRED,
            reason.token() + ": outcome",
        )


# New in the Mojo port. Proves two failures are equal exactly when their reason and detail are,
# and reasons, classes and outcomes differ when they are not the same. Catches an equality that
# compares only the reason or only the detail.
def test_failures_reasons_classes_and_outcomes_compare_by_value() raises:
    var a = Failure(Reason.IO_ERROR, "x")
    assert_true(a == Failure(Reason.IO_ERROR, "x"))
    assert_true(a != Failure(Reason.IO_ERROR, "y"))
    assert_true(a != Failure(Reason.SIGNATURE, "x"))
    assert_true(Reason.IO_ERROR != Reason.SIGNATURE)
    assert_false(Reason.IO_ERROR == Reason.SIGNATURE)
    assert_true(Class.RELEASE != Class.ENVIRONMENT)
    assert_true(Outcome.FAILED != Outcome.DEFERRED)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
