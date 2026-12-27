# =============================================================================
# test_outcome.mojo -- the reasons an installer step fails with, their classes
# and outcomes, and the failure's text.
# =============================================================================
#
# The port of crates/hostkeeper-install/src/outcome_tests.rs (all five tests, under
# the same names). `Reason.all()` is the Rust `Reason::ALL`; `class_of` is the Rust
# `class` (a method named `class` is not a good name in Mojo).
#
# New in the Mojo port: the three classes and two outcomes are values whose equality
# is asserted, `Failure` is equal to another of the same reason and detail, and a
# reason is never equal to another.
#
# No fixture file is read.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_install.outcome import Class, DRIFT_REPAIRED, Failure, Outcome, Reason


def _expect(reason: Reason, token: String, class_: Class, outcome: Outcome) raises:
    """The row of the failure table of section 4.7 that `reason` must be."""
    assert_equal(reason.token(), token)
    assert_true(reason.class_of() == class_, token + ": class")
    assert_true(reason.outcome() == outcome, token + ": outcome")


# Proves every reason has the token, class and outcome the failure table gives it, and
# `package_scripts` as packages-native.md section 10.2 gives it, in token order. Catches
# a token that is respelled (the tokens are only ever added), a reason of the wrong class
# and a busy installer that is failed instead of deferred.
def test_every_reason_has_its_token_class_and_outcome() raises:
    _expect(Reason.INSTALLER_ERROR, "installer_error", Class.RELEASE, Outcome.FAILED)
    _expect(Reason.IO_ERROR, "io_error", Class.ENVIRONMENT, Outcome.FAILED)
    _expect(Reason.MANIFEST_INVALID, "manifest_invalid", Class.RELEASE, Outcome.FAILED)
    _expect(Reason.ORDER_INVALID, "order_invalid", Class.RELEASE, Outcome.FAILED)
    _expect(Reason.PACKAGE_CONFLICT, "package_conflict", Class.RELEASE, Outcome.FAILED)
    _expect(Reason.PACKAGE_MANAGER_BUSY, "package_manager_busy", Class.ENVIRONMENT, Outcome.DEFERRED)
    _expect(Reason.PACKAGE_SCRIPTS, "package_scripts", Class.RELEASE, Outcome.FAILED)
    _expect(Reason.SIGNATURE, "signature", Class.ENVIRONMENT, Outcome.FAILED)
    _expect(Reason.UNSAFE_DIRECTORY, "unsafe_directory", Class.ENVIRONMENT, Outcome.FAILED)


# Proves `Reason.all()` lists every reason once, sorted by token, in the order of the
# failure table. Catches a reason added to the type but not to the list, or a list out
# of token order.
def test_all_lists_every_reason_once_sorted_by_token() raises:
    var all = Reason.all()
    assert_equal(len(all), 9)
    var tokens = List[String]()
    for reason in all:
        tokens.append(reason.token())
    for i in range(1, len(tokens)):
        assert_true(tokens[i - 1] < tokens[i], tokens[i - 1] + " is before " + tokens[i])
    assert_true(all[0] == Reason.INSTALLER_ERROR)
    assert_true(all[1] == Reason.IO_ERROR)
    assert_true(all[2] == Reason.MANIFEST_INVALID)
    assert_true(all[3] == Reason.ORDER_INVALID)
    assert_true(all[4] == Reason.PACKAGE_CONFLICT)
    assert_true(all[5] == Reason.PACKAGE_MANAGER_BUSY)
    assert_true(all[6] == Reason.PACKAGE_SCRIPTS)
    assert_true(all[7] == Reason.SIGNATURE)
    assert_true(all[8] == Reason.UNSAFE_DIRECTORY)


# Proves only a busy package manager is deferred. Catches a second reason that is
# deferred, which a daemon would send the order of again and again.
def test_only_a_busy_package_manager_is_deferred() raises:
    var deferred = List[Reason]()
    for reason in Reason.all():
        if reason.outcome() == Outcome.DEFERRED:
            deferred.append(reason)
    assert_equal(len(deferred), 1)
    assert_true(deferred[0] == Reason.PACKAGE_MANAGER_BUSY)


# Proves a failure writes its token, a colon, a space and its detail, and answers its
# reason and detail. Catches a report whose text differs from the one the verdict
# carries.
def test_a_failure_displays_its_token_then_its_detail() raises:
    var failure = Failure(Reason.SIGNATURE, "no signer names it")
    assert_equal(String(failure), "signature: no signer names it")
    assert_true(failure.reason() == Reason.SIGNATURE)
    assert_equal(failure.detail(), "no signer names it")


# Proves the reason a step that corrected drift reports is the token `drift_repaired`.
# Catches a respelled token, which a report of an older daemon would no longer match.
def test_drift_repaired_is_the_reported_token() raises:
    assert_equal(DRIFT_REPAIRED, "drift_repaired")


# New in the Mojo port. Proves two failures are equal exactly when their reason and
# detail are, and that two reasons, classes and outcomes differ when they are not the
# same. Catches an equality that compares only the reason or only the detail.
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
