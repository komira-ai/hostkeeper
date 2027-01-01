# =============================================================================
# test_mac_files_platform.mojo -- where a Mac keeps the files the daemon reads, and which platform this build is for.
# =============================================================================
#
# The port of the macOS arms of crates/hostkeeper-daemon/tests/mac_files.rs's a_mac_names_the_two_domains_and_linux_none and
# a_host_without_managed_paths_renders_nothing, and of `HostFiles::for_platform`, over `HostFiles.for_platform` and
# `HostFiles.tls_roots`; and of `Platform::host` for the build.
#
# Deviations from the Rust: the Rust tests of the whole start with the managed paths are `test_mac_start`'s.
# =============================================================================

from std.sys.info import CompilationTarget
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_daemon.host_files import CA_BUNDLE_MACOS, HostFiles
from hostkeeper_daemon.platform import HostPlatform, PlatformKind

# Proves a Mac names its three managed domains, the signers file beside the stores file, no console and no repository directory,
# and Linux and OpenRC name none of the Mac's paths. Catches a Mac that reads the Linux paths, or a Linux host that renders a Mac's
# managed preferences.
def test_a_mac_names_the_managed_files_and_linux_none() raises:
    var mac = HostFiles.for_platform(PlatformKind.MACOS)
    assert_equal(mac.managed_config.value(), "/Library/Managed Preferences/dev.hostkeeper.config.plist")
    assert_equal(mac.managed_stores.value(), "/Library/Managed Preferences/dev.hostkeeper.stores.plist")
    assert_equal(mac.managed_macos_pkg.value(), "/Library/Managed Preferences/dev.hostkeeper.macos-pkg.plist")
    assert_equal(mac.macos_pkg_signers.value(), "/etc/hostkeeper/macos-pkg.toml")
    assert_false(Bool(mac.console))
    assert_false(Bool(mac.repositories))
    for kind in [PlatformKind.LINUX, PlatformKind.OPENRC]:
        var linux = HostFiles.for_platform(kind)
        assert_false(Bool(linux.managed_config))
        assert_false(Bool(linux.managed_stores))
        assert_false(Bool(linux.managed_macos_pkg))
        assert_false(Bool(linux.macos_pkg_signers))
        assert_true(Bool(linux.repositories))
    assert_true(mac != HostFiles.for_platform(PlatformKind.LINUX))


# Proves only a Mac reads a CA bundle (the macOS one, `/etc/ssl/cert.pem`). Catches a Linux host that reads a bundle of its own.
def test_only_a_mac_reads_a_ca_bundle() raises:
    assert_equal(HostFiles.tls_roots(PlatformKind.MACOS).value(), String(CA_BUNDLE_MACOS))
    assert_equal(String(CA_BUNDLE_MACOS), "/etc/ssl/cert.pem")
    assert_false(Bool(HostFiles.tls_roots(PlatformKind.LINUX)))
    assert_false(Bool(HostFiles.tls_roots(PlatformKind.OPENRC)))


# Proves a build that is not for macOS is not a Mac (the platform of this host is Linux or OpenRC by the markers, and a build for
# macOS is the Mac), and the Mac's platform names the plist directory and the run directory of macOS. Catches a Linux build that takes itself for a Mac.
def test_this_build_is_not_a_mac_and_the_mac_platform_is_macos() raises:
    # The platform of a build for macOS is the Mac; any other build is a Linux or OpenRC host.
    comptime if CompilationTarget.is_macos():
        assert_true(HostPlatform.host().kind == PlatformKind.MACOS)
    else:
        assert_true(HostPlatform.host().kind != PlatformKind.MACOS)
    var mac = HostPlatform.macos()
    assert_equal(mac.unit_dir, "/Library/LaunchDaemons")
    assert_equal(mac.unit_suffix, ".plist")
    assert_equal(mac.run_dir, "/var/run")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
