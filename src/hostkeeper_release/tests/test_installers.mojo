# =============================================================================
# test_installers.mojo -- the rules of the entry's installer.
# =============================================================================
#
# The port of crates/hostkeeper-release/tests/manifest/installers.rs: the rules
# of `check_manifest_for`, each field an installer requires missing and each it
# refuses present; the coordinator's check (`check_manifest`) applies none of
# them. A refusal is asserted by its kind and by its full text, exactly.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.release import Hook, InstallerBounds, Manifest
from hostkeeper_release.installer import ARCHIVE_INSTALLER, Installer, UnknownInstaller
from hostkeeper_release.manifest import check_manifest, check_manifest_for
from hostkeeper_release.manifest_error import ManifestError
from hostkeeper_testkit.release_manifests import (
    container,
    manifest as manifest_of,
    place,
    platform_of,
    web,
)


def _check_for(installer: Installer, manifest: Manifest) raises -> ManifestError:
    """The error the installer's rules refuse `manifest` with; raises when none."""
    var caught = Optional[ManifestError]()
    var _a0 = web()
    var _a1 = platform_of(installer.as_str())
    try:
        check_manifest_for(_a0, _a1, installer, manifest)
    except e:
        caught = Optional[ManifestError](e)
    if not caught:
        raise Error(String("taken by ") + installer.as_str())
    return caught.take()


def _coordinator_takes(installer: Installer, manifest: Manifest) raises:
    check_manifest(web(), platform_of(installer.as_str()), manifest)


def _refused(installer: Installer, manifest: Manifest, field: String) raises:
    """Asserts `installer` refuses `manifest` for `field`, and the coordinator's check takes it."""
    var e = _check_for(installer, manifest)
    assert_equal(e.kind, ManifestError.REFUSED, installer.as_str() + " " + field)
    assert_equal(
        String(e),
        "the manifest of the " + installer.as_str() + " entry may not have " + field,
    )
    _coordinator_takes(installer, manifest)


def _missing(installer: Installer, manifest: Manifest, field: String) raises:
    """Asserts `installer` needs `field` in `manifest`, and the coordinator's check takes it."""
    var e = _check_for(installer, manifest)
    assert_equal(e.kind, ManifestError.MISSING, installer.as_str() + " " + field)
    assert_equal(
        String(e),
        "the manifest of the " + installer.as_str() + " entry needs " + field,
    )
    _coordinator_takes(installer, manifest)


def _unknown(text: String) raises -> UnknownInstaller:
    var caught = Optional[UnknownInstaller]()
    try:
        _ = Installer.parse(text)
    except e:
        caught = Optional[UnknownInstaller](e)
    if not caught:
        raise Error(String("read as an installer: ") + text)
    return caught.take()


# Proves an entry of either installer is refused without a hook or without
# installer bounds, each by the field it misses, and that the coordinator's
# check takes both; and the text reads the rule it breaks.
# Catches an entry passing without a hook or bounds, or a refusal worded
# otherwise than the rule.
def test_every_installer_needs_a_hook_and_installer_bounds() raises:
    var all = Installer.all()
    for i in range(len(all)):
        var installer = all[i]
        var no_hook = manifest_of(installer.as_str())
        no_hook.hook = Optional[Hook]()
        _missing(installer, no_hook, "hook")
        var no_bounds = manifest_of(installer.as_str())
        no_bounds.installer_bounds = Optional[InstallerBounds]()
        _missing(installer, no_bounds, "installer_bounds")
    assert_equal(
        String(ManifestError.missing("macos-pkg", "package")),
        "the manifest of the macos-pkg entry needs package",
    )
    assert_equal(ManifestError.missing("macos-pkg", "package").kind, ManifestError.MISSING)


# Proves a native package's manifest is refused without the package's identity,
# for every installer.
# Catches a native manifest passing without its package name.
def test_every_installer_needs_the_packages_name() raises:
    var all = Installer.all()
    for i in range(len(all)):
        var installer = all[i]
        var m = manifest_of(installer.as_str())
        m.package = Optional[String]()
        _missing(installer, m, "package")


# Proves `place` is refused for every installer, and `containers` for apt
# (whose container unit is a systemd unit the package ships), each by its own
# field, while the coordinator takes them.
# Catches `place` passing for a format whose own tool places its files, or
# `containers` passing for an installer that runs none.
def test_place_and_containers_are_refused_for_every_installer() raises:
    var all = Installer.all()
    for i in range(len(all)):
        var installer = all[i]
        var m = manifest_of(installer.as_str())
        m.place.clear()
        m.place.append(place("file", "files/a", "/etc/web/a"))
        _refused(installer, m, "place")
    # A container's unit is a systemd unit.
    var m = manifest_of("apt")
    m.run.append("web-api.service")
    m.containers.clear()
    m.containers.append(container())
    _refused(Installer.APT, m, "containers")
    assert_equal(
        String(ManifestError.refused("apt", "place")),
        "the manifest of the apt entry may not have place",
    )
    assert_equal(ManifestError.refused("apt", "place").kind, ManifestError.REFUSED)


# Proves the installers read exactly their own spellings, in the order of the
# spellings; each spelling round trips; each withdrawn or unknown or
# differently cased name is refused with its full text; and the text of a
# refusal quotes the name.
# Catches a spelling that does not round trip, a withdrawn installer (deb, rpm,
# arch, apk, hostkeeper-archive, tarball, oci-image) read as one a daemon may
# list, or an unknown or differently cased name read as an installer.
def test_the_installers_read_their_own_spellings_only() raises:
    var all = Installer.all()
    assert_equal(len(all), 2)
    assert_equal(all[0].as_str(), "apt")
    assert_equal(all[1].as_str(), "macos-pkg")
    assert_true(all[0] == Installer.APT)
    assert_true(all[1] == Installer.MACOS_PKG)
    assert_true(all[0] < all[1], "declared in the order of the spellings")
    for i in range(len(all)):
        var installer = all[i]
        assert_true(Installer.parse(installer.as_str()) == installer)
        assert_equal(String(installer), installer.as_str())
    var unknowns = List[String]()
    unknowns.append("deb")
    unknowns.append("rpm")
    unknowns.append("arch")
    unknowns.append("apk")
    unknowns.append("dnf")
    unknowns.append("snap")
    unknowns.append("APT")
    unknowns.append("")
    unknowns.append("flatpak")
    unknowns.append("hostkeeper-archive")
    unknowns.append("tarball")
    unknowns.append("oci-image")
    for i in range(len(unknowns)):
        var e = _unknown(unknowns[i])
        assert_equal(e.kind, UnknownInstaller.UNKNOWN)
        assert_equal(e.text, unknowns[i])
        assert_equal(String(e), '"' + unknowns[i] + '" is not an installer this daemon knows')
    assert_equal(
        String(UnknownInstaller.unknown("snap")),
        '"snap" is not an installer this daemon knows',
    )


# Proves apt alone is a backend of the repository installer.
# Catches an artifact installer taken for a repository backend or the other way,
# which would have the daemon look for a repository on a macos-pkg entry.
def test_apt_alone_is_a_backend_of_the_repository_installer() raises:
    var repository = List[Installer]()
    var all = Installer.all()
    for i in range(len(all)):
        if all[i].is_repository():
            repository.append(all[i])
    assert_equal(len(repository), 1)
    assert_true(repository[0] == Installer.APT)


# Proves the archive installer's name is a constant that no installer answers
# to, and that it is refused as an unknown name.
# Catches the archive installer's name changed, which the coordinator and the
# daemon read on old data, or an installer of this package answering to it.
def test_the_archive_installers_name_is_a_constant_and_no_installer() raises:
    assert_equal(ARCHIVE_INSTALLER, "hostkeeper-archive")
    var all = Installer.all()
    for i in range(len(all)):
        assert_true(all[i].as_str() != ARCHIVE_INSTALLER)
    var e = _unknown(ARCHIVE_INSTALLER)
    assert_equal(e.kind, UnknownInstaller.UNKNOWN)
    assert_equal(e.text, ARCHIVE_INSTALLER)
    assert_equal(
        String(e), '"hostkeeper-archive" is not an installer this daemon knows'
    )


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
