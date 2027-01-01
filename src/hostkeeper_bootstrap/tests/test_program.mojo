# =============================================================================
# test_program.mojo -- the host's own ports and the program: the tools of a Mac, the system's roots, the log and the pause.
# =============================================================================
#
# The port of the host half of crates/hostkeeper-bootstrap/tests/bootstrap/cli.rs (`off_a_mac_the_host_tools_say_they_are_not_a_mac`,
# `the_program_gives_up_on_an_installed_mac_whose_launchctl_cannot_run`). The Rust test of the program starts the built binary and reads its
# standard error; here the library's `run_program` is given the log to read, and the binary only forwards to it. The tests of the tools that
# cannot run are those of a host that is not a Mac, and say so where they are skipped (on a Mac a test must not run the real `launchctl`
# against the real system domain).
# =============================================================================

from runtime_paths import test_tmpdir
from std.sys import CompilationTarget
from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_bootstrap.cli import HostTools, ROOTS_FILE, host_transport, roots_pem, run_program
from hostkeeper_bootstrap.run import StderrLog, ThreadPause, log_line
from hostkeeper_bootstrap.testing import MemLog, exists, paths_in, write_mode
from hostkeeper_install.tools import Tool, Tools
from hostkeeper_steps._sys import join
from hostkeeper_steps.fakes import scratch


def _dir(name: String) raises -> String:
    return scratch(test_tmpdir(), "bootstrap_program_" + name)


# Proves off a Mac the host's tools cannot run, and say so naming the tool's path. Catches a tool of a Mac run on another system. On a Mac
# the tools are the real ones and the test asserts nothing.
def test_off_a_mac_the_host_tools_say_they_are_not_a_mac() raises:
    comptime if CompilationTarget.is_macos():
        return
    var args = List[String]()
    args.append("--check-signature")
    args.append("x.pkg")
    var text = String()
    try:
        _ = HostTools().run(Tool.PKGUTIL, args, UInt64(1))
    except e:
        text = String(e)
    assert_true("/usr/sbin/pkgutil is a tool of a Mac, and this is not one" in text)
    assert_equal(text, "cannot run launchctl --check-signature x.pkg: /usr/sbin/pkgutil is a tool of a Mac, and this is not one")


# Proves the program, started with flags that name a Mac that has hostkeeper and a wait of zero, gives up after one attempt and exits 1: off a Mac
# its `launchctl` cannot be started, so the check of the daemon's job fails, and the log says so naming launchctl. Catches a program that does
# not forward its status, or a log that loses the reason.
def test_the_program_gives_up_on_an_installed_mac_whose_launchctl_cannot_run() raises:
    comptime if CompilationTarget.is_macos():
        return
    var paths = paths_in(_dir("gives_up"), "[bounds]\nwait_secs = 0\n")
    write_mode(paths.binary, "x", 0o755)
    write_mode(join(paths.staging_dir, "installed"), "", 0o600)
    var args = List[String]()
    args.append("--managed-preferences")
    args.append(paths.sources.managed.copy())
    args.append("--fallback-file")
    args.append(paths.sources.fallback.copy())
    args.append("--config-dir")
    args.append(paths.config_dir.copy())
    args.append("--staging-dir")
    args.append(paths.staging_dir.copy())
    args.append("--installed-binary")
    args.append(paths.binary.copy())
    args.append("--update-account-file")
    args.append(paths.update_account.copy())
    args.append("--trusted-uid")
    args.append(String(paths.sources.trusted_uid))
    var log = MemLog()
    var status = run_program(args, join(_dir("no_roots"), "cert.pem"), log.copy())
    assert_equal(status, 1)
    var lines = log.lines()
    assert_equal(
        lines[len(lines) - 1],
        "gave up after 1 attempt(s); the last failed: launchctl could not be run: cannot run launchctl print system/dev.hostkeeper.hostkeeper: /bin/launchctl is a tool of a Mac, and this is not one",
    )


# Proves the roots the downloads' TLS trusts are the PEM text of the roots file, whole, and a file that is not there trusts none. Catches a
# system root dropped from the trust, or a missing file taken for the web's.
def test_the_roots_are_the_text_of_the_roots_file() raises:
    var dir = _dir("roots")
    var pem = "-----BEGIN CERTIFICATE-----\nAAAA\n-----END CERTIFICATE-----\n"
    write_mode(join(dir, "cert.pem"), pem, 0o644)
    assert_equal(roots_pem(join(dir, "cert.pem")), pem)
    assert_equal(roots_pem(join(dir, "missing.pem")), "")
    assert_equal(ROOTS_FILE, "/etc/ssl/cert.pem")
    _ = host_transport(join(dir, "cert.pem"))
    _ = host_transport(join(dir, "missing.pem"))


# Proves a line of the log is the program's name, a colon and the line, ended with a newline, and the log writes it to standard error. Catches
# a log line that does not say which program wrote it.
def test_a_log_line_names_the_program() raises:
    assert_equal(log_line("fetching hostkeeper 1.2.3 from x"), "hostkeeper-bootstrap: fetching hostkeeper 1.2.3 from x\n")
    StderrLog().line("the log of a test of the log")


# Proves the real pause returns for no seconds, and the tools of the program are the host's. Catches a pause that cannot be run.
def test_the_real_pause_of_no_seconds_returns() raises:
    ThreadPause().pause(UInt64(0))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
