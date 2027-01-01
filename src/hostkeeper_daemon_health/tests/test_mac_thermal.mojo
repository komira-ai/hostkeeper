# =============================================================================
# test_mac_thermal.mojo -- a Mac's thermal pressure: `pmset -g therm` and `powermetrics --samplers thermal -n 1` read from fixtures,
# the rule judged sample by sample into whole records (five samples at heavy assert, trapping escalates, ten minutes nominal
# deassert), `powermetrics` run only under a limit and at most every five minutes, and every failure as the source's state; the
# source driven as the daemon drives it into a keeper over a scratch state directory.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/mac_thermal.rs, all 11 tests (a_mark_that_does_not_parse_starts_the_rule_again keeps
# its name), over the fixtures of `tests/fixtures/mac_health` staged at `fixtures/mac_health`. The programs are scripted fakes:
# nothing runs a program, and the clock is the test's.
#
# Not ported: none. New here: the_mark_is_the_json_the_rust_writes (the mark's text, key by key, as serde writes and reads it).
#
# Where the Mojo differs from the Rust: `parse_pmset` and `parse_powermetrics` raise the reason where the Rust returns it as an
# `Err`; the mark is `ThermalMark.to_json` and `ThermalMark.from_text`, where the Rust uses serde.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_observe.error import RunError
from hostkeeper_proto.host_health import HardwareComponent, HardwareEvent, HardwareEventState, HardwareSeverity

from hostkeeper_daemon_health.hardware_sources import poll
from hostkeeper_daemon_health.mac_thermal import (
    Assertion,
    HEAVY_SAMPLES,
    NOMINAL_SECS,
    POWERMETRICS_EVERY_SECS,
    Pressure,
    SOURCE,
    THERMAL_EVERY_SECS,
    ThermalMark,
    ThermalSource,
    judge,
    parse_pmset,
    parse_powermetrics,
    pmset_argv,
    powermetrics_argv,
)
from hostkeeper_daemon_health.testing_ipmi import TestUnixClock
from hostkeeper_daemon_health.testing_mac import (
    NOW,
    exited,
    fixture_text,
    mac_keeper,
    ok_status,
    printed,
    record,
    same_events,
    signalled,
    unreadable_status,
)
from hostkeeper_daemon_health.testing_scratch import Scratch
from hostkeeper_daemon_health.testing_smart import ScriptedRunner, one, two

comptime NOMINAL_LINES = (
    "Note: No thermal warning level has been recorded; Note: No performance warning level has been recorded; "
    + "CPU_Scheduler_Limit \t= 100; CPU_Speed_Limit \t= 100"
)
"""What `pmset -g therm` of the nominal fixture is read as."""

comptime LIMITED_LINES = (
    "Thermal warning level set to 2.; Performance warning level set to 1.; CPU_Scheduler_Limit \t= 100; "
    + "CPU_Speed_Limit \t= 72"
)
"""What `pmset -g therm` of the limited fixture is read as."""

comptime WARNING = HardwareSeverity.HARDWARE_SEVERITY_WARNING
comptime CRITICAL = HardwareSeverity.HARDWARE_SEVERITY_CRITICAL
comptime ASSERTED = HardwareEventState.HARDWARE_EVENT_STATE_ASSERTED
comptime DEASSERTED = HardwareEventState.HARDWARE_EVENT_STATE_DEASSERTED


def _measured(level: String) raises -> String:
    """`powermetrics`' answer at `level`."""
    return fixture_text("powermetrics-heavy.txt").replace(
        "Current pressure level: Heavy", "Current pressure level: " + level
    )


def _record(
    event_id: String, at: UInt64, severity: Int, state: Int, message: String, raw: String, about: String
) -> HardwareEvent:
    return record(
        HardwareComponent.HARDWARE_COMPONENT_THERMAL,
        "thermal pressure",
        "thermal",
        "thermal_pressure",
        event_id,
        at,
        severity,
        state,
        message,
        raw,
        about,
    )


def _at(n: UInt64) -> UInt64:
    return NOW + n * THERMAL_EVERY_SECS


def _samples(mut mark: ThermalMark, from_secs: UInt64, levels: List[Pressure]) -> List[HardwareEvent]:
    """Judges `levels`, one every `THERMAL_EVERY_SECS` from `from_secs`, each with the `raw` `s<n>`: every record, in order."""
    var events = List[HardwareEvent]()
    for n in range(len(levels)):
        events.extend(judge(mark, levels[n], "s" + String(n), from_secs + UInt64(n) * THERMAL_EVERY_SECS))
    return events^


def _repeat(level: Pressure, times: Int) -> List[Pressure]:
    var out = List[Pressure]()
    for _ in range(times):
        out.append(level)
    return out^


def _levels(*levels: Pressure) -> List[Pressure]:
    var out = List[Pressure]()
    for level in levels:
        out.append(level)
    return out^


def _none() -> List[HardwareEvent]:
    return List[HardwareEvent]()


def _limited(text: String) raises -> Bool:
    return parse_pmset(text).limited


def _pmset_refused(text: String, why: String) raises:
    try:
        _ = parse_pmset(text)
        assert_true(False, "refused: " + why)
    except e:
        assert_equal(String(e), why)


# Proves both fixtures are read: no warning level and limits of 100 is no limit; a warning level above 0 or a speed limit under 100
# is one; the lines read are kept for the record's `raw`. Catches a Mac throttled for heat read as unlimited (no sample taken), or
# an idle one read as limited (powermetrics run every minute).
def test_the_pmset_fixtures_are_read() raises:
    var nominal = parse_pmset(fixture_text("pmset-nominal.txt"))
    assert_false(nominal.limited)
    assert_equal(nominal.lines, String(NOMINAL_LINES))
    var limited = parse_pmset(fixture_text("pmset-limited.txt"))
    assert_true(limited.limited)
    assert_equal(limited.lines, String(LIMITED_LINES))


# Proves each gauge on its own: a warning level of 0 limits nothing and of 1 limits; a speed or scheduler limit of 100 limits
# nothing and of 99 limits; the notes alone are no limit; output with none of these lines, or a number that does not read, is
# refused with its reason. Catches one gauge's threshold off by one, or a broken answer read as nominal.
def test_each_pmset_gauge_is_judged_at_its_bound() raises:
    assert_false(_limited("Thermal warning level set to 0."))
    assert_true(_limited("Thermal warning level set to 1."))
    assert_false(_limited("Performance warning level set to 0."))
    assert_true(_limited("Performance warning level set to 4."))
    assert_false(_limited("CPU_Speed_Limit = 100"))
    assert_true(_limited("CPU_Speed_Limit = 99"))
    assert_false(_limited("\tCPU_Scheduler_Limit \t= 100"))
    assert_true(_limited("\tCPU_Scheduler_Limit \t= 99"))
    assert_false(_limited("Note: No thermal warning level has been recorded"))
    _pmset_refused(
        "Note: No CPU power status has been recorded\nCPU_Available_CPUs = 12\n", "pmset printed no thermal state"
    )
    _pmset_refused("", "pmset printed no thermal state")
    _pmset_refused(
        "Thermal warning level set to high.", 'pmset printed "Thermal warning level set to high.", which has no number'
    )
    _pmset_refused("CPU_Speed_Limit = ", 'pmset printed "CPU_Speed_Limit =", which has no number')


# Proves the level of `powermetrics` is read in any case, every level macOS names, and that output with no level, or a level this
# release does not know, is refused with its reason. Catches a heavy Mac read as another level, or a broken answer read as a level.
def test_the_powermetrics_level_is_read() raises:
    assert_true(parse_powermetrics(fixture_text("powermetrics-heavy.txt")) == Pressure.HEAVY)
    var levels = _levels(Pressure.NOMINAL, Pressure.MODERATE, Pressure.HEAVY, Pressure.TRAPPING, Pressure.SLEEPING)
    for i in range(len(levels)):
        assert_true(Pressure.from_word(levels[i].word()).value() == levels[i])
        assert_true(parse_powermetrics(_measured(levels[i].word().upper())) == levels[i])
    assert_false(Bool(Pressure.from_word("scorching")))
    try:
        _ = parse_powermetrics("**** Thermal pressure ****\n")
        assert_true(False, "no level")
    except e:
        assert_equal(String(e), "powermetrics printed no pressure level")
    try:
        _ = parse_powermetrics(_measured("Scorching"))
        assert_true(False, "unknown level")
    except e:
        assert_equal(String(e), 'powermetrics printed the level "Scorching"')


# Proves five samples in a row at heavy assert one warning (four do not), a moderate or nominal sample between them starts the
# count again, and a sample after the assertion asserts nothing more. Catches a short spike asserted, a broken run counted as one,
# or a condition recorded at every sample.
def test_five_heavy_samples_in_a_row_assert_a_warning() raises:
    var heavy = Pressure.HEAVY
    var mark = ThermalMark()
    same_events(_samples(mark, NOW, _repeat(heavy, 4)), _none())
    assert_equal(mark.heavy, HEAVY_SAMPLES - 1)

    var broken = ThermalMark()
    var levels = _levels(
        heavy, heavy, heavy, heavy, Pressure.MODERATE, heavy, heavy, heavy, heavy, Pressure.NOMINAL,
        heavy, heavy, heavy, heavy, heavy, heavy,
    )
    same_events(
        _samples(broken, NOW, levels),
        one(
            _record(
                "thermal:heavy:" + String(_at(14)),
                _at(14),
                WARNING,
                ASSERTED,
                "Thermal pressure heavy or worse for 5 samples in a row, at worst heavy",
                "s14",
                "",
            )
        ),
    )
    assert_true(Bool(broken.asserted))
    assert_equal(broken.asserted.value().event_id, "thermal:heavy:" + String(_at(14)))
    assert_false(broken.asserted.value().critical)
    assert_equal(broken.heavy, 6)


# Proves a run of five with one sample at trapping asserts critical (at worst trapping); a warning then escalates to a critical
# assertion about it at the first trapping sample, once; and a sleeping sample is critical as trapping is. Catches a trapping Mac
# (macOS cutting its CPUs) reported as a warning, or escalated at every sample.
def test_trapping_is_critical_and_escalates_a_warning() raises:
    var heavy = Pressure.HEAVY
    var trapping = Pressure.TRAPPING
    var mark = ThermalMark()
    same_events(
        _samples(mark, NOW, _levels(heavy, trapping, heavy, heavy, heavy)),
        one(
            _record(
                "thermal:heavy:" + String(_at(4)),
                _at(4),
                CRITICAL,
                ASSERTED,
                "Thermal pressure heavy or worse for 5 samples in a row, at worst trapping",
                "s4",
                "",
            )
        ),
    )
    same_events(judge(mark, Pressure.SLEEPING, "s5", _at(5)), _none())

    var warned = ThermalMark()
    var first = "thermal:heavy:" + String(_at(4))
    same_events(
        _samples(warned, NOW, _levels(heavy, heavy, heavy, heavy, heavy, heavy, trapping, trapping)),
        two(
            _record(
                first,
                _at(4),
                WARNING,
                ASSERTED,
                "Thermal pressure heavy or worse for 5 samples in a row, at worst heavy",
                "s4",
                "",
            ),
            _record(
                "thermal:trapping:" + String(_at(6)),
                _at(6),
                CRITICAL,
                ASSERTED,
                "Thermal pressure now trapping",
                "s6",
                first,
            ),
        ),
    )

    var asleep = ThermalMark()
    var events = _samples(asleep, NOW, _repeat(Pressure.SLEEPING, 5))
    assert_equal(len(events), 1)
    assert_equal(events[0].severity.value, CRITICAL)
    assert_equal(events[0].event_id, "thermal:sleeping:" + String(_at(4)))


def _critical_open(open: String) -> ThermalMark:
    var mark = ThermalMark()
    mark.asserted = Optional[Assertion](Assertion(open, True))
    return mark^


# Proves the condition ends only after ten minutes of nominal samples: at nine it holds, at ten a deassertion about the last
# assertion at its severity is made, once; a heavy or moderate sample in between starts the ten minutes again; nominal samples
# with nothing asserted make nothing. Catches a condition ended by one cool sample, never ended, or ended as `info` (which a full
# queue folds away).
def test_ten_minutes_nominal_end_the_condition_at_its_severity() raises:
    var nominal = Pressure.NOMINAL
    var open = "thermal:trapping:" + String(NOW)
    var mark = _critical_open(open)
    same_events(_samples(mark, NOW, _repeat(nominal, 10)), _none())
    assert_equal(mark.nominal_since.value(), NOW)
    same_events(
        judge(mark, nominal, "s10", NOW + NOMINAL_SECS),
        one(
            _record(
                "thermal:nominal:" + String(NOW + NOMINAL_SECS),
                NOW + NOMINAL_SECS,
                CRITICAL,
                DEASSERTED,
                "Thermal pressure back to nominal for 10 minutes",
                "s10",
                open,
            )
        ),
    )
    assert_false(Bool(mark.asserted))
    same_events(judge(mark, nominal, "s11", _at(11)), _none())

    var interrupted = _critical_open(open)
    var levels = _repeat(nominal, 5)
    levels.append(Pressure.HEAVY)
    levels.extend(_repeat(nominal, 10))
    levels.append(Pressure.MODERATE)
    levels.append(nominal)
    same_events(_samples(interrupted, NOW, levels), _none())
    assert_equal(interrupted.nominal_since.value(), _at(17))
    assert_true(Bool(interrupted.asserted))

    var warned = ThermalMark()
    warned.asserted = Optional[Assertion](Assertion(open, False))
    warned.nominal_since = Optional[UInt64](NOW)
    var ended = judge(warned, nominal, "s", NOW + NOMINAL_SECS)
    assert_equal(len(ended), 1)
    assert_equal(ended[0].severity.value, WARNING)

    var idle = ThermalMark()
    same_events(_samples(idle, NOW, _repeat(nominal, 20)), _none())
    var stepped_back = _critical_open(open)
    stepped_back.nominal_since = Optional[UInt64](NOW + 3600)
    same_events(judge(stepped_back, nominal, "s", NOW), _none())


# Proves the source as the daemon drives it: an unlimited Mac is sampled nominal without running `powermetrics`; a limited one
# runs it, at most once in five minutes (the samples between take its level); five such samples hold one warning in the keeper, and
# ten minutes of unlimited samples after hold its end, with what `pmset` and `powermetrics` printed as `raw`. A sample that changes
# nothing leaves the mark as it was. Catches `powermetrics` run every minute (or never), or a heavy Mac never reaching the
# coordinator.
def test_a_heavy_mac_is_held_then_its_end() raises:
    var dir = Scratch.new("mac-thermal-cycle")
    var keeper = mac_keeper(dir.path, Optional[String]("boot-1"), NOW - 3600)
    var clock = TestUnixClock(NOW)
    var runner = ScriptedRunner()
    runner.always(powermetrics_argv(), printed(_measured("Heavy")))
    var source = ThermalSource(runner.copy())
    assert_equal(source.name(), SOURCE)
    assert_equal(source.every_secs(), THERMAL_EVERY_SECS)

    runner.always(pmset_argv(), printed(fixture_text("pmset-nominal.txt")))
    assert_equal(poll(source, keeper, clock), 0)
    var calm = keeper.mark(SOURCE)
    assert_true(Bool(calm), "the nominal time began")
    clock.set(NOW + THERMAL_EVERY_SECS)
    assert_false(Bool(source.read(calm, NOW + THERMAL_EVERY_SECS).mark), "nothing changed")
    var pmset_calls = len(runner.calls())
    assert_equal(pmset_calls, 2, "pmset alone was run")

    runner.always(pmset_argv(), printed(fixture_text("pmset-limited.txt")))
    var held = 0
    for n in range(Int(HEAVY_SAMPLES)):
        clock.set(NOW + UInt64(n + 2) * THERMAL_EVERY_SECS)
        held += poll(source, keeper, clock)
    var asserted_at = NOW + 6 * THERMAL_EVERY_SECS
    var raw = String(LIMITED_LINES) + "; Current pressure level: heavy"
    var open = "thermal:heavy:" + String(asserted_at)
    assert_equal(held, 1)
    same_events(
        keeper.health().events,
        one(
            _record(
                open,
                asserted_at,
                WARNING,
                ASSERTED,
                "Thermal pressure heavy or worse for 5 samples in a row, at worst heavy",
                raw,
                "",
            )
        ),
    )
    var measured_runs = 0
    for call in runner.calls():
        if call.argv[0] == "/usr/bin/powermetrics":
            measured_runs += 1
    assert_equal(measured_runs, 1, "the five samples span four minutes, under the five between two runs")

    runner.always(pmset_argv(), printed(fixture_text("pmset-nominal.txt")))
    var ended = 0
    var steps = Int(NOMINAL_SECS // THERMAL_EVERY_SECS) + 1
    for n in range(steps):
        clock.set(asserted_at + UInt64(n + 1) * THERMAL_EVERY_SECS)
        ended += poll(source, keeper, clock)
    var ended_at = asserted_at + UInt64(steps) * THERMAL_EVERY_SECS
    assert_equal(ended, 1)
    var events = keeper.health().events.copy()
    assert_equal(len(events), 2)
    same_events(
        one(events[1]),
        one(
            _record(
                "thermal:nominal:" + String(ended_at),
                ended_at,
                WARNING,
                DEASSERTED,
                "Thermal pressure back to nominal for 10 minutes",
                NOMINAL_LINES,
                open,
            )
        ),
    )
    measured_runs = 0
    for call in runner.calls():
        if call.argv[0] == "/usr/bin/powermetrics":
            measured_runs += 1
    assert_equal(measured_runs, 1)
    _ = dir^


def _worst(read_mark: Optional[String]) -> Optional[Pressure]:
    return ThermalMark.from_text(read_mark).worst


def _runs_of(runner: ScriptedRunner, program: String) -> Int:
    var count = 0
    for call in runner.calls():
        if call.argv[0] == program:
            count += 1
    return count


# Proves `powermetrics` runs again once five minutes have passed since its last run, and not a second sooner; and that a clock
# stepped back before its last run measures again. Catches a cached level kept for good, or `powermetrics` run every minute.
def test_powermetrics_runs_at_most_every_five_minutes() raises:
    var runner = ScriptedRunner()
    runner.always(pmset_argv(), printed(fixture_text("pmset-limited.txt")))
    runner.then(powermetrics_argv(), printed(_measured("Heavy")))
    runner.then(powermetrics_argv(), printed(_measured("Trapping")))
    runner.then(powermetrics_argv(), printed(_measured("Moderate")))
    var source = ThermalSource(runner.copy())
    var first = source.read(Optional[String](), NOW)
    assert_equal(first.status.value, ok_status())
    assert_true(_worst(first.mark).value() == Pressure.HEAVY)
    var between = source.read(Optional[String](), NOW + POWERMETRICS_EVERY_SECS - 1)
    assert_equal(len(between.events), 0)
    assert_equal(_runs_of(runner, "/usr/bin/powermetrics"), 1)
    var later = source.read(Optional[String](), NOW + POWERMETRICS_EVERY_SECS)
    assert_equal(later.status.value, ok_status())
    assert_true(_worst(later.mark).value() == Pressure.TRAPPING)
    assert_equal(_runs_of(runner, "/usr/bin/powermetrics"), 2)
    var stepped_back = source.read(Optional[String](), NOW)
    assert_equal(stepped_back.status.value, ok_status())
    assert_false(Bool(_worst(stepped_back.mark)), "moderate, measured again")
    assert_equal(_runs_of(runner, "/usr/bin/powermetrics"), 3)


def _unreadable_cases(pmset: ScriptedRunner, why: String, open: String) raises:
    var source = ThermalSource(pmset.copy())
    var read = source.read(Optional[String](open), NOW)
    assert_equal(read.status.value, unreadable_status(), why)
    assert_equal(read.reason, why)
    assert_equal(len(read.events), 0, why)
    assert_false(Bool(read.mark), why)


# Proves every failure is the source `unreadable` with its reason, no record and the mark kept: `pmset` not run, exiting 1, ended
# by a signal, printing nothing read; and, under a limit, `powermetrics` exiting 1 or printing no level. Catches a Mac whose
# pressure cannot be read shown as nominal, or a failure ending a condition.
def test_every_failure_is_unreadable_with_its_reason() raises:
    var open = ThermalMark()
    open.heavy = 7
    open.worst = Optional[Pressure](Pressure.HEAVY)
    open.asserted = Optional[Assertion](Assertion("thermal:heavy:1", False))
    var mark = open.to_json()
    var spawn = ScriptedRunner()
    spawn.then_error(pmset_argv(), RunError.failed("/usr/bin/pmset", "no such file"))
    _unreadable_cases(spawn, "pmset did not run: cannot run /usr/bin/pmset: no such file", mark)
    var exit_one = ScriptedRunner()
    exit_one.then(pmset_argv(), exited(1))
    _unreadable_cases(exit_one, "pmset exited 1", mark)
    var signal = ScriptedRunner()
    signal.then(pmset_argv(), signalled())
    _unreadable_cases(signal, "pmset was ended by a signal", mark)
    var usage = ScriptedRunner()
    usage.then(pmset_argv(), printed("usage: pmset"))
    _unreadable_cases(usage, "pmset printed no thermal state", mark)
    var refused = ScriptedRunner()
    refused.then(pmset_argv(), printed(fixture_text("pmset-limited.txt")))
    refused.then(powermetrics_argv(), exited(1, "must be invoked as the superuser"))
    _unreadable_cases(refused, "powermetrics exited 1", mark)
    var blank = ScriptedRunner()
    blank.then(pmset_argv(), printed(fixture_text("pmset-limited.txt")))
    blank.then(powermetrics_argv(), printed("**** Thermal pressure ****\n"))
    _unreadable_cases(blank, "powermetrics printed no pressure level", mark)


# Proves a mark that does not parse is read as none: the rule starts again from no samples. Catches a state file from a later
# release, or a damaged mark, stopping the source.
def test_a_mark_that_does_not_parse_starts_the_rule_again() raises:
    var runner = ScriptedRunner()
    runner.always(pmset_argv(), printed(fixture_text("pmset-nominal.txt")))
    var source = ThermalSource(runner.copy())
    var read = source.read(Optional[String]("not json"), NOW)
    assert_equal(read.status.value, ok_status())
    var expected = ThermalMark()
    expected.nominal_since = Optional[UInt64](NOW)
    assert_equal(read.mark.value(), expected.to_json())
    assert_equal(len(read.events), 0)


# Proves a `powermetrics` that fails is not run again within five minutes of its failed run: the samples between are `unreadable`
# with its reason; five minutes after it, it runs again. Catches a daemon spawning a failing `powermetrics` every minute for as long
# as macOS limits the Mac.
def test_a_failing_powermetrics_runs_at_most_every_five_minutes_too() raises:
    var runner = ScriptedRunner()
    runner.always(pmset_argv(), printed(fixture_text("pmset-limited.txt")))
    runner.then(powermetrics_argv(), exited(1, "must be invoked as the superuser"))
    runner.then(powermetrics_argv(), printed(_measured("Heavy")))
    var source = ThermalSource(runner.copy())
    var times = List[UInt64]()
    times.append(NOW)
    times.append(NOW + THERMAL_EVERY_SECS)
    times.append(NOW + POWERMETRICS_EVERY_SECS - 1)
    for i in range(len(times)):
        var failed = source.read(Optional[String](), times[i])
        assert_equal(failed.status.value, unreadable_status())
        assert_equal(failed.reason, "powermetrics exited 1")
        assert_equal(len(failed.events), 0)
        assert_false(Bool(failed.mark))
    assert_equal(_runs_of(runner, "/usr/bin/powermetrics"), 1)
    assert_equal(source.read(Optional[String](), NOW + POWERMETRICS_EVERY_SECS).status.value, ok_status())
    assert_equal(_runs_of(runner, "/usr/bin/powermetrics"), 2)


# Proves the mark is the JSON the Rust writes and reads: keys in the order of the struct, `null` for what is not there, the level
# as its lower-case word; a mark of another shape, a word it does not know or a key named twice is no mark. Catches a mark the
# Rust daemon of a Mac could not read after an update to this one, or the reverse.
def test_the_mark_is_the_json_the_rust_writes() raises:
    var empty = ThermalMark()
    assert_equal(empty.to_json(), '{"heavy":0,"worst":null,"nominal_since":null,"asserted":null}')
    var full = ThermalMark()
    full.heavy = 5
    full.worst = Optional[Pressure](Pressure.TRAPPING)
    full.nominal_since = Optional[UInt64](NOW)
    full.asserted = Optional[Assertion](Assertion('thermal:"x":1', True))
    var text = full.to_json()
    assert_equal(
        text,
        '{"heavy":5,"worst":"trapping","nominal_since":'
        + String(NOW)
        + ',"asserted":{"event_id":"thermal:\\"x\\":1","critical":true}}',
    )
    var back = ThermalMark.from_text(Optional[String](text))
    assert_true(back == full)
    assert_true(ThermalMark.from_text(Optional[String]("{}")) == empty, "every key has a default")
    assert_true(ThermalMark.from_text(Optional[String]('{"other":1,"heavy":2}')).heavy == 2, "an unknown key is passed over")
    var bad = List[String]()
    bad.append("")
    bad.append("[]")
    bad.append('{"heavy":-1}')
    bad.append('{"heavy":4294967296}')
    bad.append('{"heavy":null}')
    bad.append('{"worst":"scorching"}')
    bad.append('{"worst":"Heavy"}')
    bad.append('{"worst":5}')
    bad.append('{"nominal_since":"x"}')
    bad.append('{"asserted":5}')
    bad.append('{"asserted":{"event_id":5}}')
    bad.append('{"asserted":{"critical":"yes"}}')
    bad.append('{"heavy":1,"heavy":2}')
    bad.append('{"asserted":{"critical":true,"critical":false}}')
    for i in range(len(bad)):
        var mark = ThermalMark.from_text(Optional[String](bad[i]))
        assert_true(mark == empty, bad[i])
    assert_true(ThermalMark.from_text(Optional[String]()) == empty)
    var partial = ThermalMark.from_text(Optional[String]('{"asserted":{}}'))
    assert_equal(partial.asserted.value().event_id, "")
    assert_false(partial.asserted.value().critical)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
