# =============================================================================
# test_repository_unit_b.mojo -- the repository installer of the daemon on a scratch host: the drift an activate repaired, an entry
# whose installer has no backend, the purge, the drift read, the activate and the switch back of an order, the unit of each tool run,
# and a stage of an entry for another installer.
# =============================================================================
#
# The port of twelve of the last thirteen tests of crates/hostkeeper-daemon/src/repository_tests.rs (the thirteenth below):
# the_repaired_drift_is_taken_once_by_service, an_entry_with_no_backend_is_refused_by_activate_remove_and_drift,
# removing_an_apt_service_that_records_nothing_succeeds, a_drift_read_that_cannot_run_its_tool_is_an_io_error,
# an_activate_whose_order_is_refused_ends_with_the_installers_exit,
# an_order_with_a_bad_name_fails_the_switch_before_the_host_is_touched,
# the_switch_back_activates_the_previous_version_from_its_own_entry,
# the_switch_back_of_a_first_install_stops_purges_and_unlinks_current,
# the_switch_back_of_a_first_install_fails_when_a_step_does, the_switch_back_fails_when_current_cannot_be_unlinked,
# each_tool_run_of_the_daemon_has_a_unit_of_its_own and a_stage_of_an_entry_for_another_installer_is_failed_order_invalid.
# The first nineteen tests of the file are test_repository_unit_a.
#
# Not ported: the_repaired_drift_is_taken_after_a_panic_poisoned_the_map: a thread that panics while it holds the map poisons it in
# Rust; Mojo has no unwinding, so a map is never poisoned and the case does not exist.
#
# The repository installer is the one of a daemon on a rig (`RepoHost`): the rig's launcher answers no tool run unless a test gives
# its hook one, which is the Rust `ScriptedLauncher::new()`. The tool runs of the last-but-one test are answered by `_SeenUnits`, the
# hook that keeps the unit of each run (the Rust `answer_tools` closure).
# =============================================================================

from hostkeeper_config.names import Version
from hostkeeper_hook import Class, Phase, Step, Verdict
from hostkeeper_install.repository import Drift
from hostkeeper_install.repository_launcher import RunCounter
from hostkeeper_install.repository_outcome import Reason
from hostkeeper_placed.fakes import Event, FaultFs, Log
from hostkeeper_steps._sys import join, lstat, symlink, unlink, write_private
from hostkeeper_steps.fakes import Notes
from hostkeeper_steps.launcher import StepCall, StepExit, ToolCall
from hostkeeper_steps.switch import SwitchError
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_daemon._sys import getpid
from hostkeeper_daemon.ports import DaemonPorts
from hostkeeper_daemon.reply import Reply
from hostkeeper_daemon.repository import Repository
from hostkeeper_daemon.repository_ports import first_tool_run
from hostkeeper_daemon.repository_switch import BackTo
from hostkeeper_daemon.repository_verdict import Native, backend_of_entry
from hostkeeper_daemon.testing_assert import lines, name
from hostkeeper_daemon.testing_launcher import LauncherHook, NoHook, StepReply, ToolAnswer
from hostkeeper_daemon.testing_repository_unit import (
    RepoHost,
    activate_error,
    activate_version_error,
    apt_entry,
    apt_entry_without_manifest,
    back_error,
    bare_manifest,
    drift_error,
    ended,
    entry,
    order,
    remove_error,
)
from hostkeeper_proto.release import Manifest, Target


# The hook that answers each tool run as a `dpkg-query` that finds nothing, and keeps the unit it was run in.
struct _SeenUnits(LauncherHook, Copyable, Movable):
    var units: Notes

    def __init__(out self, units: Notes):
        self.units = units.copy()

    def on_tool(self, argv: List[String], mut ctx: ToolCall) -> Optional[ToolAnswer]:
        self.units.add(ctx.unit)
        return Optional[ToolAnswer](ToolAnswer(1, String(), "dpkg-query: no packages found matching web\n"))

    def on_step(self, call: StepCall) -> Optional[StepExit]:
        return None

    def on_additive(self, service: String, step: Step) -> Optional[StepReply]:
        return None


def strs(*items: String) -> List[String]:
    """The strings, as a list."""
    var out = List[String]()
    for i in range(len(items)):
        out.append(items[i].copy())
    return out^


# The reply of a stage that was refused; a stage that gives a version is an error of the test.
def _stage_reply[
    P: DaemonPorts
](repository: Repository[P], native: Native, service: String, version: Version, wanted: Target) raises -> Reply:
    try:
        _ = repository.stage(native, name(service), version, wanted)
    except e:
        return e.copy()
    raise Error("a reply from stage, got a staged version")


# Proves the drift an activate repaired is taken once, by service, and a service that repaired nothing has none. Catches a drift
# taken for another service, and one reported twice.
def test_the_repaired_drift_is_taken_once_by_service() raises:
    var host = RepoHost[NoHook]("repo-repaired", NoHook())
    assert_false(Bool(host.repository.take_repaired(name("web"))))
    var drift = Drift(Optional[String]("1.0.0-1"), Optional[String]("2.0.0-1"))
    host.repository.parts.repaired.record(name("web"), drift.copy())
    assert_false(Bool(host.repository.take_repaired(name("api"))))
    var taken = host.repository.take_repaired(name("web"))
    assert_true(Bool(taken), "the drift of web")
    assert_true(taken.value() == drift)
    assert_false(Bool(host.repository.take_repaired(name("web"))))


# Proves an entry whose installer has no backend here is a failed switch for an activate, a remove and a drift read, and the
# installer's name is in the text. Catches an entry of another installer being activated, purged or read by the package manager.
def test_an_entry_with_no_backend_is_refused_by_activate_remove_and_drift() raises:
    var host = RepoHost[NoHook]("repo-no-backend", NoHook())
    var archive = entry("hostkeeper-archive")
    var version = Version.parse("1.0.0")
    var text = activate_version_error(host.repository, name("web"), version, host.root(), archive)
    assert_true(text.kind == SwitchError.FAILED, String(text))
    assert_true("hostkeeper-archive" in text.text and "no backend" in text.text, text.text)
    var removed = remove_error(host.repository, name("web"), archive)
    assert_true(removed.reason() == Reason.ORDER_INVALID, String(removed))
    assert_true("hostkeeper-archive" in removed.detail())
    var drift = drift_error(host.repository, name("web"), archive)
    assert_true(drift.reason() == Reason.ORDER_INVALID, String(drift))


# Proves the purge of an apt service that records no package runs no tool and succeeds, with and without the entry's own purge
# bound. Catches a purge of a package nothing recorded, and a purge that needs a bound or a manifest.
def test_removing_an_apt_service_that_records_nothing_succeeds() raises:
    var host = RepoHost[NoHook]("repo-remove-none", NoHook())
    host.repository.remove(name("web"), apt_entry(Optional[UInt64](5)))
    host.repository.remove(name("web"), apt_entry(None))
    host.repository.remove(name("web"), apt_entry_without_manifest())


# Proves the heartbeat's drift read asks the package manager for the entry's package and reports a read that cannot be made as an
# `io_error`, whether or not the entry names one. Catches a read that cannot run being taken for no drift.
def test_a_drift_read_that_cannot_run_its_tool_is_an_io_error() raises:
    var host = RepoHost[NoHook]("repo-drift", NoHook())
    var failure = drift_error(host.repository, name("web"), apt_entry(None))
    assert_true(failure.reason() == Reason.IO_ERROR, String(failure))
    assert_true("dpkg-query could not be run" in failure.detail(), String(failure))
    var nameless = drift_error(host.repository, name("web"), apt_entry_without_manifest())
    assert_true(nameless.reason() == Reason.IO_ERROR, String(nameless))


# Proves an order the installer refuses at its shape ends the activate with the installer's own exit, and records no repaired
# drift. Catches a refused order failing the switch instead of ending the step with the installer's exit.
def test_an_activate_whose_order_is_refused_ends_with_the_installers_exit() raises:
    var host = RepoHost[NoHook]("repo-activate-refused", NoHook())
    var update = order(host.root(), "web", "2.0.0")
    var error = activate_error(host.repository, update, apt_entry(None))
    ended(error, 75, "coordinator_too_old")
    assert_false(Bool(host.repository.take_repaired(name("web"))))


# Proves an order whose service or version is no name fails the activate and the switch back before anything is asked of the
# host. Catches a bad name reaching the installer, the units or the filesystem.
def test_an_order_with_a_bad_name_fails_the_switch_before_the_host_is_touched() raises:
    var host = RepoHost[NoHook]("repo-names", NoHook())
    var services = strs("Not A Name", "web")
    var versions = strs("2.0.0", "no/version")
    for i in range(len(services)):
        var update = order(host.root(), services[i], versions[i])
        var error = activate_error(host.repository, update, apt_entry(None))
        assert_true(error.kind == SwitchError.FAILED, String(error))
        error = back_error(host.repository, update, apt_entry(None), Optional[BackTo]())
        assert_true(error.kind == SwitchError.FAILED, String(error))
    assert_equal(len(host.log.events()), 0)


# Proves the switch back to a previous version activates it again from its sealed directory with its own entry, and stops no unit.
# Catches a rollback that activates with the target's entry, or stops the units.
def test_the_switch_back_activates_the_previous_version_from_its_own_entry() raises:
    var host = RepoHost[NoHook]("repo-back-previous", NoHook())
    var update = order(host.root(), "web", "2.0.0")
    var previous = Version.parse("1.0.0")
    var error = back_error(
        host.repository,
        update,
        apt_entry(None),
        Optional[BackTo](BackTo(previous.copy(), host.root(), apt_entry(None))),
    )
    ended(error, 75, "coordinator_too_old")
    assert_equal(len(host.log.events()), 0)
    error = back_error(
        host.repository,
        update,
        apt_entry(None),
        Optional[BackTo](BackTo(previous.copy(), host.root(), entry("hostkeeper-archive"))),
    )
    assert_true(error.kind == SwitchError.FAILED, String(error))


# The number of calls of the service manager in `log`.
def _unit_calls(log: Log) -> Int:
    var count = 0
    for event in log.events():
        if event.kind == Event.UNIT:
            count += 1
    return count


# Proves the switch back of a first install stops each `run` unit in order, purges the package and removes `current` when it names
# the target; and leaves `current` when it names another version or there is none. Catches a rollback that leaves the unit running,
# unlinks another version, or leaves a link to the version it removed.
def test_the_switch_back_of_a_first_install_stops_purges_and_unlinks_current() raises:
    var host = RepoHost[NoHook]("repo-back-first", NoHook())
    var update = order(host.root(), "web", "2.0.0")
    var current = join(host.root(), "packages/web/current")
    host.repository.back(update, apt_entry(Optional[UInt64](9)), Optional[BackTo]())
    assert_equal(_unit_calls(host.log), 1, "one stop")
    symlink("1.0.0", current)
    host.repository.back(update, apt_entry(None), Optional[BackTo]())
    assert_true(Bool(lstat(current)), "another version stays")
    unlink(current)
    symlink("2.0.0", current)
    host.repository.back(update, apt_entry(None), Optional[BackTo]())
    assert_false(Bool(lstat(current)), "the target's link is gone")


# Proves the switch back fails, naming the cause, when a unit does not stop, when the installer has no backend, and when `current`
# is no link to a version. Catches a rollback that goes on after a unit that did not stop, and one that reads a file as a link.
def test_the_switch_back_of_a_first_install_fails_when_a_step_does() raises:
    var host = RepoHost[NoHook]("repo-back-fails", NoHook())
    var update = order(host.root(), "web", "2.0.0")
    host.units.fail_stop("web.service")
    var error = back_error(host.repository, update, apt_entry(None), Optional[BackTo]())
    assert_true(error.kind == SwitchError.FAILED and "web.service" in error.text, String(error))
    error = back_error(host.repository, update, entry("hostkeeper-archive"), Optional[BackTo]())
    assert_true(error.kind == SwitchError.FAILED and "no backend" in error.text, String(error))
    var current = join(host.root(), "packages/web/current")
    write_private(current, String("not a link").as_bytes())
    var free = entry("apt")
    free.manifest = Optional[Manifest](bare_manifest())
    error = back_error(host.repository, update, free, Optional[BackTo]())
    assert_true(error.kind == SwitchError.FAILED, String(error))


# Proves the switch back fails, and `current` stays, when the link naming the target cannot be removed. Catches a rollback that
# reports success with the link still there.
def test_the_switch_back_fails_when_current_cannot_be_unlinked() raises:
    var host = RepoHost[NoHook]("repo-back-unlink", NoHook())
    var ports = host.rig.ports()
    ports.fs = FaultFs.failing_at(host.root(), 1, Log())
    var daemon = host.rig.daemon_with(ports^)
    var repository = daemon.ctx.repository()
    var update = order(host.root(), "web", "2.0.0")
    var current = join(host.root(), "packages/web/current")
    symlink("2.0.0", current)
    var error = back_error(repository, update, apt_entry(None), Optional[BackTo]())
    assert_true(error.kind == SwitchError.FAILED, String(error))
    assert_true(Bool(lstat(current)))
    _ = host^


# Proves every tool run of the daemon's repository installer has a unit of its own, however many ports the daemon makes: two
# heartbeat reads of the same service, each through a port of its own, run their `dpkg-query` in two units, numbered by the daemon's
# one counter. Catches a heartbeat's read and an order's step asking systemd for the same transient unit.
def test_each_tool_run_of_the_daemon_has_a_unit_of_its_own() raises:
    var seen = Notes()
    var host = RepoHost[_SeenUnits]("repo-units", _SeenUnits(seen))
    var first = first_tool_run()
    host.repository.parts.tool_runs = RunCounter(first)
    for _ in range(2):
        try:
            _ = host.repository.drift(name("web"), apt_entry(None))
        except:
            pass
    assert_equal(
        lines(seen),
        strs(
            "hostkeeper-install-web-dpkg-query-" + String(first),
            "hostkeeper-install-web-dpkg-query-" + String(first + 1),
        ),
    )
    assert_equal(Int(first >> 32), getpid())


# Proves a stage whose entry is for another installer than the backend's ends `Failed` before the commit, `order_invalid`, and
# touches nothing on the host. Catches an entry of another installer being staged through the apt backend.
def test_a_stage_of_an_entry_for_another_installer_is_failed_order_invalid() raises:
    var host = RepoHost[NoHook]("repo-stage-refused", NoHook())
    var backend = backend_of_entry(entry("apt"))
    assert_true(Bool(backend), "a backend")
    var version = Version.parse("2.0.0")
    var wrong = _stage_reply(host.repository, Native.repository(backend.value()), "web", version, entry("tarball"))
    assert_equal(
        wrong,
        Reply.finished(Verdict.failed(Phase.BEFORE_COMMIT, Class.RELEASE), Optional[String]("order_invalid"), False),
    )


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
