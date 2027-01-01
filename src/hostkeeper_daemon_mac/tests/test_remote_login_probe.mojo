# =============================================================================
# test_remote_login_probe.mojo -- the Remote Login probe a Mac's daemon runs at its start: the report of its twenty-one steps,
# from scripted programs, a scripted sshd and files in a scratch directory; the cut of long text; the banner read from an sshd that
# closes or stays silent.
# =============================================================================
#
# The port of the report tests of crates/hostkeeper-daemon/tests/remote_login_probe.rs: a_mac_without_full_disk_access_reports_all_twenty_one_steps,
# programs_that_cannot_run_are_reported_by_their_errors_and_the_files_are_still_read,
# a_command_killed_at_its_deadline_is_reported_with_the_deadline_text, a_long_output_is_cut_and_marks_its_step_truncated,
# a_long_list_of_include_lines_is_cut, a_listener_that_closes_at_once_gives_an_empty_banner_and_no_error,
# a_listener_that_never_writes_gives_a_banner_error and the_sleep_that_started_a_night_survives_its_maintenance_wakes.
# The text helpers are in test_remote_login_text, the start on a thread in test_remote_login_start.
#
# Deviations from the Rust: sshd is `FakeConnect` of the health probe's transport (the Rust plays it on a loopback listener), so
# the "silent" listener is a read that fails with ETIMEDOUT, as the real transport's read does at its deadline, and no test waits
# for one; the files are the Mac's own paths under a scratch directory.
# =============================================================================

from runtime_paths import test_tmpdir
from std.sys.info import CompilationTarget
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_launchd.launchctl import LAUNCHCTL, LaunchctlError, LaunchctlOutput
from hostkeeper_link.fakes import FakeClock
from hostkeeper_link.probe import ProbeStep, RemoteLoginProbe
from hostkeeper_observe.fake_io import Chunk, FakeConnect
from hostkeeper_observe.health import errno_econnrefused, errno_etimedout
from hostkeeper_steps._sys import remove_tree, write_atomic
from hostkeeper_steps.fakes import scratch

from hostkeeper_daemon_mac.keep_awake import PMSET
from hostkeeper_daemon_mac.mac import CODESIGN
from hostkeeper_daemon_mac.remote_login_probe import (
    ACCESS_SSH_GROUP,
    DSCL,
    FULL_DISK_ACCESS_QUERY,
    SQLITE3,
    SSHD_PLIST,
    SSHD_SERVICE,
    STEP_TEXT,
    SYSTEMSETUP,
    run,
)
from hostkeeper_daemon_mac.testing_probe import Fakes, places_under

comptime FDA_REQUIRED = "Turning Remote Login on or off requires Full Disk Access privileges.\n"
"""What `systemsetup -setremotelogin on` says on a Mac whose caller has no Full Disk Access: the message Apple documents for it."""
comptime NOT_LOADED = 'Could not find service "com.openssh.sshd" in domain for system\n'
"""What `launchctl print` says for a service that is not loaded, as the Mac prints it."""
comptime NO_RECORD = "<dscl_cmd> DS Error: -14136 (eDSRecordNotFound)\n"
"""What `dscl` says for a record that does not exist."""
comptime SSHD_LOADED = "system/com.openssh.sshd = {\n\tstate = running\n\tprogram = /usr/libexec/sshd-keygen-wrapper\n}\n"
"""What `launchctl print` says once sshd is bootstrapped."""
comptime REQUIREMENT = 'designated => cdhash H"0123456789abcdef0123456789abcdef01234567"\n'
"""The designated requirement `codesign -dr -` prints for the installed binary."""
comptime BANNER = "SSH-2.0-OpenSSH_9.8\r\n"
"""The banner sshd writes first."""
comptime STARTED: UInt64 = 1_700_000_000
"""The probe starts at this unix time."""
comptime PMSET_CUSTOM = "AC Power:\n sleep                0\n disksleep            0\n"
comptime ASSERTIONS = "Assertion status system-wide:\n   PreventUserIdleSystemSleep     0\n"
comptime PORT: UInt16 = 2222
"""The port the probe's tests have sshd at: their transport is scripted, so none is ever opened."""
comptime ADDRESS = "127.0.0.1:2222"


def _words(*words: String) -> List[String]:
    var out = List[String]()
    for word in words:
        out.append(word)
    return out^


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    for b in text.as_bytes():
        out.append(b)
    return out^


def _command(name: String, program: String, args: List[String]) -> ProbeStep:
    """A step of `name` that ran `program` with `args`, nothing else known."""
    var argv = List[String]()
    argv.append(program.copy())
    for arg in args:
        argv.append(arg.copy())
    return ProbeStep(name, argv^)


def _reading(name: String, what: String, path: String) -> ProbeStep:
    """A step of `name` that read `what` at `path`."""
    return ProbeStep(name, _words(what, path))


def _connecting(name: String) -> ProbeStep:
    """The step of the banner read."""
    return ProbeStep(name, _words("connect", ADDRESS))


def _ended(var step: ProbeStep, code: Int, stdout: String, stderr: String) -> ProbeStep:
    step.exit_code = Optional[Int](code)
    step.stdout = stdout.copy()
    step.stderr = stderr.copy()
    return step^


def _with_stdout(var step: ProbeStep, stdout: String) -> ProbeStep:
    step.stdout = stdout.copy()
    return step^


def _with_error(var step: ProbeStep, error: String) -> ProbeStep:
    step.error = error.copy()
    return step^


def _unscripted(var step: ProbeStep) -> ProbeStep:
    """`step` that could not be run because nothing answered it, as a `FakeLaunchctl` with no script says."""
    var args = List[String]()
    for i in range(1, len(step.argv)):
        args.append(step.argv[i].copy())
    step.error = String(LaunchctlError.spawn(" ".join(args), "the fake has no answer"))
    return step^


def _skeleton(tcc_db: String, running: String, installed: String, sshd_config: String, daemon_log: String) -> List[ProbeStep]:
    """Every step of the probe in its order, none with an outcome yet, for the given places."""
    var steps = List[ProbeStep]()
    steps.append(_command("remote_login_get_before", SYSTEMSETUP, _words("-getremotelogin")))
    steps.append(_command("sshd_print_before", LAUNCHCTL, _words("print", SSHD_SERVICE)))
    steps.append(_connecting("ssh_banner_before"))
    steps.append(_command("remote_login_set_on", SYSTEMSETUP, _words("-setremotelogin", "on")))
    steps.append(_command("remote_login_get_after_set", SYSTEMSETUP, _words("-getremotelogin")))
    steps.append(_command("sshd_enable", LAUNCHCTL, _words("enable", SSHD_SERVICE)))
    steps.append(_command("sshd_bootstrap", LAUNCHCTL, _words("bootstrap", "system", SSHD_PLIST)))
    steps.append(_command("sshd_print_after", LAUNCHCTL, _words("print", SSHD_SERVICE)))
    steps.append(_command("remote_login_get_after", SYSTEMSETUP, _words("-getremotelogin")))
    steps.append(_connecting("ssh_banner_after"))
    steps.append(_reading("sshd_config_include", "read", sshd_config))
    steps.append(_command("access_ssh_group", DSCL, _words(".", "-read", ACCESS_SSH_GROUP)))
    steps.append(_reading("tcc_db_open", "open", tcc_db))
    steps.append(_command("tcc_full_disk_access", SQLITE3, _words("-readonly", tcc_db, FULL_DISK_ACCESS_QUERY)))
    steps.append(_command("codesign_running", CODESIGN, _words("-dvv", running)))
    steps.append(_command("codesign_installed_requirement", CODESIGN, _words("-dr", "-", installed)))
    steps.append(_command("power_custom", PMSET, _words("-g", "custom")))
    steps.append(_command("power_settings", PMSET, _words("-g")))
    steps.append(_command("power_assertions", PMSET, _words("-g", "assertions")))
    steps.append(_command("power_log_sleep_wake", PMSET, _words("-g", "log")))
    steps.append(_reading("keep_awake_log", "read", daemon_log))
    return steps^


def _expect_same(probe: RemoteLoginProbe, expected: List[ProbeStep]) raises:
    """Every step of `probe` is the expected one, named and compared as JSON, and there are no others."""
    assert_equal(len(probe.steps), len(expected))
    for i in range(len(expected)):
        assert_equal(probe.steps[i].to_json(), expected[i].to_json())


def _clock() -> FakeClock:
    return FakeClock(STARTED, 5)


def _banner_server() -> FakeConnect:
    """An sshd that writes its banner to each of the two connections, then closes."""
    var connect = FakeConnect()
    for _ in range(2):
        var chunks = List[Chunk]()
        chunks.append(Chunk.bytes(_bytes(BANNER)))
        connect.reply(chunks^)
    return connect^


def _dir(name: String) raises -> String:
    return scratch(test_tmpdir(), name)


# Proves a Mac that has no Full Disk Access gets the full report of twenty-one steps, in order, each with the exact exit code and
# text its program gave: Remote Login off before and after the set that Full Disk Access refuses, sshd not loaded until the
# bootstrap, the banner read twice from sshd, the `Include` lines of the configuration kept (a line is kept when its first seven
# bytes are `include` in any case, so `IncludeNot` is kept too, and a line of fewer than seven bytes never is), the privacy
# database readable and its rows empty, the signature of the running binary and the requirement of the installed one, the power
# settings and the newest sleep and wake lines of the log and the daemon's own `keep_awake:` lines. Catches a step left out, run
# twice or out of order, an exit code or a stream swapped, a command that is not the documented one, and an `Include` rule that
# keeps a comment or drops a line of another case.
def test_a_mac_without_full_disk_access_reports_all_twenty_one_steps() raises:
    var dir = _dir("probe-fda")
    var places = places_under(dir, PORT)
    write_atomic(
        dir,
        "sshd_config",
        String(
            "# Include commented\nInclude /etc/ssh/sshd_config.d/*\n  INCLUDE /x/y\nIncludeNot z\nIncl\n"
            "PasswordAuthentication no\n"
        ).as_bytes(),
    )
    write_atomic(dir, "TCC.db", String("").as_bytes())
    write_atomic(
        dir,
        "daemon.err.log",
        String(
            "hostkeeper daemon: level=info keep_awake: pmset sleep was 1, set to 0\n"
            "hostkeeper daemon: level=error other: x\n"
        ).as_bytes(),
    )
    var fakes = Fakes()
    fakes.pmset.always(_words("-g", "custom"), LaunchctlOutput.success(PMSET_CUSTOM))
    fakes.pmset.always(_words("-g"), LaunchctlOutput.success("System-wide power settings:\n"))
    fakes.pmset.always(_words("-g", "assertions"), LaunchctlOutput.success(ASSERTIONS))
    var log = List[String]()
    log.append("Time stamp                Domain               Message")
    log.append("2026-11-16 04:57:12 -0800 Sleep               \tEntering Sleep state due to 'Idle Sleep'")
    log.append("2026-11-16 05:13:40 -0800 DarkWake            \tDarkWake from Deep Idle [CDNP]")
    log.append("2026-11-16 05:14:01 -0800 Assertions          \tPID 1 Created")
    log.append("2026-11-16 07:02:10 -0800 Wake                \tWake from Deep Idle [CDNVA] : due to HID")
    fakes.pmset_log.answer(log, Optional[Int](0))
    var get = _words("-getremotelogin")
    fakes.systemsetup.then(get, LaunchctlOutput.success("Remote Login: Off\n"))
    fakes.systemsetup.then(get, LaunchctlOutput.success("Remote Login: Off\n"))
    fakes.systemsetup.then(get, LaunchctlOutput.success("Remote Login: On\n"))
    fakes.systemsetup.always(_words("-setremotelogin", "on"), LaunchctlOutput.exit(1, FDA_REQUIRED))
    var print = _words("print", SSHD_SERVICE)
    fakes.launchctl.then(print, LaunchctlOutput.exit(113, NOT_LOADED))
    fakes.launchctl.then(print, LaunchctlOutput.success(SSHD_LOADED))
    fakes.launchctl.always(_words("enable", SSHD_SERVICE), LaunchctlOutput.success(""))
    fakes.launchctl.always(_words("bootstrap", "system", SSHD_PLIST), LaunchctlOutput.success(""))
    fakes.dscl.always(_words(".", "-read", ACCESS_SSH_GROUP), LaunchctlOutput.exit(56, NO_RECORD))
    fakes.sqlite3.always(_words("-readonly", places.tcc_db, FULL_DISK_ACCESS_QUERY), LaunchctlOutput.success(""))
    fakes.codesign.always(
        _words("-dvv", places.running),
        LaunchctlOutput(Optional[Int](0), List[UInt8](), _bytes("Identifier=hostkeeper\nSignature=adhoc\n")),
    )
    fakes.codesign.always(
        _words("-dr", "-", places.installed),
        LaunchctlOutput(Optional[Int](0), _bytes(REQUIREMENT), List[UInt8]()),
    )

    var probe = run(fakes.tools(), places, _banner_server(), _clock())

    assert_equal(probe.started_unix, STARTED)
    var steps = _skeleton(places.tcc_db, places.running, places.installed, places.sshd_config, places.daemon_log)
    var expected = List[ProbeStep]()
    expected.append(_ended(steps[0].copy(), 0, "Remote Login: Off\n", ""))
    expected.append(_ended(steps[1].copy(), 113, "", NOT_LOADED))
    expected.append(_with_stdout(steps[2].copy(), BANNER))
    expected.append(_ended(steps[3].copy(), 1, "", FDA_REQUIRED))
    expected.append(_ended(steps[4].copy(), 0, "Remote Login: Off\n", ""))
    expected.append(_ended(steps[5].copy(), 0, "", ""))
    expected.append(_ended(steps[6].copy(), 0, "", ""))
    expected.append(_ended(steps[7].copy(), 0, SSHD_LOADED, ""))
    expected.append(_ended(steps[8].copy(), 0, "Remote Login: On\n", ""))
    expected.append(_with_stdout(steps[9].copy(), BANNER))
    expected.append(_with_stdout(steps[10].copy(), "Include /etc/ssh/sshd_config.d/*\nINCLUDE /x/y\nIncludeNot z"))
    expected.append(_ended(steps[11].copy(), 56, "", NO_RECORD))
    expected.append(_with_stdout(steps[12].copy(), "readable"))
    expected.append(_ended(steps[13].copy(), 0, "", ""))
    expected.append(_ended(steps[14].copy(), 0, "", "Identifier=hostkeeper\nSignature=adhoc\n"))
    expected.append(_ended(steps[15].copy(), 0, REQUIREMENT, ""))
    expected.append(_ended(steps[16].copy(), 0, PMSET_CUSTOM, ""))
    expected.append(_ended(steps[17].copy(), 0, "System-wide power settings:\n", ""))
    expected.append(_ended(steps[18].copy(), 0, ASSERTIONS, ""))
    var logged = _ended(
        steps[19].copy(),
        0,
        "2026-11-16 04:57:12 -0800 Sleep Entering Sleep state due to 'Idle Sleep'\n"
        "2026-11-16 07:02:10 -0800 Wake Wake from Deep Idle [CDNVA] : due to HID",
        "",
    )
    expected.append(logged^)
    expected.append(
        _with_stdout(steps[20].copy(), "hostkeeper daemon: level=info keep_awake: pmset sleep was 1, set to 0")
    )
    _expect_same(probe, expected)
    # Each program was asked exactly what its steps say, in order.
    var calls = fakes.systemsetup.calls()
    assert_equal(len(calls), 4)
    assert_equal(" ".join(calls[0]), "-getremotelogin")
    assert_equal(" ".join(calls[1]), "-setremotelogin on")
    assert_equal(" ".join(calls[2]), "-getremotelogin")
    assert_equal(" ".join(calls[3]), "-getremotelogin")
    assert_equal(len(fakes.pmset_log.calls()), 1)
    assert_equal(" ".join(fakes.pmset_log.calls()[0]), "-g log")
    var ctl = fakes.launchctl.calls()
    assert_equal(len(ctl), 4)
    assert_equal(" ".join(ctl[0]), "print system/com.openssh.sshd")
    assert_equal(" ".join(ctl[1]), "enable system/com.openssh.sshd")
    assert_equal(" ".join(ctl[2]), "bootstrap system /System/Library/LaunchDaemons/ssh.plist")
    assert_equal(" ".join(ctl[3]), "print system/com.openssh.sshd")
    remove_tree(dir)


# Proves a host where no program can be started reports each command step with no exit code, no text, and the error the program's
# port gave; the steps that read the machine itself (the configuration, the privacy database, the daemon's log, the banner) still
# run and say why they could not: the operating system's own error for the files, a refused connect for the banner, and the
# power log's own error. Catches a probe that stops at the first program that fails, or that drops the reason.
def test_programs_that_cannot_run_are_reported_by_their_errors_and_the_files_are_still_read() raises:
    var dir = _dir("probe-unscripted")
    var places = places_under(dir, PORT)
    var fakes = Fakes()
    var refused = FakeConnect()
    refused.refuse(errno_econnrefused())
    refused.refuse(errno_econnrefused())

    var probe = run(fakes.tools(), places, refused, _clock())

    var steps = _skeleton(places.tcc_db, places.running, places.installed, places.sshd_config, places.daemon_log)
    assert_equal(len(probe.steps), 21)
    for i in range(len(steps)):
        var name = steps[i].name
        var step = probe.steps[i].copy()
        if name.startswith("ssh_banner"):
            assert_true(step.error != "")
            assert_equal(step.stdout, "")
            assert_equal(step.error, "Connection refused (os error " + String(errno_econnrefused()) + ")")
            step.error = String()
            assert_equal(step.to_json(), steps[i].to_json())
        elif name == "sshd_config_include" or name == "keep_awake_log":
            assert_true(step.error.endswith("No such file or directory (os error 2)"))
            step.error = String()
            assert_equal(step.to_json(), steps[i].to_json())
        elif name == "tcc_db_open":
            assert_true(step.error.endswith("No such file or directory (os error 2)"))
            step.error = String()
            assert_equal(step.to_json(), steps[i].to_json())
        elif name == "power_log_sleep_wake":
            assert_equal(step.to_json(), _with_error(steps[i].copy(), "the fake has no answer").to_json())
        else:
            assert_equal(step.to_json(), _unscripted(steps[i].copy()).to_json())
    assert_equal(probe.steps[0].error, "cannot run launchctl -getremotelogin: the fake has no answer")
    assert_equal(len(fakes.codesign.calls()), 2)
    assert_equal(len(fakes.dscl.calls()), 1)
    assert_equal(len(fakes.sqlite3.calls()), 1)
    assert_equal(len(fakes.systemsetup.calls()), 4)
    assert_equal(len(fakes.launchctl.calls()), 4)
    remove_tree(dir)


# Proves a command that timed out reports the port's own timeout text as its error, with no exit code, and the other steps go on.
# Catches a timeout read as a clean exit, or a probe that gives up at the first one.
def test_a_command_killed_at_its_deadline_is_reported_with_the_deadline_text() raises:
    var dir = _dir("probe-timeout")
    var fakes = Fakes()
    fakes.systemsetup.then_error(_words("-getremotelogin"), LaunchctlError.timed_out("-getremotelogin"))
    fakes.systemsetup.always(_words("-getremotelogin"), LaunchctlOutput.success("Remote Login: Off\n"))
    var probe = run(fakes.tools(), places_under(dir, PORT), _banner_server(), _clock())
    var first = probe.steps[0].copy()
    assert_equal(first.error, "launchctl -getremotelogin did not finish within its deadline and was killed")
    assert_false(Bool(first.exit_code))
    assert_equal(first.stdout, "")
    assert_equal(probe.steps[4].stdout, "Remote Login: Off\n")
    assert_equal(len(probe.steps), 21)
    remove_tree(dir)


# Proves the text of a command is cut to the limit and the step says so: standard output over the limit alone marks the step,
# standard error over the limit alone does, a text of exactly the limit does not, and bytes that are not UTF-8 become U+FFFD.
# Catches a long output sent whole (and the heartbeat with it), a cut that is not marked, and a mark on a text that fit.
def test_a_long_output_is_cut_and_marks_its_step_truncated() raises:
    var dir = _dir("probe-long")
    var fakes = Fakes()
    var args = _words("-getremotelogin")
    var long = String("o") * (STEP_TEXT + 1)
    var exact = String("e") * STEP_TEXT
    fakes.systemsetup.then(args, LaunchctlOutput(Optional[Int](0), _bytes(long), List[UInt8]()))
    fakes.systemsetup.then(args, LaunchctlOutput(Optional[Int](0), List[UInt8](), _bytes(long)))
    fakes.systemsetup.then(args, LaunchctlOutput(Optional[Int](0), _bytes(exact), _bytes(exact)))
    var probe = run(fakes.tools(), places_under(dir, PORT), _banner_server(), _clock())
    var by_name = List[ProbeStep]()
    by_name.append(probe.steps[0].copy())
    by_name.append(probe.steps[4].copy())
    by_name.append(probe.steps[8].copy())
    assert_equal(by_name[0].stdout.byte_length(), STEP_TEXT)
    assert_true(by_name[0].truncated)
    assert_equal(by_name[1].stderr.byte_length(), STEP_TEXT)
    assert_equal(by_name[1].stdout, "")
    assert_true(by_name[1].truncated)
    assert_equal(by_name[2].stdout, exact)
    assert_equal(by_name[2].stderr, exact)
    assert_false(by_name[2].truncated)
    # The three `-getremotelogin` calls took the three answers; the set call has none.
    assert_equal(len(fakes.systemsetup.calls()), 4)
    remove_tree(dir)


# Proves bytes that are not UTF-8 in a command's output become U+FFFD and do not mark the step. Catches a step that fails, or
# is dropped, because its program wrote a byte that is not text.
def test_bytes_that_are_not_text_are_replaced_in_a_commands_output() raises:
    var dir = _dir("probe-lossy")
    var fakes = Fakes()
    var args = _words("-getremotelogin")
    var bad = List[UInt8]()
    bad.append(UInt8(0xFF))
    bad.append(UInt8(ord("a")))
    fakes.systemsetup.then(args, LaunchctlOutput(Optional[Int](0), bad^, List[UInt8]()))
    var probe = run(fakes.tools(), places_under(dir, PORT), _banner_server(), _clock())
    assert_equal(probe.steps[0].stdout, "\uFFFDa")
    assert_false(probe.steps[0].truncated)
    remove_tree(dir)


# Proves the `Include` lines of a configuration longer than the limit are cut and the step is marked truncated, and a configuration
# that is not UTF-8 is the step's error. Catches an unbounded step, and a binary file read as a list of lines.
def test_a_long_list_of_include_lines_is_cut_and_a_file_that_is_not_text_is_an_error() raises:
    var dir = _dir("probe-include")
    var places = places_under(dir, PORT)
    var config = String()
    for i in range(120):
        config += "Include /etc/ssh/sshd_config.d/" + String(i) + "-a-long-name-so-the-lines-pass-the-limit\n"
    write_atomic(dir, "sshd_config", config.as_bytes())
    var fakes = Fakes()
    var probe = run(fakes.tools(), places, _banner_server(), _clock())
    var step = probe.steps[10].copy()
    assert_equal(step.name, "sshd_config_include")
    assert_equal(step.stdout.byte_length(), STEP_TEXT)
    assert_true(step.truncated)
    assert_equal(step.error, "")
    var bad = List[UInt8]()
    bad.append(UInt8(0xFF))
    bad.append(UInt8(0xFE))
    write_atomic(dir, "sshd_config", Span(bad))
    var again = run(fakes.tools(), places, _banner_server(), _clock())
    assert_equal(again.steps[10].error, "stream did not contain valid UTF-8")
    assert_equal(again.steps[10].stdout, "")
    remove_tree(dir)


# Proves an sshd that accepts and closes at once gives a banner step with empty text and no error: the read ended with nothing,
# which is not a failure; and one that accepts and never writes gives, when the read's deadline passes, a banner step with an error
# and empty text, so the probe does not wait for sshd for ever. Catches a closed connection reported as a failure, and a silent one
# reported as a banner.
def test_a_closing_sshd_gives_an_empty_banner_and_a_silent_one_gives_an_error() raises:
    var dir = _dir("probe-banner")
    var places = places_under(dir, PORT)
    var closing = FakeConnect()
    closing.reply(List[Chunk]())
    closing.reply(List[Chunk]())
    var probe = run(Fakes().tools(), places, closing, _clock())
    for at in [2, 9]:
        assert_true(probe.steps[at].name.startswith("ssh_banner"))
        assert_equal(probe.steps[at].error, "")
        assert_equal(probe.steps[at].stdout, "")
    var silent = FakeConnect()
    for _ in range(2):
        var chunks = List[Chunk]()
        chunks.append(Chunk.fail(errno_etimedout()))
        silent.reply(chunks^)
    var quiet = run(Fakes().tools(), places, silent, _clock())
    for at in [2, 9]:
        assert_equal(quiet.steps[at].stdout, "")
        # strerror says "Connection timed out" for ETIMEDOUT on Linux (110) and "Operation timed out" on a Mac (60).
        comptime if CompilationTarget.is_macos():
            assert_equal(quiet.steps[at].error, "Operation timed out (os error 60)")
        else:
            assert_equal(quiet.steps[at].error, "Connection timed out (os error 110)")
    assert_equal(len(silent.connected()), 2)
    assert_equal(silent.connected()[0][0].port, PORT)
    assert_equal(silent.connected()[0][1].connect_ms, 2000)
    assert_equal(silent.connected()[0][1].read_ms, 2000)
    remove_tree(dir)


def _two(n: Int) -> String:
    """`n` as two digits."""
    if n < 10:
        return "0" + String(n)
    return String(n)


def _maintenance_wake(hour: Int, minute: Int) -> List[String]:
    """A dark wake of a Mac that sleeps through a night, as `pmset -g log` writes it: the dark wake, the return to sleep and the
    wakes the system has scheduled."""
    var at = "2026-11-16 " + _two(hour) + ":" + _two(minute)
    var out = List[String]()
    out.append(
        at
        + ":01 -0600 DarkWake            \tDarkWake from Deep Idle [CDN] : due to NUB.SPMI0Sw3IRQ nub-spmi0.0x02"
        " rtc/Maintenance Using AC (Charge:0%) 10 secs"
    )
    out.append(
        at
        + ":11 -0600 Sleep               \tEntering Sleep state due to 'Maintenance Sleep':TCPKeepAlive=active Using AC"
        " (Charge:0%) 601 secs"
    )
    out.append(
        at
        + ':13 -0600 Wake Requests       \t[*process=mDNSResponder request=Maintenance deltaSecs=3238 wakeAt=2026-11-16'
        ' 07:57:09 info="DHCP lease renewal"] [process=powerd request=CSPNEvaluation deltaSecs=3648 wakeAt=2026-11-16 08:03:59]'
    )
    return out^


# Proves the line that says why a Mac went to sleep is not pushed out of the report by the dark wakes of the night after it, and a
# sleep or wake that starts or ends a system sleep is not left out with them: from a log of a sleep, nine hours of maintenance
# wakes (far more than the step's bound) and the wake by a keyboard, the step keeps the sleep, the wake and a later sleep by
# software, whole and in order, and is not cut. Catches a log kept by its oldest lines, and a maintenance wake taken for the end of
# a sleep.
def test_the_sleep_that_started_a_night_survives_its_maintenance_wakes() raises:
    var dir = _dir("probe-night")
    var log = List[String]()
    log.append("Time stamp                Domain               Message")
    log.append(
        "2026-11-15 22:57:12 -0600 Sleep               \tEntering Sleep state due to 'Idle Sleep':TCPKeepAlive=active Using AC"
        " (Charge:0%)"
    )
    for hour in range(9):
        var minutes = [0, 12, 24, 36, 48]
        for minute in minutes:
            log.extend(_maintenance_wake(hour, minute))
    log.append(
        "2026-11-16 09:14:11 -0600 Wake                \tWake from Deep Idle [CDNVA] : due to smc.sysState.Wake(0x70070000)"
        " USB2_wake SMC.OutboxNotEmpty nub-spmi-a2.0x0B/HID Activity Using AC (Charge:0%)"
    )
    log.append(
        "2026-11-16 09:20:00 -0600 Sleep               \tEntering Sleep state due to 'Software Sleep pid=1': Using AC"
        " (Charge:0%)"
    )
    var all = 0
    for line in log:
        all += line.byte_length() + 1
    assert_true(all > 3 * 3072)
    var fakes = Fakes()
    fakes.pmset_log.answer(log, Optional[Int](0))

    var probe = run(fakes.tools(), places_under(dir, PORT), _banner_server(), _clock())

    var step = probe.steps[19].copy()
    assert_equal(step.name, "power_log_sleep_wake")
    assert_equal(step.exit_code.value(), 0)
    assert_false(step.truncated)
    assert_equal(
        step.stdout,
        "2026-11-15 22:57:12 -0600 Sleep Entering Sleep state due to 'Idle Sleep':TCPKeepAlive=active Using AC (Charge:0%)\n"
        "2026-11-16 09:14:11 -0600 Wake Wake from Deep Idle [CDNVA] : due to smc.sysState.Wake(0x70070000) USB2_wake"
        " SMC.OutboxNotEmpty nub-spmi-a2.0x0B/HID Activity Using AC (Charge:0%)\n"
        "2026-11-16 09:20:00 -0600 Sleep Entering Sleep state due to 'Software Sleep pid=1': Using AC (Charge:0%)",
    )
    remove_tree(dir)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
