# =============================================================================
# test_macos_order.mojo -- what an order says that `macos-pkg` acts on (`Order.of`), and when a Mac announces the installer.
# =============================================================================
#
# The port of the first five tests of crates/hostkeeper-install/tests/macos_pkg/stage.rs (`Order::of` and `announces`), under the
# same names. A `Target` is built with all its fields, as `hostkeeper_proto.release` makes one.
#
# No fixture file is read.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config.daemon import Sha256Hex
from hostkeeper_config.names import ServiceName, Version
from hostkeeper_launchd.label import Label
from hostkeeper_proto.release import (
    Blob,
    Container,
    Hook,
    InstallerBounds,
    Location,
    Manifest,
    Param,
    Place,
    Target,
)

from hostkeeper_install.fakes_mac import SERVICE
from hostkeeper_install.fakes_mac_rig import Rig
from hostkeeper_install.installer import StageOrder
from hostkeeper_install.macos_order import Bounds, Order, announces
from hostkeeper_install.macos_signers import Signers
from hostkeeper_install.outcome import Class, Failure, Outcome, Reason

comptime DIGEST = "abababababababababababababababababababababababababababababababab"


def _hook(command: List[String]) -> Hook:
    return Hook(command.copy(), Optional[String](), None, UInt64(0), None, None, Optional[String](), Optional[String](), None)


def _manifest(package: Optional[String], run: List[String], bounds: Optional[InstallerBounds]) -> Manifest:
    return Manifest(
        package.copy(),
        None,
        run.copy(),
        Optional[String](),
        List[Place](),
        Dict[String, Param](),
        "",
        List[Container](),
        bounds.copy(),
        None,
    )


def _bounds() -> Optional[InstallerBounds]:
    return Optional[InstallerBounds](InstallerBounds(UInt64(60), UInt64(120), UInt64(30)))


def _target(manifest: Optional[Manifest]) -> Target:
    return Target(
        "macos-pkg",
        List[Location](),
        String(DIGEST),
        UInt64(1),
        Optional[Blob](),
        manifest.copy(),
        Optional[String](),
        Optional[String](),
    )


def _entry() -> Target:
    var run: List[String] = [SERVICE, "svc.worker"]
    return _target(Optional[Manifest](_manifest(Optional[String]("dev.svc.server"), run, _bounds())))


def _entry_with(package: Optional[String], run: List[String], bounds: Optional[InstallerBounds]) -> Target:
    return _target(Optional[Manifest](_manifest(package, run, bounds)))


def _hooked(command: List[String]) -> Target:
    var run: List[String] = [SERVICE, "svc.worker"]
    var manifest = _manifest(Optional[String]("dev.svc.server"), run, _bounds())
    manifest.hook = Optional[Hook](_hook(command))
    return _target(Optional[Manifest](manifest^))


def _stage_order(entry: Optional[Target]) raises -> StageOrder:
    var service = ServiceName.parse(SERVICE)
    var version = Version.parse("1.0")
    var digest = Sha256Hex.parse(String(DIGEST)).value().copy()
    return StageOrder(service^, version^, digest^, entry.copy())


def _order_of(entry: Optional[Target]) raises -> Order:
    return Order.of(_stage_order(entry))


def _refused(entry: Optional[Target]) raises -> Failure:
    var stage = _stage_order(entry)
    try:
        _ = Order.of(stage)
    except e:
        return e.copy()
    raise Error("taken: the order was read")


# Proves the order is read from the stage order's entry: its identifier, jobs, bounds and hook program. Catches A6's stage order
# read with another identifier, other jobs, other bounds or another hook program than its entry's manifest gives.
def test_the_order_is_read_from_the_stage_orders_entry() raises:
    var order = _order_of(Optional[Target](_entry()))
    assert_equal(order.identifier, "dev.svc.server")
    assert_equal(order.service.as_str(), SERVICE)
    assert_equal(order.version.as_str(), "1.0")
    assert_equal(len(order.run), 2)
    assert_equal(order.run[0].as_str(), SERVICE)
    assert_equal(order.run[1].as_str(), "svc.worker")
    assert_true(order.bounds == Bounds(UInt64(60), UInt64(120), UInt64(30)))
    assert_false(Bool(order.hook))
    var command: List[String] = ["/usr/local/bin/svc", "update-hook"]
    var hooked = _order_of(Optional[Target](_hooked(command)))
    assert_equal(hooked.hook.value(), "/usr/local/bin/svc")
    assert_false(Bool(_order_of(Optional[Target](_hooked(List[String]()))).hook))


# Proves a hook command whose program is not an absolute path is manifest_invalid. Catches a relative hook program being read as
# an order.
def test_a_relative_hook_program_is_manifest_invalid() raises:
    var command: List[String] = ["bin/svc"]
    var err = _refused(Optional[Target](_hooked(command)))
    assert_true(err.reason() == Reason.MANIFEST_INVALID)
    assert_equal(err.detail(), 'the hook command\'s program "bin/svc" is not an absolute path')


# Proves an order with no entry, or an entry naming a repository, a package version or an attestation, is order_invalid. Catches
# such an order being staged; each is `order_invalid` before anything runs.
def test_an_order_with_no_entry_or_a_repository_a_package_version_or_an_attestation_is_order_invalid() raises:
    var details = List[String]()
    var found = List[Failure]()
    found.append(_refused(None))
    details.append("a macos-pkg order carries no entry")
    var repository = _entry()
    repository.repository = Optional[String]("komira")
    found.append(_refused(Optional[Target](repository^)))
    details.append("a macos-pkg entry names a repository")
    var versioned = _entry()
    versioned.package_version = Optional[String]("1.0-1")
    found.append(_refused(Optional[Target](versioned^)))
    details.append("a macos-pkg entry names a package version")
    var attested = _entry()
    attested.attestation = Optional[Blob](Blob(String(DIGEST), UInt64(1), List[Location]()))
    found.append(_refused(Optional[Target](attested^)))
    details.append("a macos-pkg entry carries an attestation")
    for i in range(len(found)):
        assert_true(found[i].reason() == Reason.ORDER_INVALID, details[i])
        assert_true(found[i].reason().class_of() == Class.RELEASE)
        assert_true(found[i].reason().outcome() == Outcome.FAILED)
        assert_equal(found[i].detail(), details[i])


# Proves a manifest missing what macos-pkg needs is manifest_invalid, each with its text. Catches a manifest with no package, an
# empty package, a `run` entry that is no launchd label or no installer bounds being read as an order.
def test_a_manifest_missing_what_macos_pkg_needs_is_manifest_invalid() raises:
    var run: List[String] = [SERVICE]
    var bad_run: List[String] = ["a label"]
    var no_manifest = _target(None)
    var entries: List[Target] = [
        no_manifest^,
        _entry_with(None, run, _bounds()),
        _entry_with(Optional[String](""), run, _bounds()),
        _entry_with(Optional[String]("dev.svc.server"), bad_run, _bounds()),
        _entry_with(Optional[String]("dev.svc.server"), run, None),
    ]
    var label_error = String()
    try:
        _ = Label.parse("a label")
    except e:
        label_error = String(e)
    var details: List[String] = [
        "the entry carries no manifest",
        "the manifest names no package",
        "the manifest names no package",
        'the run label "a label": ' + label_error,
        "the manifest has no installer_bounds",
    ]
    for i in range(len(entries)):
        var err = _refused(Optional[Target](entries[i].copy()))
        assert_true(err.reason() == Reason.MANIFEST_INVALID, details[i])
        assert_equal(err.detail(), details[i])


# Proves a Mac announces macos-pkg only with both tools and a signer. Catches a Mac announcing `macos-pkg` without `installer`,
# without `pkgutil` or without a signer.
def test_a_mac_announces_macos_pkg_only_with_both_tools_and_a_signer() raises:
    var rig = Rig("order-announce")
    var host = rig.host()
    assert_false(announces(host, Optional[Signers](rig.signers.copy())), "no tool present")
    rig.write("/usr/sbin/installer", "", 0o755)
    assert_false(announces(host, Optional[Signers](rig.signers.copy())), "no pkgutil")
    rig.write("/usr/sbin/pkgutil", "", 0o755)
    assert_true(announces(host, Optional[Signers](rig.signers.copy())))
    assert_false(announces(host, None), "no signers file")
    rig.remove_file("/usr/sbin/installer")
    assert_false(announces(host, Optional[Signers](rig.signers.copy())), "no installer")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
