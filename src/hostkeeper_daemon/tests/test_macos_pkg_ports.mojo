# =============================================================================
# test_macos_pkg_ports.mojo -- the `macos-pkg` installer's ports of a daemon that runs no such installer: an empty value, and the
# one text a step for a `macos-pkg` entry says on such a host.
# =============================================================================
#
# The port of the ports of crates/hostkeeper-daemon/src/macos_pkg.rs, reduced to the shell of step H29: the Rust `MacosPkgPorts`
# holds the Mac's signers file, installer and `pkgutil`; here it holds nothing, and `RepositoryPorts.macos_pkg` is none on every
# host this daemon runs on. The steps that raise `NO_MACOS_PKG` are tested in test_repository_switch_macos_pkg.mojo.
#
# Not ported: the Rust tests of the Mac's ports (step H29).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false

from hostkeeper_install.repository_config import Repositories
from hostkeeper_install.version_fs import Owner

from hostkeeper_daemon.macos_pkg import NO_MACOS_PKG, MacosPkgPorts
from hostkeeper_daemon.repository_ports import RepositoryPorts
from hostkeeper_daemon_health.testing_scratch import Scratch


# Proves the text of a step for a `macos-pkg` entry says what is missing: this daemon runs no macos-pkg installer, and the Mac with a
# signers file, an installer and `pkgutil` is not this host. Catches a text that blames the entry, or one that says nothing of the
# installer.
def test_the_text_says_this_daemon_runs_no_macos_pkg_installer() raises:
    assert_equal(
        String(NO_MACOS_PKG),
        "this daemon runs no macos-pkg installer: it is no Mac with a signers file, installer and pkgutil",
    )


# Proves the ports are a value that can be made and copied (`Copyable`, `Movable`) and that a host's repository ports hold none:
# `RepositoryPorts.macos_pkg` of a host's ports is none, and a copy of them is none too. Catches ports that are made with a
# `macos-pkg` installer on a host that has none.
def test_the_ports_of_a_host_hold_no_macos_pkg_installer() raises:
    var ports = MacosPkgPorts()
    var copied = ports.copy()
    _ = copied^
    var scratch = Scratch.new("macos-pkg-ports")
    var host = RepositoryPorts(scratch.join("packages"), scratch.path, Repositories(), Owner.root())
    assert_false(Bool(host.macos_pkg))
    assert_false(Bool(host.copy().macos_pkg))
    _ = scratch^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
