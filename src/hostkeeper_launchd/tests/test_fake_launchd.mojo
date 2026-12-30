# =============================================================================
# test_fake_launchd.mojo -- the stateful fake of launchd that the launcher's tests stand on: what each command does to the jobs
# it holds, and the files it writes for a job that ends.
# =============================================================================
#
# The port of crates/hostkeeper-launchd/tests/fake_launchd.rs. The fake reads the plist a `bootstrap` is given; its job's
# output is written to the paths that plist names.
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_launchd.label import Label
from hostkeeper_launchd.launchctl import JobState, LaunchctlOutput, parse_print, print_args
from hostkeeper_launchd.plist import StepJob, step_plist
from hostkeeper_launchd.testing import Ending, FakeLaunchd, words
from hostkeeper_steps._sys import join, mkdir_p, read_text, write_atomic
from hostkeeper_steps.fakes import scratch

comptime LABEL = "dev.hostkeeper.fake-a"


def _plist_file(dir: String, label: String) raises -> String:
    """A step plist of `label` whose output goes to `<dir>/stdout` and `<dir>/stderr`."""
    var job = StepJob(
        Label.parse(label), "/bin/true", List[String](), join(dir, "stdout"), join(dir, "stderr")
    )
    write_atomic(dir, label + ".plist", step_plist(job).as_bytes())
    return join(dir, label + ".plist")


def _run(fake: FakeLaunchd, text: String) raises -> LaunchctlOutput:
    return fake.run(words(text))


# Proves a bootstrap loads the job and starts it, a print shows it running with a pid and the runs count, and a boot-out removes
# it and a second boot-out says the job is not there. Catches a fake that is not stateful.
def test_bootstrap_print_and_bootout() raises:
    var dir = scratch(test_tmpdir(), "launchd_fake_basic")
    var plist = _plist_file(dir, LABEL)
    var fake = FakeLaunchd()
    assert_equal(_run(fake, "print system/" + String(LABEL)).code.value(), 113)
    assert_equal(_run(fake, "bootstrap system " + plist).code.value(), 0)
    var printed = _run(fake, "print system/" + String(LABEL))
    var info = parse_print(printed.stdout_text())
    assert_true(info.state == JobState.RUNNING)
    assert_equal(info.pid.value(), UInt32(4000))
    assert_equal(info.runs.value(), UInt32(1))
    assert_equal(_run(fake, "bootout system/" + String(LABEL)).code.value(), 0)
    var again = _run(fake, "bootout system/" + String(LABEL))
    assert_equal(again.code.value(), 3)
    assert_equal(again.stderr_text(), "Boot-out failed: 3: No such process")
    assert_equal(len(fake.calls()), 5)


# Proves a bootstrap of a job that is loaded already, or one scripted to fail, fails with launchd's own words and loads
# nothing. Catches a second load that replaces the first.
def test_a_second_bootstrap_and_a_failing_one() raises:
    var dir = scratch(test_tmpdir(), "launchd_fake_twice")
    var plist = _plist_file(dir, LABEL)
    var fake = FakeLaunchd()
    _ = _run(fake, "bootstrap system " + plist)
    var twice = _run(fake, "bootstrap system " + plist)
    assert_equal(twice.code.value(), 37)
    assert_equal(twice.stderr_text(), "Bootstrap failed: 37: Operation already in progress")
    var other = FakeLaunchd()
    other.fail_bootstrap(LABEL)
    var refused = _run(other, "bootstrap system " + plist)
    assert_equal(refused.code.value(), 5)
    assert_equal(refused.stderr_text(), "Bootstrap failed: 5: Input/output error")
    assert_false(Bool(other.job_record(LABEL)))


# Proves a job scripted to end after a number of prints shows as running until then, then as ended with its exit code and
# writes its output to the files of its plist; a job that crashes ends with code 1; one scripted to unload is not loaded after.
# Catches an ending that comes early or late, or output written elsewhere.
def test_a_job_ends_as_scripted_and_writes_its_output() raises:
    var dir = scratch(test_tmpdir(), "launchd_fake_ends")
    var plist = _plist_file(dir, LABEL)
    var fake = FakeLaunchd()
    fake.always_ends(LABEL, 2, Ending.exit(7, "out text\n", "err text\n"))
    _ = _run(fake, "bootstrap system " + plist)
    for _ in range(2):
        var running = parse_print(_run(fake, "print system/" + String(LABEL)).stdout_text())
        assert_true(running.state == JobState.RUNNING)
    var ended = parse_print(_run(fake, "print system/" + String(LABEL)).stdout_text())
    assert_true(ended.state == JobState.NOT_RUNNING)
    assert_equal(ended.last_exit_status.value(), Int32(7))
    assert_true(not ended.pid)
    assert_equal(read_text(join(dir, "stdout")), "out text\n")
    assert_equal(read_text(join(dir, "stderr")), "err text\n")
    var crash = FakeLaunchd()
    crash.crash(LABEL)
    _ = _run(crash, "bootstrap system " + plist)
    var crashed = parse_print(_run(crash, "print system/" + String(LABEL)).stdout_text())
    assert_equal(crashed.last_exit_status.value(), Int32(1))
    var gone = FakeLaunchd()
    gone.unload(LABEL)
    _ = _run(gone, "bootstrap system " + plist)
    assert_equal(_run(gone, "print system/" + String(LABEL)).code.value(), 113)


# Proves queued fates apply to the starts of a label in order, one for each start, and the steady fate to every start after.
# Catches a fate used twice.
def test_queued_fates_apply_to_each_start_in_order() raises:
    var dir = scratch(test_tmpdir(), "launchd_fake_queue")
    var plist = _plist_file(dir, LABEL)
    var fake = FakeLaunchd()
    fake.then_ends(LABEL, 0, Ending.exit(11, "", ""))
    fake.always_ends(LABEL, 0, Ending.exit(22, "", ""))
    var codes = List[Int32]()
    for _ in range(3):
        _ = _run(fake, "bootstrap system " + plist)
        codes.append(parse_print(_run(fake, "print system/" + String(LABEL)).stdout_text()).last_exit_status.value())
        _ = _run(fake, "bootout system/" + String(LABEL))
    assert_equal(codes[0], Int32(11))
    assert_equal(codes[1], Int32(22))
    assert_equal(codes[2], Int32(22))


# Proves a preloaded job is there and can be running or not, an idle job loads and never starts, kickstart starts a job that is
# not running (and with `-k` one that is), `enable` and `disable` are recorded and `print-disabled` lists them, and a command the
# fake does not know is a spawn error. Catches a command the fake silently accepts.
def test_the_other_commands() raises:
    var fake = FakeLaunchd()
    fake.preload(LABEL, "plist text", False)
    var waiting = parse_print(_run(fake, "print system/" + String(LABEL)).stdout_text())
    assert_true(waiting.state == JobState.NOT_RUNNING)
    assert_equal(_run(fake, "kickstart system/" + String(LABEL)).code.value(), 0)
    assert_true(fake.job_record(LABEL).value().running)
    assert_equal(fake.job_record(LABEL).value().runs, 1)
    assert_equal(_run(fake, "kickstart system/" + String(LABEL)).code.value(), 0)
    assert_equal(fake.job_record(LABEL).value().runs, 1)
    assert_equal(_run(fake, "kickstart -k system/" + String(LABEL)).code.value(), 0)
    assert_equal(fake.job_record(LABEL).value().runs, 2)
    assert_equal(_run(fake, "kickstart system/dev.hostkeeper.absent").code.value(), 113)
    assert_equal(_run(fake, "disable system/" + String(LABEL)).code.value(), 0)
    var listed = _run(fake, "print-disabled system").stdout_text()
    assert_equal(listed, 'disabled services = {\n\t"' + String(LABEL) + '" => disabled\n}\n')
    assert_equal(_run(fake, "enable system/" + String(LABEL)).code.value(), 0)
    assert_equal(
        _run(fake, "print-disabled system").stdout_text(),
        'disabled services = {\n\t"' + String(LABEL) + '" => enabled\n}\n',
    )
    var failed = String()
    try:
        _ = _run(fake, "frobnicate")
    except e:
        failed = String(e)
    assert_equal(failed, "cannot run launchctl frobnicate: the fake launchd does not know this command")
    assert_equal(String(print_args(Label.parse(LABEL))[1]), "system/" + String(LABEL))
    var idle = FakeLaunchd()
    idle.idle_on_load("dev.hostkeeper.fake-b")
    var dir = scratch(test_tmpdir(), "launchd_fake_idle")
    var plist = _plist_file(dir, "dev.hostkeeper.fake-b")
    _ = _run(idle, "bootstrap system " + plist)
    assert_false(idle.job_record("dev.hostkeeper.fake-b").value().running)
    # A disabled job is not loaded by bootstrap.
    var disabled = FakeLaunchd()
    _ = _run(disabled, "disable system/dev.hostkeeper.fake-b")
    var refused = _run(disabled, "bootstrap system " + plist)
    assert_equal(refused.code.value(), 5)


# Proves the fake refuses a command with no words, fails a bootstrap of a plist it cannot read with launchd's I/O error, and
# prints a label given without the domain. Catches a fake that crashes on what a real launchctl would refuse.
def test_the_fake_refuses_what_launchctl_would() raises:
    var fake = FakeLaunchd()
    var failed = String()
    try:
        _ = fake.run(List[String]())
    except e:
        failed = String(e)
    assert_equal(failed, "cannot run launchctl : the fake launchd does not know this command")
    var dir = scratch(test_tmpdir(), "launchd_fake_unreadable")
    var junk = join(dir, "dev.hostkeeper.fake-c.plist")
    write_atomic(dir, "dev.hostkeeper.fake-c.plist", String("not a plist").as_bytes())
    var refused = _run(fake, "bootstrap system " + junk)
    assert_equal(refused.code.value(), 5)
    assert_equal(refused.stderr_text(), "Bootstrap failed: 5: Input/output error")
    assert_equal(_run(fake, "print " + String(LABEL)).code.value(), 113)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
