# =============================================================================
# test_host_ports_say.mojo -- the line the daemon says once at its start about the installers it announces (`say_announced`).
# =============================================================================
#
# The port of `say_announced` of crates/hostkeeper-daemon/src/cli.rs: "hostkeeper daemon: announces the installers a, b; the
# os-release family is deb" on standard error. The Rust says it inside the start and its tests do not read it; this test gives the
# function an announcement of several installers and reads what it says.
#
# Not ported: nothing. The stream is the buffer the harness gives (`Stream.buffer`), not standard error.
# =============================================================================

from std.testing import TestSuite, assert_equal

from hostkeeper_install.announce import Announcement, Family
from hostkeeper_release.installer import Installer

from hostkeeper_daemon.host_ports import say_announced
from hostkeeper_daemon.streams import Stream


# Proves the line names every installer of the announcement in its order, joined by a comma and a space, and the host's family
# (`deb`), or `none` for a host with no family; an announcement of one installer has no separator. Catches a line that drops an
# installer, joins them without the separator, or leaves the family out.
def test_the_line_names_each_installer_and_the_family() raises:
    var both = List[Installer]()
    both.append(Installer.APT)
    both.append(Installer.MACOS_PKG)
    var err = Stream.buffer()
    say_announced(Announcement(both^, Optional[Family](Family.DEB)), err)
    assert_equal(
        err.text(), "hostkeeper daemon: announces the installers apt, macos-pkg; the os-release family is deb\n"
    )
    var one = List[Installer]()
    one.append(Installer.APT)
    var other = Stream.buffer()
    say_announced(Announcement(one^, Optional[Family]()), other)
    assert_equal(other.text(), "hostkeeper daemon: announces the installers apt; the os-release family is none\n")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
