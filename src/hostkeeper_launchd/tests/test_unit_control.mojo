# =============================================================================
# test_unit_control.mojo -- the linking side's unit control over launchd: which `launchctl` commands each call issues, the
# snapshot of the placed links that `daemon_reload` compares, that a failing `launchctl` is always an error, and that a stop
# returns only once launchd has unloaded the job.
# =============================================================================
#
# The port of crates/hostkeeper-launchd/tests/unit_control.rs. The launchctl behind it is the scripted fake, the unit directory a
# scratch one, and the clock the steps' fake clock, which moves only when slept on. Deviations from the Rust: the fake answers in
# the order of the calls it has an answer for, so a test queues the answers of one command in the order it will be asked.
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_launchd.label import Label
from hostkeeper_launchd.launchctl import (
    LaunchctlError,
    LaunchctlOutput,
    bootout_args,
    bootstrap_args,
    kickstart_args,
    print_args,
)
from hostkeeper_launchd.testing import FakeLaunchctl
from hostkeeper_launchd.unit_control import LaunchdUnitControl, UNLOAD_POLL_SECS
from hostkeeper_placed.unit_control import UnitControlError
from hostkeeper_steps._sys import IoError, join, mkdir_p, symlink, write_atomic
from hostkeeper_steps.fakes import FakeClock, scratch

comptime WEB = "dev.hostkeeper.web-main"
comptime DB = "dev.hostkeeper.db"
comptime BOUND: UInt64 = 300


def _label(text: String) raises -> Label:
    return Label.parse(text)


def _loaded(state: String) -> LaunchctlOutput:
    return LaunchctlOutput.success("system/x = {\n\tstate = " + state + "\n}\n")


def _running() -> LaunchctlOutput:
    return _loaded("running")


def _calls(fake: FakeLaunchctl) -> List[String]:
    var out = List[String]()
    for call in fake.calls():
        out.append(" ".join(call))
    return out^


def _bootstrap(rig: _Rig, label: String) -> List[String]:
    return bootstrap_args(rig.link(label))


struct _Rig(Movable):
    """A unit directory with two placed links and two version directories holding their files."""

    var units: String
    var v1: String
    var v2: String

    def __init__(out self, name: String) raises:
        var root = scratch(test_tmpdir(), "launchd_unit_control_" + name)
        self.units = join(root, "units")
        self.v1 = join(root, "v1")
        self.v2 = join(root, "v2")
        mkdir_p(self.units)
        mkdir_p(self.v1)
        mkdir_p(self.v2)
        for dir in [self.v1.copy(), self.v2.copy()]:
            for label in [String(WEB), String(DB)]:
                write_atomic(dir, label + ".plist", label.as_bytes())
        symlink(join(self.v1, String(WEB) + ".plist"), self.link(WEB))
        symlink(join(self.v2, String(DB) + ".plist"), self.link(DB))

    def link(self, label: String) -> String:
        return join(self.units, label + ".plist")

    def repoint(self, label: String, dir: String) raises:
        """Makes the link of `label` point at the file of the same name in `dir`."""
        # A link is replaced by a new one under a temporary name, then renamed over it.
        from hostkeeper_steps._sys import rename, unlink

        unlink(self.link(label))
        symlink(join(dir, label + ".plist"), self.link(label))

    def control(
        self, fake: FakeLaunchctl, clock: FakeClock, bound: UInt64 = BOUND
    ) raises IoError -> LaunchdUnitControl[FakeLaunchctl, FakeClock]:
        return LaunchdUnitControl[FakeLaunchctl, FakeClock](
            fake.copy(), self.units, clock.copy(), bound
        )


def _err_of_reload(control: LaunchdUnitControl[FakeLaunchctl, FakeClock]) -> UnitControlError:
    try:
        control.daemon_reload()
    except e:
        return e^
    return UnitControlError("none", "no error")


def _err_of_stop(control: LaunchdUnitControl[FakeLaunchctl, FakeClock], unit: String) -> UnitControlError:
    try:
        control.stop_unit(unit)
    except e:
        return e^
    return UnitControlError("none", "no error")


# Proves a control made over the links already there reloads nothing: the first snapshot is taken at construction, and those
# jobs are taken to have been loaded by launchd at boot. Catches a first reload that boots every job again.
def test_the_links_there_at_construction_need_no_reload() raises:
    var rig = _Rig("first")
    var fake = FakeLaunchctl()
    var control = rig.control(fake, FakeClock())
    control.daemon_reload()
    assert_equal(len(fake.calls()), 0)


# Proves a new link is bootstrapped when its job is not loaded: print, then bootstrap of the link. Catches a new job that is not
# loaded, or one booted out that was never loaded.
def test_a_new_link_is_bootstrapped() raises:
    var rig = _Rig("new")
    var fake = FakeLaunchctl()
    var control = rig.control(fake, FakeClock())
    var extra = "dev.hostkeeper.extra"
    write_atomic(rig.v1, extra + ".plist", String("x").as_bytes())
    symlink(join(rig.v1, extra + ".plist"), rig.link(extra))
    fake.then(print_args(_label(extra)), LaunchctlOutput.not_loaded())
    fake.then(bootstrap_args(rig.link(extra)), LaunchctlOutput.success(""))
    control.daemon_reload()
    var calls = _calls(fake)
    assert_equal(len(calls), 2)
    assert_equal(calls[0], "print system/dev.hostkeeper.extra")
    assert_equal(calls[1], "bootstrap system " + rig.link(extra))
    # A second reload finds nothing changed.
    control.daemon_reload()
    assert_equal(len(fake.calls()), 2)


# Proves a re-pointed link whose job is loaded is stopped (print, bootout, print until unloaded) and then bootstrapped from its
# link, and that only the changed label is touched. Catches a loaded job bootstrapped over, or an unchanged one reloaded.
def test_a_repointed_link_is_booted_out_and_bootstrapped() raises:
    var rig = _Rig("repoint")
    var fake = FakeLaunchctl()
    var control = rig.control(fake, FakeClock())
    rig.repoint(WEB, rig.v2)
    var web = _label(WEB)
    fake.then(print_args(web), _running())
    fake.then(print_args(web), _running())
    fake.then(bootout_args(web), LaunchctlOutput.success(""))
    fake.then(print_args(web), LaunchctlOutput.not_loaded())
    fake.then(bootstrap_args(rig.link(WEB)), LaunchctlOutput.success(""))
    control.daemon_reload()
    var calls = _calls(fake)
    assert_equal(len(calls), 5)
    assert_equal(calls[0], "print system/" + String(WEB))
    assert_equal(calls[1], "print system/" + String(WEB))
    assert_equal(calls[2], "bootout system/" + String(WEB))
    assert_equal(calls[3], "print system/" + String(WEB))
    assert_equal(calls[4], "bootstrap system " + rig.link(WEB))


# Proves a link that is gone has its loaded job booted out and nothing bootstrapped, and a gone link whose job is not loaded
# runs nothing but the print. Catches a removed placement left running.
def test_a_removed_link_is_booted_out_only() raises:
    var rig = _Rig("removed")
    var fake = FakeLaunchctl()
    var control = rig.control(fake, FakeClock())
    from hostkeeper_steps._sys import unlink

    unlink(rig.link(DB))
    var db = _label(DB)
    fake.then(print_args(db), LaunchctlOutput.not_loaded())
    control.daemon_reload()
    assert_equal(len(fake.calls()), 1)
    # The same, with the job loaded.
    var rig2 = _Rig("removed_loaded")
    var fake2 = FakeLaunchctl()
    var control2 = rig2.control(fake2, FakeClock())
    unlink(rig2.link(DB))
    fake2.then(print_args(db), _running())
    fake2.then(print_args(db), _running())
    fake2.then(bootout_args(db), LaunchctlOutput.success(""))
    fake2.then(print_args(db), LaunchctlOutput.not_loaded())
    control2.daemon_reload()
    assert_equal(len(fake2.calls()), 4)
    for call in _calls(fake2):
        assert_false(call.startswith("bootstrap"))


# Proves regular files, names that are not `<label>.plist` and links that lead nowhere are left alone: reloading after they
# appear issues no command. Catches a regular file in the unit directory loaded or a dangling link counted as a placement.
def test_regular_files_other_names_and_dangling_links_are_left_alone() raises:
    var rig = _Rig("ignored")
    var fake = FakeLaunchctl()
    var control = rig.control(fake, FakeClock())
    write_atomic(rig.units, "dev.hostkeeper.regular.plist", String("x").as_bytes())
    write_atomic(rig.units, "notes.txt", String("x").as_bytes())
    symlink(join(rig.v1, "nothing.plist"), join(rig.units, "dev.hostkeeper.dangling.plist"))
    symlink(join(rig.v1, WEB + ".plist"), join(rig.units, "other-name.cfg"))
    control.daemon_reload()
    assert_equal(len(fake.calls()), 0)


# Proves a link whose name is not a label is an error at construction, naming the path and the label's refusal, and a missing
# directory is a not-found error. Catches a name that would reach launchctl unchecked.
def test_a_bad_link_name_or_a_missing_directory_is_an_error() raises:
    var rig = _Rig("bad_name")
    symlink(join(rig.v1, WEB + ".plist"), join(rig.units, "bad name.plist"))
    var refused = String()
    try:
        _ = LaunchdUnitControl[FakeLaunchctl, FakeClock](
            FakeLaunchctl(), rig.units, FakeClock(), BOUND
        )
    except e:
        refused = String(e)
    assert_equal(
        refused,
        join(rig.units, "bad name.plist") + ': launchd label "bad name" holds the byte 0x20, which a label may not',
    )
    var missing_kind = -1
    try:
        _ = LaunchdUnitControl[FakeLaunchctl, FakeClock](
            FakeLaunchctl(), join(rig.units, "nowhere"), FakeClock(), BOUND
        )
    except e:
        missing_kind = e.kind
    assert_equal(missing_kind, IoError.NOT_FOUND)
    # A directory that goes away is an error of the reload, naming what was read.
    var rig2 = _Rig("vanishing")
    var control = rig2.control(FakeLaunchctl(), FakeClock())
    from hostkeeper_steps._sys import remove_tree

    remove_tree(rig2.units)
    var err = _err_of_reload(control)
    assert_equal(err.action, "read " + rig2.units)


# Proves a start of a job that is not loaded bootstraps its plist, one loaded and running does nothing, and one loaded and not
# running is kickstarted. Catches a kickstart of a job that is not loaded, or a restart of one that runs.
def test_start_unit_bootstraps_kickstarts_or_does_nothing() raises:
    var rig = _Rig("start")
    var fake = FakeLaunchctl()
    var control = rig.control(fake, FakeClock())
    var web = _label(WEB)
    fake.then(print_args(web), LaunchctlOutput.not_loaded())
    fake.then(bootstrap_args(rig.link(WEB)), LaunchctlOutput.success(""))
    control.start_unit(WEB)
    assert_equal(len(fake.calls()), 2)
    fake.then(print_args(web), _running())
    control.start_unit(WEB)
    assert_equal(len(fake.calls()), 3)
    fake.then(print_args(web), _loaded("waiting"))
    fake.then(kickstart_args(web), LaunchctlOutput.success(""))
    control.start_unit(WEB)
    var calls = _calls(fake)
    assert_equal(len(calls), 5)
    assert_equal(calls[4], "kickstart system/" + String(WEB))


# Proves a job is active only when loaded and running. Catches a job that waits read as active, or not loaded as an error.
def test_is_active_is_loaded_and_running() raises:
    var rig = _Rig("active")
    var fake = FakeLaunchctl()
    var control = rig.control(fake, FakeClock())
    var web = _label(WEB)
    fake.then(print_args(web), _running())
    assert_true(control.is_active(WEB))
    fake.then(print_args(web), _loaded("waiting"))
    assert_false(control.is_active(WEB))
    fake.then(print_args(web), LaunchctlOutput.not_loaded())
    assert_false(control.is_active(WEB))


# Proves every failing launchctl is an error that names the command and why: an exit that is not 0 (with the standard error), an
# end by a signal, a command that could not run, a print that could not be read. Catches a failure swallowed or a reason lost.
def test_a_failing_launchctl_is_always_an_error() raises:
    var rig = _Rig("failing")
    var fake = FakeLaunchctl()
    var control = rig.control(fake, FakeClock())
    var web = _label(WEB)
    fake.then(print_args(web), LaunchctlOutput.not_loaded())
    fake.then(bootstrap_args(rig.link(WEB)), LaunchctlOutput.exit(5, "Bootstrap failed: 5: Input/output error"))
    var refused = UnitControlError("none", "no error")
    try:
        control.start_unit(WEB)
    except e:
        refused = e^
    assert_equal(refused.action, "launchctl bootstrap system " + rig.link(WEB))
    assert_equal(refused.why, "exit 5: Bootstrap failed: 5: Input/output error")
    fake.then(print_args(web), _loaded("waiting"))
    fake.then(kickstart_args(web), LaunchctlOutput(Optional[Int](), List[UInt8](), List[UInt8]()))
    try:
        control.start_unit(WEB)
    except e:
        refused = e^
    assert_equal(refused.action, "launchctl kickstart system/" + String(WEB))
    assert_equal(refused.why, "ended by a signal: ")
    fake.then_error(print_args(web), LaunchctlError.spawn("print system/x", "no such file"))
    try:
        _ = control.is_active(WEB)
    except e:
        refused = e^
    assert_equal(refused.action, "launchctl print system/" + String(WEB))
    assert_equal(refused.why, "cannot run launchctl print system/x: no such file")
    fake.then_error(bootstrap_args(rig.link(WEB)), LaunchctlError.timed_out("bootstrap"))
    fake.then(print_args(web), LaunchctlOutput.not_loaded())
    try:
        control.start_unit(WEB)
    except e:
        refused = e^
    assert_equal(refused.why, "launchctl bootstrap did not finish within its deadline and was killed")


# Proves a reload that failed is tried again, whole, at the next call, and one that succeeded after is not. Catches a snapshot
# replaced by a reload that did not finish.
def test_a_failed_reload_is_tried_again() raises:
    var rig = _Rig("retry")
    var fake = FakeLaunchctl()
    var control = rig.control(fake, FakeClock())
    rig.repoint(WEB, rig.v2)
    var web = _label(WEB)
    fake.then(print_args(web), LaunchctlOutput.not_loaded())
    fake.then(bootstrap_args(rig.link(WEB)), LaunchctlOutput.exit(1, "no"))
    var err = _err_of_reload(control)
    assert_equal(err.why, "exit 1: no")
    fake.then(print_args(web), LaunchctlOutput.not_loaded())
    fake.then(bootstrap_args(rig.link(WEB)), LaunchctlOutput.success(""))
    control.daemon_reload()
    assert_equal(len(fake.calls()), 4)
    control.daemon_reload()
    assert_equal(len(fake.calls()), 4)


# Proves a unit that is not a label is refused, by the verb of the call, before launchctl is run. Catches a bad name reaching
# launchctl.
def test_a_bad_label_is_refused_before_launchctl() raises:
    var rig = _Rig("bad_label")
    var fake = FakeLaunchctl()
    var control = rig.control(fake, FakeClock())
    var err = _err_of_stop(control, "a b")
    assert_equal(err.action, "launchctl bootout system/a b")
    assert_equal(err.why, 'launchd label "a b" holds the byte 0x20, which a label may not')
    try:
        control.start_unit("")
    except e:
        err = e^
    assert_equal(err.action, "launchctl kickstart system/")
    assert_equal(err.why, "a launchd label may not be empty")
    try:
        _ = control.is_active("a/b")
    except e:
        err = e^
    assert_equal(err.action, "launchctl print system/a/b")
    assert_equal(len(fake.calls()), 0)


# Proves a stop of a job that is not loaded is done after one print, and a stop of a loaded one boots it out and prints until it
# is unloaded, sleeping `UNLOAD_POLL_SECS` between two prints on the clock. Catches a stop that returns before launchd has let
# the job go, or one that polls at another rate.
def test_a_stop_waits_until_launchd_has_unloaded_the_job() raises:
    var rig = _Rig("stop")
    var fake = FakeLaunchctl()
    var clock = FakeClock()
    var control = rig.control(fake, clock)
    var web = _label(WEB)
    fake.then(print_args(web), LaunchctlOutput.not_loaded())
    control.stop_unit(WEB)
    assert_equal(len(fake.calls()), 1)
    fake.then(print_args(web), _running())
    fake.then(bootout_args(web), LaunchctlOutput.success(""))
    fake.then(print_args(web), _running())
    fake.then(print_args(web), _running())
    fake.then(print_args(web), LaunchctlOutput.not_loaded())
    control.stop_unit(WEB)
    assert_equal(len(fake.calls()), 6)
    var slept = clock.slept()
    assert_equal(len(slept), 2)
    assert_equal(slept[0], UNLOAD_POLL_SECS)
    assert_equal(slept[1], UNLOAD_POLL_SECS)


# Proves a job still loaded at the bound after a bootout that exited 0 is an error naming the bound and its last printed state.
# Catches a stop that waits without end, or one that gives up without saying why.
def test_a_job_still_loaded_at_the_bound_is_an_error() raises:
    var rig = _Rig("bound")
    var fake = FakeLaunchctl()
    var clock = FakeClock()
    var control = rig.control(fake, clock, 3)
    var web = _label(WEB)
    fake.then(print_args(web), _running())
    fake.then(bootout_args(web), LaunchctlOutput.success(""))
    fake.always(print_args(web), _loaded("waiting"))
    var err = _err_of_stop(control, WEB)
    assert_equal(err.action, "launchctl bootout system/" + String(WEB))
    assert_equal(
        err.why, "launchd still holds the job 3 s after the bootout exited 0; its last printed state is waiting"
    )
    assert_equal(len(clock.slept()), 3)


# Proves a bootout that did not exit 0 is judged by one print: a job no longer loaded is stopped, one still loaded is an error
# carrying the exit and the standard error, and the wait does not sleep. Catches a failed bootout read as done, or retried.
def test_a_failed_bootout_is_judged_by_one_print() raises:
    var rig = _Rig("failed_bootout")
    var fake = FakeLaunchctl()
    var clock = FakeClock()
    var control = rig.control(fake, clock)
    var web = _label(WEB)
    fake.then(print_args(web), _running())
    fake.then(bootout_args(web), LaunchctlOutput.exit(3, "Boot-out failed: 3: No such process"))
    fake.then(print_args(web), LaunchctlOutput.not_loaded())
    control.stop_unit(WEB)
    fake.then(print_args(web), _running())
    fake.then(bootout_args(web), LaunchctlOutput.exit(5, "Boot-out failed: 5: Input/output error"))
    fake.then(print_args(web), _running())
    var err = _err_of_stop(control, WEB)
    assert_equal(err.why, "launchctl bootout exited with Some(5): Boot-out failed: 5: Input/output error")
    assert_equal(len(clock.slept()), 0)
    fake.then(print_args(web), _running())
    fake.then_error(bootout_args(web), LaunchctlError.spawn("bootout", "gone"))
    err = _err_of_stop(control, WEB)
    assert_equal(err.why, "cannot run launchctl bootout: gone")
    fake.then_error(print_args(web), LaunchctlError.timed_out("print"))
    err = _err_of_stop(control, WEB)
    assert_equal(err.action, "launchctl bootout system/" + String(WEB))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
