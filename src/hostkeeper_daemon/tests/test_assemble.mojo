# =============================================================================
# test_assemble.mojo -- the daemon put together: the order of the start (the registration socket, the sweep of package leftovers, the
# boot pass, the boot step and the readiness notice), the alerts of the parts of it that do not stop the start, and the host build's
# ports and files, built from paths alone.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/assemble.rs, 12 of its 13 tests:
# the_daemon_reaches_ready_only_after_the_boot_pass, orphans_are_removed_at_start, a_fetch_file_that_cannot_be_removed_is_an_alert,
# a_sweep_that_fails_or_a_packages_directory_that_cannot_be_used_is_an_alert,
# a_registration_socket_that_cannot_be_removed_stops_the_start, the_registration_socket_directory_is_updater_under_the_run_directory,
# the_host_ports_are_built_from_flags_and_files_without_the_network, the_start_of_the_host_build_stops_at_the_ports_it_cannot_build,
# a_linux_host_has_its_console_and_repositories, this_host_has_the_files_of_its_own_platform,
# a_config_with_a_release_channel_and_trusted_signers_still_starts_the_daemon and a_start_with_no_notifier_is_ready.
#
# Not ported: a_mac_has_its_managed_preferences_and_signers_and_no_console_or_repositories (macOS: the Mojo `HostFiles` carries no
# managed-preference, signers or `macos-pkg` fields until the Mac's step H29).
#
# How the Rust seams read here:
#
#   * The `Tap` launcher of the first test, which puts the mark `additive restore` in the placed log, is the scripted launcher's
#     `during_additive_mark`, which puts `hook restore` in it at the start of the boot step's run (the rig's ports hold a
#     `ScriptedLauncher`, which a `Tap` cannot replace). The readiness notice puts `ready` in the same log, as in Rust.
#   * `start_with(&settings, &files, OWN, &notifier, &Platform::linux())` is `start_via` with the Linux `FakeCliHost`; a build for
#     another platform than the host's has no `Platform` argument here, so the no-adapters error of a Mac is `check_supported`'s.
#   * `Rig` is `PlainRig`; `rig.store.add` is `rig.store.add`, and `rig.packages` (the path) is `rig.packages_dir`.
# =============================================================================

from std.sys.info import CompilationTarget
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from libc.path_calls import FileKind

from hostkeeper_observe.error import RunError
from hostkeeper_observe.fake_io import FakeCommandRunner
from hostkeeper_observe.ports import CommandOutput
from hostkeeper_placed.fakes import Event
from hostkeeper_steps._sys import IoError, chmod, join, list_names, lstat, mkdir_p, read_text, symlink, write_private
from hostkeeper_steps.fakes import Notes
from hostkeeper_steps.launcher import Bound, Invocation, StepCall
from hostkeeper_hook import Step

from hostkeeper_daemon.adapters import SYSTEMCTL_DEADLINE_MS
from hostkeeper_daemon.alerts import ALERT_START, alert_line
from hostkeeper_daemon.boot_types import BootReport, BootStep, Stage
from hostkeeper_daemon.cli_start import start_via
from hostkeeper_daemon.defaults import DEADMAN_POLL_SECS, GH_BINARY, PKI_DIR, SIGSTORE_TRUSTED_ROOT
from hostkeeper_daemon.host_files import AGETTY, ENROLLMENT_ISSUE, ConsoleFiles, HostFiles
from hostkeeper_daemon.host_ports import host_ports_systemd
from hostkeeper_daemon.notify import NoNotifier, ReadyNotifier
from hostkeeper_daemon.platform import HostPlatform, PlatformKind, check_supported
from hostkeeper_daemon.settings import EXIT_CONFIG, EXIT_FAILED, Settings
from hostkeeper_daemon.start import before_records, load_config, startup, startup_notifying
from hostkeeper_daemon.start_error import StartError
from hostkeeper_daemon.testing_assert import alerting, lines
from hostkeeper_daemon.testing_cli import FakeCliHost
from hostkeeper_daemon.testing_launcher import NoHook, PlacedLog
from hostkeeper_daemon.testing_manifest import manifest_with
from hostkeeper_daemon.testing_orders import d, own_version
from hostkeeper_daemon.testing_packages import FakeNotifier
from hostkeeper_daemon.testing_rig import PlainRig

comptime RESTORE = 'boot = "restore"'


struct _MarkReady(ReadyNotifier, Copyable, Movable):
    """A readiness notifier that puts a mark in the placed log, in its place among the writes and calls of the service manager, and
    then tells `inner`."""

    var inner: FakeNotifier
    var log: PlacedLog

    def __init__(out self, inner: FakeNotifier, log: PlacedLog):
        self.inner = inner.copy()
        self.log = log.copy()

    def ready(self) raises IoError:
        self.log.mark("ready")
        self.inner.ready()


def _make_dir(dir: String, mode: Int) raises:
    """`dir` and the directories above it, `dir` itself at `mode`."""
    mkdir_p(dir)
    chmod(dir, mode)


def _exists(path: String) raises -> Bool:
    """Whether anything is at `path`, a link included."""
    return Bool(lstat(path))


def _is_dir(path: String) raises -> Bool:
    """Whether a directory is at `path`."""
    var found = lstat(path)
    return Bool(found) and found.value().kind == FileKind.DIRECTORY


def _is_file(path: String) raises -> Bool:
    """Whether a regular file is at `path`."""
    var found = lstat(path)
    return Bool(found) and found.value().kind == FileKind.REGULAR


def _restoring_web(rig: PlainRig) raises:
    """`web` at 1.0.0 names the boot step `restore`, and runs from `current`."""
    var extra = List[String]()
    extra.append(String(RESTORE))
    _ = rig.store.add("web", "1.0.0", manifest_with("web", "1.0.0", extra))
    rig.store.seal("web", "1.0.0", d())
    rig.store.link("web", "current", "1.0.0")


def _at(events: List[Event], text: String) raises -> Int:
    """The place of the mark `text` among `events`."""
    for i in range(len(events)):
        if events[i].kind == Event.MARK and events[i].text == text:
            return i
    raise Error("the mark " + text + " is not in the events")


def _files(rig: PlainRig) -> HostFiles:
    """The host's files of the rig, none of them there."""
    return HostFiles(
        stores=rig.dir.join("stores.toml"),
        pki=rig.dir.join("pki"),
        console=Optional[ConsoleFiles](),
        repositories=Optional[String](),
        os_root=rig.dir.join("os"),
    )


def _refused(settings: Settings, rig: PlainRig) raises -> StartError:
    """The error the start of the rig's daemon is refused with; the test fails when it starts."""
    try:
        var started = startup(settings, rig.ports(), own_version())
        started^.end()
    except e:
        return e^
    raise Error("the start was not refused")


# Proves a start does its parts in order and tells systemd last: a registration socket kbf's agent left is removed first; the boot
# pass reads and writes its records, and the readiness notice comes after the boot step, with the stages in that order. Catches a
# start that does its parts out of order, or tells systemd too early.
def test_the_daemon_reaches_ready_only_after_the_boot_pass() raises:
    var rig = PlainRig.new("assemble-order", NoHook())
    _restoring_web(rig)
    var run_dir = rig.settings().kbf_run_dir()
    assert_equal(run_dir, join(rig.run_dir, "updater"))
    mkdir_p(run_dir)
    var stale = join(run_dir, "register.sock")
    write_private(stale, List[UInt8]())
    rig.placed_log.log().clear()

    rig.launcher.during_additive_mark(rig.placed_log)
    var notifier = _MarkReady(FakeNotifier.new(Notes()), rig.placed_log)
    var started = startup_notifying(rig.settings(), rig.ports(), own_version(), notifier)

    assert_false(_exists(stale), "the stale registration socket is removed")
    var report = started.boot_report()
    var want = List[Stage]()
    want.append(Stage.UNLINK_REGISTRATION_SOCKET)
    want.append(Stage.CLEAR_POLICY_RC_D)
    want.append(Stage.BEFORE_RECORDS)
    want.append(Stage.READ_RECORDS)
    want.append(Stage.WRITE_BOOT_ID)
    want.append(Stage.RESUME_UNINSTALLS)
    want.append(Stage.RUN_UPDATES)
    want.append(Stage.RESTART_WATCHERS)
    want.append(Stage.START_RUN_UNITS)
    want.append(Stage.BOOT_STEPS)
    want.append(Stage.READY)
    assert_equal(len(report.stages), len(want))
    for i in range(len(want)):
        assert_equal(report.stages[i], want[i], "stage " + String(i))
    assert_equal(report.services.of("web").boot_step, BootStep.succeeded())
    assert_equal(len(report.archive_versions), 0)

    var events = rig.placed_log.log().events()
    var boot = _at(events, "hook restore")
    var ready = _at(events, "ready")
    assert_true(boot < ready, String(boot) + " is not before " + String(ready))
    assert_equal(notifier.inner.sent(), 1)
    started^.end()
    _ = rig^


# Proves a crashed stage's leftovers do not survive a start: a `.stage-*` directory and a seal with no version beside it, under a
# service directory, are removed by the start, and the version that is there, its seal and `current` are left alone. Catches a
# crashed stage's leftovers surviving a start.
def test_orphans_are_removed_at_start() raises:
    var rig = PlainRig.new("assemble-sweep", NoHook())
    _ = rig.add("web", "2.0.0")
    rig.store.seal("web", "2.0.0", d())
    var service = join(rig.packages_dir, "web")
    _make_dir(join(service, ".stage-x"), 0o700)
    write_private(join(service, "9.9.9.seal"), "{}".as_bytes())
    write_private(join(rig.packages_dir, "not-a-dir"), "x".as_bytes())
    write_private(join(service, ".fetch-123-0"), "half a download".as_bytes())
    var started = startup(rig.settings(), rig.ports(), own_version())
    assert_false(_exists(join(service, ".fetch-123-0")))
    assert_false(_exists(join(service, ".stage-x")))
    assert_false(_exists(join(service, "9.9.9.seal")))
    assert_true(_is_dir(join(service, "2.0.0")) and _is_file(join(service, "2.0.0.seal")))
    assert_true(_exists(join(service, "current")))
    started^.end()
    _ = rig^


# Proves a `.fetch-*` file an earlier release left that cannot be removed neither stops the start nor passes unsaid: the staging
# sweep has nothing to do there, the fetch sweep fails, and that is one alert naming the service. Catches a fetch file that cannot be
# removed stopping the start or passing unsaid.
def test_a_fetch_file_that_cannot_be_removed_is_an_alert() raises:
    var rig = PlainRig.new("assemble-fetch-alert", NoHook())
    _ = rig.add("web", "2.0.0")
    var service = join(rig.packages_dir, "web")
    write_private(join(service, ".fetch-123-0"), "half a download".as_bytes())
    chmod(service, 0o555)
    var pair = alerting(rig.daemon())
    var daemon = pair[0].copy()
    var log = pair[1].copy()
    var report = BootReport()
    before_records(daemon, report)
    chmod(service, 0o755)
    var seen = lines(log)
    assert_equal(len(seen), 1, String(len(seen)) + " alerts")
    assert_true(seen[0].startswith(alert_line(ALERT_START, "service=web: ")), seen[0])
    assert_true(_is_file(join(service, ".fetch-123-0")))
    assert_equal(len(report.stages), 1)
    assert_equal(report.stages[0], Stage.BEFORE_RECORDS)
    _ = rig^


# Proves a sweep that fails, and a packages directory that cannot be listed or opened, are each one alert and the start goes on: a
# service directory that cannot be swept is named, a packages directory that cannot be listed or opened is not blamed on a service.
# Catches a sweep that fails silently, or a packages directory that cannot be used stopping the start.
def test_a_sweep_that_fails_or_a_packages_directory_that_cannot_be_used_is_an_alert() raises:
    var rig = PlainRig.new("assemble-sweep-alert", NoHook())
    _ = rig.add("web", "2.0.0")
    var service = join(rig.packages_dir, "web")
    chmod(service, 0o000)
    var pair = alerting(rig.daemon())
    var daemon = pair[0].copy()
    var log = pair[1].copy()
    var report = BootReport()
    before_records(daemon, report)
    chmod(service, 0o755)
    var seen = lines(log)
    assert_equal(len(seen), 1, String(len(seen)) + " alerts")
    assert_true(seen[0].startswith(alert_line(ALERT_START, "service=web: ")), seen[0])
    assert_equal(len(report.stages), 1)
    assert_equal(report.stages[0], Stage.BEFORE_RECORDS)

    var listing = PlainRig.new("assemble-list-alert", NoHook())
    write_private(listing.packages_dir, "x".as_bytes())
    var why = String()
    try:
        _ = list_names(listing.packages_dir)
    except e:
        why = String(e)
    assert_true(why.byte_length() > 0, "a file where the packages go cannot be listed")
    var listed = alerting(listing.daemon())
    var listed_daemon = listed[0].copy()
    var listed_log = listed[1].copy()
    var listed_report = BootReport()
    before_records(listed_daemon, listed_report)
    var heard = lines(listed_log)
    assert_true(len(heard) > 0, "the listing is an alert")
    assert_equal(
        heard[0],
        alert_line(ALERT_START, "the package directory cannot be listed, so no leftover is removed: " + why),
    )

    # A packages directory that is a link lists, and is not opened: the sweep says so once.
    var linked = PlainRig.new("assemble-open-alert", NoHook())
    var real = linked.dir.join("real-packages")
    _make_dir(join(real, "web"), 0o755)
    symlink(real, linked.packages_dir)
    var opened = alerting(linked.daemon())
    var opened_daemon = opened[0].copy()
    var opened_log = opened[1].copy()
    var opened_report = BootReport()
    before_records(opened_daemon, opened_report)
    var said = lines(opened_log)
    assert_equal(len(said), 1, String(len(said)) + " alerts")
    assert_true(
        said[0].startswith(
            alert_line(ALERT_START, "the package directory cannot be opened, so no leftover is removed: ")
        ),
        said[0],
    )
    _ = rig^
    _ = listing^
    _ = linked^


# Proves a start does not go on past something it could not make safe: a path where the registration socket is that cannot be removed
# stops the start naming the path, with nothing made in the run directory. Catches a start that goes on past a registration socket
# it could not remove.
def test_a_registration_socket_that_cannot_be_removed_stops_the_start() raises:
    var rig = PlainRig.new("assemble-unlink", NoHook())
    var stale = join(rig.settings().kbf_run_dir(), "register.sock")
    mkdir_p(join(stale, "inner"))
    var error = _refused(rig.settings(), rig)
    assert_equal(error.kind, StartError.IO, String(error))
    assert_equal(error.path, stale)
    assert_equal(error.exit_code(), EXIT_FAILED)
    var made = list_names(rig.run_dir)
    assert_equal(len(made), 1, "nothing else is made in the run directory")
    assert_equal(made[0], "updater")
    _ = rig^


# Proves the run directory of kbf's agent is `updater` under the settings' run directory, whatever shape the run directory has.
# Catches a registration socket directory taken from the wrong directory.
def test_the_registration_socket_directory_is_updater_under_the_run_directory() raises:
    var rig = PlainRig.new("assemble-run-dir", NoHook())
    var given = List[String]()
    var expected = List[String]()
    given.append("/run")
    expected.append("/run/updater")
    given.append("/var/run")
    expected.append("/var/run/updater")
    given.append("/a/b/c")
    expected.append("/a/b/c/updater")
    given.append("/")
    expected.append("/updater")
    given.append("run")
    expected.append("run/updater")
    for i in range(len(given)):
        var settings = rig.settings()
        settings.run_dir = given[i]
        assert_equal(settings.kbf_run_dir(), expected[i], given[i])
    _ = rig^


# Proves the ports of the host's build read the right places and fall back to nothing unwired: the dead-man poll and the host's
# directories for placement; the ports' launcher is the host's systemd launcher, which refuses a hook that is not there by its path
# before it spawns anything, and their unit control runs `systemctl` through the adapters' launcher; a stores file that is not sound
# stops the ports as `Stores` naming it; `--package-lock-wait-secs` reaches the repository installer's ports. Catches ports of the
# host's build that read the wrong place or fall back to the unwired ones, and a lock wait that does not reach the installer.
def test_the_host_ports_are_built_from_flags_and_files_without_the_network() raises:
    var rig = PlainRig.new("assemble-host-ports", NoHook())
    var files = _files(rig)
    _make_dir(rig.packages_dir, 0o755)
    var systemctl = FakeCommandRunner()
    var settings = rig.settings()
    settings.package_lock_wait_secs = 42
    var ports = host_ports_systemd(rig.daemon_config(), settings, files, own_version(), systemctl.copy())
    assert_true(Bool(ports.poll_secs))
    assert_equal(ports.poll_secs.value(), DEADMAN_POLL_SECS)
    assert_equal(ports.repository.lock_wait_secs, UInt64(42))
    assert_equal(ports.roots.packages().dir(), rig.packages_dir)

    # The launcher is the host's: a hook that is not there does not start, named by its path (the unwired launcher would answer that
    # it has none), and nothing is spawned for it.
    var missing = rig.dir.join("no-such-hook")
    var invocation = Invocation(
        Step.PREPARE,
        Optional[String](join(rig.packages_dir, "web")),
        Optional[String](rig.dir.join("params.toml")),
    )
    var call = StepCall("web", invocation^, List[String](), missing, "updater-web-prepare-1", Bound.unbounded())
    var refused = Optional[String]()
    try:
        _ = ports.launcher.run(call)
    except e:
        refused = Optional[String](String(e))
    assert_true(Bool(refused), "the launcher refuses a hook that is not there")
    assert_equal(refused.value(), "the hook did not start: " + missing + ": No such file or directory (os error 2)")

    # The unit control is the adapters' `systemctl`, not the unwired one that refused.
    systemctl.then(CommandOutput(Optional[Int32](Int32(0)), List[UInt8](), False))
    ports.units.daemon_reload()
    var calls = systemctl.calls()
    assert_equal(len(calls), 1)
    assert_equal(len(calls[0].argv), 2)
    assert_equal(calls[0].argv[0], "systemctl")
    assert_equal(calls[0].argv[1], "daemon-reload")
    assert_equal(calls[0].deadline_ms, SYSTEMCTL_DEADLINE_MS)
    # Nothing more answered: the next command cannot run, and that is the call's error.
    var stopped = String()
    try:
        ports.units.stop_unit("web.service")
    except e:
        stopped = String(e)
    assert_equal(stopped, "systemctl stop -- web.service failed: " + String(RunError.empty()))

    # A stores file that is not sound stops the ports, naming the file.
    write_private(files.stores, "not a stores file".as_bytes())
    chmod(files.stores, 0o644)
    var failure = Optional[StartError]()
    var config = rig.daemon_config()
    var stores_settings = rig.settings()
    var version = own_version()
    try:
        _ = host_ports_systemd(config, stores_settings, files, version, FakeCommandRunner())
    except e:
        failure = Optional[StartError](e^)
    assert_true(Bool(failure), "a stores file that is not sound")
    assert_equal(failure.value().kind, StartError.STORES, String(failure.value()))
    assert_equal(failure.value().path, files.stores)
    assert_equal(failure.value().exit_code(), EXIT_CONFIG)
    _ = rig^


# Proves a start of the host's build does not go on past ports it could not build: a config that does not load stops the start as a
# `Config` error, before any port is built or the notice sent; and the platform that has no adapters in this build, a Mac, is refused
# as `NoAdapters` naming it, with the exit status of a failure. Catches a start that goes on past a config that does not load, or a
# Mac given adapters of another platform.
def test_the_start_of_the_host_build_stops_at_the_ports_it_cannot_build() raises:
    var rig = PlainRig.new("assemble-start-with", NoHook())
    var files = _files(rig)
    var notifier = FakeNotifier.new(Notes())
    var settings = rig.settings()
    settings.config = rig.dir.join("no-such.toml")
    var error = Optional[StartError]()
    try:
        var started = start_via(settings, files, own_version(), FakeCliHost(FakeCommandRunner()), notifier.copy())
        started^.end()
    except e:
        error = Optional[StartError](e^)
    assert_true(Bool(error), "no config")
    assert_equal(error.value().kind, StartError.CONFIG, String(error.value()))

    # Only a build for another system than macOS has no macOS adapters; a Mac's build has them.
    comptime if not CompilationTarget.is_macos():
        var refused = Optional[StartError]()
        try:
            check_supported(PlatformKind.MACOS)
        except e:
            refused = Optional[StartError](e^)
        assert_true(Bool(refused), "no macOS adapters in a Linux build")
        assert_equal(refused.value().kind, StartError.NO_ADAPTERS, String(refused.value()))
        assert_equal(refused.value().path, "macOS")
        assert_equal(String(refused.value()), "this build of hostkeeper has no adapters for macOS")
        assert_equal(refused.value().exit_code(), EXIT_FAILED)
    assert_equal(notifier.sent(), 0)
    _ = rig^


# Proves a Linux host is given its own files, not another host's: the console's issue file is the daemon's runtime directory's
# `enrollment.issue`, redrawn by `/sbin/agetty`, as on every systemd host; an OpenRC host has the same files and the same console
# files left out; the repository entries are read from their directory; the packaged files hostkeeper's own package installs for
# `hostkeeper-pxe` are where the package puts them. Catches a Linux host given another host's files.
def test_a_linux_host_has_its_console_and_repositories() raises:
    var linux = HostFiles(
        stores="/etc/hostkeeper/stores.toml",
        pki="/etc/updater/pki",
        console=Optional[ConsoleFiles](ConsoleFiles("/run/hostkeeper/enrollment.issue", "/sbin/agetty")),
        repositories=Optional[String]("/etc/hostkeeper/repositories"),
        os_root="/",
    )
    assert_true(HostFiles.for_platform(PlatformKind.LINUX) == linux)
    var openrc = HostFiles(
        stores="/etc/hostkeeper/stores.toml",
        pki="/etc/updater/pki",
        console=Optional[ConsoleFiles](),
        repositories=Optional[String]("/etc/hostkeeper/repositories"),
        os_root="/",
    )
    assert_true(HostFiles.for_platform(PlatformKind.OPENRC) == openrc)
    assert_equal(ENROLLMENT_ISSUE, "/run/hostkeeper/enrollment.issue")
    assert_equal(AGETTY, "/sbin/agetty")
    # The packaged files hostkeeper's own package installs for `hostkeeper-pxe`.
    assert_equal(GH_BINARY, "/usr/lib/hostkeeper/gh")
    assert_equal(SIGSTORE_TRUSTED_ROOT, "/usr/lib/hostkeeper/trusted_root.json")


# Proves the files of this host are the files of this build's platform, and the pki directory is unchanged. Catches the files of this
# host chosen for another platform than the binary's.
def test_this_host_has_the_files_of_its_own_platform() raises:
    assert_true(HostFiles.host() == HostFiles.for_platform(HostPlatform.host().kind))
    assert_equal(PKI_DIR, "/etc/updater/pki")


# Proves a daemon config that keeps `release_channel` and `[trusted_signers]` still starts the daemon, which reads neither: the config
# of a host set up while a release that requires them may run keeps both; the loader accepts them and the daemon starts. Catches a
# daemon config that no longer starts the daemon for keys it reads no more.
def test_a_config_with_a_release_channel_and_trusted_signers_still_starts_the_daemon() raises:
    var rig = PlainRig.new("assemble-old-config", NoHook())
    var text = read_text(rig.config)
    assert_true("release_channel = " in text, text)
    assert_true("[trusted_signers]" in text, text)
    var config = load_config(rig.settings())
    assert_true(Bool(config.release_channel), "the loader accepts both keys")
    assert_equal(config.release_channel.value().as_str(), "https://releases.example")
    assert_equal(config.trusted_signers.organisation, "komira-ai")
    var started = startup(rig.settings(), rig.ports(), own_version())
    var report = started.boot_report()
    assert_true(Bool(report.ready))
    assert_true(report.ready.value().ok)
    started^.end()
    _ = rig^


# Proves a start with no notifier is ready, and `NoNotifier` is not a notifier that fails. Catches a start with no notifier changing.
def test_a_start_with_no_notifier_is_ready() raises:
    var rig = PlainRig.new("assemble-no-notifier", NoHook())
    var started = startup(rig.settings(), rig.ports(), own_version())
    var report = started.boot_report()
    assert_true(Bool(report.ready))
    assert_true(report.ready.value().ok)
    NoNotifier().ready()
    started^.end()
    _ = rig^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
