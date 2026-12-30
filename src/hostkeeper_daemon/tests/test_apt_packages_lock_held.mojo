# =============================================================================
# test_apt_packages_lock_held.mojo -- when an `apt-get` run that did not succeed found the dpkg lock held: only by the words apt and
# dpkg print for it, and never for a run that exited 0.
# =============================================================================
#
# The port of `lock_held` of crates/hostkeeper-daemon/src/apt_packages.rs. The Rust tests read it through an install that fails with
# a held lock (ported in test_apt_packages.mojo); these tests call it on its own, with the case the install never reaches (it asks
# only after a run that did not exit 0): a run that exited 0, whatever its text.
#
# Not ported: none.
# =============================================================================

from std.testing import TestSuite, assert_false, assert_true

from hostkeeper_install.apt_parse import BUSY

from hostkeeper_daemon.apt_packages import _lock_held


# Proves a run that exited 0 never found a lock held, even when its text holds every phrase apt prints for one. Catches a
# successful install judged a failure by the words it printed.
def test_a_run_that_exited_0_found_no_lock_held() raises:
    var needles = BUSY()
    for i in range(len(needles)):
        assert_false(_lock_held(Optional[Int](0), "apt-get: " + needles[i]), needles[i])


# Proves a run that failed found the lock held when its text holds one of the phrases, for an exit code or for a signal, and did not
# when it holds none. Catches a failed install read as a held lock for any text, or a held lock missed for a run ended by a signal.
def test_a_run_that_failed_found_the_lock_held_by_the_words_it_printed() raises:
    var needles = BUSY()
    for i in range(len(needles)):
        assert_true(_lock_held(Optional[Int](100), "E: " + needles[i] + " (held by 41)"), needles[i])
        assert_true(_lock_held(Optional[Int](), needles[i]), needles[i])
    assert_false(_lock_held(Optional[Int](100), "E: Unable to locate package web"))
    assert_false(_lock_held(Optional[Int](), ""))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
