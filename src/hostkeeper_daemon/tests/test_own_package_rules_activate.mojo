# =============================================================================
# test_own_package_rules_activate.mojo -- how an `activate` of hostkeeper's own package went: the result compares by what it says and
# writes the text Rust's `Debug` writes.
# =============================================================================
#
# Behaviour tests of `OwnActivate` of own_package_rules.mojo, which the Rust derives (`PartialEq` and `Debug` of its
# `OwnActivate`) and the Mojo writes by hand: the equality of an ended and a deferred result, the inequality operator, and the
# `Debug` text of a succeeded result with and without a reason. The Rust tests of own_package_tests.rs assert results with these.
#
# Not ported: none (no Rust test of its own: the derives are the Rust's).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_daemon.own_package_rules import OwnActivate
from hostkeeper_steps.record import Activated


def _succeeded(reason: Optional[String]) -> OwnActivate:
    return OwnActivate.ended(Activated.succeeded(reason.copy()))


# Proves an ended result and a deferred one are never equal, two ended results are equal when their endings are, and two deferred
# ones when their reason and detail are; `!=` says the opposite. Catches an equality that takes a deferred result for an ended one
# (the activate would be taken as done), or one that compares only the reason.
def test_results_are_equal_by_what_they_say() raises:
    var ended = _succeeded(None)
    var deferred = OwnActivate.deferred("busy", "dpkg holds the lock")
    assert_false(ended == deferred)
    assert_true(ended != deferred)
    assert_false(deferred == ended)

    assert_true(ended == _succeeded(None))
    assert_false(ended != _succeeded(None))
    assert_true(ended != _succeeded(Optional[String]("drift_repaired")))

    assert_true(deferred == OwnActivate.deferred("busy", "dpkg holds the lock"))
    assert_true(deferred != OwnActivate.deferred("busy", "another text"))
    assert_true(deferred != OwnActivate.deferred("io_error", "dpkg holds the lock"))


# Proves the text of a succeeded result is Rust's: `Ended(Succeeded { reason: Some("drift_repaired") })` with a reason, and
# `Ended(Succeeded { reason: None })` without one. Catches a text that drops the reason, which a failed assertion would then not show.
def test_a_succeeded_result_writes_its_reason_as_rust_does() raises:
    assert_equal(String(_succeeded(Optional[String]("drift_repaired"))), 'Ended(Succeeded { reason: Some("drift_repaired") })')
    assert_equal(String(_succeeded(None)), "Ended(Succeeded { reason: None })")
    assert_equal(
        String(OwnActivate.deferred("busy", "x")), 'Deferred { reason: "busy", detail: "x" }'
    )


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
