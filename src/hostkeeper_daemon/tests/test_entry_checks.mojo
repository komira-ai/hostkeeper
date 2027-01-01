# =============================================================================
# test_entry_checks.mojo -- the entry an order carries and the files the host build reads: an order's entry is judged before
# anything is staged, an order with none is refused before any port, and the installers the daemon announces are the ones its
# receipt check lists.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/entry_checks.rs (packages.md sections 3.3, 4.4 and 7.4), ten of its thirteen tests:
# an_entry_whose_digest_is_not_the_orders_package_digest_is_order_invalid,
# a_macos_pkg_entry_with_an_attestation_is_order_invalid_and_one_without_is_not,
# a_location_that_breaks_the_locator_or_store_grammar_is_order_invalid_and_nothing_is_run,
# an_installer_the_daemon_does_not_list_is_deferred_and_nothing_is_run,
# an_entry_with_no_manifest_is_manifest_invalid_before_any_stage,
# a_manifest_that_needs_a_newer_daemon_is_daemon_too_old_before_any_stage,
# every_verb_that_names_a_package_judges_its_entry_before_it_stages, an_order_without_an_entry_is_refused_before_any_port,
# an_announced_installer_with_no_ports_is_failed_before_any_tool and
# the_installers_announced_are_the_ones_the_receipt_check_lists.
#
# Not ported: an_unsound_signers_file_refuses_the_start_naming_the_file, a_missing_signers_file_starts_and_a_sound_one_loads and
# only_a_mac_has_a_signers_file_path. They drive the Mac's `macos-pkg.toml` (`HostFiles.macos_pkg_signers`, `load_signers`,
# `SIGNERS_FILE`, `StartError.MacosPkg`), which this daemon does not have until the macOS installer (step H29): a `macos-pkg`
# entry is refused here as a Linux daemon refuses an installer it does not list.
#
# Every test runs on the apt host of the harness (`StdApt`: the repository installer's fake of apt and dpkg answers the tool
# runs of the daemon's step launcher). `_World.untouched` is what each refusal must leave: no tool of the package manager ran,
# no step record and no package directory were made.
# =============================================================================

from hostkeeper_install.announce import Announcement, Family
from hostkeeper_observe.fake_io import FakeCommandRunner
from hostkeeper_placed.rig import there
from hostkeeper_proto.agent import Order
from hostkeeper_proto.release import (
    Blob,
    Container,
    Location,
    Manifest,
    Param,
    Place,
    Target,
)
from hostkeeper_release.grammar import check_locator
from hostkeeper_release.installer import Installer
from hostkeeper_steps._sys import join, mkdir_p, write_atomic
from std.sys.info import CompilationTarget
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_daemon.entry import MACOS_PKG_ATTESTED
from hostkeeper_daemon.host_files import HostFiles
from hostkeeper_daemon.host_ports import host_ports_systemd
from hostkeeper_daemon.platform import PlatformKind
from hostkeeper_daemon.refusal import Refusal
from hostkeeper_daemon.reply import Reply
from hostkeeper_daemon.testing_apt import APT_SERVICE, StdApt, TestDaemon, apt_entry
from hostkeeper_daemon.testing_assert import snapshot
from hostkeeper_daemon.testing_orders import (
    d,
    digest,
    force_order,
    force_rollback_order,
    install_order,
    own_version,
    update_order,
    with_entry,
)
from hostkeeper_hook import Class, Phase, Verdict
from hostkeeper_steps.record import RECORD_FILE

comptime VERSION = "1.5.0"


def _location(store: String, locator: String) -> Location:
    return Location(store, locator)


def _blob(locator: String) -> Blob:
    """An attestation blob of the digest `d()` with one location of the channel store."""
    var locations = List[Location]()
    locations.append(_location("channel", locator))
    return Blob(d(), UInt64(1), locations^)


def _not_listed() -> Reply:
    """What an entry of an installer the daemon does not list is answered: deferred for a second, with the reason."""
    return Reply.finished(
        Verdict.deferred(Optional[UInt64](UInt64(1))),
        Optional[String]("installer_not_listed"),
        False,
    )


def _is_order_invalid(reply: Reply) -> Bool:
    var refusal = reply.refusal()
    return Bool(refusal) and refusal.value() == Refusal.ORDER_INVALID


def _no_record(apt: StdApt, service: String) -> Bool:
    return not there(apt.rig.state + "/" + service + "/" + RECORD_FILE)


struct _World(Copyable, Movable):
    """A host that announces apt, an entry of the service whose digest is the order's, and the order's package digest."""

    var apt: StdApt
    var entry: Target

    def __init__(out self, name: String) raises:
        self.apt = StdApt.new(name)
        self.entry = apt_entry(String(VERSION) + "-1", d())

    def daemon(self) raises -> TestDaemon:
        return self.apt.daemon()

    def install(self, entry: Target) -> Order:
        """An `install` of the service carrying `entry`."""
        return with_entry(install_order(APT_SERVICE, VERSION, d(), 1), entry)

    def untouched(self) raises:
        """Nothing was run, staged or written for the order: no tool of the package manager ran, no step record and no package
        directory were made."""
        assert_equal(len(self.apt.host.calls()), 0, "no tool ran")
        assert_true(_no_record(self.apt, APT_SERVICE), "no step record")
        assert_false(there(self.apt.rig.packages_dir + "/" + APT_SERVICE), "no package directory")


# Proves an entry whose digest is not the order's `package_digest` is refused `order_invalid` and nothing is run, staged or
# written. Catches such an entry being staged or run.
def test_an_entry_whose_digest_is_not_the_orders_package_digest_is_order_invalid() raises:
    var world = _World("entries-digest")
    var daemon = world.daemon()
    var wrong = world.entry.copy()
    wrong.digest = digest("cd")
    var reply = daemon.order(world.install(wrong))
    assert_true(_is_order_invalid(reply), String(reply))
    world.untouched()


# Proves a `macos-pkg` entry that carries an attestation is refused `order_invalid` with the daemon's text, nothing run or
# written, and the same entry with no attestation is not `order_invalid` (this daemon does not list `macos-pkg`, so it is
# deferred `installer_not_listed`). Catches an attested `macos-pkg` entry being staged, or deferred as though it could be checked.
def test_a_macos_pkg_entry_with_an_attestation_is_order_invalid_and_one_without_is_not() raises:
    var world = _World("entries-macos-pkg-attested")
    var daemon = world.daemon()
    var attested = world.entry.copy()
    attested.installer = "macos-pkg"
    attested.attestation = Optional[Blob](_blob("pkg/x.sigstore.json"))
    var reply = daemon.order(world.install(attested))
    assert_true(_is_order_invalid(reply), String(reply))
    assert_equal(reply.kind, Reply.REFUSED, "a refusal: " + String(reply))
    assert_equal(reply.detail, MACOS_PKG_ATTESTED)
    world.untouched()
    var bare = attested.copy()
    bare.attestation = Optional[Blob]()
    var again = daemon.order(world.install(bare))
    assert_false(_is_order_invalid(again), String(again))
    world.untouched()


# Proves a location that leaves its store is refused `order_invalid` with the grammar's own words and nothing is run: a locator
# with `..`, `%`, a scheme, `//`, a query or 1025 bytes, in the artifact's locations or the attestation's, and a store name that
# is not one. Catches a location that leaves its store being used.
def test_a_location_that_breaks_the_locator_or_store_grammar_is_order_invalid_and_nothing_is_run() raises:
    var locators = List[String]()
    locators.append("a/../b")
    locators.append("a%2Fb")
    locators.append("https:evil.example/x")
    locators.append("a//b")
    locators.append("a?x=1")
    locators.append(String("a") * 1025)
    var world = _World("entries-locators")
    var daemon = world.daemon()
    var with_blob = world.entry.copy()
    with_blob.attestation = Optional[Blob](_blob("pkg/x.sigstore.json"))
    for n in range(len(locators)):
        var locator = locators[n].copy()
        var artifact = with_blob.copy()
        artifact.locations.append(_location("channel", locator))
        var bundle = with_blob.copy()
        var blob = bundle.attestation.value().copy()
        blob.locations.append(_location("channel", locator))
        bundle.attestation = Optional[Blob](blob^)
        var entries = List[Target]()
        entries.append(artifact^)
        entries.append(bundle^)
        for entry in entries:
            var order = with_entry(install_order(APT_SERVICE, VERSION, d(), UInt64(n + 1)), entry)
            var reply = daemon.order(order)
            assert_true(_is_order_invalid(reply), locator + ": " + String(reply))
            assert_equal(reply.kind, Reply.REFUSED, "a refusal: " + String(reply))
            var why = String()
            var broke = False
            try:
                check_locator(locator)
            except e:
                broke = True
                why = String(e)
            assert_true(broke, "the locator breaks a rule")
            assert_true(why in reply.detail, reply.detail)
            world.untouched()
    var entry = world.entry.copy()
    entry.locations.append(_location("Bad_Store", "a/b"))
    var reply = daemon.order(world.install(entry))
    assert_true(_is_order_invalid(reply), String(reply))
    world.untouched()


def _archive_entry() -> Target:
    """An artifact entry of the archive installer, as an A24 coordinator still lists it."""
    var manifest = Manifest(
        Optional[String](),
        None,
        List[String](),
        Optional[String](),
        List[Place](),
        Dict[String, Param](),
        "0.1.0",
        List[Container](),
        None,
        None,
    )
    return Target(
        "hostkeeper-archive",
        List[Location](),
        d(),
        UInt64(1),
        Optional[Blob](),
        Optional[Manifest](manifest^),
        Optional[String](),
        Optional[String](),
    )


# Proves an installer the daemon does not list is deferred for a second with the reason `installer_not_listed`, not
# `manifest_invalid`, nothing run and nothing written: an entry of `tarball`, `deb` and of a name no daemon knows, and one of
# `hostkeeper-archive` (an A24 coordinator still lists it). Catches an unlisted installer judged as a bad manifest or staged.
def test_an_installer_the_daemon_does_not_list_is_deferred_and_nothing_is_run() raises:
    var world = _World("entries-unlisted")
    var daemon = world.daemon()
    var installers = List[String]()
    installers.append("tarball")
    installers.append("deb")
    installers.append("some-future-installer")
    for installer in installers:
        var entry = world.entry.copy()
        entry.installer = installer.copy()
        assert_equal(daemon.order(world.install(entry)), _not_listed(), installer)
        world.untouched()
    assert_equal(daemon.order(world.install(_archive_entry())), _not_listed())
    world.untouched()


# Proves an entry with no manifest is refused `manifest_invalid` before anything is run. Catches such an entry reaching the stage.
def test_an_entry_with_no_manifest_is_manifest_invalid_before_any_stage() raises:
    var world = _World("entries-manifest")
    var daemon = world.daemon()
    var none = world.entry.copy()
    none.manifest = Optional[Manifest]()
    var reply = daemon.order(world.install(none))
    assert_true(reply.refusal() == Optional[Refusal](Refusal.MANIFEST_INVALID), String(reply))
    world.untouched()


# Proves a manifest whose `min_hostkeeper` is above the daemon's version is refused `daemon_too_old` before anything is run.
# Catches a daemon older than the manifest staging the package.
def test_a_manifest_that_needs_a_newer_daemon_is_daemon_too_old_before_any_stage() raises:
    var world = _World("entries-too-old")
    var daemon = world.daemon()
    var entry = world.entry.copy()
    var manifest = entry.manifest.value().copy()
    manifest.min_hostkeeper = "9.0.0"
    entry.manifest = Optional[Manifest](manifest^)
    var reply = daemon.order(world.install(entry))
    assert_true(reply.refusal() == Optional[Refusal](Refusal.DAEMON_TOO_OLD), String(reply))
    world.untouched()


def _four_orders(entry: Target, n: UInt64) -> List[Order]:
    """`update`, `force_rollback`, `install` and `force` carrying `entry`, as the Rust `orders` closure."""
    var orders = List[Order]()
    orders.append(with_entry(update_order("web", "2.0.0", d(), n), entry))
    orders.append(with_entry(force_rollback_order("web", "2.0.0", d(), n), entry))
    orders.append(with_entry(install_order("fresh", "1.0.0", d(), n), entry))
    orders.append(with_entry(force_order("web", "2.0.0", d(), n, 0), entry))
    return orders^


# Proves `update`, `force_rollback`, `install` and `force` each refuse an entry whose digest is not the order's with
# `order_invalid` and defer an entry of an installer not listed, nothing run for any of them. Catches a verb that skips the
# entry's checks.
def test_every_verb_that_names_a_package_judges_its_entry_before_it_stages() raises:
    var world = _World("entries-verbs")
    _ = world.apt.rig.add("web", "2.0.0")
    var calls = len(world.apt.host.calls())
    var daemon = world.daemon()
    var wrong_digest = world.entry.copy()
    wrong_digest.digest = digest("cd")
    var tarball = world.entry.copy()
    tarball.installer = "tarball"
    for order in _four_orders(wrong_digest, 1):
        var reply = daemon.order(order)
        assert_true(_is_order_invalid(reply), order.order_id + ": " + String(reply))
    for order in _four_orders(tarball, 1):
        assert_equal(daemon.order(order), _not_listed(), order.order_id)
    assert_equal(len(world.apt.host.calls()), calls, "no tool ran")


# Proves an order with no entry (`update`, `force_rollback`, `install`, `force`, and the update of hostkeeper itself) is refused
# `order_invalid` before any tool of the package manager runs and before anything is staged, written or recorded. Catches an
# order with no entry reaching a port.
def test_an_order_without_an_entry_is_refused_before_any_port() raises:
    var world = _World("entries-none")
    _ = world.apt.rig.add("web", "2.0.0")
    _ = world.apt.rig.add("hostkeeper", "0.2.0")
    var calls = len(world.apt.host.calls())
    var before = snapshot(world.apt.rig.packages_dir)
    var daemon = world.daemon()
    var orders = List[Order]()
    orders.append(update_order("web", "2.0.0", d(), 1))
    orders.append(force_rollback_order("web", "2.0.0", d(), 2))
    orders.append(install_order("fresh", "1.0.0", d(), 3))
    orders.append(force_order("web", "2.0.0", d(), 4, 0))
    orders.append(update_order("hostkeeper", "0.2.0", d(), 5))
    for order in orders:
        var reply = daemon.order(order)
        assert_true(_is_order_invalid(reply), order.order_id + ": " + String(reply))
    assert_equal(len(world.apt.host.calls()), calls, "no tool ran")
    assert_equal(snapshot(world.apt.rig.packages_dir), before)
    assert_true(_no_record(world.apt, "web"))
    assert_true(_no_record(world.apt, "fresh"))


# Proves an entry of `macos-pkg` on a daemon that announces it but holds none of its ports (a host that is no Mac with its
# signers file, installer and pkgutil) ends `Failed` before the commit, class `environment`, reason `io_error`, nothing run.
# Catches such an entry being staged. (An installer's name this build has no steps of is no installer of the receipt check: it
# is never announced.)
def test_an_announced_installer_with_no_ports_is_failed_before_any_tool() raises:
    var world = _World("entries-no-backend")
    var ports = world.apt.ports()
    var installers = List[Installer]()
    installers.append(Installer.MACOS_PKG)
    ports.announcement = Announcement(installers^, Optional[Family]())
    var daemon = world.apt.rig.daemon_with(ports^)
    var mac = world.entry.copy()
    mac.installer = "macos-pkg"
    mac.repository = Optional[String]()
    mac.package_version = Optional[String]()
    assert_equal(
        daemon.order(world.install(mac)),
        Reply.finished(
            Verdict.failed(Phase.BEFORE_COMMIT, Class.ENVIRONMENT),
            Optional[String]("io_error"),
            False,
        ),
    )
    world.untouched()


# Proves the heartbeat and the receipt check list the same installers, and a start decides them from the host: the host's ports
# announce no installer on their own (a host with no repository entry announces none), its family `deb` comes from the
# `os-release` under the files' `os_root` (no file: no family), the daemon holds that announcement for every heartbeat of its
# start, and the receipt check judges an entry against the same list (`apt`, which the host did not announce, is
# `installer_not_listed`). Catches the two lists differing.
def test_the_installers_announced_are_the_ones_the_receipt_check_lists() raises:
    var world = _World("entries-announce")
    var root = world.apt.rig.dir.path
    var files = HostFiles.for_platform(PlatformKind.LINUX)
    files.repositories = Optional[String]()
    files.console = None
    files.os_root = root + "/os"
    files.stores = root + "/no-stores.toml"
    files.pki = root + "/pki"
    var none = host_ports_systemd(
        world.apt.rig.daemon_config(), world.apt.rig.settings(), files, own_version(), FakeCommandRunner()
    ).announcement.copy()
    assert_equal(len(none.names()), 0)
    assert_false(Bool(none.family))
    var etc = join(files.os_root, "etc")
    mkdir_p(etc)
    var text = String("ID=debian\n")
    write_atomic(etc, "os-release", text.as_bytes())
    var debian = host_ports_systemd(
        world.apt.rig.daemon_config(), world.apt.rig.settings(), files, own_version(), FakeCommandRunner()
    ).announcement.copy()
    assert_equal(len(debian.names()), 0)
    # A Mac never reads os-release, so it has no family whatever the file says.
    comptime if CompilationTarget.is_macos():
        assert_false(Bool(debian.family))
    else:
        assert_true(Bool(debian.family) and debian.family.value() == Family.DEB)
    assert_true(root.byte_length() > 0 and world.apt.rig.dir.path.byte_length() > 0, "the world outlives the reads: its scratch directory goes with its last use")

    var other = _World("entries-announce-daemon")
    var daemon = other.daemon()
    var names = List[String]()
    names.append("apt")
    assert_equal(daemon.ctx.ports.announcement_port().names(), names)
    var bare = other.apt.rig.daemon_with(other.apt.rig.ports())
    assert_equal(len(bare.ctx.ports.announcement_port().names()), 0)
    assert_equal(bare.order(other.install(other.entry)), _not_listed())
    other.untouched()


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
