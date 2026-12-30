# =============================================================================
# test_selfupdate_consts_judgement.mojo -- how a step-7 judgement of a hostkeeper release prints.
# =============================================================================
#
# crates/hostkeeper-daemon/tests/floor.rs (ported in test_floor.mojo) compares judgements and never prints one; Rust's `assert_eq!`
# prints them on a failure, so the text is part of what a failing test says. This asserts the `Debug` text of both cases.
# Not ported: none.
# =============================================================================

from std.testing import TestSuite, assert_equal

from hostkeeper_daemon.selfupdate_consts import Judgement


# Proves a judgement prints as Rust's `Debug` does: `Accepted` and `Unsupported`. Catches a case printed as the other, which would
# make a failing floor test say the opposite of what happened.
def test_a_judgement_prints_its_case_name() raises:
    assert_equal(String(Judgement.ACCEPTED), String("Accepted"))
    assert_equal(String(Judgement.UNSUPPORTED), String("Unsupported"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
