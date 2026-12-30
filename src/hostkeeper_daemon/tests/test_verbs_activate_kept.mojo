# =============================================================================
# test_verbs_activate_kept.mojo -- `hostkeeper activate` over what the host keeps: the order of the versions it keeps, a seal with
# no version beside it, a lock another force holds, and a seal that does not parse or names no package digest.
# =============================================================================
#
# The port of the paths of crates/hostkeeper-daemon/src/verbs/force/activate.rs (`kept`, `kept_target`, `activate`) that its tests
# (tests/activate.rs, ported as test_activate) do not reach: the tie of two seals written at the same instant, a seal left with
# no version directory, the `Err` of the lock, and the links of the `and_then` chain after `check_tree`. The Rust has no test of
# its own for them.
#
# Deviations from the Rust: the two links of the chain after `check_tree` (`Seal::parse`, `PackageDigest::new`) are the functions
# `parsed_seal` and `seal_package_digest` of verbs_activate, so that a test gives them a seal that does not parse and a seal that
# names no package digest: a tree that passed `check_tree` never shows either. The tie of `kept` is `_newer` over two `Sealed`
# values with one time, as no two seals a test writes are written at one instant of the filesystem's clock.
# Not ported: none.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config.names import Version
from hostkeeper_steps._sys import join, write_private
from hostkeeper_steps.layout import Layout
from hostkeeper_steps.prune import Sealed
from hostkeeper_steps.seal import Seal

from hostkeeper_daemon.locks import Holder, Package, ServiceGuard
from hostkeeper_daemon.order_types import HookedVerb, PackageDigest
from hostkeeper_daemon.refusal import Refusal
from hostkeeper_daemon.reply import Reply
from hostkeeper_daemon.testing_assert import name
from hostkeeper_daemon.testing_force import UNIT, WEB, link_of
from hostkeeper_daemon.testing_host import StdHost, TestDaemon, runs, unit
from hostkeeper_daemon.testing_orders import d
from hostkeeper_daemon.verbs_activate import _newer, activate, kept, parsed_seal, seal_package_digest


def _two_kept(label: String) raises -> StdHost:
    """`web` forced to 1.0.0 and then to 2.0.0, with no prune: 2.0.0 is `current`, 1.0.0 `previous`, both are kept whole."""
    var rig = StdHost.new(label)
    var old_units: List[String] = [UNIT, unit(WEB, "old")]
    var new_units: List[String] = [UNIT, unit(WEB, "new")]
    rig.manifest(WEB, "1.0.0", runs(WEB, "1.0.0", old_units))
    rig.manifest(WEB, "2.0.0", runs(WEB, "2.0.0", new_units))
    var daemon = rig.daemon()
    rig.forced(daemon, "1.0.0", 1)
    rig.forced(daemon, "2.0.0", 2)
    return rig^


def _held_by_a_force(daemon: TestDaemon, version: String) raises -> ServiceGuard:
    """The lock of `web`, taken as a force to `version` holds it."""
    var package = Package(HookedVerb.FORCE, Version.parse(version), PackageDigest.new(d()).value().copy())
    try:
        return daemon.ctx.locks.take(name(WEB), package)
    except taken:
        raise Error("the lock of web is held by " + String(taken))


def _unreadable_seal(bytes: Span[UInt8, _]) raises -> Reply:
    """The refusal `parsed_seal` raises for `bytes`; the test stops when it parses."""
    var version = Version.parse("1.0.0")
    try:
        _ = parsed_seal(name(WEB), version, bytes)
    except refused:
        return refused^
    raise Error("the seal parsed")


# Proves two versions staged at one instant are ordered by name, the greater first, and a version staged later is first whatever
# its name. Catches a tie of two seals that is broken the other way round, or not at all.
def test_two_versions_staged_at_one_instant_are_told_apart_by_name() raises:
    assert_true(_newer(Sealed("2.0.0", 7), Sealed("1.0.0", 7)))
    assert_false(_newer(Sealed("1.0.0", 7), Sealed("2.0.0", 7)))
    assert_true(_newer(Sealed("1.0.0", 8), Sealed("2.0.0", 7)))
    assert_false(_newer(Sealed("2.0.0", 7), Sealed("1.0.0", 8)))


# Proves a seal with no version directory beside it is not a kept version: the host keeps the two versions it has, newest staged
# first, and an activate to the seal's version is refused `not_kept` listing those two. Catches a seal alone taken for a kept
# version.
def test_a_seal_with_no_version_directory_is_not_kept() raises:
    var rig = _two_kept("activate-stray-seal")
    var layout = Layout.package(join(rig.packages_dir, WEB))
    write_private(layout.seal_path("9.9.9"), String("{}").as_bytes())
    var versions: List[String] = ["2.0.0", "1.0.0"]
    assert_equal(kept(layout), versions)
    var daemon = rig.daemon()
    assert_equal(
        activate(daemon.ctx, name(WEB), Version.parse("9.9.9"), False),
        Reply.refused(Refusal.NOT_KEPT, "web 9.9.9 is not kept on this host, which keeps 2.0.0 (current), 1.0.0"),
    )
    _ = rig^


# Proves an activate whose service lock another force holds is refused `busy` naming that force, and changes nothing: `current` still
# names 2.0.0 and the holder keeps the lock. Catches an activate that switches under a lock it was refused.
def test_an_activate_while_another_force_holds_the_lock_is_busy() raises:
    var rig = _two_kept("activate-locked")
    var daemon = rig.daemon()
    var guard = _held_by_a_force(daemon, "9.0.0")
    var other = Package(HookedVerb.FORCE, Version.parse("9.0.0"), PackageDigest.new(d()).value().copy())
    var reply = activate(daemon.ctx, name(WEB), Version.parse("1.0.0"), False)
    assert_equal(reply, Reply.refused(Refusal.BUSY, "web is locked by " + String(Holder.of_package(other))))
    assert_equal(link_of(rig, WEB, "current"), Optional[String]("2.0.0"))
    guard^.release()
    assert_false(Bool(daemon.ctx.locks.holder(name(WEB))))
    _ = rig^


# Proves a seal that does not parse is refused `release_unreadable` naming the service, the version and why, and a seal that does
# parse is given back as it is. Catches a version with a damaged seal that is switched to.
def test_a_seal_that_does_not_parse_is_unreadable() raises:
    var refused = _unreadable_seal(String("not a seal").as_bytes())
    assert_equal(refused.cause, Refusal.RELEASE_UNREADABLE)
    assert_equal(refused.kind, Reply.REFUSED)
    assert_true(
        refused.detail.startswith("web 1.0.0 is not as its seal says: "), refused.detail
    )
    var seal = Seal.new(d(), d())
    var text = seal.to_json()
    var parsed = parsed_seal(name(WEB), Version.parse("1.0.0"), text.as_bytes())
    assert_true(parsed == seal, "a seal that parses is given back")


# Proves a seal that names no package digest is refused `release_unreadable` with that reason, and one that names a digest gives
# it. Catches a version whose package digest is unknown being switched to.
def test_a_seal_that_names_no_package_digest_is_unreadable() raises:
    var version = Version.parse("1.0.0")
    var none = Seal(_tree=d(), _package=String())
    var refused = Optional[Reply]()
    try:
        _ = seal_package_digest(name(WEB), version, none)
    except reply:
        refused = Optional[Reply](reply^)
    assert_true(Bool(refused), "a seal with no package digest is refused")
    assert_equal(
        refused.value(),
        Reply.refused(Refusal.RELEASE_UNREADABLE, "web 1.0.0 is not as its seal says: its seal names no package digest"),
    )
    var digest = seal_package_digest(name(WEB), version, Seal.new(d(), d()))
    assert_equal(digest.as_str(), d())


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
