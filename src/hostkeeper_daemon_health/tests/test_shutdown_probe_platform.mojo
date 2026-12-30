# =============================================================================
# test_shutdown_probe_platform.mojo -- the parts of the shutdown probe the Rust tests do not reach: how a finding prints, the last
# line of a job list that has no line end, and the platform probe of a systemd host over a script in place of `systemctl`.
# =============================================================================
#
# crates/hostkeeper-daemon/tests/shutdown_probe.rs is ported whole in test_shutdown_probe.mojo; its Rust `Debug` prints are never
# compared there, and `for_platform(LINUX, ..)` is only made, never asked. The three tests here assert what the code does.
# `Systemd.on_program` is the one seam added for them: it names the program the runner is asked to run (the host's
# `/usr/bin/systemctl` unless a test gives another), so the probe's real `ProcessRunner` runs a script of the scratch directory.
# Not ported: none.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_observe.command import MAX_STDOUT, ProcessRunner
from hostkeeper_steps._sys import chmod, write_atomic

from hostkeeper_daemon_health.shutdown_probe import TARGET_SUFFIX, GoingDown, Openrc, PlatformProbe, Systemd, shutdown_job
from hostkeeper_daemon_health.testing_scratch import Scratch


# Proves a finding prints as Rust's `Debug` does: the case name and the quoted text, for all three cases. Catches a `No` or an
# `Unknown` printed as a `Yes`, which would put the wrong word in the log of a marker decision.
def test_a_finding_prints_its_case_and_its_text() raises:
    assert_equal(String(GoingDown.yes("a")), String('Yes("a")'))
    assert_equal(String(GoingDown.no("b")), String('No("b")'))
    assert_equal(String(GoingDown.unknown("c")), String('Unknown("c")'))


# Proves the last line of a job list with no final line end is read as a line, and a `\r\n` line end is not part of the word.
# Catches a list whose last queued job is dropped when systemctl prints no final newline.
def test_the_last_job_line_needs_no_line_end() raises:
    var found = shutdown_job("7 foo.service start waiting\n8 poweroff" + String(TARGET_SUFFIX) + " start waiting")
    assert_true(Bool(found), "the last line is read")
    assert_equal(found.value(), String("poweroff"))
    var crlf = shutdown_job("9 reboot" + String(TARGET_SUFFIX) + " start\r\n")
    assert_true(Bool(crlf), "a carriage return does not hide the line")
    assert_equal(crlf.value(), String("reboot"))
    assert_true(not Bool(shutdown_job(String("7 foo.service start waiting"))), "a line that is no shutdown job")


# Proves the probe of a systemd host asks its program for the system's state and answers from what it printed: a script that
# prints `stopping` is a system going down, one that prints `running` and lists no jobs is not. Catches a platform probe that
# does not hand a systemd host's question to the systemd probe.
def test_the_platform_probe_of_a_systemd_host_asks_the_systemd_probe() raises:
    var scratch = Scratch.new("probe-platform-systemd")
    write_atomic(scratch.path, String("stopping"), String("#!/bin/sh\necho stopping\n").as_bytes())
    write_atomic(scratch.path, String("running"), String("#!/bin/sh\necho running\n").as_bytes())
    chmod(scratch.join("stopping"), 0o755)
    chmod(scratch.join("running"), 0o755)

    var stopping = PlatformProbe(
        PlatformProbe.SYSTEMD,
        Optional[Systemd[ProcessRunner]](Systemd(ProcessRunner(MAX_STDOUT)).on_program(scratch.join("stopping"))),
        Optional[Openrc](),
    )
    assert_equal(stopping.going_down(), GoingDown.yes("the system is stopping"))

    var running = PlatformProbe(
        PlatformProbe.SYSTEMD,
        Optional[Systemd[ProcessRunner]](Systemd(ProcessRunner(MAX_STDOUT)).on_program(scratch.join("running"))),
        Optional[Openrc](),
    )
    assert_equal(running.going_down(), GoingDown.no("the system is running, with no shutdown job queued"))
    _ = scratch^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
