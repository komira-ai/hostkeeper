# =============================================================================
# test_prerequisites_set.mojo -- the set of host prerequisites the sink holds or refuses, and the passes it starts: the sink over a
# scripted platform that counts its calls, an injected clock and passes that run where they are started or are kept; the report,
# the reasons and the log lines are asserted by equality.
# =============================================================================
#
# The port of the set and pass tests of crates/hostkeeper-daemon/src/prerequisites_tests.rs: the_wait_is_capped_and_never_overflows,
# a_mac_reports_the_linux_names_not_applicable_and_runs_nothing_for_them, an_unknown_name_is_unknown_and_never_run,
# a_set_with_a_wrong_digest_is_refused_and_the_held_set_stays, the_held_set_sent_again_after_a_refusal_clears_it,
# a_set_that_breaks_the_rules_is_refused, a_set_with_the_digest_held_is_a_no_op, a_new_set_carries_over_the_state_of_a_shared_name,
# a_present_prerequisite_is_looked_at_again_every_hour, tools_that_are_gone_at_the_next_look_are_installed_again,
# a_long_reason_and_a_long_version_are_clipped, one_pass_runs_at_a_time_and_a_dropped_job_frees_the_sink,
# a_sink_sent_no_set_reports_nothing and the sinks of a host (a_linux_host_reports_not_applicable_and_runs_nothing and
# a_macs_sink_with_no_set_runs_nothing).
#
# Not ported: a_pass_that_ends_without_an_outcome_is_a_failure_with_its_wait (Mojo has no panic that unwinds), and
# a_report_during_an_install_says_installing and a_set_sent_during_a_pass_is_held_and_drops_a_name_the_pass_was_on (the steps would
# have to call the sink that holds them, which Mojo's types cannot say).
#
# Deviations from the Rust: the platform is `ScriptSteps`, a platform of scripted answers, where the Rust's tests ran the Mac's real
# steps over a `Machine`; the steps of the Mac and of Linux are in test_prerequisites and test_prerequisites_linux.
# =============================================================================

from std.memory import ArcPointer
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_link.fakes import FakeClock, RecordingLog
from hostkeeper_link.prerequisites import PrerequisiteState, PrerequisiteStatus, PrerequisitesRefusal, PushedPrerequisites
from hostkeeper_wire.prerequisites import Prerequisite, check_set, digest

from hostkeeper_daemon.prerequisites import (
    FIRST_WAIT_SECS,
    MAX_WAIT_SECS,
    Passes,
    PrerequisiteSteps,
    Prerequisites,
    RECHECK_SECS,
    wait_secs,
)

comptime START: UInt64 = 2_000_000_000
comptime NAME = "xcode-command-line-tools"
comptime OTHER = "newer-thing"


struct _Script(Movable):
    var present: Bool
    var version: String
    var check_error: String
    var install_error: String
    var checks: Int
    var installs: Int

    def __init__(out self):
        self.present = False
        self.version = String("1.0")
        self.check_error = String()
        self.install_error = String()
        self.checks = 0
        self.installs = 0


struct ScriptSteps(PrerequisiteSteps, Copyable, Movable):
    """A Mac's platform whose look and install answer as the test says, and count."""

    var script: ArcPointer[_Script]

    def __init__(out self):
        self.script = ArcPointer[_Script](_Script())

    def applies(self, prerequisite: Prerequisite) -> Bool:
        return prerequisite.on_macos()

    def check(self, name: String) raises String -> Optional[String]:
        self.script[].checks += 1
        if self.script[].check_error.byte_length() > 0:
            raise self.script[].check_error.copy()
        if self.script[].present:
            return Optional[String](self.script[].version.copy())
        return None

    def install(self, name: String) raises String -> String:
        self.script[].installs += 1
        if self.script[].install_error.byte_length() > 0:
            raise self.script[].install_error.copy()
        self.script[].present = True
        return self.script[].version.copy()


comptime _Sink = Prerequisites[ScriptSteps, FakeClock, RecordingLog]


struct Rig(Movable):
    var sink: _Sink
    var steps: ScriptSteps
    var clock: FakeClock
    var log: RecordingLog

    def __init__(out self, mode: Int = Passes.INLINE):
        self.steps = ScriptSteps()
        self.clock = FakeClock(START, 7)
        self.log = RecordingLog()
        self.sink = _Sink(self.steps.copy(), self.clock.copy(), self.log.copy(), Passes(mode))

    def calls(self) -> Int:
        return self.steps.script[].checks + self.steps.script[].installs


def _set(*names: String) -> PushedPrerequisites:
    var list = List[String]()
    for name in names:
        list.append(name)
    var d = digest(list)
    return PushedPrerequisites(d, list^)


def _short(set: PushedPrerequisites) -> String:
    return String(StringSlice(set.digest)[byte=0:12])


def _bad(names: List[String]) -> PushedPrerequisites:
    return PushedPrerequisites(String("0") * 64, names.copy())


# Proves the wait is 30 minutes doubled for each next failure, never above 24 hours, and does not overflow for a count that is far
# too high. Catches a wait that grows past the cap and a shift that overflows.
def test_the_wait_is_capped_and_never_overflows() raises:
    assert_equal(wait_secs(0), 1800)
    assert_equal(wait_secs(1), 1800)
    assert_equal(wait_secs(2), 3600)
    assert_equal(wait_secs(6), 57_600)
    assert_equal(wait_secs(7), MAX_WAIT_SECS)
    assert_equal(wait_secs(UInt32(4294967295)), MAX_WAIT_SECS)
    assert_equal(FIRST_WAIT_SECS, 1800)


# Proves a sink that was sent nothing reports nothing: no digest, no refusal, no state; and runs nothing. Catches a report that
# invents a set.
def test_a_sink_sent_no_set_reports_nothing() raises:
    var rig = Rig()
    var report = rig.sink.report()
    assert_equal(report.digest, "")
    assert_false(Bool(report.refused))
    assert_equal(len(report.states), 0)
    assert_equal(rig.calls(), 0)
    assert_equal(len(rig.log.lines()), 0)


# Proves a name of another platform is NOT_APPLICABLE and a name this release does not know is UNKNOWN, the set is held with its
# digest, and neither is ever looked at, even an hour on. Catches a Mac that installs a distribution package.
def test_names_of_another_platform_and_unknown_names_are_never_run() raises:
    var rig = Rig()
    var held = _set("crun", "fuse3", "ipmitool", "nftables", "uidmap", "xfsprogs", OTHER)
    rig.sink.apply(held)
    rig.clock.set_unix(START + 10 * RECHECK_SECS)
    var report = rig.sink.report()
    assert_equal(report.digest, held.digest)
    assert_equal(len(report.states), 7)
    for i in range(6):
        assert_true(report.states[i].status == PrerequisiteStatus.not_applicable())
    assert_true(report.states[6].status == PrerequisiteStatus.unknown())
    assert_equal(rig.calls(), 0)
    assert_equal(rig.log.lines()[0], "host prerequisites " + _short(held) + ": 7 prerequisites held")
    var both = _set("crun", NAME)
    rig.steps.script[].present = True
    rig.sink.apply(both)
    assert_equal(rig.steps.script[].checks, 1)
    var next = rig.sink.report()
    assert_true(next.states[0].status == PrerequisiteStatus.not_applicable())
    assert_true(next.states[1].status == PrerequisiteStatus.present())
    assert_equal(rig.log.lines()[1], "host prerequisites " + _short(both) + ": 2 prerequisites held")


# Proves a set whose digest is not the digest of its names is refused with the reason and the digest, the set held stays in force,
# and the log says so; a good set after it clears the refusal. Catches a set held on the coordinator's word alone.
def test_a_set_with_a_wrong_digest_is_refused_and_the_held_set_stays() raises:
    var rig = Rig()
    rig.steps.script[].present = True
    var held = _set(NAME)
    rig.sink.apply(held)
    var names: List[String] = [String(NAME), String("other-thing")]
    var bad = _bad(names)
    rig.sink.apply(bad)
    var report = rig.sink.report()
    assert_equal(report.digest, held.digest)
    assert_equal(len(report.states), 1)
    var reason = "the coordinator's digest is not the digest of its names"
    assert_true(report.refused.value() == PrerequisitesRefusal(bad.digest, reason))
    assert_equal(rig.log.lines()[len(rig.log.lines()) - 1], "error: host prerequisites 000000000000 are refused: " + reason)
    rig.sink.apply(_set(NAME, "other-thing"))
    assert_false(Bool(rig.sink.report().refused))


# Proves the set held, sent again after a refused one, clears the refusal and changes nothing else: the report holds the held
# digest and no refusal, and no program runs again. Catches a refusal that stays after the good set came back.
def test_the_held_set_sent_again_after_a_refusal_clears_it() raises:
    var rig = Rig()
    rig.steps.script[].present = True
    var held = _set(NAME)
    rig.sink.apply(held)
    var calls = rig.calls()
    var names: List[String] = [String(NAME)]
    rig.sink.apply(_bad(names))
    assert_true(Bool(rig.sink.report().refused))
    rig.sink.apply(held)
    var report = rig.sink.report()
    assert_false(Bool(report.refused))
    assert_equal(report.digest, held.digest)
    assert_true(report.states[0].status == PrerequisiteStatus.present())
    assert_equal(rig.calls(), calls)


# Proves a set that breaks the rules of a set (too many names, a name of no grammar, a name twice) is refused with the rule's own
# words, whatever its digest, the log says the same, and nothing is held or run. Catches a set held that the rules forbid.
def test_a_set_that_breaks_the_rules_is_refused() raises:
    var rig = Rig()
    var many = List[String]()
    for n in range(17):
        many.append("thing-" + chr(97 + n))
    var bad_name: List[String] = [String("Bad_Name")]
    var twice: List[String] = [String(NAME), String(NAME)]
    var cases = List[List[String]]()
    cases.append(many^)
    cases.append(bad_name^)
    cases.append(twice^)
    for k in range(len(cases)):
        var names = cases[k].copy()
        var bad = PushedPrerequisites(digest(names), names.copy())
        var why = String()
        try:
            check_set(names)
        except e:
            why = String(e)
        assert_true(why.byte_length() > 0)
        rig.sink.apply(bad)
        var report = rig.sink.report()
        assert_equal(report.digest, "")
        assert_true(report.refused.value() == PrerequisitesRefusal(bad.digest, why))
        assert_equal(
            rig.log.lines()[len(rig.log.lines()) - 1],
            "error: host prerequisites " + _short(bad) + " are refused: " + why,
        )
    assert_equal(rig.calls(), 0)


# Proves a set whose digest is the one held changes nothing: no log line, no look, no state change. Catches a set sent again that
# resets the states.
def test_a_set_with_the_digest_held_is_a_no_op() raises:
    var rig = Rig()
    rig.steps.script[].present = True
    var held = _set(NAME)
    rig.sink.apply(held)
    var before = rig.sink.report()
    var lines = len(rig.log.lines())
    rig.clock.set_unix(START + 100)
    rig.sink.apply(held)
    var after = rig.sink.report()
    assert_true(after.states[0] == before.states[0])
    assert_equal(len(rig.log.lines()), lines)
    assert_equal(rig.calls(), 1)


# Proves a new set keeps the state of a name it shares with the old one, so a failure's wait is not reset, a name added is new, and
# a name that left the set and came back starts again. Catches a failure that is forgotten when a set is sent again.
def test_a_new_set_carries_over_the_state_of_a_shared_name() raises:
    var rig = Rig()
    rig.steps.script[].install_error = String("no")
    rig.sink.apply(_set(NAME))
    var failed = rig.sink.report().states[0].copy()
    assert_equal(failed.failures, UInt32(1))
    var calls = rig.calls()
    var bigger = _set(NAME, OTHER)
    rig.sink.apply(bigger)
    var report = rig.sink.report()
    assert_equal(report.digest, bigger.digest)
    assert_true(report.states[0] == failed)
    assert_true(report.states[1].status == PrerequisiteStatus.unknown())
    assert_equal(rig.calls(), calls)
    rig.sink.apply(_set())
    assert_equal(len(rig.sink.report().states), 0)
    assert_equal(rig.log.lines()[len(rig.log.lines()) - 1], "host prerequisites " + _short(_set()) + ": 0 prerequisites held")
    rig.sink.apply(bigger)
    assert_equal(rig.calls(), calls + 2)
    assert_equal(rig.sink.report().states[0].failures, UInt32(1))


# Proves a present prerequisite is not looked at before an hour is out and is looked at once when it is, and the version is the one
# of the later look. Catches a recheck that never comes and one that comes every report.
def test_a_present_prerequisite_is_looked_at_again_every_hour() raises:
    var rig = Rig()
    rig.steps.script[].present = True
    rig.sink.apply(_set(NAME))
    rig.clock.set_unix(START + RECHECK_SECS - 1)
    _ = rig.sink.report()
    assert_equal(rig.calls(), 1)
    rig.steps.script[].version = String("2.0")
    rig.clock.set_unix(START + RECHECK_SECS)
    var state = rig.sink.report().states[0].copy()
    assert_equal(rig.calls(), 2)
    assert_equal(state.version, "2.0")
    assert_equal(state.seen_unix, START + RECHECK_SECS)
    _ = rig.sink.report()
    assert_equal(rig.calls(), 2)


# Proves a look that finds the prerequisite gone installs it again. Catches a prerequisite that stays present after it was removed.
def test_a_prerequisite_that_is_gone_at_the_next_look_is_installed_again() raises:
    var rig = Rig()
    rig.steps.script[].present = True
    rig.sink.apply(_set(NAME))
    rig.steps.script[].present = False
    rig.clock.set_unix(START + RECHECK_SECS)
    assert_true(rig.sink.report().states[0].status == PrerequisiteStatus.present())
    assert_equal(rig.steps.script[].installs, 1)
    assert_equal(rig.steps.script[].checks, 2)


# Proves a look that cannot run fails the prerequisite with the step's reason and installs nothing. Catches an install after a look
# that did not say the prerequisite was absent.
def test_a_look_that_cannot_run_is_a_failure() raises:
    var rig = Rig()
    rig.steps.script[].check_error = String("pkgutil --pkg-info could not be run: boom")
    rig.sink.apply(_set(NAME))
    var state = rig.sink.report().states[0].copy()
    assert_true(state.status == PrerequisiteStatus.failed())
    assert_equal(state.reason, "pkgutil --pkg-info could not be run: boom")
    assert_equal(rig.steps.script[].installs, 0)


# Proves a reason and a version are cut to what the coordinator reads, at a character boundary. Catches a cut through a character
# and a reason or version past its bound.
def test_a_long_reason_and_a_long_version_are_clipped() raises:
    var rig = Rig()
    rig.steps.script[].install_error = String("failed:") + String("é") * 300
    rig.sink.apply(_set(NAME))
    var reason = rig.sink.report().states[0].reason.copy()
    assert_true(reason.byte_length() <= 256 and reason.byte_length() > 250)
    assert_true(reason.startswith("failed:éé"))
    var other = Rig()
    other.steps.script[].present = True
    other.steps.script[].version = String("9") * 100
    other.sink.apply(_set(NAME))
    assert_equal(other.sink.report().states[0].version, String("9") * 64)
    var short = Rig()
    short.steps.script[].present = True
    short.steps.script[].version = String("9") + String("é") * 40
    short.sink.apply(_set(NAME))
    assert_equal(short.sink.report().states[0].version, String("9") + String("é") * 31)


# Proves a pass is not started twice while one is held by its dispatcher, and a job the dispatcher drops without running leaves the
# sink free to start another. Catches two passes at once and a sink never due again after a lost worker.
def test_one_pass_runs_at_a_time_and_a_dropped_job_frees_the_sink() raises:
    var rig = Rig(Passes.MANUAL)
    rig.steps.script[].present = True
    var held = _set(NAME)
    rig.sink.apply(held)
    _ = rig.sink.report()
    rig.sink.apply(held)
    assert_equal(rig.sink.pending(), 1)
    assert_true(rig.sink.report().states[0].status == PrerequisiteStatus.pending())
    assert_equal(rig.calls(), 0)
    assert_true(rig.sink.drop_pending())
    _ = rig.sink.report()
    assert_equal(rig.sink.pending(), 1)
    assert_true(rig.sink.run_pending())
    assert_equal(rig.calls(), 1)
    assert_true(rig.sink.report().states[0].status == PrerequisiteStatus.present())
    assert_equal(rig.sink.pending(), 0)
    assert_false(rig.sink.run_pending())
    assert_false(rig.sink.drop_pending())


# Proves a pass started in `Passes.THREAD` runs on a thread of its own and ends: the set's report reads present once the thread has
# made its outcome, and the next report starts no second pass. The wait is on the report's own state (no sleep, no deadline).
# Catches a pass that is started and never run, and a thread whose pass never ends.
def test_a_pass_on_its_own_thread_runs_and_ends() raises:
    var rig = Rig(Passes.THREAD)
    rig.steps.script[].present = True
    rig.sink.apply(_set(NAME))
    var present = False
    for _ in range(200_000_000):
        if rig.sink.report().states[0].status == PrerequisiteStatus.present():
            present = True
            break
    assert_true(present)
    assert_equal(rig.steps.script[].checks, 1)
    assert_equal(rig.sink.report().states[0].version, "1.0")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
