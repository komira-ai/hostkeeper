# =============================================================================
# test_ceiling.mojo -- the ceiling on a `prepare` whose manifest bound is 0, and
# the oldest reader.
# =============================================================================
#
# New in the Mojo port: the Rust crate tests the ceiling through the runner (the
# runner's tests, with a fake launcher) and the oldest reader through the daemon;
# neither module has a test file of its own. They are held here as the Rust code
# reads them: the exit the ceiling makes, the cases it leaves alone, and the
# version of the oldest reader.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config import HostkeeperVersion
from hostkeeper_hook import Outcome, Step, StepReport

from hostkeeper_steps.ceiling import PREPARE_CEILING_SECS, REASON_PREPARE_CEILING, prepare_ceiling, read
from hostkeeper_steps.launcher import Bound, StepExit
from hostkeeper_steps.reader import oldest_reader


def _killed(tail: String) -> StepExit:
    var lines = List[String]()
    lines.append(tail)
    return StepExit(None, None, lines^)


# Proves a `prepare` of manifest bound 0 that ended with no code at its deadline reads
# as exit 75 with the line `{"reason":"prepare_ceiling"}` and no standard error, and
# the updater's reading of that is a deferral with that reason. Catches a ceiling that
# is not read as a deferral, or whose line is not the one the report reader takes.
def test_a_prepare_of_no_bound_stopped_at_its_ceiling_is_a_deferral() raises:
    var got = read(0, Step.PREPARE, _killed("the hook was killed"), True)
    assert_equal(got.code.value(), Outcome.DEFERRED.code())
    assert_equal(got.last_line.value(), '{"reason":"prepare_ceiling"}')
    assert_equal(len(got.stderr_tail), 0)
    assert_true(Outcome.from_exit(got.code) == Outcome.DEFERRED)
    var report = StepReport.read(got.last_line.value())
    assert_equal(report.reason.value(), String(REASON_PREPARE_CEILING))
    assert_equal(String(REASON_PREPARE_CEILING), "prepare_ceiling")


# Proves every other end reads as it is, standard error included: a step that ended
# before its deadline, one that has a code, one whose manifest bound is not 0, and a
# step that is not `prepare`. Catches a ceiling that turns another end into a deferral.
def test_every_other_end_is_read_as_it_is() raises:
    var before = _killed("early")
    assert_true(read(0, Step.PREPARE, before.copy(), False) == before)
    var coded = StepExit(Optional[Int](1), None, List[String]())
    assert_true(read(0, Step.PREPARE, coded.copy(), True) == coded)
    var own_bound = _killed("own bound")
    assert_true(read(600, Step.PREPARE, own_bound.copy(), True) == own_bound)
    for step in [Step.CUTOVER, Step.VERIFY, Step.ROLLBACK, Step.CLEANUP]:
        var ended = _killed("other step")
        assert_true(read(0, step, ended.copy(), True) == ended)


# Proves the ceiling is an hour, as the bound of a step of 3600 seconds, and the
# reason is the documented token. Catches a change of the ceiling.
def test_the_ceiling_is_an_hour() raises:
    assert_equal(PREPARE_CEILING_SECS, UInt64(3600))
    assert_true(prepare_ceiling() == Bound.seconds(3600))
    assert_false(prepare_ceiling().is_unbounded)


# Proves the oldest reader is release 0.1.194. Catches a change of the oldest reader,
# which a release that writes a new format must make on purpose.
def test_the_oldest_reader_is_0_1_194() raises:
    assert_true(oldest_reader() == HostkeeperVersion(0, 1, 194))
    assert_equal(String(oldest_reader()), "0.1.194")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
