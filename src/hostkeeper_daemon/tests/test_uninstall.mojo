# =============================================================================
# test_uninstall.mojo -- `uninstall`: the sequence of design section 4.7 in its order, what ends it early and what is then left,
# the refusals before anything changes, and what it never touches.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/uninstall.rs, whole (10 tests):
# uninstall_runs_the_sequence_in_the_documented_order, a_stuck_unit_ends_failed_unit_stuck_with_nothing_removed,
# uninstall_hook_exit_codes_map_to_verdicts, uninstall_unsupported_is_refused_before_anything_changes,
# uninstall_never_touches_the_services_data_directory, uninstall_leaves_other_services_package_and_versions_alone,
# boot_resumes_a_tombstoned_uninstall_without_an_order, an_uninstall_holds_its_service_and_a_lost_step_is_interrupted,
# an_uninstall_of_a_service_with_nothing_installed_removes_what_is_left and
# an_uninstall_of_a_service_of_an_installer_without_steps_removes_nothing.
# Not ported: none. In Mojo the Rust closures of the launcher (`during_additive`, `answer_tools`, `additive_fault`) are the
# launcher's data-shaped scripts (`during_additive_mark`, `during_additive_advance`, `hold_additive`, `additive_killed`,
# `additive_lost`, `additive_lost_unstoppable`, `AptHook.mark_installer_runs`); the signal and channel of the lock test are a
# `Gate`; the params file is read as text and its two values through `params_value`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_hook import Class, Phase, Step, Verdict, VerdictKind
from hostkeeper_hook.params import STAGED_RELEASE_KEY, TARGET_VERSION_KEY
from hostkeeper_placed.fakes import Event, FakeUnitControl, FsWrite, UnitCall
from hostkeeper_placed.rig import put, there
from hostkeeper_placed.store import InstalledEntry
from hostkeeper_steps._sys import chmod, join, mkdir_p, read_text, unlink
from hostkeeper_steps.launcher import Bound
from hostkeeper_steps.record import RECORD_FILE, Finished

from hostkeeper_daemon.boot_types import Outcome
from hostkeeper_daemon.halt import HELD_HALT_FILE, HaltStore
from hostkeeper_daemon.refusal import Refusal
from hostkeeper_daemon.reply import Reply
from hostkeeper_daemon.testing_assert import name, snapshot, succeeded
from hostkeeper_daemon.testing_host import StdHost, TestDaemon
from hostkeeper_daemon.testing_launcher import NoHook, params_value
from hostkeeper_daemon.testing_orders import d, uninstall_order, update_order
from hostkeeper_daemon.testing_rig import Rig
from hostkeeper_daemon.testing_threads import spawn_order


def _secs(n: UInt64) raises -> Bound:
    """A bound of `n` seconds."""
    return Bound.seconds(n)


def _finished(var verdict: Verdict, reason: Optional[String]) -> Reply:
    return Reply.finished(verdict^, reason.copy())


def _no_reason() -> Optional[String]:
    return Optional[String]()


def _installed(farm: StdHost, daemon: TestDaemon, service: String, version: String) raises:
    """`service` installed at `version` from a package that runs a unit, with an `uninstall` bound of 300 seconds. The version
    directories the install seals are read-only; they are opened up for the user the test runs as, as root's mode lets an
    uninstall delete them on a host."""
    _ = farm.publish_placed(service, version, Optional[UInt64](300))
    assert_equal(daemon.order(farm.install(service, version, 1)), succeeded())
    farm.open_up()


def _wants_link(service: String) -> String:
    """The enablement link of the unit `<service>.service`, as the host names it."""
    return "/etc/systemd/system/multi-user.target.wants/" + service + ".service"


def _gone(farm: StdHost, service: String) raises -> Bool:
    """Whether nothing of `service` is left: no package directory, no step record, no installed package, no enablement link, no
    record of its installer, no tombstone."""
    var record = farm.rig.placed_record()
    return (
        not there(join(farm.packages_dir, service))
        and not there(join(join(farm.state, service), String(RECORD_FILE)))
        and not farm.apt_installed(service)
        and not farm.rig.there(_wants_link(service))
        and not record.installed_entry(service)
        and not record.tombstone(service)
    )


def _components(path: String) -> Int:
    """How many non-empty components `path` has."""
    var count = 0
    for part in path.split("/"):
        if part.byte_length() > 0:
            count += 1
    return count


def _below(path: String) -> String:
    """`path` without its leading `/`."""
    if path.startswith("/"):
        return String(path[byte=1:])
    return path.copy()


def _effects(farm: StdHost) -> List[String]:
    """The events of the rig's placement log as a test reads them: each write of `placed.json` as `placed.json`, each removal as
    `remove <host path without its leading />` (a directory with a `/`) of a path at most three levels below the root, which is
    the version directory and no file inside it, each stop and reload, each mark; the temporary files, fsyncs, starts and queries
    of units are left out."""
    var out = List[String]()
    for event in farm.placed_log.log().events():
        if event.kind == Event.FS:
            var write = event.write.copy()
            if write.kind == FsWrite.RENAME and write.second.endswith("placed.json"):
                out.append("placed.json")
            elif write.kind == FsWrite.REMOVE and _components(write.first) <= 3:
                out.append("remove " + _below(write.first))
            elif write.kind == FsWrite.REMOVE_DIR and _components(write.first) <= 3:
                out.append("remove " + _below(write.first) + "/")
        elif event.kind == Event.UNIT:
            if event.call.kind == UnitCall.STOP:
                out.append("stop " + event.call.unit)
            elif event.call.kind == UnitCall.DAEMON_RELOAD:
                out.append("daemon-reload")
        else:
            out.append(event.text)
    return out^


def _within(path: String, dir: String) -> Bool:
    """Whether `path` is `dir` or below it, by whole components."""
    return path == dir or path.startswith(dir + "/")


# Proves the steps of the uninstall run in the order of design section 4.7: the tombstone is written first; the `run` unit is
# stopped; the hook's `uninstall` step runs, and its success is recorded; the installer's `remove` purges the package, takes its
# enablement links away and runs the `daemon-reload`; then, last, `current`, the seal, the version directory and the package
# directory go, the state directory with them, and the tombstone with them. Catches a step run out of the order of design section
# 4.7, for example the package removed before the hook ran.
def test_uninstall_runs_the_sequence_in_the_documented_order() raises:
    var farm = StdHost.new("uninstall-order")
    var daemon = farm.daemon()
    _installed(farm, daemon, "web", "1.0.0")
    farm.hook.mark_installer_runs(farm.placed_log)
    farm.launcher.during_additive_mark(farm.placed_log)
    farm.placed_log.log().clear()

    assert_equal(daemon.order(uninstall_order("web", 4)), succeeded())

    var want: List[String] = [
        # 1. The tombstone.
        "placed.json",
        # 2. The `run` unit stopped.
        "stop web.service",
        # 3. The hook's `uninstall` step, and its success recorded.
        "hook uninstall",
        "placed.json",
        # 4. The installer's `remove`: the package purged, the units' links taken away, the service manager reloaded, and the
        # record of the installer dropped.
        "dpkg --purge",
        "daemon-reload",
        "placed.json",
        # 5. Last: `current`, the seal, the version directory, the package directory; then the step record and its directory
        # (the daemon's own, not through the placement's filesystem); then the tombstone goes.
        "remove packages/web/current",
        "remove packages/web/1.0.0.seal",
        "remove packages/web/1.0.0/",
        "remove packages/web/",
        "placed.json",
    ]
    assert_equal(_effects(farm), want)
    assert_false(there(join(farm.state, "web")))
    assert_true(_gone(farm, "web"))
    var ran = farm.launcher.additive_ran()
    assert_equal(len(ran), 1)
    assert_equal(ran[0].call.step, "uninstall")
    assert_equal(ran[0].call.unit, "updater-web-uninstall-1")
    assert_equal(ran[0].call.bound, _secs(300))
    # The package's hook is the program at its fixed path, run with no argument of its own.
    assert_equal(len(ran[0].call.hook_args), 0)
    assert_equal(ran[0].call.executable, join(farm.packages_dir, "web/1.0.0/tree/usr/lib/web/hostkeeper-hook"))
    assert_equal(params_value(ran[0].params_text, String(TARGET_VERSION_KEY)), Optional[String]("1.0.0"))
    assert_equal(
        params_value(ran[0].params_text, String(STAGED_RELEASE_KEY)),
        Optional[String](join(farm.packages_dir, "web/1.0.0")),
    )
    var stopped = False
    for unit in farm.launcher.stops():
        if unit == "updater-web-uninstall-1":
            stopped = True
    assert_true(stopped)


# Proves an uninstall stops at a unit that will not stop, and removes nothing when it does: the order ends `Failed`, class
# environment, `unit_stuck`; the tombstone stands; the hook is not run; every file, link, seal and directory of the service is
# still there; the next order, once the unit stops, finishes the uninstall. Catches an uninstall that goes on past a unit that
# will not stop, or removes anything when it does not.
def test_a_stuck_unit_ends_failed_unit_stuck_with_nothing_removed() raises:
    var farm = StdHost.new("uninstall-stuck")
    _installed(farm, farm.daemon(), "web", "1.0.0")
    var before = snapshot(farm.rig.dir.path)
    var stuck = FakeUnitControl.new(farm.placed_log.log())
    stuck.fail_stop("web.service")
    var daemon = farm.daemon_with(farm.rig.placed_fs, stuck)
    assert_equal(
        daemon.order(uninstall_order("web", 1)),
        _finished(Verdict.failed(Phase.BEFORE_COMMIT, Class.ENVIRONMENT), Optional[String]("unit_stuck")),
    )
    assert_equal(len(farm.launcher.additive_runs()), 0)
    assert_true(Bool(farm.rig.placed_record().tombstone("web")))
    # Only `placed.json` changed: it holds the tombstone.
    var root = farm.rig.dir.path + "/"
    var placed = farm.rig.host_path("/placed/placed.json")
    assert_true(placed.startswith(root), placed)
    var changed = List[String]()
    for entry in snapshot(farm.rig.dir.path):
        var known = False
        for old in before:
            if old == entry:
                known = True
        if not known:
            changed.append(entry.copy())
    # Each entry of a snapshot is `<path below the scratch directory>\n<contents>`.
    assert_equal(len(changed), 1)
    assert_true(changed[0].startswith(String(placed[byte = root.byte_length() :]) + "\n"), changed[0])

    assert_equal(farm.daemon().order(uninstall_order("web", 2)), succeeded())
    assert_true(_gone(farm, "web"))


# Proves an exit of the `uninstall` step is read as its verdict and that each run is bounded by the manifest's `uninstall` bound:
# 0 completes; 1 leaves the service stopped and tombstoned, with its files; 75 is `Deferred` with the hook's wait, the tombstone
# kept; 76 halts, and the next order is refused `halted` and runs nothing; a run killed at its bound (the clock past it) is a
# failure. Catches an exit read as another verdict, or a bound that is not the manifest's.
def test_uninstall_hook_exit_codes_map_to_verdicts() raises:
    var farm = StdHost.new("uninstall-exits")
    var daemon = farm.daemon()
    var services: List[String] = ["ok", "fails", "defers", "halts", "killed"]
    for service in services:
        _installed(farm, daemon, service, "1.0.0")
    farm.launcher.additive_line("fails", Step.UNINSTALL, 1, '{"class":"environment","reason":"drain"}')
    farm.launcher.additive_line("defers", Step.UNINSTALL, 75, '{"retry_after_secs":120}')
    farm.launcher.additive_exits("halts", Step.UNINSTALL, 76)
    farm.launcher.additive_killed("killed", Step.UNINSTALL)
    # The run of `killed` is bounded; the clock goes past its bound while it runs.
    farm.launcher.during_additive_advance("killed", farm.clock)

    # A release whose step record is gone runs its step in generation 0.
    unlink(join(join(farm.state, "ok"), String(RECORD_FILE)))
    assert_equal(daemon.order(uninstall_order("ok", 1)), succeeded())
    assert_true(_gone(farm, "ok"))
    assert_equal(farm.launcher.additive_ran()[0].call.unit, "updater-ok-uninstall-0")
    assert_equal(
        daemon.order(uninstall_order("fails", 1)),
        _finished(Verdict.failed(Phase.BEFORE_COMMIT, Class.ENVIRONMENT), Optional[String]("drain")),
    )
    assert_equal(
        daemon.order(uninstall_order("defers", 1)),
        _finished(Verdict.deferred(Optional[UInt64](120)), _no_reason()),
    )
    assert_equal(daemon.order(uninstall_order("halts", 1)), _finished(Verdict.halt(), _no_reason()))
    assert_equal(
        daemon.order(uninstall_order("killed", 1)),
        _finished(Verdict.failed(Phase.BEFORE_COMMIT, Class.RELEASE), _no_reason()),
    )
    var record = farm.rig.placed_record()
    var left: List[String] = ["fails", "defers", "halts", "killed"]
    for service in left:
        var tombstone = record.tombstone(service).value().copy()
        assert_false(tombstone.hook_done, service)
        assert_equal(tombstone.halted, service == "halts", service)
        assert_true(there(join(join(farm.packages_dir, service), "1.0.0")), service)
        assert_true(Bool(farm.apt_installed(service)), service)
        assert_true(farm.rig.there(_wants_link(service)), service)
    var ran = farm.launcher.additive_ran()
    assert_equal(len(ran), 5)
    for each in ran:
        assert_equal(each.call.bound, _secs(300))

    var held = daemon.order(uninstall_order("halts", 2))
    assert_true(held.refusal() == Optional(Refusal.HALTED), String(held))
    assert_equal(len(farm.launcher.additive_runs()), 5)


# Proves an uninstall that cannot finish is refused before it changes anything: a manifest without an `uninstall` bound is
# `uninstall_unsupported`, as is the service `hostkeeper`; an unfinished order in the step record is `busy`, a halt in it
# `halted`, a held halt generation that does not read `halt_unreadable`, and a release that is not the tree its seal names
# `release_unreadable`. In each case `placed.json` holds no tombstone, nothing was stopped and no hook ran. Catches an uninstall
# begun that cannot finish, or that changes something before it refuses.
def test_uninstall_unsupported_is_refused_before_anything_changes() raises:
    var farm = StdHost.new("uninstall-refused")
    var daemon = farm.daemon()
    _ = farm.publish_placed("web", "1.0.0", Optional[UInt64]())
    assert_equal(daemon.order(farm.install("web", "1.0.0", 1)), succeeded())
    var installed: List[String] = ["lost", "halted", "garbled", "altered", "unsealed"]
    for service in installed:
        _installed(farm, daemon, service, "1.0.0")
    # hostkeeper's install is its self-update, which this package (no binary) cannot run: its package is put in place as an
    # install leaves it.
    _ = farm.rig.placed("hostkeeper", "1.0.0", Optional[UInt64](300))
    farm.rig.link("hostkeeper", "current", "1.0.0")
    farm.launcher.lose("lost", Step.VERIFY)
    _ = farm.publish_placed("lost", "2.0.0", Optional[UInt64](300))
    var lost = daemon.order(farm.update("lost", "2.0.0", 2))
    assert_true(lost.refusal() == Optional(Refusal.LAUNCHER_FAILED), String(lost))
    farm.launcher.exits("halted", Step.PREPARE, 76)
    _ = farm.publish_placed("halted", "2.0.0", Optional[UInt64](300))
    assert_equal(daemon.order(farm.update("halted", "2.0.0", 2)), _finished(Verdict.halt(), _no_reason()))
    put(join(join(farm.state, "garbled"), String(HELD_HALT_FILE)), "x\n")
    var hook = join(farm.packages_dir, "altered/1.0.0/tree/usr/lib/altered/hostkeeper-hook")
    chmod(hook, 0o755)
    put(hook, "#!changed\n")
    unlink(join(farm.packages_dir, "unsealed/1.0.0.seal"))
    farm.placed_log.log().clear()
    var before = snapshot(farm.rig.dir.path)

    var services: List[String] = ["web", "hostkeeper", "lost", "halted", "garbled", "altered", "unsealed"]
    var refusals = [
        Refusal.UNINSTALL_UNSUPPORTED,
        Refusal.UNINSTALL_UNSUPPORTED,
        Refusal.BUSY,
        Refusal.HALTED,
        Refusal.HALT_UNREADABLE,
        Refusal.RELEASE_UNREADABLE,
        Refusal.RELEASE_UNREADABLE,
    ]
    for i in range(len(services)):
        var reply = daemon.order(uninstall_order(services[i], 1))
        assert_true(reply.refusal() == Optional(refusals[i]), services[i] + ": " + String(reply))
        assert_true(reply.kind == Reply.REFUSED, services[i] + ": " + String(reply))
    var web = daemon.order(uninstall_order("web", 1))
    assert_true(web.kind == Reply.REFUSED, String(web))
    assert_equal(web.detail, "the manifest of web 1.0.0 has no [hook.timeout_secs] uninstall")
    assert_equal(len(farm.rig.placed_record().tombstone_services()), 0)
    assert_equal(len(_effects(farm)), 0)
    assert_equal(len(farm.launcher.additive_runs()), 0)
    assert_equal(snapshot(farm.rig.dir.path), before)


# Proves an uninstall never touches the service's own data: a sentinel under the fake `/var/lib/<service>` and one under
# `/etc/<service>` survive the uninstall byte for byte, and the recording filesystem logs no operation below either. Catches an
# uninstall that removes the service's data or configuration with its package.
def test_uninstall_never_touches_the_services_data_directory() raises:
    var farm = StdHost.new("uninstall-data")
    var daemon = farm.daemon()
    _installed(farm, daemon, "web", "1.0.0")
    var data = join(farm.rig.dir.path, "var/lib/web")
    var config = join(farm.rig.dir.path, "etc/web")
    var dirs: List[String] = [data, config]
    for dir in dirs:
        mkdir_p(dir)
        put(join(dir, "sentinel"), "the service's own\n")
    farm.placed_log.log().clear()
    assert_equal(daemon.order(uninstall_order("web", 1)), succeeded())
    for dir in dirs:
        assert_equal(read_text(join(dir, "sentinel")), "the service's own\n")
    var touched = 0
    for event in farm.placed_log.log().events():
        if event.kind != Event.FS:
            continue
        var paths = List[String]()
        paths.append(event.write.first.copy())
        if event.write.kind == FsWrite.RENAME or event.write.kind == FsWrite.SYMLINK:
            paths.append(event.write.second.copy())
        for path in paths:
            if _within(path, "/var/lib/web") or _within(path, "/etc/web"):
                touched += 1
    assert_equal(touched, 0)


# Proves an uninstall removes nothing that is another service's: `api` and `web` both installed, `web` uninstalled; the entry of
# `api` in `placed.json`, its package, its enablement link, its version directory, its seal, its `current` and its step record
# are as they were. A held-halt file `web` was left with, holding no halt, goes with the rest of `web`'s state directory. Catches
# an uninstall that removes by a pattern that reaches another service.
def test_uninstall_leaves_other_services_package_and_versions_alone() raises:
    var farm = StdHost.new("uninstall-other")
    var daemon = farm.daemon()
    _installed(farm, daemon, "web", "1.0.0")
    _installed(farm, daemon, "api", "2.0.0")
    HaltStore(farm.state).raise_to(name("web"), 4)
    # What else a crash may leave in the state directory goes, a held halt of no halt too.
    put(join(join(farm.state, "web"), "params.toml.tmp"), "x")
    var api_entry = farm.rig.placed_record().installed_entry("api")
    assert_true(Bool(api_entry), "api is recorded as installed")
    var api_package = farm.apt_installed("api")
    assert_true(Bool(api_package), "api's package is installed")
    var api_dir = join(farm.packages_dir, "api")
    var api_before = snapshot(api_dir)
    var record_before = read_text(join(join(farm.state, "api"), String(RECORD_FILE)))

    assert_equal(daemon.order(uninstall_order("web", 1)), succeeded())

    var record = farm.rig.placed_record()
    assert_true(record.installed_entry("api") == api_entry)
    assert_true(farm.apt_installed("api") == api_package)
    assert_true(farm.rig.there(_wants_link("api")))
    assert_equal(snapshot(api_dir), api_before)
    assert_equal(read_text(join(join(farm.state, "api"), String(RECORD_FILE))), record_before)
    assert_true(_gone(farm, "web"))
    assert_false(there(join(farm.state, "web")))


# Proves a tombstone does not wait for an order, and that the start resumes it from its beginning: an uninstall whose hook failed
# leaves its tombstone; the daemon's next start resumes it without any order, runs the hook again and finishes it, and the report
# carries its verdict for the heartbeat; a halted uninstall is left halted by the start. Catches a tombstone that waits for an
# order to be finished, or a resume that starts again from the beginning.
def test_boot_resumes_a_tombstoned_uninstall_without_an_order() raises:
    var farm = StdHost.new("uninstall-boot")
    var daemon = farm.daemon()
    _installed(farm, daemon, "web", "1.0.0")
    _installed(farm, daemon, "api", "1.0.0")
    farm.launcher.additive_exits("web", Step.UNINSTALL, 1)
    farm.launcher.additive_exits("api", Step.UNINSTALL, 76)
    var first = daemon.order(uninstall_order("web", 1))
    assert_true(first.kind == Reply.FINISHED and first.verdict.kind == VerdictKind.FAILED, String(first))
    assert_equal(daemon.order(uninstall_order("api", 1)), _finished(Verdict.halt(), _no_reason()))
    _ = daemon^

    var pair = farm.booted()
    var restarted = pair[0].copy()
    ref report = pair[1]
    assert_true(
        report.services.of("web").verdict() == Optional(Finished(Verdict.succeeded(False), _no_reason())),
        String(report.services.of("web").outcome),
    )
    var api = report.services.of("api").outcome.copy()
    assert_true(api.kind == Outcome.INTERRUPTED and api.refusal == Refusal.HALTED, String(api))
    assert_true(_gone(farm, "web"))
    assert_true(farm.rig.placed_record().tombstone("api").value().halted)
    var runs = List[String]()
    for each in farm.launcher.additive_ran():
        runs.append(each.call.service.copy())
    var want: List[String] = ["web", "api", "web"]
    assert_equal(runs, want)
    _ = restarted^


# Proves a second uninstall is not run beside the first, nor another order beside it, and that a launcher failure is not taken
# for the hook's verdict: a resend while the uninstall runs answers that it runs, an update of the service is `busy` (`locked by
# an order to uninstall it`); a launcher that lost the step's unit has it stopped and the uninstall interrupted with the
# tombstone kept, and one whose unit cannot be stopped keeps the service locked, every later order of it `busy`. Catches a
# second uninstall run beside the first, or a launcher failure read as the hook's verdict.
def test_an_uninstall_holds_its_service_and_a_lost_step_is_interrupted() raises:
    var farm = StdHost.new("uninstall-lock")
    var daemon = farm.daemon()
    _installed(farm, daemon, "web", "1.0.0")
    var gate = farm.launcher.hold_additive("web", Step.UNINSTALL)
    var running = spawn_order(daemon, uninstall_order("web", 1))
    gate.entered(running)
    assert_equal(daemon.order(uninstall_order("web", 1)), Reply.running())
    assert_equal(
        daemon.order(update_order("web", "2.0.0", d(), 2)),
        Reply.refused(Refusal.BUSY, "web is locked by an order to uninstall it"),
    )
    gate.release()
    assert_equal(running.result(), succeeded())
    # The host's scratch directory goes with it: it must outlive the daemon's order.
    _ = farm^

    var lost_farm = StdHost.new("uninstall-lost")
    var lost_daemon = lost_farm.daemon()
    _installed(lost_farm, lost_daemon, "lost", "1.0.0")
    _installed(lost_farm, lost_daemon, "stuck", "1.0.0")
    lost_farm.launcher.additive_lost("lost", Step.UNINSTALL)
    lost_farm.launcher.additive_lost_unstoppable("stuck", Step.UNINSTALL)
    var lost = lost_daemon.order(uninstall_order("lost", 1))
    assert_true(lost.refusal() == Optional(Refusal.LAUNCHER_FAILED), String(lost))
    assert_true(Bool(lost_farm.rig.placed_record().tombstone("lost")))
    var stuck = lost_daemon.order(uninstall_order("stuck", 1))
    assert_true(stuck.refusal() == Optional(Refusal.UNSTOPPED), String(stuck))
    var again = lost_daemon.order(uninstall_order("stuck", 2))
    assert_true(again.refusal() == Optional(Refusal.BUSY), String(again))
    assert_equal(lost_daemon.order(uninstall_order("lost", 2)), succeeded())
    _ = lost_farm^


# Proves an uninstall of a service with no release installed neither fails nor runs a hook, and leaves nothing a failed install
# staged: with only a staged version and its step record left, the tombstone is written as done with its hook, nothing is
# stopped or run, and the package and the record go; with nothing of the service on the host, it is a success that writes
# nothing. Catches an uninstall of an absent release that fails, runs a hook, or leaves what a failed install staged.
def test_an_uninstall_of_a_service_with_nothing_installed_removes_what_is_left() raises:
    var farm = StdHost.new("uninstall-absent")
    var daemon = farm.daemon()
    _ = farm.publish_placed("web", "1.0.0", Optional[UInt64](300))
    farm.launcher.exits("web", Step.PREPARE, 1)
    var failed = daemon.order(farm.install("web", "1.0.0", 1))
    assert_true(failed.kind == Reply.FINISHED and failed.verdict.kind == VerdictKind.FAILED, String(failed))
    farm.open_up()
    farm.placed_log.log().clear()
    assert_equal(daemon.order(uninstall_order("web", 1)), succeeded())
    assert_true(_gone(farm, "web"))
    assert_equal(len(farm.launcher.additive_runs()), 0)
    for effect in _effects(farm):
        assert_false(effect.startswith("stop "), effect)

    farm.placed_log.log().clear()
    assert_equal(daemon.order(uninstall_order("web", 2)), succeeded())
    assert_equal(len(farm.placed_log.log().events()), 0)

    # Only a staged version, and no state directory at all.
    var rig = Rig.new("uninstall-staged", NoHook())
    rig.stage("api", "1.0.0")
    assert_equal(rig.daemon().order(uninstall_order("api", 1)), succeeded())
    assert_false(there(join(rig.packages_dir, "api")))
    assert_false(there(rig.state))


# Proves an uninstall does not remove a service by the steps of another installer: a service `placed.json` records with an
# installer this daemon has no steps of (one a newer binary installed, before a fallback) is stopped and its hook run, and then
# nothing of it is removed: the uninstall is interrupted naming the installer, and its links, its package and its tombstone stay
# for a daemon that has those steps. Catches an uninstall of another installer's service by the apt steps.
def test_an_uninstall_of_a_service_of_an_installer_without_steps_removes_nothing() raises:
    var farm = StdHost.new("uninstall-installer")
    var daemon = farm.daemon()
    _installed(farm, daemon, "web", "1.0.0")
    var record = farm.rig.placed_record()
    record.put_installed("web", InstalledEntry("oci-image"))
    farm.rig.save_placed(record)
    var reply = daemon.order(uninstall_order("web", 1))
    assert_equal(
        reply,
        Reply.interrupted(
            Refusal.LINK_FAILED,
            'web is installed by the installer "oci-image", which this daemon has no steps of',
        ),
    )
    var after = farm.rig.placed_record()
    assert_true(after.tombstone("web").value().hook_done)
    assert_true(farm.rig.there(_wants_link("web")))
    assert_true(Bool(farm.apt_installed("web")))
    var kept = join(join(farm.packages_dir, "web"), "1.0.0")
    assert_true(there(kept))
    _ = farm^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
