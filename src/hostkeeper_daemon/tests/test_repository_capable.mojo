# =============================================================================
# test_repository_capable.mojo -- the native installer a host could run once it has a repository entry (`repositories.capable`),
# which a pushed set may give it after the start.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/repository_capable.rs, its one test:
# a_debian_host_with_apt_is_capable_of_it_and_no_other_host_is. Not ported: none.
#
# Deviations from the Rust, all of the shape of the language: the scratch directories are the harness's `Scratch` (below the test's
# temporary directory), `APT_TOOLS` is a function, and the announcement is made empty and given its family.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_install.announce import Announcement, Family
from hostkeeper_install.repository_announce import APT_TOOLS, DPKG_STATUS
from hostkeeper_release.installer import Installer
from hostkeeper_steps._sys import join, mkdir_p, write_private

from hostkeeper_daemon.repositories import capable
from hostkeeper_daemon.repository_ports import parent_path
from hostkeeper_daemon_health.testing_scratch import Scratch


# `text` written as the file `file` below `root`, its directories made.
def _put(root: String, file: String, text: String) raises:
    var path = join(root, file)
    mkdir_p(parent_path(path))
    write_private(path, text.as_bytes())


# A Debian host under `root`: apt's tools and an installed apt 2.6.1.
def _debian(root: String) raises:
    for tool in APT_TOOLS():
        _put(root, tool, "")
    _put(root, String(DPKG_STATUS), "Package: apt\nStatus: install ok installed\nVersion: 2.6.1\n")


# An announcement of a host of the family `family` (none: no family), announcing no installer.
def _announcement(family: Optional[Family]) -> Announcement:
    var announcement = Announcement()
    announcement.family = family.copy()
    return announcement^


# Proves a Debian host with apt's tools and a recent apt is capable of `apt` whether or not it has an entry, and a host of another
# family, a host with no family, or a host without the tools is not.
def test_a_debian_host_with_apt_is_capable_of_it_and_no_other_host_is() raises:
    var root = Scratch.new("capable-debian")
    _debian(root.path)
    var found = capable(_announcement(Optional[Family](Family.DEB)), root.path)
    assert_true(Bool(found))
    assert_true(found.value() == Installer.APT)
    assert_false(Bool(capable(_announcement(Optional[Family](Family.RPM)), root.path)))
    assert_false(Bool(capable(_announcement(Optional[Family]()), root.path)))
    var bare = Scratch.new("capable-bare")
    assert_false(Bool(capable(_announcement(Optional[Family](Family.DEB)), bare.path)))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
