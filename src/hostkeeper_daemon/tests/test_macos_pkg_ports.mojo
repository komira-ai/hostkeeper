# =============================================================================
# test_macos_pkg_ports.mojo -- the `macos-pkg` installer's ports: when a host has them, what it announces with them, and the one
# text a step for a `macos-pkg` entry says on a host that has none.
# =============================================================================
#
# The port of the ports of crates/hostkeeper-daemon/src/macos_pkg.rs: `ports` (the Rust `macos_pkg::ports`), `announced` and what
# the observer saw. The steps that raise `NO_MACOS_PKG` on a host without the ports are tested in
# test_repository_switch_macos_pkg.mojo, and the steps with the ports in test_repository_pkg.mojo.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_install.announce import Announcement
from hostkeeper_install.host import Host, Ids
from hostkeeper_install._sys import mkdir_p
from hostkeeper_install.macos_signers import Signers
from hostkeeper_install.macos_signers import parse as parse_signers
from hostkeeper_install.repository_config import Repositories
from hostkeeper_release.installer import Installer
from hostkeeper_steps._sys import write_atomic
from hostkeeper_install.version_fs import Owner

from hostkeeper_daemon.macos_pkg import NO_MACOS_PKG, MacosPkgPorts, SeenServices, announced, ports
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


def _signers() raises -> Signers:
    return parse_signers(
        'signers = ["0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"]\n'.as_bytes()
    )


def _mac_root(scratch: Scratch, with_tools: Bool) raises -> Host:
    """A host whose root is the scratch directory, with `/usr/sbin/installer` and `/usr/sbin/pkgutil` under it as files."""
    if with_tools:
        mkdir_p(scratch.join("usr/sbin"), 0o755)
        write_atomic(scratch.join("usr/sbin"), "installer", Span("x".as_bytes()))
        write_atomic(scratch.join("usr/sbin"), "pkgutil", Span("x".as_bytes()))
    return Host(scratch.path, Ids.mac())


# Proves the installer's ports exist only on a Mac that announces it: none on a build that is not for macOS, none without the
# installer and `pkgutil`, none without a signers file, and present with all three; and `announced` adds `macos-pkg` to the
# announcement exactly when the ports are present. Catches a host announcing an installer it cannot run, or not announcing one it
# can.
def test_the_ports_exist_only_on_a_mac_that_announces_the_installer() raises:
    var scratch = Scratch.new("macos-pkg-ports-mac")
    assert_false(Bool(ports(False, _mac_root(scratch, True), Optional[Signers](_signers()))))
    var bare = Scratch.new("macos-pkg-ports-mac-bare")
    assert_false(Bool(ports(True, _mac_root(bare, False), Optional[Signers](_signers()))))
    assert_false(Bool(ports(True, _mac_root(scratch, True), Optional[Signers]())))
    var found = ports(True, _mac_root(scratch, True), Optional[Signers](_signers()))
    assert_true(Bool(found))
    var plain = Announcement()
    assert_equal(len(announced(plain.copy(), Optional[MacosPkgPorts]()).installers), 0)
    var with_pkg = announced(plain^, found^)
    assert_equal(len(with_pkg.installers), 1)
    assert_true(with_pkg.installers[0] == Installer.MACOS_PKG)
    _ = scratch^


# Proves what the observer saw of a service is kept between heartbeats and shared by the copies of the ports: a `Seen` put back
# is the one the next take gives, and a service not seen yet has an empty one. Catches every file hashed at every heartbeat.
def test_what_the_observer_saw_is_kept_and_shared() raises:
    var seen = SeenServices()
    var copy = seen.copy()
    var first = seen.take("web")
    assert_equal(len(first.hashed), 0)
    first.hashed.append(String("/usr/local/bin/web"))
    copy.put("web", first^)
    var again = seen.take("web")
    assert_equal(len(again.hashed), 1)
    assert_equal(len(seen.take("other").hashed), 0)


# Proves a host's repository ports hold no installer until one is given, and a copy of them keeps it. Catches ports made with a
# `macos-pkg` installer on a host that has none.
def test_the_repository_ports_hold_the_installer_given_them() raises:
    var scratch = Scratch.new("macos-pkg-ports")
    var host = RepositoryPorts(scratch.join("packages"), scratch.path, Repositories(), Owner.root())
    assert_false(Bool(host.macos_pkg))
    var given = ports(True, _mac_root(scratch, True), Optional[Signers](_signers()))
    var with_pkg = host^.with_macos_pkg(given.take())
    assert_true(Bool(with_pkg.macos_pkg))
    assert_true(Bool(with_pkg.copy().macos_pkg))
    _ = scratch^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
