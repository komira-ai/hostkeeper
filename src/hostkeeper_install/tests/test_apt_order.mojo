# =============================================================================
# test_apt_order.mojo -- what an order asks of the repository installer: the entry's shape
# against its installer's kind (packages-repositories.md section 2.3) and the manifest rules of
# a repository entry (section 3.4, packages-native.md section 10.2).
# =============================================================================
#
# The port of crates/hostkeeper-install/tests/apt/order.rs (all ten tests, under the same
# names). `Order.from_entry` takes the backend as a type parameter (`Order.from_entry(Apt(),
# service, version, entry, max_package_bytes)`) and raises `Failure`. The Rust edits of a
# `Target` in a table of boxed closures are `_edit(which, target)`, an if-chain by the number of
# the case, named by `_edit_names()`. A `Target` is built with all its fields, as
# `hostkeeper_proto.release` makes one.
#
# New in the Mojo port: the text of each refusal of the manifest's rules, and of the entry for another
# installer, by exact equality where Rust asserts only the reason (and two of the run-unit texts).
#
# No fixture file is read.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config.names import ServiceName, Version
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
from hostkeeper_release.installer import Installer
from hostkeeper_testkit.release_manifests import container, place, text

from hostkeeper_install.apt import Apt
from hostkeeper_install.fakes_env import assert_failure
from hostkeeper_install.repository import Order, judge_kind
from hostkeeper_install.repository_outcome import Class, Failure, Outcome, Reason

comptime PIN = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"


def _hook() -> Hook:
    """`Hook::default()`: no command, no boot step, no bounds."""
    return Hook(
        List[String](),
        Optional[String](),
        None,
        UInt64(0),
        None,
        None,
        Optional[String](),
        Optional[String](),
        None,
    )


def _bounds(stage: Int, activate: Int, remove: Int) -> Optional[InstallerBounds]:
    return Optional[InstallerBounds](InstallerBounds(UInt64(stage), UInt64(activate), UInt64(remove)))


def _entry() -> Target:
    var run: List[String] = ["mdm.service"]
    var manifest = Manifest(
        Optional[String]("mdm"),
        Optional[Hook](_hook()),
        run^,
        Optional[String](),
        List[Place](),
        Dict[String, Param](),
        "",
        List[Container](),
        _bounds(60, 120, 30),
        None,
    )
    return Target(
        "apt",
        List[Location](),
        String(PIN),
        UInt64(0),
        Optional[Blob](),
        Optional[Manifest](manifest^),
        Optional[String]("main"),
        Optional[String]("1.4.0-1"),
    )


def _units(count: Int) -> List[String]:
    var out = List[String]()
    for n in range(count):
        out.append("mdm-" + String(n) + ".service")
    return out^


def _order(target: Target) raises -> Order:
    var service = ServiceName.parse("mdm")
    var version = Version.parse("1.4.0")
    return Order.from_entry(Apt(), service, version, target, UInt64(4096))


def _failure_of(target: Target) raises -> Optional[Failure]:
    """The failure the entry is refused with; none when it is taken."""
    var service = ServiceName.parse("mdm")
    var version = Version.parse("1.4.0")
    try:
        _ = Order.from_entry(Apt(), service, version, target, UInt64(4096))
    except e:
        return Optional[Failure](e.copy())
    return Optional[Failure]()


def _refused(target: Target, reason: Reason) raises -> Failure:
    """The failure the entry is refused with, which must be of `reason`; raises when the entry is taken."""
    var found = _failure_of(target)
    if not found:
        raise Error("taken: the entry was accepted")
    assert_true(found.value().reason() == reason, String(found.value()))
    return found.take()


def _hook_with_command(command: List[String]) -> Hook:
    var hook = _hook()
    hook.command = command.copy()
    return hook^


def _edit_names() -> List[String]:
    var out: List[String] = [
        "no manifest",
        "no package",
        "a package in capitals",
        "a one-letter package",
        "no package version",
        "a version of a letter first",
        "a version with a space",
        "a hook command led by a relative path",
        "a place entry",
        "a container",
        "no run unit and no hook command",
        "65 run units",
        "no bounds",
        "a stage bound of 0",
        "an activate bound of 0",
        "a remove bound of 0",
    ]
    return out^


def _edit(which: Int, mut target: Target):
    """Breaks the rule of case `which` (named by `_edit_names`) in the good entry `target`."""
    if which == 0:
        target.manifest = Optional[Manifest]()
    elif which == 1:
        target.manifest.value().package = Optional[String]()
    elif which == 2:
        target.manifest.value().package = Optional[String]("Mdm")
    elif which == 3:
        target.manifest.value().package = Optional[String]("m")
    elif which == 4:
        target.package_version = Optional[String]()
    elif which == 5:
        target.package_version = Optional[String]("v1")
    elif which == 6:
        target.package_version = Optional[String]("1 0")
    elif which == 7:
        var command: List[String] = ["bin/x"]
        target.manifest.value().hook = Optional[Hook](_hook_with_command(command))
    elif which == 8:
        var places = List[Place]()
        places.append(place("file", "a", "/b"))
        target.manifest.value().place = places^
    elif which == 9:
        var containers = List[Container]()
        containers.append(container())
        target.manifest.value().containers = containers^
    elif which == 10:
        target.manifest.value().run = List[String]()
    elif which == 11:
        target.manifest.value().run = _units(65)
    elif which == 12:
        target.manifest.value().installer_bounds = Optional[InstallerBounds]()
    elif which == 13:
        target.manifest.value().installer_bounds = _bounds(0, 1, 1)
    elif which == 14:
        target.manifest.value().installer_bounds = _bounds(1, 0, 1)
    else:
        target.manifest.value().installer_bounds = _bounds(1, 1, 0)


# Proves a good entry is accepted, and the order carries the entry's repository, package,
# version, pin, run units, bounds and the daemon's package limit, and no hook program for an
# entry with no command; boot and params are not the order's (the built-in steps ignore them).
# Catches an order that loses a field of the entry, or takes a program from a hook with no
# command.
def test_a_good_entry_is_an_order() raises:
    var target = _entry()
    var hook = _hook()
    hook.boot = Optional[String]("migrate")
    target.manifest.value().hook = Optional[Hook](hook^)
    target.manifest.value().params["level"] = text("1")
    var order = _order(target)
    assert_equal(order.repository, "main")
    assert_equal(order.package, "mdm")
    assert_equal(order.package_version, "1.4.0-1")
    assert_equal(order.pin, PIN)
    assert_equal(len(order.run), 1)
    assert_equal(order.run[0], "mdm.service")
    assert_false(Bool(order.hook))
    assert_equal(order.bounds.stage, 60)
    assert_equal(order.bounds.activate, 120)
    assert_equal(order.bounds.remove, 30)
    assert_equal(order.max_package_bytes, 4096)
    assert_equal(order.service.as_str(), "mdm")
    assert_equal(order.version.as_str(), "1.4.0")
    var plain = _order(_entry())
    assert_false(Bool(plain.hook))


# Proves a hook command led by an absolute path is accepted, and the order carries the program,
# `command[0]`; the arguments after it are the daemon's.
# Catches a program that is dropped, or an argument taken for the program.
def test_a_hook_command_led_by_an_absolute_path_is_carried() raises:
    var target = _entry()
    var command: List[String] = ["/usr/bin/mdm", "update-hook"]
    target.manifest.value().hook = Optional[Hook](_hook_with_command(command))
    var order = _order(target)
    assert_equal(order.hook.value(), "/usr/bin/mdm")


# Proves an entry for another installer is `order_invalid`, and so is one that names an artifact
# (locations, bytes or an attestation), failed, release.
# Catches an entry for another installer taken by this backend, or an artifact's fields ignored.
def test_the_entry_must_be_the_backends_and_name_no_artifact() raises:
    var other = _entry()
    other.installer = "tarball"
    var failure = _refused(other, Reason.ORDER_INVALID)
    assert_equal(failure.detail(), 'the entry is for "tarball", not apt')
    var located = _entry()
    var locations = List[Location]()
    locations.append(Location("s", "l"))
    located.locations = locations^
    var sized = _entry()
    sized.bytes = 1
    var attested = _entry()
    attested.attestation = Optional[Blob](Blob(String(PIN), UInt64(1), List[Location]()))
    var targets = List[Target]()
    targets.append(located^)
    targets.append(sized^)
    targets.append(attested^)
    for i in range(len(targets)):
        var refused = _refused(targets[i], Reason.ORDER_INVALID)
        assert_failure(refused, Reason.ORDER_INVALID, Class.RELEASE, Outcome.FAILED)


# Proves an entry with no repository is `coordinator_too_old`, deferred, environment.
# Catches an entry of a coordinator that dropped the field, failed as the release's.
def test_an_entry_without_a_repository_is_from_an_old_coordinator() raises:
    var target = _entry()
    target.repository = Optional[String]()
    var failure = _refused(target, Reason.COORDINATOR_TOO_OLD)
    assert_failure(failure, Reason.COORDINATOR_TOO_OLD, Class.ENVIRONMENT, Outcome.DEFERRED)


def _pin_without_first() -> String:
    var out = String("123456789abcdef")
    for _ in range(3):
        out += "0123456789abcdef"
    return out^


# Proves a pin that is not 64 lower-case hex digits is `order_invalid`.
# Catches a pin of 63 digits, of capitals, with a letter past f, or empty.
def test_a_bad_pin_is_refused() raises:
    var short = _pin_without_first()
    var upper = String()
    for _ in range(4):
        upper += "0123456789ABCDEF"
    var bad: List[String] = [short, upper, short + "g", ""]
    for pin in bad:
        var target = _entry()
        target.digest = pin.copy()
        _ = _refused(target, Reason.ORDER_INVALID)


# Proves each manifest rule of a repository entry is `manifest_invalid`: no manifest, no
# package, a package or a version outside dpkg's grammar, a hook command led by a relative path,
# `place` entries, containers, no run unit with no hook command and 65 of them, and missing or
# zero installer bounds; 1 and 64 run units are accepted.
# Catches a rule of the manifest that is not enforced, or a refusal of the wrong class.
def test_each_manifest_rule_is_manifest_invalid() raises:
    var names = _edit_names()
    for which in range(len(names)):
        var target = _entry()
        _edit(which, target)
        var found = _failure_of(target)
        assert_true(Bool(found), "taken: " + names[which])
        assert_failure(found.value(), Reason.MANIFEST_INVALID, Class.RELEASE, Outcome.FAILED)
    for count in range(1, 65, 63):
        var target = _entry()
        target.manifest.value().run = _units(count)
        assert_equal(len(_order(target).run), count)


# Proves an artifact installer's entry naming a repository or a package version is
# `order_invalid`, and one naming neither is accepted.
# Catches an artifact entry that carries a repository's fields into an order.
def test_an_artifact_entry_names_no_repository() raises:
    var artifact = _entry()
    artifact.repository = Optional[String]()
    artifact.package_version = Optional[String]()
    judge_kind(Installer.MACOS_PKG, artifact)
    var with_repository = artifact.copy()
    with_repository.repository = Optional[String]("main")
    var with_version = artifact.copy()
    with_version.package_version = Optional[String]("1-1")
    var targets = List[Target]()
    targets.append(with_repository^)
    targets.append(with_version^)
    for i in range(len(targets)):
        var refused = False
        try:
            judge_kind(Installer.MACOS_PKG, targets[i])
        except e:
            refused = True
            assert_failure(e, Reason.ORDER_INVALID, Class.RELEASE, Outcome.FAILED)
        assert_true(refused, "taken: an artifact entry naming a repository")
    judge_kind(Installer.APT, _entry())


def _config_entry(units: Int) -> Target:
    """The entry of a config package (hostgroups.md section 6.1): a hook command, and `run` units `units` of them."""
    var target = _entry()
    var command: List[String] = ["/usr/lib/mdm/config-hook", "update-hook"]
    target.manifest.value().hook = Optional[Hook](_hook_with_command(command))
    target.manifest.value().run = _units(units)
    return target^


# Proves an entry whose manifest names a hook command and no `run` unit, a config package's, is
# an order with no run unit and the hook's program, and that 1 and 64 units with a hook command
# are accepted too.
# Catches a config package refused `manifest_invalid` at the stage for its 0 run units.
def test_a_hook_command_with_no_run_unit_is_an_order() raises:
    var order = _order(_config_entry(0))
    assert_equal(len(order.run), 0)
    assert_equal(order.hook.value(), "/usr/lib/mdm/config-hook")
    for count in range(1, 65, 63):
        assert_equal(len(_order(_config_entry(count)).run), count)


# Proves an entry with no `run` unit and no hook command, which would change files and restart
# nothing, is still refused `manifest_invalid`, failed, release, and says why; so is one whose
# hook has an empty command, which names no program.
# Catches 0 run units accepted for every entry, not only one with a hook command.
def test_no_run_unit_and_no_hook_command_is_refused() raises:
    for which in range(2):
        var target = _config_entry(0)
        if which == 0:
            target.manifest.value().hook = Optional[Hook]()
        else:
            target.manifest.value().hook = Optional[Hook](_hook())
        var failure = _refused(target, Reason.MANIFEST_INVALID)
        assert_failure(failure, Reason.MANIFEST_INVALID, Class.RELEASE, Outcome.FAILED)
        assert_equal(
            String(failure),
            "manifest_invalid: the manifest has 0 run units and no hook command, not 1 to 64",
        )


# Proves 65 `run` units are refused `manifest_invalid` with a hook command as without one: the
# hook lowers the least count to 0, never the most.
# Catches a hook command that lifts the bound of 64 units.
def test_sixty_five_run_units_with_a_hook_command_are_refused() raises:
    var failure = _refused(_config_entry(65), Reason.MANIFEST_INVALID)
    assert_equal(String(failure), "manifest_invalid: the manifest has 65 run units, not 0 to 64")
    var plain = _config_entry(65)
    plain.manifest.value().hook = Optional[Hook]()
    assert_equal(
        String(_refused(plain, Reason.MANIFEST_INVALID)),
        "manifest_invalid: the manifest has 65 run units, not 1 to 64",
    )


# New in the Mojo port. Proves the text of the refusals of the entry's own rules: a hook
# command led by a relative path, `place` entries, containers, bounds that are not above 0,
# no manifest and no package, by exact equality where Rust asserts only the reason. Catches a
# refusal whose words an operator's report no longer matches.
def test_the_refusals_of_the_manifest_rules_say_what_is_wrong() raises:
    var texts: List[String] = [
        "manifest_invalid: the entry has no manifest",
        "manifest_invalid: the manifest names no package",
    ]
    for which in range(2):
        var target = _entry()
        _edit(which, target)
        assert_equal(String(_refused(target, Reason.MANIFEST_INVALID)), texts[which])
    var relative = _entry()
    _edit(7, relative)
    assert_equal(
        String(_refused(relative, Reason.MANIFEST_INVALID)),
        'manifest_invalid: the manifest\'s hook.command names "bin/x", not an absolute path',
    )
    var placed = _entry()
    _edit(8, placed)
    assert_equal(
        String(_refused(placed, Reason.MANIFEST_INVALID)),
        "manifest_invalid: the manifest has place entries; the package places its own files",
    )
    var boxed = _entry()
    _edit(9, boxed)
    assert_equal(
        String(_refused(boxed, Reason.MANIFEST_INVALID)),
        "manifest_invalid: the manifest has containers; a package runs no image",
    )
    var unbounded = _entry()
    _edit(13, unbounded)
    assert_equal(
        String(_refused(unbounded, Reason.MANIFEST_INVALID)),
        "manifest_invalid: the manifest has no installer bounds above 0",
    )
    var digest = _entry()
    digest.digest = String("zz")
    assert_equal(
        String(_refused(digest, Reason.ORDER_INVALID)),
        "order_invalid: the entry's digest is not 64 lower-case hex digits",
    )


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
