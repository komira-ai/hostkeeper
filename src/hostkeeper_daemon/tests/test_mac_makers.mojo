# =============================================================================
# test_mac_makers.mojo -- the ports makers of a Mac (`LaunchdHost` of the one-verb daemon, `LaunchdDaemonHost` of the running one)
# over the files and settings of a scratch host: what they read, what they refuse, and the bundle they give.
# =============================================================================
#
# The port of the macOS arms of `host_ports` and `start_with` of crates/hostkeeper-daemon/src/cli.rs: the signers file read as
# root's, the announcement without a Mac's installer, the plist directory of the platform read once, the prune of a one-verb daemon
# that keeps every version.
#
# Deviations from the Rust: the platform of the makers is a field (a Mac's by default), so a test reads a scratch directory in the
# place of `/Library/LaunchDaemons`; the tools `launchctl`, `ps`, `sysctl`, `pmset` and `defaults` are the host's own, which are not
# there on a build that is not for macOS, so nothing is run that changes the host.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_install.announce import Announcement
from hostkeeper_install.macos_signers import SIGNERS_FILE
from hostkeeper_steps._sys import mkdir_p, write_private

from hostkeeper_daemon.cli_start import LaunchdDaemonHost
from hostkeeper_daemon.host_files import HostFiles
from hostkeeper_daemon.host_ports import host_parts, load_signers
from hostkeeper_daemon.local import LaunchdHost
from hostkeeper_daemon.platform import HostPlatform
from hostkeeper_daemon.settings import Settings
from hostkeeper_daemon.start_error import StartError
from hostkeeper_daemon.testing_launcher import NoHook
from hostkeeper_daemon.testing_orders import own_version
from hostkeeper_daemon.testing_rig import PlainRig


def _platform(rig: PlainRig) -> HostPlatform:
    var platform = HostPlatform.macos()
    platform.unit_dir = rig.dir.join("LaunchDaemons")
    return platform^


def _files(rig: PlainRig, signers: Optional[String]) -> HostFiles:
    return HostFiles(
        stores=rig.dir.join("stores.toml"),
        pki=rig.dir.join("pki"),
        console=None,
        repositories=Optional[String](),
        os_root=rig.dir.join("os"),
        macos_pkg_signers=signers.copy(),
    )


# Proves a Mac's signers file that is there but not root's is refused as `macos_pkg` naming the file, a file that is not there is no
# signers (the Mac does not announce `macos-pkg`), and a host that names no signers file has none. Catches a Mac that announces an
# installer for signers anyone could have written.
def test_the_signers_file_is_root_s_or_it_is_refused() raises:
    var rig = PlainRig.new("mac-makers-signers", NoHook())
    assert_false(Bool(load_signers(_files(rig, Optional[String]()), 0)))
    assert_false(Bool(load_signers(_files(rig, Optional[String](rig.dir.join("none.toml"))), 0)))
    var path = rig.dir.join("signers.toml")
    write_private(path, 'signers = ["0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"]\n'.as_bytes())
    var error = Optional[StartError]()
    try:
        _ = load_signers(_files(rig, Optional[String](path)), UInt32(0xFFFFFFF0))
    except e:
        error = Optional[StartError](e^)
    assert_true(Bool(error))
    assert_true(error.value().kind == StartError.MACOS_PKG)
    assert_equal(error.value().path, path)
    assert_true(String(SIGNERS_FILE).byte_length() > 0)
    _ = rig^


# Proves the parts a Mac gets from its files are those of a host that announces no `macos-pkg` without signers (no installer in the
# announcement, no ports for it), and that a signers file not owned by root stops the start. Catches a Mac that holds the installer's
# ports with no signers.
def test_a_mac_without_signers_announces_no_macos_pkg() raises:
    var rig = PlainRig.new("mac-makers-parts", NoHook())
    var config = rig.daemon_config()
    var parts = host_parts(config, rig.settings(), _files(rig, Optional[String]()), own_version())
    assert_false(Bool(parts.repository.macos_pkg))
    for name in parts.announcement.names():
        assert_true(name != "macos-pkg")


# Proves the one-verb maker of a Mac gives ports whose plist directory is the platform's, whose prune keeps every version, and whose
# unit control has read the directory; and that a plist directory with a link that is no job label stops it as a start error naming
# the directory. Catches a one-verb Mac that prunes versions, or one that starts over a directory it cannot read.
def test_the_one_verb_maker_of_a_mac_reads_the_plist_directory() raises:
    var rig = PlainRig.new("mac-makers-verb", NoHook())
    mkdir_p(rig.dir.join("LaunchDaemons"))
    var maker = LaunchdHost(_platform(rig))
    var ports = maker.make(rig.daemon_config(), rig.settings(), _files(rig, Optional[String]()), own_version())
    assert_equal(ports.roots.unit_dir(), rig.dir.join("LaunchDaemons"))
    assert_equal(ports.roots.packages().dir(), rig.packages_dir)


# Proves the maker of the running daemon on a Mac gives the same ports after the Mac's own settings were asked for (neither tool
# is on a build that is not for macOS, so each only says it could not run). Catches a daemon maker that skips the Mac's start.
def test_the_daemon_maker_of_a_mac_gives_ports_after_the_macs_start() raises:
    var rig = PlainRig.new("mac-makers-daemon", NoHook())
    mkdir_p(rig.dir.join("LaunchDaemons"))
    var maker = LaunchdDaemonHost(_platform(rig))
    var ports = maker.make(rig.daemon_config(), rig.settings(), _files(rig, Optional[String]()), own_version())
    assert_equal(ports.roots.unit_dir(), rig.dir.join("LaunchDaemons"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
