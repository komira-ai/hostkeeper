# =============================================================================
# test_loop_halts.mojo -- the halt generations of a reply, the halt the host
# holds of a service, and what the host waits for while its update's `verify`
# defers.
# =============================================================================
#
# The port of crates/hostkeeper-link/tests/heartbeat/halts.rs, local_halt.rs and
# deferring.rs. The held-halt store is `FakeHalts`, which judges the generations
# as the daemon's store does (see fakes_ports).
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config import Version
from hostkeeper_link.beat import LocalHalt, ServiceFacts, VerifyDeferrals
from hostkeeper_link.names import Reason
from hostkeeper_link.fakes_dispatch import FakePorts, Rig, START_UNIX
from hostkeeper_link.fakes_ports import HeardCall, reason, recorded, service, version
from hostkeeper_link.heartbeater import Heartbeater
from hostkeeper_link.order import Reply
from hostkeeper_link.ports import HeldHalt, RecordedDeferrals
from hostkeeper_link.words import Feature


def _beat(mut heartbeater: Heartbeater[FakePorts]):
    _ = heartbeater.beat_once()


def _halts(generations: List[Tuple[String, UInt64]], features: List[Feature]) raises -> Reply:
    var reply = Reply()
    reply.features = features.copy()
    for pair in generations:
        reply.halt_generations.append((service(pair[0]), pair[1]))
    return reply^


def _with_halt(*generations: Tuple[String, UInt64]) raises -> Reply:
    var list = List[Tuple[String, UInt64]]()
    for pair in generations:
        list.append(pair)
    return _halts(list, [Feature.HALT_V1])


def _without_halt(*generations: Tuple[String, UInt64]) raises -> Reply:
    var list = List[Tuple[String, UInt64]]()
    for pair in generations:
        list.append(pair)
    return _halts(list, List[Feature]())


def _unheld() -> HeldHalt:
    return HeldHalt(0)


def _held(generation: UInt64, var written_unix: Optional[UInt64]) raises -> HeldHalt:
    return HeldHalt(generation, Optional[Reason](reason("disk_tainted")), written_unix^)


def _reported(rig: Rig, at: Int, name: String) raises -> Optional[LocalHalt]:
    """The hold the beat `at` reports for `name`."""
    var wanted = service(name)
    for facts in rig.world.link.beats()[at].services:
        if facts.name == wanted:
            return facts.local_halt.copy()
    raise Error("the service is listed")


def _heard(rig: Rig, expected: List[HeardCall]) -> Bool:
    return rig.world.halts.heard_calls() == expected


# Proves every halt generation of a `halt-v1` reply reaches the store in order, with the one the `halt-v1` reply before named
# (none for the first, 0 for a service it did not name), and none of a reply without it; a service that holds no halt keeps
# none. Catches a loop that judges a generation itself against a value it kept (so the store, which alone knows whether the
# service holds a halt, never hears an equal or older one), one that hands a generation over without `halt-v1`, and one that
# hands over the wrong generation before.
def test_every_halt_generation_of_a_reply_goes_to_the_store_and_none_without_halt_v1() raises:
    var rig = Rig.new(test_tmpdir(), "halts_heard")
    rig.install([recorded("x", "1.0")])
    var heartbeater = rig.heartbeater()
    for generation in range(3):
        var values: List[UInt64] = [5, 3, 7]
        rig.world.link.answer(_with_halt(("x", values[generation])))
    rig.world.link.answer(_without_halt(("x", UInt64(20))))
    rig.world.link.answer(_with_halt(("x", UInt64(8)), ("y", UInt64(1))))
    for _ in range(5):
        _beat(heartbeater)
    var expected: List[HeardCall] = [
        HeardCall("x", Optional[UInt64](), 5),
        HeardCall("x", Optional[UInt64](5), 3),
        HeardCall("x", Optional[UInt64](3), 7),
        HeardCall("x", Optional[UInt64](7), 8),
        HeardCall("y", Optional[UInt64](0), 1),
    ]
    assert_true(_heard(rig, expected))
    assert_false(rig.world.halts.held(service("x")))


# Proves a halt held under no generation is held under the first generation heard since the start, left by the same again, and
# lifted only by a greater one. Catches a halt held under no generation lifted by the first one a reply names when no reply
# came before it, or one held under a generation lifted by the same one again.
def test_a_halt_is_held_under_the_first_generation_heard_and_lifted_only_by_a_greater_one() raises:
    var rig = Rig.new(test_tmpdir(), "halts_held")
    rig.install([recorded("x", "1.0")])
    var x = service("x")
    rig.world.halts.halt(x, _unheld())
    var heartbeater = rig.heartbeater()
    for _ in range(2):
        rig.world.link.answer(_with_halt(("x", UInt64(4))))
        _beat(heartbeater)
        assert_true(rig.world.halts.held(x).value() == 4)
    rig.world.link.answer(_with_halt(("x", UInt64(5))))
    _beat(heartbeater)
    assert_false(rig.world.halts.held(x))


# Proves a halt held under generation 0 (it came while no reply named the service) is lifted by the reply naming generation 1.
# Catches the first clear of a service lost on a host whose halt came while no reply named the service.
def test_a_halt_before_any_clear_is_lifted_by_the_first_clear() raises:
    var rig = Rig.new(test_tmpdir(), "halts_first_clear")
    rig.install([recorded("x", "1.0")])
    var x = service("x")
    var heartbeater = rig.heartbeater()
    rig.world.link.answer(_with_halt())
    _beat(heartbeater)
    rig.world.halts.halt(x, _unheld())
    rig.world.link.answer(_with_halt(("x", UInt64(1))))
    _beat(heartbeater)
    var expected: List[HeardCall] = [HeardCall("x", Optional[UInt64](0), 1)]
    assert_true(_heard(rig, expected))
    assert_false(rig.world.halts.held(x))
    _beat(heartbeater)
    assert_true(_heard(rig, expected))


# Proves a halt generation the store does not take is logged and the next reply that carries it hands it over again. Catches a
# generation the store does not take dropped silently, or not tried again.
def test_a_halt_generation_the_store_does_not_take_is_logged_and_handed_over_again() raises:
    var rig = Rig.new(test_tmpdir(), "halts_unwritable")
    rig.install([recorded("x", "1.0")])
    var heartbeater = rig.heartbeater()
    rig.world.halts.fail(True)
    rig.world.link.answer(_with_halt(("x", UInt64(2))))
    _beat(heartbeater)
    var lines: List[String] = ["error: halt generation 2 of x is not taken: permission denied"]
    assert_true(rig.world.log.lines() == lines)
    rig.world.halts.fail(False)
    rig.world.link.answer(_with_halt(("x", UInt64(2))))
    _beat(heartbeater)
    var expected: List[HeardCall] = [HeardCall("x", Optional[UInt64](), 2), HeardCall("x", Optional[UInt64](2), 2)]
    assert_true(_heard(rig, expected))


# Proves a service whose host holds a halt is reported with its reason, generation and the seconds since it was written, and
# that the store is asked once per installed service per beat. Catches a hold left out of the facts, an age taken from the
# wrong clock, and a store asked for services that are not installed or asked more than once a beat.
def test_a_held_halt_is_reported_with_its_reason_generation_and_age() raises:
    var rig = Rig.new(test_tmpdir(), "local_halt_held")
    rig.install([recorded("x", "1.0"), recorded("y", "2.0")])
    rig.world.halts.halt(service("x"), _held(15, Optional[UInt64](START_UNIX - 600)))
    var heartbeater = rig.heartbeater()
    _beat(heartbeater)
    var expected = LocalHalt(15, Optional[Reason](reason("disk_tainted")), Optional[UInt64](600))
    assert_true(_reported(rig, 0, "x").value() == expected)
    assert_equal(rig.world.halts.asked(), 2)
    _beat(heartbeater)
    assert_equal(rig.world.halts.asked(), 4)


# Proves a service that holds no halt reports none, beside one that does. Catches a hold reported for every service once any
# holds one.
def test_a_service_with_no_hold_reports_no_local_halt() raises:
    var rig = Rig.new(test_tmpdir(), "local_halt_none")
    rig.install([recorded("x", "1.0"), recorded("y", "2.0")])
    rig.world.halts.halt(service("x"), _held(15, Optional[UInt64](START_UNIX - 600)))
    var _hb1_rig = rig.heartbeater()
    _beat(_hb1_rig)
    assert_false(_reported(rig, 0, "y"))
    assert_true(Bool(_reported(rig, 0, "x")))


# Proves a reply's halt generation at or below the held one lifts nothing and the next beat still reports the hold. Catches a
# stale generation from the coordinator lifting the halt the host holds, or hiding it from the next heartbeat.
def test_a_reply_generation_below_the_held_one_leaves_the_hold_reported() raises:
    var rig = Rig.new(test_tmpdir(), "local_halt_stale")
    rig.install([recorded("x", "1.0")])
    rig.world.halts.halt(service("x"), _held(15, Optional[UInt64](START_UNIX - 600)))
    rig.world.link.answer(_with_halt(("x", UInt64(3))))
    var heartbeater = rig.heartbeater()
    _beat(heartbeater)
    _beat(heartbeater)
    var expected: List[HeardCall] = [HeardCall("x", Optional[UInt64](), 3)]
    assert_true(_heard(rig, expected))
    assert_equal(_reported(rig, 1, "x").value().generation, 15)


# Proves a reply's halt generation above the held one lifts the hold and the next beat reports none. Catches a lifted halt
# still reported as held.
def test_a_reply_generation_above_the_held_one_lifts_the_reported_hold() raises:
    var rig = Rig.new(test_tmpdir(), "local_halt_lifted")
    rig.install([recorded("x", "1.0")])
    rig.world.halts.halt(service("x"), _held(15, Optional[UInt64](START_UNIX - 600)))
    rig.world.link.answer(_with_halt(("x", UInt64(16))))
    var heartbeater = rig.heartbeater()
    _beat(heartbeater)
    assert_true(Bool(_reported(rig, 0, "x")))
    _beat(heartbeater)
    var expected: List[HeardCall] = [HeardCall("x", Optional[UInt64](), 16)]
    assert_true(_heard(rig, expected))
    assert_false(_reported(rig, 1, "x"))


# Proves a hold written after the clock's now is reported as 0 seconds old. Catches an age that wraps when the write is stamped
# in the future.
def test_a_hold_written_in_the_future_is_zero_seconds_old() raises:
    var rig = Rig.new(test_tmpdir(), "local_halt_future")
    rig.install([recorded("x", "1.0")])
    rig.world.halts.halt(service("x"), _held(2, Optional[UInt64](START_UNIX + 90)))
    var _hb2_rig = rig.heartbeater()
    _beat(_hb2_rig)
    assert_equal(_reported(rig, 0, "x").value().age_secs.value(), 0)


# Proves a hold whose write time is unknown is reported with no age. Catches an unknown write time reported as age 0 or as the
# whole clock.
def test_a_hold_with_no_write_time_reports_no_age() raises:
    var rig = Rig.new(test_tmpdir(), "local_halt_unwritten")
    rig.install([recorded("x", "1.0")])
    rig.world.halts.halt(service("x"), _held(2, Optional[UInt64]()))
    var _hb3_rig = rig.heartbeater()
    _beat(_hb3_rig)
    var halt = _reported(rig, 0, "x").value().copy()
    assert_false(halt.age_secs)
    assert_equal(halt.generation, 2)


# Proves a service whose record says its `verify` is deferring is reported with the run, the count, the last reason and
# detail and the time of the first deferral, by the heartbeat's own clock, and a service beside it with none. Catches what a
# host waits for left out of the facts, dated from the wrong clock, or reported for every service once one defers.
def test_a_deferring_verify_is_reported_with_since_when() raises:
    var rig = Rig.new(test_tmpdir(), "deferring_reported")
    var waiting = recorded("tierstore", "0.3.211")
    waiting.updating = Optional[Version](version("0.3.212"))
    waiting.deferring = Optional[RecordedDeferrals](
        RecordedDeferrals(
            3,
            2,
            Optional[Reason](reason("provider_busy")),
            Optional[String]("read of /Volumes/build: Operation not permitted"),
            Optional[UInt64](240),
        )
    )
    rig.install([waiting^, recorded("web", "1.0")])
    var _hb4_rig = rig.heartbeater()
    _beat(_hb4_rig)
    var expected = VerifyDeferrals(
        3,
        2,
        Optional[Reason](reason("provider_busy")),
        Optional[String]("read of /Volumes/build: Operation not permitted"),
        Optional[UInt64](START_UNIX - 240),
    )
    var found = _facts_of(rig, "tierstore")
    assert_true(found.deferring.value() == expected)
    assert_false(_facts_of(rig, "web").deferring)


def _facts_of(rig: Rig, name: String) raises -> ServiceFacts:
    var wanted = service(name)
    for facts in rig.world.link.beats()[0].services:
        if facts.name == wanted:
            return facts.copy()
    raise Error("the service is listed")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
