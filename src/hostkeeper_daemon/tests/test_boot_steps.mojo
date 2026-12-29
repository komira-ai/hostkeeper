# =============================================================================
# test_boot_steps.mojo -- after the start pass (design section 6.5): the manifest's `[hook] boot` step of each service, from
# `current`, after every update has reached its verdict; the readiness notice, exactly once, whatever the start found; and the flag
# that asks for the notice.
# =============================================================================
#
# The port of the boot half of crates/hostkeeper-daemon/tests/boot_steps.rs, and of its flag case:
# `the_boot_hook_runs_from_current_after_all_updates_and_before_ready`, `a_service_without_a_boot_step_runs_no_boot_hook`,
# `a_failing_boot_hook_is_logged_and_the_daemon_still_becomes_ready`, `a_service_with_an_unfinished_update_runs_no_boot_hook`,
# `ready_is_sent_exactly_once`, `the_notify_systemd_flag_needs_the_socket_systemd_sets`,
# `the_boot_step_unit_carries_the_generation_of_the_last_update`, `a_boot_step_the_launcher_lost_is_stopped_or_its_service_held`,
# `a_boot_step_whose_params_cannot_be_written_or_removed_fails` and `a_current_that_is_not_a_version_of_the_service_runs_no_boot_step`.
#
# Not ported here, the notifier half of the same Rust file, which is test_notify.mojo's: `the_systemd_notifier_writes_ready_to_the_given_socket`,
# `the_systemd_notifier_writes_ready_to_an_abstract_socket` and `a_full_notify_queue_fails_the_notice_without_waiting`.
#
# How the Rust seams read here:
#
#   * `Log` is `Notes`; `FakeNotifier::new(log)` writes `ready` to it, as the launcher's `log_to` writes `run <unit>`, `stop <unit>`
#     and `additive <unit>` to the same one, so the order of all three is asserted as one list.
#   * `additive_exits(service, &[1])` is `additive_codes(service, [1])`, `additive_fault(service, fault)` is `additive_fault_of`,
#     `additive_runs()` is `additive_ran()`, and the effect `during_additive(|_| ..)` that puts a directory where the params file
#     was is `during_additive_swap_file_for_dir(path)` (a closure cannot hang on a launcher, SPEC D4); `during_additive(|_| {})` is
#     `during_additive_clear()`.
#   * The params file's text is read by the line, `"updater.staged_release" = "<current>"` and `"updater.target_version" = "1.0.0"`, which
#     is what `Params::staged_release` and `target_version` read.
#   * `drop(daemon)` is the end of the helper that made it: no copy of the handle outlives it.
#   * `rig.store.link/seal` are `rig.link/seal`; `rig.packages` (the path) is `rig.rig.packages_dir`; `rig.scratch.path().join(x)` is
#     `rig.rig.dir.join(x)`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config.hostkeeper_version import HostkeeperVersion
from hostkeeper_hook import Step

from hostkeeper_daemon.boot import after_boot, boot_pass
from hostkeeper_daemon.boot_types import BootReport, BootStep, Outcome
from hostkeeper_daemon.cli import run_with
from hostkeeper_daemon.cli_notify import SystemdVars, notifier
from hostkeeper_daemon.cli_parse import Command, parse
from hostkeeper_daemon.refusal import Refusal
from hostkeeper_daemon.settings import EXIT_CONFIG, EXIT_FAILED
from hostkeeper_daemon.start import startup_notifying
from hostkeeper_daemon.start_error import StartError
from hostkeeper_daemon.streams import Streams
from hostkeeper_daemon.testing_assert import alerting, lines, name
from hostkeeper_daemon.testing_host import StdHost, TestDaemon
from hostkeeper_daemon.testing_launcher import AdditiveFault
from hostkeeper_daemon.testing_manifest import manifest_with
from hostkeeper_daemon.testing_orders import OWN, d
from hostkeeper_daemon.testing_packages import FakeNotifier
from hostkeeper_daemon.testing_versions import hook_path
from hostkeeper_steps._sys import chmod, lstat, mkdir, mkdir_p, remove_tree, symlink, unlink, unlink_if_there, write_private
from hostkeeper_steps.fakes import Notes
from hostkeeper_steps.launcher import Bound

comptime RESTORE = 'boot = "restore"'


def _own() raises -> HostkeeperVersion:
    """The version of the daemon under test."""
    return HostkeeperVersion.parse(OWN)


def _put(path: String, text: String) raises:
    """Writes `text` to the file `path`, in place of what is there, at mode 0644."""
    unlink_if_there(path)
    write_private(path, List[UInt8](text.as_bytes()))
    chmod(path, 0o644)


def _there(path: String) raises -> Bool:
    """Whether something is at `path` (a link is not followed)."""
    return Bool(lstat(path))


def _restoring(rig: StdHost, service: String, version: String) raises:
    """`service` runs `version` from a sealed package whose manifest names the boot step `restore`."""
    var extra = List[String]()
    extra.append(String(RESTORE))
    rig.add_with(service, version, manifest_with(service, version, extra))
    rig.link(service, "current", version)


def _want(*lines_: String) -> List[String]:
    """The lines as a list."""
    var out = List[String]()
    for line in lines_:
        out.append(String(line))
    return out^


def _same(got: List[String], want: List[String]) raises:
    """`got` is `want`, line by line."""
    assert_equal(len(got), len(want), String(len(got)) + " lines, want " + String(len(want)))
    for i in range(len(want)):
        assert_equal(got[i], want[i])


def _interrupted(rig: StdHost, service: String, version: String) raises:
    """The update of `service` to `version` is cut off in `prepare` (the launcher loses the unit), and the daemon that ordered it
    is over when this returns: the state a restart finds."""
    var pair = rig.booted()
    var daemon = pair[0].copy()
    rig.launcher.lose(service, Step.PREPARE)
    var reply = daemon.order(rig.update(service, version, 1))
    assert_true(reply.refusal() == Optional(Refusal.LAUNCHER_FAILED), String(reply))


struct _After(Movable):
    """A daemon whose start pass ran, the report after its boot steps and readiness notice, and its alerts."""

    var daemon: TestDaemon
    var report: BootReport
    var alerts: Notes

    def __init__(out self, var daemon: TestDaemon, var report: BootReport, var alerts: Notes):
        self.daemon = daemon^
        self.report = report^
        self.alerts = alerts^


def _booted_after(rig: StdHost) raises -> _After:
    """A daemon whose start pass ran on `rig`, its alerts in a log, and the report after its boot steps and readiness notice."""
    mkdir_p(rig.state)
    var pair = alerting(rig.daemon())
    var daemon = pair[0].copy()
    var report = boot_pass(daemon)
    after_boot(daemon, report, FakeNotifier.new(Notes()))
    return _After(daemon^, report^, pair[1].copy())


def _boot_step(report: BootReport, service: String) raises -> BootStep:
    """The boot step of `service` in the report."""
    return report.services.of(service).boot_step.copy()


def _failed_with(report: BootReport, service: String) raises -> String:
    """The reason the boot step of `service` failed; fails the test when it did not."""
    var step = _boot_step(report, service)
    assert_equal(step.kind, BootStep.FAILED, service + ": " + String(step))
    return step.why.copy()


# Proves a boot step runs after the update that was cut off has reached its verdict, from `current`, with the params of `current`
# and the manifest's `cutover` bound, and before the readiness notice: `beta`'s update cut off in `prepare` runs to its verdict
# first, then `alpha`'s `restore` (its unit stopped first, in case an earlier start left it), and the notice comes last; the hook
# is called with no arguments, and its params file is gone afterwards. Catches a boot step run before an update has reached its
# verdict, from another release, or a readiness notice sent before the boot steps.
def test_the_boot_hook_runs_from_current_after_all_updates_and_before_ready() raises:
    var rig = StdHost.new("steps-order")
    _restoring(rig, "alpha", "1.0.0")
    rig.add_staged("beta", "2.0.0")
    _interrupted(rig, "beta", "2.0.0")
    var log = Notes()
    rig.launcher.log_to(log)
    var ready = FakeNotifier.new(log)
    var started = startup_notifying(rig.settings(), rig.ports(), _own(), ready)
    _same(
        lines(log),
        _want(
            "stop updater-beta-prepare-1",
            "run updater-beta-prepare-1",
            "run updater-beta-cutover-1",
            "run updater-beta-verify-1",
            "run updater-beta-cleanup-1",
            "stop updater-alpha-boot-0",
            "additive updater-alpha-boot-0",
            "ready",
        ),
    )
    var report = started.boot_report()
    assert_equal(_boot_step(report, "alpha"), BootStep.succeeded())
    assert_equal(_boot_step(report, "beta"), BootStep.not_run())
    var ran = rig.launcher.additive_ran()
    var current = rig.rig.packages_dir + "/alpha/1.0.0"
    assert_equal(len(ran), 1)
    assert_equal(ran[0].service, "alpha")
    assert_equal(ran[0].step, "restore")
    assert_equal(ran[0].executable, current + "/tree/" + hook_path("alpha"))
    assert_true(ran[0].bound == Bound.seconds(300))
    # A package's hook is called with no arguments: its program is the whole command.
    assert_equal(len(ran[0].hook_args), 0)
    assert_true(('"updater.staged_release" = "' + current + '"') in ran[0].params, ran[0].params)
    assert_true('"updater.target_version" = "1.0.0"' in ran[0].params, ran[0].params)
    assert_false(_there(rig.state + "/alpha/params.toml"))
    started^.end()


# Proves no boot step is invented for a service that has none: a `current` whose manifest names no `boot` step, and a service with
# no `current`, run nothing, and the notice goes out. Catches a boot step invented for a service that has none.
def test_a_service_without_a_boot_step_runs_no_boot_hook() raises:
    var rig = StdHost.new("steps-none")
    rig.running("alpha", "1.0.0")
    rig.stage("beta", "1.0.0")
    var log = Notes()
    var ready = FakeNotifier.new(log)
    var started = startup_notifying(rig.settings(), rig.ports(), _own(), ready)
    var report = started.boot_report()
    assert_equal(_boot_step(report, "alpha"), BootStep.not_run())
    assert_equal(_boot_step(report, "beta"), BootStep.not_run())
    assert_equal(len(rig.launcher.additive_ran()), 0)
    _same(lines(log), _want("ready"))
    started^.end()


# Proves a failing boot step does not stop the start, roll anything back or go unreported: a step that exits 1, a `current` with no
# seal, a garbled seal, a seal of another tree, a hook that is not there, a manifest that does not load, and a unit that cannot be
# stopped first each fail that service's boot step alone; nothing is rolled back, and the notice goes out once. Catches a failing boot
# step that stops the start, rolls something back, or goes unreported.
def test_a_failing_boot_hook_is_logged_and_the_daemon_still_becomes_ready() raises:
    var rig = StdHost.new("steps-failing")
    _restoring(rig, "exits", "1.0.0")
    rig.launcher.additive_codes("exits", [1])
    _restoring(rig, "unsealed", "1.0.0")
    unlink(rig.rig.packages_dir + "/unsealed/1.0.0.seal")
    _restoring(rig, "garbled", "1.0.0")
    _put(rig.rig.packages_dir + "/garbled/1.0.0.seal", "{")
    _restoring(rig, "changed", "1.0.0")
    _put(rig.rig.packages_dir + "/changed/1.0.0/extra", "x")
    # A package whose tree has no hook at its fixed path (sealed as it is).
    _restoring(rig, "hookless", "1.0.0")
    unlink(rig.rig.packages_dir + "/hookless/1.0.0/tree/" + hook_path("hookless"))
    rig.seal("hookless", "1.0.0", d())
    # A package whose `target.json`, the entry it was staged for, does not load (sealed as it is).
    _restoring(rig, "unreadable", "1.0.0")
    _put(rig.rig.packages_dir + "/unreadable/1.0.0/target.json", "{")
    rig.seal("unreadable", "1.0.0", d())
    _restoring(rig, "stuck", "1.0.0")
    rig.launcher.fail_stops("stuck")
    var ready = FakeNotifier.new(Notes())
    var started = startup_notifying(rig.settings(), rig.ports(), _own(), ready)
    var report = started.boot_report()
    var services = _want("exits", "unsealed", "garbled", "changed", "hookless", "unreadable", "stuck")
    for i in range(len(services)):
        var step = _boot_step(report, services[i])
        assert_equal(step.kind, BootStep.FAILED, services[i] + ": " + String(step))
    assert_equal(_boot_step(report, "exits"), BootStep.failed("the boot step ended with code Some(1): "))
    var why = _failed_with(report, "changed")
    assert_true(why.startswith("artifact_changed: "), why)
    var ran = rig.launcher.additive_ran()
    assert_equal(len(ran), 1)
    assert_equal(ran[0].service, "exits")
    assert_equal(len(rig.launcher.runs()), 0)
    assert_equal(ready.sent(), 1)
    assert_true(Bool(report.ready))
    assert_true(report.ready.value().ok)
    started^.end()


# Proves no boot step runs beside an update that is not over: `alpha`'s update to 2.0.0 is cut off in `prepare` again during the
# start; `alpha` is left unfinished and its `restore` does not run, while the notice still goes out. Catches a boot step run beside
# an update that is not over.
def test_a_service_with_an_unfinished_update_runs_no_boot_hook() raises:
    var rig = StdHost.new("steps-unfinished")
    _restoring(rig, "alpha", "1.0.0")
    rig.add_staged("alpha", "2.0.0")
    _interrupted(rig, "alpha", "2.0.0")
    rig.launcher.lose("alpha", Step.PREPARE)
    var ready = FakeNotifier.new(Notes())
    var started = startup_notifying(rig.settings(), rig.ports(), _own(), ready)
    var alpha = started.boot_report().services.of("alpha")
    assert_equal(alpha.outcome.kind, Outcome.INTERRUPTED, String(alpha.outcome))
    assert_equal(alpha.boot_step, BootStep.held())
    assert_equal(len(rig.launcher.additive_ran()), 0)
    assert_equal(ready.sent(), 1)
    started^.end()


# Proves the notice is sent exactly once, after the boot steps, when the start found trouble: with a corrupt record and a failing
# boot step it is the last line of the log, once; a notice that fails is reported in the report, and the daemon still starts.
# Catches a notice sent twice, or not at all, when the start found trouble.
def test_ready_is_sent_exactly_once() raises:
    var rig = StdHost.new("steps-ready-once")
    _restoring(rig, "alpha", "1.0.0")
    rig.launcher.additive_codes("alpha", [1])
    mkdir_p(rig.state + "/beta")
    write_private(rig.state + "/beta/step-record.json", List[UInt8]("{".as_bytes()))
    var log = Notes()
    rig.launcher.log_to(log)
    var ready = FakeNotifier.new(log)
    var started = startup_notifying(rig.settings(), rig.ports(), _own(), ready)
    assert_equal(ready.sent(), 1)
    var logged = lines(log)
    assert_equal(logged[len(logged) - 1], "ready")
    var count = 0
    for i in range(len(logged)):
        if logged[i] == "ready":
            count += 1
    assert_equal(count, 1)
    assert_equal(started.boot_report().services.of("beta").outcome.kind, Outcome.CORRUPT)
    started^.end()

    var failing = FakeNotifier.failing()
    var again = startup_notifying(rig.settings(), rig.ports(), _own(), failing)
    assert_equal(failing.sent(), 1)
    var report = again.boot_report()
    assert_true(Bool(report.ready))
    assert_false(report.ready.value().ok)
    assert_equal(report.ready.value().error, "the service manager is gone")
    again^.end()
    # The rig owns the scratch directory the second start read its config from: it must outlive that start.
    assert_true(_there(rig.state))


def _daemon_args(rig: StdHost, missing: String, notify: Bool) -> List[String]:
    """The command line of `hostkeeper daemon` on the rig's directories and a config that is not there."""
    var args = _want(
        "hostkeeper",
        "daemon",
        "--config",
        missing,
        "--state-dir",
        rig.state,
        "--packages-dir",
        rig.rig.packages_dir,
    )
    if notify:
        args.append("--notify-systemd")
    return args^


# Proves `--notify-systemd` without a socket is not ignored, and a socket is not used without the flag: the flag is off by default;
# with it and no notify socket the daemon exits 1 before it changes anything, saying so on standard error; with a socket it starts as
# usual (here, to the config error of a missing config, exit 3); in neither does the state directory come to be. Catches the flag
# without a socket ignored, or a socket used without the flag.
def test_the_notify_systemd_flag_needs_the_socket_systemd_sets() raises:
    var rig = StdHost.new("steps-flag")
    var cli = parse(_want("hostkeeper", "daemon"))
    assert_equal(cli.command.kind, Command.DAEMON, "`hostkeeper daemon` is the daemon verb")
    var flags = cli.command.daemon.value().copy()
    assert_false(flags.notify_systemd)
    _ = notifier(flags, Optional[String]("/x"))
    var missing = rig.rig.dir.join("missing.toml")
    var streams = Streams.captured()
    var code = run_with(parse(_daemon_args(rig, missing, True)), SystemdVars.none(), streams)
    assert_equal(Int(code), Int(EXIT_FAILED))
    assert_false(_there(rig.state))
    var error = StartError.no_notify_socket()
    assert_equal(Int(error.exit_code()), Int(EXIT_FAILED))
    var text = "--notify-systemd was given, but no notify socket was set for the daemon (NOTIFY_SOCKET)"
    assert_equal(String(error), text)
    assert_equal(streams.err.text(), "hostkeeper daemon: " + text + "\n")
    var socket = Optional[String](rig.rig.dir.join("n.sock"))
    var code2 = run_with(
        parse(_daemon_args(rig, missing, True)), SystemdVars(socket, Optional[String]()), Streams.captured()
    )
    assert_equal(Int(code2), Int(EXIT_CONFIG))
    assert_false(_there(rig.state))


# Proves the unit of a boot step is `updater-<service>-boot-<generation>`, the generation of the service's last update: after an
# update to 2.0.0 (whose manifest names `restore`) the boot step is 2.0.0's, and its unit, and the stop before it, are
# `updater-alpha-boot-1`. Catches a boot step unit whose name cannot be found again.
def test_the_boot_step_unit_carries_the_generation_of_the_last_update() raises:
    var rig = StdHost.new("steps-generation")
    _restoring(rig, "alpha", "1.0.0")
    # The update switches `current` to 2.0.0, so the boot step is 2.0.0's.
    var extra = List[String]()
    extra.append(String(RESTORE))
    _ = rig.publish_manifest("alpha", "2.0.0", manifest_with("alpha", "2.0.0", extra))
    var pair = rig.booted()
    var daemon = pair[0].copy()
    var report = pair[1].copy()
    var reply = daemon.order(rig.update("alpha", "2.0.0", 1))
    assert_false(Bool(reply.refusal()), String(reply))
    after_boot(daemon, report, FakeNotifier.new(Notes()))
    assert_equal(_boot_step(report, "alpha"), BootStep.succeeded())
    var ran = rig.launcher.additive_ran()
    assert_equal(len(ran), 1)
    assert_equal(ran[0].unit, "updater-alpha-boot-1")
    _same(rig.launcher.stops(), _want("updater-alpha-boot-1"))


def _line(alert: String, service: String, why: String) -> String:
    """An alert line of the daemon's log for `service`."""
    return "hostkeeper daemon: level=error alert=" + alert + " service=" + service + ": " + why


# Proves a boot step whose launcher lost it is not forgotten while its unit may still run, and a failure is not unlogged: a hook
# that cannot start fails the step with its params file gone; a unit the launcher lost is stopped before its params file goes; one
# that cannot be stopped keeps its params file and its service locked, so an order of it is `busy`; each failure is one exact alert.
# Catches a lost boot step forgotten while its unit may still run, or a failure that goes unlogged.
def test_a_boot_step_the_launcher_lost_is_stopped_or_its_service_held() raises:
    var rig = StdHost.new("steps-lost")
    var services = _want("lost", "nostart", "stuck")
    for i in range(len(services)):
        _restoring(rig, services[i], "1.0.0")
    rig.launcher.additive_fault_of("lost", AdditiveFault.LOST)
    rig.launcher.additive_fault_of("nostart", AdditiveFault.NO_START)
    rig.launcher.additive_fault_of("stuck", AdditiveFault.LOST_UNSTOPPABLE)
    var after = _booted_after(rig)
    var lost = "the launcher failed: updater-lost-boot-0 was lost; its unit updater-lost-boot-0 was stopped"
    assert_equal(_failed_with(after.report, "lost"), lost)
    assert_equal(_failed_with(after.report, "nostart"), "the hook did not start: no such file")
    var stuck = (
        "the launcher failed: updater-stuck-boot-0 was lost; its unit updater-stuck-boot-0 could not be stopped (the launcher"
        " failed: updater-stuck-boot-0 could not be stopped), so stuck stays locked"
    )
    assert_equal(_failed_with(after.report, "stuck"), stuck)
    _same(
        rig.launcher.stops(),
        _want(
            "updater-lost-boot-0",
            "updater-lost-boot-0",
            "updater-nostart-boot-0",
            "updater-stuck-boot-0",
            "updater-stuck-boot-0",
        ),
    )
    assert_false(_there(rig.state + "/lost/params.toml"))
    assert_false(_there(rig.state + "/nostart/params.toml"))
    assert_true(_there(rig.state + "/stuck/params.toml"))
    var held = after.daemon.ctx.locks.holder(name("stuck"))
    assert_true(Bool(held), "held")
    assert_true(held.value().stuck)
    _same(
        lines(after.alerts),
        _want(
            _line("boot_step_failed", "lost", lost),
            _line("boot_step_failed", "nostart", "the hook did not start: no such file"),
            _line("unstoppable_unit", "stuck", stuck),
            _line("boot_step_failed", "stuck", stuck),
        ),
    )
    rig.add_staged("stuck", "2.0.0")
    var reply = after.daemon.order(rig.update("stuck", "2.0.0", 1))
    assert_true(reply.refusal() == Optional(Refusal.BUSY), String(reply))


# Proves a boot step is not run without its params file, and a params file that cannot be removed is not taken for a success:
# params that cannot be written (a directory is in the way) run nothing; params the step leaves unremovable fail the step after it
# ran; each is reported, the notice goes out, and once the way is clear the next start runs the step. Catches a boot step run without
# its params file, or one whose params file cannot be removed taken for a success.
def test_a_boot_step_whose_params_cannot_be_written_or_removed_fails() raises:
    var rig = StdHost.new("steps-params")
    _restoring(rig, "alpha", "1.0.0")
    var params = rig.state + "/alpha/params.toml"
    mkdir_p(params + "/inside")
    var first = _booted_after(rig).report.copy()
    assert_equal(_boot_step(first, "alpha").kind, BootStep.FAILED)
    assert_equal(len(rig.launcher.additive_ran()), 0)
    assert_true(Bool(first.ready))
    assert_true(first.ready.value().ok)
    remove_tree(params)

    rig.launcher.during_additive_swap_file_for_dir(params)
    var second = _booted_after(rig).report.copy()
    assert_equal(_boot_step(second, "alpha").kind, BootStep.FAILED)
    assert_equal(len(rig.launcher.additive_ran()), 1)

    remove_tree(params)
    rig.launcher.during_additive_clear()
    var third = _booted_after(rig).report.copy()
    assert_equal(_boot_step(third, "alpha"), BootStep.succeeded())
    assert_equal(len(rig.launcher.additive_ran()), 2)


struct _Current(Copyable, Movable):
    """A service whose `current` is a directory (`target` none), or a link to `target`."""

    var service: String
    var target: Optional[String]

    def __init__(out self, service: String, var target: Optional[String]):
        self.service = service.copy()
        self.target = target^


# Proves a `current` that leads the boot step out of the service's versions is not followed: a `current` that is a directory, that
# links out of the package directory, that is absolute, or whose name is not a version fails the boot step and runs nothing; one that
# links to a version that is not there fails it too. Catches a `current` that leads the boot step out of the service's versions.
def test_a_current_that_is_not_a_version_of_the_service_runs_no_boot_step() raises:
    var rig = StdHost.new("steps-current")
    _restoring(rig, "other", "1.0.0")
    var elsewhere = rig.rig.packages_dir + "/other/1.0.0"
    var cases = List[_Current]()
    cases.append(_Current("dir", None))
    cases.append(_Current("outside", Optional[String]("../other/1.0.0")))
    cases.append(_Current("absolute", Optional[String](elsewhere)))
    cases.append(_Current("dotted", Optional[String](".hidden")))
    cases.append(_Current("dangling", Optional[String]("9.9.9")))
    for i in range(len(cases)):
        _restoring(rig, cases[i].service, "1.0.0")
        var current = rig.rig.packages_dir + "/" + cases[i].service + "/current"
        unlink(current)
        if cases[i].target:
            symlink(cases[i].target.value(), current)
        else:
            mkdir(current)
    rig.link("other", "current", "missing")
    var after = _booted_after(rig)
    for i in range(len(cases)):
        var step = _boot_step(after.report, cases[i].service)
        assert_equal(step.kind, BootStep.FAILED, cases[i].service + ": " + String(step))
    assert_equal(
        _failed_with(after.report, "outside"),
        "`current` links to ../other/1.0.0, not to a version directory beside it",
    )
    assert_equal(len(rig.launcher.additive_ran()), 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
