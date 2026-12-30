# =============================================================================
# test_repositories.mojo -- the repository configuration at the daemon's start and the entry's kind on receipt
# (packages-repositories.md sections 2.3, 3.1 and 4.1; packages-tests.md, "The repository configuration" and "Which installers a
# daemon announces"). The directory of repository entries is owned by root on a host, and these tests run as the user that runs
# them: the defects below are ones that root's own check refuses whoever the user is.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/repositories.rs, all seven tests:
# an_unsound_repositories_directory_refuses_the_start_naming_it, a_missing_repositories_directory_starts,
# only_a_linux_host_has_a_repositories_path, a_debian_host_announces_apt_with_a_repository_entry_and_not_without,
# the_start_gives_the_repository_installer_its_entries_and_directories, an_entry_of_the_wrong_kind_is_judged_on_receipt and
# an_apt_entry_not_listed_is_still_installer_not_listed.
#
# Not ported: none whole. Deviations from the Rust, all of the shape of the language:
#   * The start is `host_ports_systemd` over a `FakeCommandRunner` that stands for `systemctl` and is never asked, and its error is
#     read through a function that returns it (`_refusal`); the Mac's `HostFiles` fields (`macos_pkg_signers`, `managed_*`) do not
#     exist in this build (step H29), so `files` builds the five this build has.
#   * `repository.lock` is private to its type, so its place is read by taking the lock (`hold`) and looking for the file the lock
#     makes at `<state>/installer.lock`.
#   * `Daemon.new(.., Ports { announcement, ..rig.ports() })` is `rig.ports()` with its `announcement` replaced.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config._text import same_optional
from hostkeeper_config.daemon import DaemonConfig
from hostkeeper_hook import Step, Verdict
from hostkeeper_install.announce import Announcement, Family, OsHost, announce
from hostkeeper_install.repository_announce import APT_TOOLS, DPKG_STATUS
from hostkeeper_install.repository_config import Repositories, Repository, parse
from hostkeeper_install.version_fs import Owner
from hostkeeper_observe.fake_io import FakeCommandRunner
from hostkeeper_placed.rig import there
from hostkeeper_proto.agent import Order
from hostkeeper_proto.release import Blob, Location, Manifest, Target
from hostkeeper_release.installer import Installer
from hostkeeper_steps._sys import chmod, join, mkdir, mkdir_p, write_private

from hostkeeper_daemon.executor import Daemon
from hostkeeper_daemon.host_files import ConsoleFiles, HostFiles
from hostkeeper_daemon.host_ports import host_ports_systemd
from hostkeeper_daemon.platform import PlatformKind
from hostkeeper_daemon.refusal import Refusal
from hostkeeper_daemon.repositories import REPOSITORIES_DIR, announced, load
from hostkeeper_daemon.repository_ports import parent_path
from hostkeeper_daemon.reply import Reply
from hostkeeper_daemon.settings import EXIT_CONFIG, ROOT_UID, Settings
from hostkeeper_daemon.start_error import StartError
from hostkeeper_daemon.ports_systemd import SystemdPorts
from hostkeeper_daemon.testing_apt import manifest as apt_manifest
from hostkeeper_daemon.testing_launcher import NoHook
from hostkeeper_daemon.testing_orders import d, install_order, own_version, with_entry
from hostkeeper_daemon.testing_ports import TestPorts
from hostkeeper_daemon.testing_rig import PlainRig

comptime SERVICE = "mdm"
comptime VERSION = "1.0.0"


# The host files of a Linux host under `root`, with `repositories` as its entries' directory.
def _files(root: String, repositories: Optional[String]) -> HostFiles:
    return HostFiles(
        join(root, "no-stores.toml"),
        join(root, "pki"),
        Optional[ConsoleFiles](),
        repositories,
        join(root, "os"),
    )


# The error of the start of the host's ports over `host`, none when it starts.
def _refusal(config: DaemonConfig, settings: Settings, host: HostFiles) -> Optional[StartError]:
    try:
        _ = host_ports_systemd(config, settings, host, own_version(), FakeCommandRunner())
    except e:
        return Optional[StartError](e^)
    return None


# The ports of the start over `host`; a start that is refused fails the test with the error.
def _start(config: DaemonConfig, settings: Settings, host: HostFiles) raises -> SystemdPorts[FakeCommandRunner]:
    try:
        return host_ports_systemd(config, settings, host, own_version(), FakeCommandRunner())
    except e:
        raise Error("the start is refused: " + String(e))


# `text` written as the file `file` below `root`, its directories made.
def _put(root: String, file: String, text: String) raises:
    var path = join(root, file)
    mkdir_p(parent_path(path))
    write_private(path, text.as_bytes())


# Makes a Debian host under `root` whose apt tools are present and whose installed apt is `version`.
def _debian_with_apt(root: String, version: String) raises:
    _put(root, "etc/os-release", "ID=debian\n")
    for tool in APT_TOOLS():
        _put(root, tool, "")
    _put(root, String(DPKG_STATUS), "Package: apt\nStatus: install ok installed\nVersion: " + version + "\n\n")


# One valid repository entry named `main`, as the loader would hold it.
def _one_repository(dir: String) raises -> Repositories:
    var text = (
        "Types: deb\nURIs: https://repo.example/debian\nSuites: stable\nComponents: main\nSigned-By: "
        + dir
        + "/main.gpg\n"
    )
    var entries = List[Repository]()
    try:
        entries.append(parse("main", text, dir))
    except e:
        raise Error("not a sound stanza: " + String(e))
    return Repositories(entries^)


# Proves a start refuses a repositories directory it cannot trust and names it: a directory that is writable by others (and so, as
# the test's user, not owned by root either) is `StartError.REPOSITORIES` naming that directory, its text starting with the path,
# with the config's exit status, and the packages directory is not touched. A path that is a regular file is refused the same way.
# Catches a start that goes on past a repository configuration it cannot trust.
def test_an_unsound_repositories_directory_refuses_the_start_naming_it() raises:
    var rig = PlainRig.new("repositories-unsound", NoHook())
    var dir = rig.dir.join("repositories")
    mkdir(dir)
    chmod(dir, 0o777)
    var file = rig.dir.join("repositories-file")
    write_private(file, String("").as_bytes())
    var config = rig.daemon_config()
    var settings = rig.settings()
    var paths = List[String]()
    paths.append(dir)
    paths.append(file)
    for path in paths:
        var host = _files(rig.dir.path, Optional[String](path))
        var found = _refusal(config, settings, host)
        assert_true(Bool(found), "the start is refused: " + path)
        var error = found.value().copy()
        assert_equal(error.kind, StartError.REPOSITORIES, String(error))
        assert_equal(error.path, path)
        assert_true(String(error).startswith(path), String(error))
        assert_equal(error.exit_code(), EXIT_CONFIG)
        assert_false(there(rig.packages_dir), "the packages directory is not touched")


# Proves a host with no repositories directory starts, and announces no installer: a missing directory is no repository. Catches a
# missing directory being a defect that keeps a host from starting.
def test_a_missing_repositories_directory_starts() raises:
    var rig = PlainRig.new("repositories-missing", NoHook())
    mkdir_p(rig.packages_dir)
    var host = _files(rig.dir.path, Optional[String](rig.dir.join("no-repositories")))
    var ports = _start(rig.daemon_config(), rig.settings(), host)
    assert_equal(len(ports.announcement.names()), 0)


# Proves only a Linux host has a repositories path: systemd and OpenRC hosts name `/etc/hostkeeper/repositories`, a Mac names none
# and reads none (no entries, and no error for a path that is not there). Catches a Mac reading a directory it has no use for.
def test_only_a_linux_host_has_a_repositories_path() raises:
    var linux = Optional[String](String(REPOSITORIES_DIR))
    assert_true(same_optional(HostFiles.for_platform(PlatformKind.LINUX).repositories, linux))
    assert_true(same_optional(HostFiles.for_platform(PlatformKind.OPENRC).repositories, linux))
    assert_false(Bool(HostFiles.for_platform(PlatformKind.MACOS).repositories))
    var rig = PlainRig.new("repositories-mac", NoHook())
    var mac = _files(rig.dir.path, Optional[String]())
    assert_true(load(mac.repositories, ROOT_UID).is_empty())
    _ = rig^


# Proves a Debian host announces `apt` exactly when packages-repositories.md section 4.1 says: with its tools, an installed apt 2.6
# and one valid repository entry, the list is `apt`; with no repository entry, or with apt below 2.2, it is empty; the family is
# kept either way. Catches a host announcing `apt` with nothing to install from, or not announcing it when it could run it.
def test_a_debian_host_announces_apt_with_a_repository_entry_and_not_without() raises:
    var rig = PlainRig.new("repositories-announce", NoHook())
    var root = rig.dir.join("os")
    _debian_with_apt(root, "2.6.1")
    var base = announce(OsHost(False, root))
    assert_true(Bool(base.family) and base.family.value() == Family.DEB)
    var entries = _one_repository(rig.dir.join("repositories"))
    var found = announced(base.copy(), root, entries)
    var names = found.names()
    assert_equal(len(names), 1)
    assert_equal(names[0], "apt")
    assert_true(Bool(found.family) and found.family.value() == Family.DEB)

    var none = announced(base.copy(), root, Repositories())
    assert_equal(len(none.names()), 0)
    _debian_with_apt(root, "2.1.9")
    var old = announced(base.copy(), root, entries)
    assert_equal(len(old.names()), 0)
    # The rig's scratch directory goes with its last use, which would be above.
    _ = rig^


# Proves the start hands the repository installer the entries it loaded and the host's directories: a host with no repositories
# directory gives no entry, the packages directory its own, the work directories and the installer lock beside it, and `/` as the
# root. Catches a repository installer that stages against another directory than the daemon's packages, or with entries the start
# did not check.
def test_the_start_gives_the_repository_installer_its_entries_and_directories() raises:
    var rig = PlainRig.new("repositories-ports", NoHook())
    mkdir_p(rig.packages_dir)
    var host = _files(rig.dir.path, Optional[String](rig.dir.join("no-repositories")))
    var ports = _start(rig.daemon_config(), rig.settings(), host)
    ref repository = ports.repository
    assert_true(repository.repositories.snapshot().is_empty())
    assert_equal(repository.packages_dir, rig.packages_dir)
    assert_true(repository.owner == Owner.root())
    var state = parent_path(rig.packages_dir)
    assert_equal(repository.dirs.work, join(state, "apt"))
    assert_equal(repository.dirs.root, "/")
    var held = repository.lock.hold()
    assert_true(there(join(state, "installer.lock")), "the installer lock is beside the packages directory")
    _ = held^
    _ = rig^


# The manifest of `apt` for the package `mdm`: it runs no unit.
def _apt_manifest_of_mdm() -> Manifest:
    var made = apt_manifest()
    made.package = Optional[String](String(SERVICE))
    made.run = List[String]()
    return made^


# The entry of `apt` naming the repository `main`.
def _apt_entry() -> Target:
    return Target(
        Installer.APT.as_str(),
        List[Location](),
        d(),
        UInt64(0),
        Optional[Blob](),
        Optional[Manifest](_apt_manifest_of_mdm()),
        Optional[String]("main"),
        Optional[String]("1.0.0-1"),
    )


# A daemon over the rig whose announcement lists `installers`.
def _daemon_announcing(rig: PlainRig, var installers: List[Installer]) raises -> Daemon[TestPorts[NoHook]]:
    var ports = rig.ports()
    ports.announcement = Announcement(installers^, Optional[Family](Family.DEB))
    return rig.daemon_with(ports^)


# The install of `mdm` carrying `entry`.
def _order(entry: Target) -> Order:
    return with_entry(install_order(SERVICE, VERSION, d(), 1), entry)


# Whether the step record of `mdm` is there.
def _has_record(rig: PlainRig) -> Bool:
    try:
        _ = rig.record(SERVICE)
        return True
    except:
        return False


# No tool of the package manager ran, no step ran and nothing was written for the service.
def _untouched(rig: PlainRig) raises:
    assert_equal(len(rig.launcher.steps(SERVICE)), 0)
    assert_false(_has_record(rig), "no step record")
    assert_false(there(join(rig.packages_dir, SERVICE)))


# Proves the entry's kind is judged on receipt, after the installer is known to be listed: with a daemon that lists `apt`, an apt
# entry that names no repository is deferred `coordinator_too_old` for 300 seconds, an apt entry that names a location, bytes or an
# attestation is refused `order_invalid`; none stages or writes anything. Catches an entry of the wrong kind reaching the package
# port.
def test_an_entry_of_the_wrong_kind_is_judged_on_receipt() raises:
    var rig = PlainRig.new("repositories-kind", NoHook())
    var listed = List[Installer]()
    listed.append(Installer.APT)
    var daemon = _daemon_announcing(rig, listed^)

    var no_repository = _apt_entry()
    no_repository.repository = Optional[String]()
    assert_equal(
        daemon.order(_order(no_repository)),
        Reply.finished(
            Verdict.deferred(Optional[UInt64](UInt64(300))),
            Optional[String]("coordinator_too_old"),
            False,
        ),
    )
    var located = _apt_entry()
    located.locations.append(Location("channel", "pkg/mdm.deb"))
    var sized = _apt_entry()
    sized.bytes = UInt64(5)
    var wrong = List[Target]()
    wrong.append(located^)
    wrong.append(sized^)
    for entry in wrong:
        var reply = daemon.order(_order(entry))
        var refusal = reply.refusal()
        assert_true(Bool(refusal) and refusal.value() == Refusal.ORDER_INVALID, String(reply))
    _untouched(rig)


# Proves the listing is judged before the kind: with a daemon that lists no installer, an apt entry (whatever its kind defects) is
# `installer_not_listed`, deferred for one second, not `coordinator_too_old` or `order_invalid`; a sound apt entry reaches no step
# either. Catches the kind check answering for an installer the daemon does not list.
def test_an_apt_entry_not_listed_is_still_installer_not_listed() raises:
    var rig = PlainRig.new("repositories-not-listed", NoHook())
    var daemon = _daemon_announcing(rig, List[Installer]())
    var not_listed = Reply.finished(
        Verdict.deferred(Optional[UInt64](UInt64(1))),
        Optional[String]("installer_not_listed"),
        False,
    )
    var no_repository = _apt_entry()
    no_repository.repository = Optional[String]()
    var entries = List[Target]()
    entries.append(_apt_entry())
    entries.append(no_repository^)
    for entry in entries:
        assert_equal(daemon.order(_order(entry)), not_listed)
    _untouched(rig)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
