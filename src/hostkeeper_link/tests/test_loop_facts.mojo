# =============================================================================
# test_loop_facts.mojo -- what the heartbeat of the loop says of the host.
# =============================================================================
#
# The port of the facts, size and renewal tests of crates/hostkeeper-link/tests/heartbeat/facts.rs and size.rs that the loop
# answers for: step records that name a service twice, the enrollment loop's word on the certificate, a health detail that is a
# token, and a heartbeat over the service limit.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from runtime_paths import test_tmpdir

from hostkeeper_wire.wire import MAX_RENEW_ERROR

from hostkeeper_link.beat import Renewal
from hostkeeper_link.fakes_dispatch import Rig, START_UNIX
from hostkeeper_link.fakes_ports import Observation, recorded, service
from hostkeeper_link.ports import BeatOutcome, LinkError, Oversize, RecordedService
from hostkeeper_link.words import Health, Liveness


# Proves step records that name one service twice send nothing and say which name. Catches a heartbeat with two entries of one
# service, which the coordinator refuses.
def test_step_records_that_name_a_service_twice_send_nothing() raises:
    var rig = Rig.new(test_tmpdir(), "facts_twice")
    rig.install([recorded("x", "1.0"), recorded("x", "2.0")])
    var heartbeater = rig.heartbeater()
    assert_true(heartbeater.beat_once() == BeatOutcome.no_facts())
    assert_equal(len(rig.world.link.calls()), 0)
    assert_equal(
        "|".join(rig.world.log.lines()),
        "error: no heartbeat: the installed services cannot be read: the step records name x twice",
    )


# Proves a heartbeat over the service limit is refused, logged and not sent, and one at the limit is sent. Catches a list cut to
# fit or a beat sent past the limit.
def test_a_heartbeat_over_the_service_limit_is_refused_logged_and_not_sent() raises:
    var rig = Rig.new(test_tmpdir(), "facts_services")
    var names = List[String]()
    for n in range(17):
        names.append("s" + String(n))
    var all = List[RecordedService]()
    for i in range(17):
        all.append(recorded(names[i], "1.0"))
    rig.install(all^)
    var heartbeater = rig.heartbeater()
    assert_true(heartbeater.beat_once() == BeatOutcome.not_sent(LinkError.too_large(Oversize.services(17))))
    assert_equal(len(rig.world.link.calls()), 0)
    assert_equal(
        "|".join(rig.world.log.lines()), "error: the heartbeat is not sent: it lists 17 services, more than 16"
    )
    var sixteen = List[RecordedService]()
    for i in range(16):
        sixteen.append(recorded(names[i], "1.0"))
    rig.world.records.set(sixteen^)
    assert_true(heartbeater.beat_once() == BeatOutcome.sent())
    assert_equal(len(rig.world.link.beats()[0].services), 16)


# Proves each beat says the certificate end and error the enrollment loop holds then, an error cut to the wire's bound at a
# character boundary and an empty one as none. Catches an error sent past the bound, split inside a character, or sent empty.
def test_a_heartbeat_says_the_enrollment_loops_word_on_the_certificate() raises:
    var rig = Rig.new(test_tmpdir(), "facts_renewal")
    rig.install(List[RecordedService]())
    var heartbeater = rig.heartbeater()
    assert_true(heartbeater.beat_once() == BeatOutcome.sent())
    var long = String("a") + String(chr(0xE9)) * 200
    rig.world.renewal.set(Renewal(Optional[UInt64](1_235_000_000), Optional[String](long^)))
    assert_true(heartbeater.beat_once() == BeatOutcome.sent())
    rig.world.renewal.set(Renewal(Optional[UInt64](1_235_000_000), Optional[String](String())))
    assert_true(heartbeater.beat_once() == BeatOutcome.sent())
    var beats = rig.world.link.beats()
    assert_equal(beats[0].sent_unix, START_UNIX)
    assert_true(beats[0].renewal == Renewal())
    var clipped = String("a") + String(chr(0xE9)) * 127
    assert_equal(clipped.byte_length(), MAX_RENEW_ERROR - 1)
    assert_true(beats[1].renewal == Renewal(Optional[UInt64](1_235_000_000), Optional[String](clipped^)))
    assert_true(beats[2].renewal == Renewal(Optional[UInt64](1_235_000_000), None))


# Proves a health detail that is a token of the grammar is sent as the service's health reason, and one that is not is not.
# Catches a detail sent as a reason whatever it says.
def test_a_health_detail_that_is_a_token_is_the_health_reason() raises:
    var rig = Rig.new(test_tmpdir(), "facts_health_reason")
    rig.install([recorded("x", "1.0"), recorded("y", "1.0")])
    rig.world.observer.set(
        service("x"), Observation(Liveness.RUNNING, Health.UNHEALTHY, None, Optional[String]("probe_failed"))
    )
    rig.world.observer.set(
        service("y"), Observation(Liveness.RUNNING, Health.UNHEALTHY, None, Optional[String]("Not A Token!"))
    )
    var heartbeater = rig.heartbeater()
    assert_true(heartbeater.beat_once() == BeatOutcome.sent())
    var services = rig.world.link.beats()[0].services.copy()
    assert_equal(services[0].health_reason.value(), "probe_failed")
    assert_false(Bool(services[1].health_reason))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
