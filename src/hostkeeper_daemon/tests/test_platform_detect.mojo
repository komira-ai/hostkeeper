# =============================================================================
# test_platform_detect.mojo -- which service manager a host runs, read from the host and never from its distribution: a Mac, an
# OpenRC host with only its marker, and every other combination of the two markers, which is a systemd host.
# =============================================================================
#
# Behaviour tests of crates/hostkeeper-launchd/src/platform.rs's `detect` (a Mac is a Mac whatever the markers say, a host with only
# the OpenRC marker is OpenRC, a host with the systemd marker is systemd whatever else it has, a host with neither is taken for
# systemd) over `HostPlatform.detect`, and of the `Path::is_dir` of its marker lookup over `_is_dir`. The Rust file has no test of
# its own.
#
# Not ported: none (there is no Rust test). Deviation: `detect` takes the three answers where the Rust takes a closure; the lookup of the real markers
# (`HostPlatform.host()`) reads the test host's own filesystem and is not asserted here.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_daemon.platform import HostPlatform, PlatformKind, _is_dir
from hostkeeper_daemon_health.testing_scratch import Scratch
from hostkeeper_steps._sys import join, mkdir, write_private


# Proves a Mac is named by its launchd directories whatever the Linux markers say, and the platform has the run directory of a Mac:
# `/Library/LaunchDaemons`, the suffix `.plist`, `/var/run`. Catches a Mac that is taken for a Linux host because a marker
# directory is there.
def test_a_mac_is_a_mac_whatever_the_markers_say() raises:
    var mac = HostPlatform.macos()
    assert_true(mac.kind == PlatformKind.MACOS)
    assert_equal(mac.unit_dir, "/Library/LaunchDaemons")
    assert_equal(mac.unit_suffix, ".plist")
    assert_equal(mac.run_dir, "/var/run")
    assert_true(HostPlatform.detect(True, False, False) == mac)
    assert_true(HostPlatform.detect(True, True, True) == mac)
    assert_true(HostPlatform.detect(True, False, True) == mac)


# Proves a host with only the OpenRC marker is an OpenRC host (init scripts in `/etc/init.d`, no suffix, the run directory `/run`),
# and a host with the systemd marker, or with neither, is a systemd host. Catches an Alpine host started as a systemd host, which
# would run no service, or a systemd host that has an OpenRC marker left started as OpenRC.
def test_only_the_openrc_marker_makes_an_openrc_host() raises:
    var openrc = HostPlatform.detect(False, False, True)
    assert_true(openrc.kind == PlatformKind.OPENRC)
    assert_equal(openrc.unit_dir, "/etc/init.d")
    assert_equal(openrc.unit_suffix, "")
    assert_equal(openrc.run_dir, "/run")

    assert_true(HostPlatform.detect(False, True, True) == HostPlatform.linux())
    assert_true(HostPlatform.detect(False, True, False) == HostPlatform.linux())
    assert_true(HostPlatform.detect(False, False, False) == HostPlatform.linux())
    assert_equal(HostPlatform.linux().unit_dir, "/etc/systemd/system")
    assert_equal(HostPlatform.linux().unit_suffix, ".service")


# Proves the platform writes Rust's `Debug` text for its kind: `Linux`, `Openrc` and `Macos`, and as a whole the kind, the unit
# directory, the suffix and the run directory. Catches a failed assertion that does not say which platform the host was taken for.
def test_a_platform_writes_its_kind_and_its_paths() raises:
    assert_equal(String(PlatformKind.LINUX), "Linux")
    assert_equal(String(PlatformKind.OPENRC), "Openrc")
    assert_equal(String(PlatformKind.MACOS), "Macos")
    assert_equal(
        String(HostPlatform.openrc()),
        "Platform { kind: Openrc, unit_dir: /etc/init.d, unit_suffix: , run_dir: /run }",
    )
    assert_true(HostPlatform.linux() != HostPlatform.openrc())


# Proves a marker is looked up as `Path::is_dir` does: a directory is one, a file is not, a path that is not there is not, and a
# path below a file (which cannot be looked at at all) is not either. Catches a marker lookup that fails the start of a daemon on a
# host where the path of the marker cannot be read.
def test_a_marker_is_a_directory_only_when_one_is_there() raises:
    var scratch = Scratch.new("platform-markers")
    var dir = scratch.join("dir")
    mkdir(dir)
    var file = scratch.join("file")
    write_private(file, String("not a directory").as_bytes())
    assert_true(_is_dir(dir))
    assert_false(_is_dir(file))
    assert_false(_is_dir(scratch.join("missing")))
    assert_false(_is_dir(join(file, "below")))
    assert_true(scratch.path.byte_length() > 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
