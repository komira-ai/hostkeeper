# =============================================================================
# test_status.mojo -- what `Daemon.status` holds: each service's running version, last result, held halt and record, how it is
# observed, and the error of a status that cannot list the services.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/status.rs: status_reports_running_version_last_result_and_held_halt and
# a_status_that_cannot_list_the_services_is_an_error_naming_the_directory. Both are ported; none is left out.
#
# Deviations from the Rust, all of the shape of the language: the six statuses are copied out of the list one by one (a status is
# not destructured); `RecordState` is the struct of its kinds, so a record is read through `kind` and `record`; the running order
# is `spawn_order`, joined at the end through its `Spawned`; the daemon type is never named (`apt.daemon()`, and `Daemon(...)`
# with the ports it is given).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config.hostkeeper_version import HostkeeperVersion
from hostkeeper_hook import Step, Verdict
from hostkeeper_observe.observe import HealthView, Observation, RunUnitRestarts, ServiceState, VersionView
from hostkeeper_steps._sys import join, mkdir_p, write_private
from hostkeeper_steps.record import RECORD_FILE

from hostkeeper_daemon.executor import Daemon
from hostkeeper_daemon.halt import HaltStore
from hostkeeper_daemon.ports import Dirs
from hostkeeper_daemon.reply import RecordState, Reply
from hostkeeper_daemon.testing_apt import StdApt
from hostkeeper_daemon.testing_apt_services import installed, manifest_text, publish, update_of
from hostkeeper_daemon.testing_assert import name
from hostkeeper_daemon.testing_host import StdHost
from hostkeeper_daemon.testing_orders import BASE, OWN, update_order, with_entry
from hostkeeper_daemon.testing_threads import spawn_order


def _own() raises -> HostkeeperVersion:
    """The version of the daemon under test."""
    return HostkeeperVersion.parse(OWN)


def _record_file(state: String, service: String, text: String) raises:
    """The step record of `service` under `state`, holding the text `text`."""
    mkdir_p(join(state, service))
    write_private(join(join(state, service), RECORD_FILE), text.as_bytes())


# Proves each field of the status is read from its own service: `done` (whose order ended), `busy` (a step running), `halted` (a
# halt with a held generation), `broken` (a record that does not read), `newer` (a record a newer daemon wrote) and `idle` (nothing
# running), each with what it holds, listed in name order, with the observation of the one service the daemon runs. Catches a field
# of the status dropped or read from the wrong service.
def test_status_reports_running_version_last_result_and_held_halt() raises:
    var apt = StdApt.new("status-fields")
    installed(apt, "done", "2.0.0")
    _ = apt.rig.store_add("idle", "1.0.0", manifest_text("idle", "1.0.0"))
    apt.rig.link("idle", "current", ".hidden")
    apt.rig.launcher.exits("halted", Step.PREPARE, 76)
    var gate = apt.rig.launcher.hold("busy", Step.CUTOVER)
    # `halted` and `busy` run `BASE` before the daemon starts, as a host that was installed before the daemon under test started.
    installed(apt, "halted", String(BASE))
    installed(apt, "busy", String(BASE))
    var daemon = apt.daemon()
    var done_entry = publish(apt, "done", "2.1.0")
    var done_order = with_entry(update_order("done", "2.1.0", done_entry.digest, 3), done_entry)
    var done_reply = daemon.order(done_order)
    assert_equal(done_reply.kind, Reply.FINISHED, String(done_reply))
    _ = daemon.order(update_of(apt, "halted", "2.0.0", 1))
    HaltStore(apt.rig.state).raise_to(name("halted"), 3)
    _record_file(apt.rig.state, "broken", "{")
    _record_file(apt.rig.state, "newer", '{"schema": 9}')
    var busy_order = update_of(apt, "busy", "2.0.0", 1)
    var running = spawn_order(daemon, busy_order^)
    gate.entered(running)

    var status = daemon.status()
    assert_true(status.version == _own())
    var names = List[String]()
    for i in range(len(status.services)):
        names.append(String(status.services[i].service))
    assert_equal(len(names), 6)
    assert_equal(names[0], "broken")
    assert_equal(names[1], "busy")
    assert_equal(names[2], "done")
    assert_equal(names[3], "halted")
    assert_equal(names[4], "idle")
    assert_equal(names[5], "newer")
    var broken = status.services[0].copy()
    var busy = status.services[1].copy()
    var done = status.services[2].copy()
    var halted = status.services[3].copy()
    var idle = status.services[4].copy()
    var newer = status.services[5].copy()

    assert_true(idle.record == RecordState.absent())
    assert_false(Bool(idle.running_version))
    assert_false(idle.step_running())
    assert_true(Bool(done.running_version))
    assert_equal(String(done.running_version.value()), "2.1.0")
    var last = done.last_result()
    assert_true(Bool(last))
    assert_true(last.value().verdict == Verdict.succeeded(False))
    assert_equal(done.held_halt, Optional[UInt64](0))
    assert_false(done.step_running())
    assert_true(busy.step_running() and busy.locked)
    assert_false(Bool(busy.last_result()))
    assert_true(Bool(busy.running_version))
    assert_equal(
        String(busy.running_version.value()),
        "2.0.0",
        "the switch to the target comes before the cutover that is held",
    )
    assert_equal(busy.record.kind, RecordState.UNFINISHED, "the running order is unfinished: " + String(busy.record.kind))
    var current = busy.record.record.value().copy()
    assert_equal(current.step, Step.CUTOVER)
    assert_equal(current.attempt, 1)
    assert_equal(current.order_try, Optional[UInt64](1))
    assert_equal(current.target_version, "2.0.0")
    assert_equal(done.record.kind, RecordState.FINISHED, "the finished order: " + String(done.record.kind))
    var finished = done.record.record.value().copy()
    assert_equal(finished.order_try, Optional[UInt64](3))
    assert_equal(finished.target_version, "2.1.0")
    assert_equal(finished.tarball_digest, done_entry.digest)
    var halt_last = halted.last_result()
    assert_true(Bool(halt_last))
    assert_true(halt_last.value().verdict == Verdict.halt())
    assert_equal(halted.held_halt, Optional[UInt64](3))
    assert_equal(broken.record.kind, RecordState.UNREADABLE)
    assert_false(broken.step_running())
    assert_true(newer.record == RecordState.newer(9))
    # The service runs `done.service`, which the rig's service manager does not list.
    assert_true(Bool(done.observation))
    assert_true(
        done.observation.value()
        == Observation(
            "done",
            ServiceState.absent(),
            VersionView.not_live(),
            HealthView.not_probed(),
            Optional[String]("2.1.0"),
            Optional[String](),
            List[RunUnitRestarts](),
        )
    )
    assert_false(Bool(idle.observation), String(idle.service))
    assert_false(Bool(broken.observation), String(broken.service))
    assert_false(Bool(newer.observation), String(newer.service))

    gate.release()
    _ = running.result()
    # The rig's scratch directory goes with the last use of `apt`, which would be the busy order's argument above.
    _ = apt^


def _assert_listing_error(failed: Bool, text: String, dir: String) raises:
    """A status that failed (`failed`) with `text`, which starts with the text of a listing that failed under `dir`."""
    assert_true(failed, "a status that cannot list the services under " + dir)
    assert_true(text.startswith("cannot list the services under " + dir + ": "), text)


# Proves a status that cannot list the services is an error, not an empty host, and it names the directory it could not list: a file
# where the packages directory is, and a file where the state directory is. Catches a status that cannot list the services reported as
# an empty host, or one that names the wrong directory.
def test_a_status_that_cannot_list_the_services_is_an_error_naming_the_directory() raises:
    var host = StdHost.new("status-fail")
    var file = host.rig.dir.join("not-a-dir")
    var body = String("x")
    write_private(file, body.as_bytes())

    var packages_a_file = Dirs(host.rig.state, file, host.rig.dir.join("facts.json"))
    var first = Daemon(host.rig.daemon_config(), packages_a_file^, host.rig.ports(), _own())
    var failed = False
    var text = String()
    try:
        _ = first.status()
    except e:
        failed = True
        text = String(e)
    _assert_listing_error(failed, text, file)

    var state_a_file = Dirs(file, host.rig.packages_dir, host.rig.facts_file())
    var second = Daemon(host.rig.daemon_config(), state_a_file^, host.rig.ports(), _own())
    failed = False
    text = String()
    try:
        _ = second.status()
    except e:
        failed = True
        text = String(e)
    _assert_listing_error(failed, text, file)
    # The host's scratch directory goes with the last use of `host`, which would be the second daemon's ports above.
    _ = host^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
