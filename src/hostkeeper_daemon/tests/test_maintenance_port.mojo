# =============================================================================
# test_maintenance_port.mojo -- what the sequencer of `hostkeeper_daemon_maintenance` needs of the daemon
# (`hostkeeper_daemon.maintenance_port`): its boot id, log, alerts and launch, and the resume of a turn from a context.
# =============================================================================
#
# New in the Mojo port (the Rust `drive` reads these from `Ctx`); one test per method:
#   * test_the_port_reads_the_boot_id_of_the_daemons_clock: the clock's boot id, and the error of a clock that cannot read it.
#     Catches a port that makes up a boot id or hides that it cannot be read (the turn would then never wait for its reboot).
#   * test_the_port_logs_and_alerts_through_the_context: a line is written with the daemon's prefix, an alert with its level, token
#     and detail. Catches a log or an alert that is dropped or written in another form.
#   * test_the_port_launches_a_step_through_the_launcher_of_the_host: the stage launched is `hostkeeper prepare`, ended `ok`.
#     Catches a port whose launch is not the daemon's.
#   * test_resume_maintenance_of_a_context_with_no_record_is_none: none and nothing launched. Catches a resume that makes up a turn.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_steps._sys import mkdir_p
from hostkeeper_steps.maintenance_machine import Launch, Outcome

from hostkeeper_daemon_maintenance.drive import RunParams
from hostkeeper_daemon_maintenance.hook_params import MaintainParams
from hostkeeper_daemon.maintenance_launch import write_params
from hostkeeper_daemon.maintenance_port import DaemonRunPort, resume_maintenance, run_port
from hostkeeper_daemon.program import host_exe
from hostkeeper_daemon.testing_assert import alerting, lines
from hostkeeper_daemon.testing_launcher import NoHook
from hostkeeper_daemon.testing_launcher_maintain import launched
from hostkeeper_daemon.testing_maintain import assert_nothing_driven, boot, fresh, linux_kinds, strings, terms
from hostkeeper_daemon.testing_rig import PlainRig


# Proves the boot id of the port is the daemon clock's, and a clock that cannot read it makes the port raise. Catches a port that
# makes up a boot id or hides that it cannot be read.
def test_the_port_reads_the_boot_id_of_the_daemons_clock() raises:
    var rig = PlainRig.new("port-boot-id", NoHook())
    var daemon = rig.daemon()
    var port = run_port(daemon.ctx)
    assert_equal(port.boot_id(), boot("boot-1"))
    rig.clock.lose_boot_id()
    var failed = False
    try:
        _ = port.boot_id()
    except:
        failed = True
    assert_true(failed, "an unreadable boot id is an error")
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves a line the port logs is written with the daemon's prefix, and an alert with its level, token and detail. Catches a log or
# an alert that is dropped or written in another form.
def test_the_port_logs_and_alerts_through_the_context() raises:
    var rig = PlainRig.new("port-log", NoHook())
    var made = alerting(rig.daemon())
    var daemon = made[0].copy()
    var log = made[1].copy()
    var port = run_port(daemon.ctx)
    port.log(String("maintenance run run-1: resumed"))
    port.alert(String("maintenance_stopped"), String("maintenance run run-1: stopped"))
    assert_equal(
        lines(log),
        strings(
            "hostkeeper daemon: maintenance run run-1: resumed",
            "hostkeeper daemon: level=error alert=maintenance_stopped maintenance run run-1: stopped",
        ),
    )
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves the port launches the stage as the daemon does: through the host's launcher as `hostkeeper prepare`, and the exit 0 ends
# `ok`. Catches a port whose launch is not the daemon's.
def test_the_port_launches_a_step_through_the_launcher_of_the_host() raises:
    var rig = PlainRig.new("port-launch", NoHook())
    var dir = rig.maintenance_dir()
    mkdir_p(dir)
    var daemon = rig.daemon()
    var order = terms(linux_kinds(), Optional[UInt64]())
    write_params(dir, order.copy())
    var port = DaemonRunPort(daemon.ctx.copy(), host_exe())
    var outcome = port.launch(dir, fresh(), Launch.stage(), RunParams.of(MaintainParams.new(order^)))
    assert_equal(outcome, Outcome.ok())
    assert_equal(launched(rig.launcher), strings("hostkeeper prepare"))
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves a context whose host holds no run record resumes nothing: none, and nothing launched. Catches a resume that makes up a
# turn.
def test_resume_maintenance_of_a_context_with_no_record_is_none() raises:
    var rig = PlainRig.new("port-resume-none", NoHook())
    var daemon = rig.daemon()
    assert_nothing_driven(resume_maintenance(daemon.ctx))
    assert_equal(len(launched(rig.launcher)), 0)
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
