# =============================================================================
# test_locks_held_text.mojo -- the text of the error `ServiceLocks.take` raises: who holds a service's lock, and whether the hold is
# for good.
# =============================================================================
#
# The port of the `Debug` text of `Held` (`Held { holder: .., stuck: .. }`) of crates/hostkeeper-daemon/src/locks.rs, which the
# Rust derives and its tests never print; the daemon's replies that name a holder (`busy`) are made from the `Holder` text
# alone, which test_force_b and test_abort already assert.
#
# Deviations from the Rust: Mojo has no derived `Debug`, so `Held.write_to` writes the shape by hand: `Held { holder: <the
# holder's text>, stuck: <true or false> }`, where the Rust prints the holder as its own `Debug` text.
# Not ported: none.
# =============================================================================

from std.testing import TestSuite, assert_equal

from hostkeeper_config.names import Version

from hostkeeper_daemon.locks import Held, Holder, Package
from hostkeeper_daemon.order_types import HookedVerb, PackageDigest
from hostkeeper_daemon.testing_orders import d


# Proves the error of a lock that is taken names its holder and says whether the hold is for good: a holder for a package, an
# uninstall, a `clear_halt`, a `clear_record` or the activate of the daemon's own package is told by its words, and `stuck` is
# `true` for a step that could not be stopped and `false` otherwise. Catches a text that drops the holder or the flag.
def test_the_error_of_a_taken_lock_names_the_holder_and_whether_it_is_stuck() raises:
    var package = Package(HookedVerb.FORCE, Version.parse("2.0.0"), PackageDigest.new(d()).value().copy())
    assert_equal(
        String(Held(Holder.of_package(package), False)),
        "Held { holder: an order to force it to 2.0.0, stuck: false }",
    )
    assert_equal(String(Held(Holder.uninstall(), True)), "Held { holder: an order to uninstall it, stuck: true }")
    assert_equal(String(Held(Holder.clear_halt(), False)), "Held { holder: a `clear_halt`, stuck: false }")
    assert_equal(String(Held(Holder.clear_record(), True)), "Held { holder: a `clear_record`, stuck: true }")
    assert_equal(
        String(Held(Holder.own_activate(), False)),
        "Held { holder: the activate of its own package, stuck: false }",
    )


# Proves two holds are the same only when their holders and their flags are: a held lock that is stuck is not the lock held the
# same way and not stuck. Catches a comparison that ignores the flag.
def test_a_stuck_hold_is_not_the_same_hold_as_one_that_is_not() raises:
    assert_equal(Held(Holder.uninstall(), True) == Held(Holder.uninstall(), True), True)
    assert_equal(Held(Holder.uninstall(), True) == Held(Holder.uninstall(), False), False)
    assert_equal(Held(Holder.uninstall(), True) == Held(Holder.clear_halt(), True), False)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
