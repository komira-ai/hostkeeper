# =============================================================================
# test_receipt.mojo -- the daemon's check of an order's entry on receipt.
# =============================================================================
#
# The port of crates/hostkeeper-release/tests/manifest/receipt.rs: the version
# first, then the installer the daemon lists, then the manifest. A refusal is
# asserted by its kind, its reason, whether it is deferred, and its full text,
# exactly.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config import HostkeeperVersion, Platform
from hostkeeper_proto.release import Manifest, Target
from hostkeeper_release.installer import ARCHIVE_INSTALLER, Installer
from hostkeeper_release.manifest_error import ManifestError
from hostkeeper_release.receipt import Daemon, ReceiptError, check_receipt
from hostkeeper_testkit.release_manifests import (
    LINUX,
    entry as entry_of,
    pad_manifest_to,
    text,
    version,
    web,
)


def _daemon(running: String) raises -> Daemon:
    var listed = List[Installer]()
    listed.append(Installer.APT)
    return Daemon(LINUX(), version(running), listed^)


def _check(target: Target, running: String) raises -> Installer:
    return check_receipt(web(), target, _daemon(running))


def _refusal_by(target: Target, daemon: Daemon) raises -> ReceiptError:
    """The error the daemon refuses `target` with; raises when it is taken."""
    var caught = Optional[ReceiptError]()
    var service = web()
    try:
        _ = check_receipt(service, target, daemon)
    except e:
        caught = Optional[ReceiptError](e)
    if not caught:
        raise Error(String("taken: ") + target.installer)
    return caught.take()


def _refusal(target: Target, running: String) raises -> ReceiptError:
    return _refusal_by(target, _daemon(running))


def _with_min(var target: Target, minimum: String) -> Target:
    target.manifest.value().min_hostkeeper = minimum
    return target^


# Proves an entry of a listed installer is taken by a daemon that is new enough,
# and answered with its own installer, and that the floor is inclusive.
# Catches an entry the daemon can take refused, or answered with another
# installer, or a daemon of exactly `min_hostkeeper` refused.
def test_an_entry_of_a_listed_installer_from_a_new_enough_daemon_is_taken() raises:
    var listed = _daemon("0.4.0").installers.copy()
    for i in range(len(listed)):
        var taken = _check(entry_of(listed[i].as_str()), "0.4.0")
        assert_true(taken == listed[i], listed[i].as_str())
    # The floor is inclusive: a daemon of exactly `min_hostkeeper` takes it.
    var floor = _check(_with_min(entry_of("apt"), "1.2.3"), "1.2.3")
    assert_true(floor == Installer.APT)


# Proves a manifest above the daemon is `daemon_too_old` whatever else it holds
# (a missing package, a run entry of another service, an installer nobody
# lists), deferred, with its full text; and that versions compare as numbers.
# Catches a manifest a newer daemon wrote judged by this one's rules
# (`manifest_invalid` instead of `daemon_too_old`), or the installer judged
# before the version, or versions compared as text.
def test_a_manifest_above_the_daemon_is_daemon_too_old_whatever_else_it_holds() raises:
    var wrong = _with_min(entry_of("apt"), "0.5.0")
    wrong.manifest.value().package = Optional[String]()
    wrong.manifest.value().run = List[String]()
    wrong.manifest.value().run.append("api.service")
    wrong.installer = "flatpak"
    var err = _refusal(wrong, "0.4.9")
    assert_equal(err.kind, ReceiptError.DAEMON_TOO_OLD)
    assert_true(err.needs == version("0.5.0"))
    assert_true(err.running == version("0.4.9"))
    assert_equal(err.reason(), "daemon_too_old")
    assert_true(err.is_deferred())
    assert_equal(String(err), "the manifest needs hostkeeper 0.5.0; this daemon is 0.4.9")
    # Compared as numbers, not text.
    var numeric = _refusal(_with_min(entry_of("apt"), "0.10.0"), "0.9.0")
    assert_equal(numeric.kind, ReceiptError.DAEMON_TOO_OLD)
    assert_equal(String(numeric), "the manifest needs hostkeeper 0.10.0; this daemon is 0.9.0")


# Proves an installer the daemon does not list is `installer_not_listed`,
# deferred, whatever else is wrong with the manifest, with the name quoted in
# the full text.
# Catches an installer the daemon does not list reaching the manifest's rules
# (`manifest_invalid`), or failing the order instead of deferring it.
def test_an_installer_the_daemon_does_not_list_is_installer_not_listed() raises:
    var names = List[String]()
    names.append("rpm")
    names.append("deb")
    names.append("oci-image")
    names.append("tarball")
    names.append(ARCHIVE_INSTALLER)
    names.append("flatpak")
    names.append("Apt")
    names.append("")
    for i in range(len(names)):
        var target = entry_of("apt")
        target.installer = names[i]
        # The manifest is wrong for any of them too; the installer is the answer.
        target.manifest.value().package = Optional[String]()
        var err = _refusal(target, "0.4.0")
        assert_equal(err.kind, ReceiptError.INSTALLER_NOT_LISTED, names[i])
        assert_equal(err.installer, names[i], names[i])
        assert_equal(
            String(err),
            String("the entry's installer \"") + names[i] + "\" is not one this daemon lists",
            names[i],
        )
        assert_equal(err.reason(), "installer_not_listed")
        assert_true(err.is_deferred())
    assert_equal(
        String(ReceiptError.installer_not_listed("rpm")),
        "the entry's installer \"rpm\" is not one this daemon lists",
    )


# Proves a manifest that breaks a rule, one with a `min_hostkeeper` that is no
# version, and an entry with no manifest are each `manifest_invalid`, not
# deferred, with the full text of the rule.
# Catches such a manifest taken, or its refusal deferred instead of failed.
def test_a_manifest_that_breaks_a_rule_or_has_no_version_is_manifest_invalid() raises:
    var no_package = entry_of("apt")
    no_package.manifest.value().package = Optional[String]()
    var err = _refusal(no_package, "0.4.0")
    assert_equal(err.kind, ReceiptError.INVALID)
    assert_equal(err.invalid.value().kind, ManifestError.MISSING)
    assert_equal(err.reason(), "manifest_invalid")
    assert_false(err.is_deferred())
    assert_equal(String(err), "the manifest of the apt entry needs package")

    var bad_version = _with_min(entry_of("apt"), "next")
    var bad = _refusal(bad_version, "0.4.0")
    assert_equal(bad.kind, ReceiptError.INVALID)
    assert_equal(bad.invalid.value().kind, ManifestError.MIN_HOSTKEEPER)
    assert_equal(bad.reason(), "manifest_invalid")
    assert_false(bad.is_deferred())
    assert_equal(
        String(bad),
        'min_hostkeeper "next" is not major.minor.patch: three whole numbers without leading zeros or a suffix',
    )

    var none = entry_of("apt")
    none.manifest = Optional[Manifest]()
    var missing = _refusal(none, "0.4.0")
    assert_equal(missing.kind, ReceiptError.NO_MANIFEST)
    assert_equal(missing.reason(), "manifest_invalid")
    assert_false(missing.is_deferred())
    assert_equal(String(missing), "the entry has no manifest")


# Proves a daemon that lists no installer takes no entry: every entry is
# `installer_not_listed`.
# Catches a daemon with an empty list taking any entry.
def test_a_daemon_that_lists_no_installer_takes_no_entry() raises:
    var daemon = Daemon(LINUX(), HostkeeperVersion(9, 9, 9), List[Installer]())
    var err = _refusal_by(entry_of("apt"), daemon)
    assert_equal(err.kind, ReceiptError.INSTALLER_NOT_LISTED)
    assert_equal(err.installer, "apt")
    assert_equal(String(err), "the entry's installer \"apt\" is not one this daemon lists")


def _break(at: Int, mut manifest: Manifest) raises:
    """Breaks the rule every manifest keeps that case `at` names."""
    if at == 0:
        manifest.run = List[String]()
        manifest.run.append("api.service")
    elif at == 1:
        manifest.health_url = Optional[String]("http://localhost:8080/")
    elif at == 2:
        manifest.hook.value().boot = Optional[String]("prepare")
    elif at == 3:
        manifest.params["updater.x"] = text("y")
    elif at == 4:
        manifest.installer_bounds.value().stage_secs = 0
    else:
        pad_manifest_to(manifest, 16 * 1024 + 1)


# Proves the daemon applies every rule every manifest keeps (the unit names, the
# health URL, the boot step, the reserved params, the installer bounds, the size)
# on receipt, trusting no check the coordinator made, and before the installer's
# own rules (the manifest here also lacks its package).
# Catches the daemon taking a manifest the coordinator's rules refuse, or
# judging the installer's rule before the shared ones.
def test_on_receipt_the_daemon_applies_every_rule_every_manifest_keeps_before_its_installers() raises:
    var kinds = List[Int]()
    var said = List[String]()
    kinds.append(ManifestError.RUN_UNIT)
    said.append(
        'the run entry "api.service" does not begin with the service name, alone or followed by `-`'
    )
    kinds.append(ManifestError.HEALTH_URL)
    said.append(
        'health_url "http://localhost:8080/" is not an http:// URL to a loopback address (127.0.0.1 or [::1])'
    )
    kinds.append(ManifestError.BOOT)
    said.append(
        'hook.boot "prepare" is not the name of an additive step: 1 to 64 of a-z, 0-9 and `_`, and none of prepare, cutover, verify, rollback, cleanup, uninstall, drain, resume'
    )
    kinds.append(ManifestError.RESERVED_PARAM)
    said.append(
        'the params key "updater.x" is in the namespace `updater.`, which only the daemon writes'
    )
    kinds.append(ManifestError.INSTALLER_BOUND)
    said.append("installer_bounds.stage_secs is 0, not 1 to 3600")
    kinds.append(ManifestError.TOO_LARGE)
    said.append("the manifest is 16385 bytes encoded, more than 16384")
    for at in range(len(kinds)):
        var target = entry_of("apt")
        # The installer's rule is broken too: an apt manifest names its package.
        target.manifest.value().package = Optional[String]()
        var broken = target.manifest.value().copy()
        _break(at, broken)
        target.manifest = Optional[Manifest](broken^)
        var err = _refusal(target, "0.4.0")
        var label = String("case ") + String(at)
        assert_equal(err.reason(), "manifest_invalid", label)
        assert_equal(err.kind, ReceiptError.INVALID, label)
        assert_equal(err.invalid.value().kind, kinds[at], label)
        assert_equal(String(err), said[at], label)


# Proves the daemon judges unit names by its own platform: a Linux entry's
# systemd units are not launchd labels on a Mac, and a Mac's labels are not
# systemd units on Linux.
# Catches the daemon judging unit names by another platform than its own.
def test_on_receipt_the_unit_names_are_those_of_the_daemons_platform() raises:
    var listed = List[Installer]()
    listed.append(Installer.MACOS_PKG)
    listed.append(Installer.APT)
    var mac = Daemon(Platform.MACOS_ARM64, version("0.4.0"), listed^)
    var taken = check_receipt(web(), entry_of("macos-pkg"), mac)
    assert_true(taken == Installer.MACOS_PKG)
    # A Linux entry's systemd units are not launchd labels of the service on a Mac.
    var linux = entry_of("apt")
    linux.manifest.value().run = List[String]()
    linux.manifest.value().run.append("web-cache.timer")
    var on_mac = _refusal_by(linux, mac)
    assert_equal(on_mac.kind, ReceiptError.INVALID)
    assert_equal(on_mac.invalid.value().kind, ManifestError.RUN_UNIT)
    assert_equal(
        String(on_mac),
        'the run entry "web-cache.timer" is not a launchd label of the service: it is neither the service name nor the service name, `.` and more',
    )
    # And a Mac's labels are not systemd units on Linux.
    var on_linux = entry_of("macos-pkg")
    on_linux.installer = "apt"
    var refused = _refusal(on_linux, "0.4.0")
    assert_equal(refused.kind, ReceiptError.INVALID)
    assert_equal(refused.invalid.value().kind, ManifestError.RUN_UNIT)
    assert_equal(
        String(refused),
        'the run entry "web" is not a unit of a kind a package may carry (`.service`, `.socket`, `.timer`)',
    )


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
