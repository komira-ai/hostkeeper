# =============================================================================
# test_host_cert.mojo -- what a heartbeat says of the host's certificate and clock (host_cert.mojo, `FleetState.note_cert`).
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/host_cert_state_tests.rs, at the state the coordinator keeps: the Rust tests read
# it through `Hosts.Get` and `Hosts.List`, which are the listener's (H11), so each test here reads the host's
# `HostCert` from the fleet's state after the heartbeats.
#
#   - get_and_list_answer_the_certificate_of_the_last_heartbeat: a_cert_end_and_a_renewal_error_are_kept_per_host_from_the_last_beat.
#   - a_heartbeat_counts_as_skewed_only_past_the_bound_either_way: the same name.
#   - the_skew_bound_is_the_one_the_coordinator_is_given: a_bound_given_to_the_coordinator_is_the_one_the_count_uses.
#   - not ported: the call that answers them (`get_host`, `list_hosts`, H11's) and the test of the `--clock-skew-secs` flag,
#     the_clock_skew_flag_defaults_to_two_minutes_and_takes_a_value (a flag of the listener's binary); the bound is given to the
#     coordinator by `Core.with_skew_after` here.
# New: the_gap_to_the_wall_clock_is_read_either_way (`is_skewed`) and the trusted root's words (`attention`).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.agent import TrustedRootReason
from hostkeeper_wire import Heartbeat

from hostkeeper_coordinator_fleet.host_cert import CLOCK_SKEW_AFTER, TrustedRootSaid, is_skewed
from hostkeeper_coordinator_fleet.testing import (
    DB,
    UNIX,
    WEB,
    Rig,
    ask,
    beat_of,
    new_daemon,
    runs,
    web_rig,
)

from hostkeeper_wire import ServiceBeat


def _beat(sent: Optional[UInt64]) raises -> Heartbeat:
    """A heartbeat of a daemon running `web` and `db` 1.0 that says the time `sent`."""
    var services = List[ServiceBeat]()
    services.append(runs(String(WEB), "1.0"))
    services.append(runs(String(DB), "1.0"))
    var out = beat_of(new_daemon(), services^)
    out.sent_unix = sent.copy()
    return out^


def _skewed(rig: Rig, host: String) -> UInt64:
    """How many heartbeats of `host` were counted skewed."""
    var held = rig.core.fleet_state().certs.get(host)
    if not held:
        return 9999
    return held.value().skewed_beats


def _at(rig: Rig, offset: Int) -> UInt64:
    """The wall clock now, `offset` seconds on."""
    return UInt64(Int(rig.wall()) + offset)


# Proves: the certificate end and the renewal error of a host are those of its last heartbeat, per host: one host's do not
# show on another, a heartbeat that does not say them clears them, and a host that has not beaten has none.
# Catches: a certificate end or renewal error not stored, stored from another host, or kept past a heartbeat that no longer says
# it.
def test_a_cert_end_and_a_renewal_error_are_kept_per_host_from_the_last_beat() raises:
    """A host's certificate end and renewal error are those of its last heartbeat."""
    var rig = web_rig()
    var failing = _beat(Optional[UInt64](rig.wall()))
    failing.cert_not_after_unix = Optional[UInt64](UNIX + 3_600)
    failing.last_renew_error = Optional[String]("renewal refused: host_excluded")
    _ = ask(rig, "d1", "daemon", failing^)
    var fine = _beat(Optional[UInt64](rig.wall()))
    fine.cert_not_after_unix = Optional[UInt64](UNIX + 604_800)
    _ = ask(rig, "d2", "daemon", fine^)
    var state = rig.core.fleet_state()
    var d1 = state.certs.get(String("d1")).value().copy()
    assert_equal(d1.cert_not_after_unix.value(), UNIX + 3_600)
    assert_equal(d1.last_renew_error.value(), "renewal refused: host_excluded")
    var d2 = state.certs.get(String("d2")).value().copy()
    assert_equal(d2.cert_not_after_unix.value(), UNIX + 604_800)
    assert_false(Bool(d2.last_renew_error))
    assert_false(Bool(state.certs.get(String("d3"))))

    var renewed = _beat(Optional[UInt64](rig.wall()))
    renewed.cert_not_after_unix = Optional[UInt64](UNIX + 604_800)
    _ = ask(rig, "d1", "daemon", renewed^)
    var again = rig.core.fleet_state().certs.get(String("d1")).value().copy()
    assert_equal(again.cert_not_after_unix.value(), UNIX + 604_800)
    assert_false(Bool(again.last_renew_error))
    _ = ask(rig, "d1", "daemon", _beat(Optional[UInt64]()))
    var old = rig.core.fleet_state().certs.get(String("d1")).value().copy()
    assert_false(Bool(old.cert_not_after_unix))
    assert_false(Bool(old.sent_unix))


# Proves: a heartbeat counts as skewed only when its time is more than the bound from the wall clock, either way: offsets of 0,
# +120 and -120 do not count, +121 and -121 do, a heartbeat that says no time does not; the count moves with the wall clock
# and not the coordinator's own clock, and each host's count is its own.
# Catches: a skew counted at or inside the bound, not counted past it, counted one way only, counted for a heartbeat that says
# no time, or not kept from one heartbeat to the next.
def test_a_heartbeat_counts_as_skewed_only_past_the_bound_either_way() raises:
    """A heartbeat counts as skewed only past the bound, either way."""
    var rig = web_rig()
    assert_equal(CLOCK_SKEW_AFTER, 120)
    var offsets = List[Int]()
    offsets.append(0)
    offsets.append(120)
    offsets.append(-120)
    offsets.append(121)
    offsets.append(-121)
    var counts = List[UInt64]()
    counts.append(0)
    counts.append(0)
    counts.append(0)
    counts.append(1)
    counts.append(2)
    for i in range(len(offsets)):
        _ = ask(rig, "d1", "daemon", _beat(Optional[UInt64](_at(rig, offsets[i]))))
        assert_equal(_skewed(rig, "d1"), counts[i])
    _ = ask(rig, "d1", "daemon", _beat(Optional[UInt64]()))
    assert_equal(_skewed(rig, "d1"), 2)
    # The coordinator's clock moves on; a host whose clock moved with it is on time.
    rig.at(2_000 + 1_000)
    _ = ask(rig, "d1", "daemon", _beat(Optional[UInt64](_at(rig, 0))))
    assert_equal(_skewed(rig, "d1"), 2)
    # Another host's count is its own.
    _ = ask(rig, "d2", "daemon", _beat(Optional[UInt64](UNIX)))
    assert_equal(_skewed(rig, "d2"), 1)
    assert_equal(_skewed(rig, "d1"), 2)


# Proves: the bound the coordinator is given is the one the count uses: at 10 seconds, +10 is on time and +11 is skewed.
# Catches: a count that keeps the default bound whatever the coordinator is given.
def test_a_bound_given_to_the_coordinator_is_the_one_the_count_uses() raises:
    """The bound the coordinator is given is the one the count uses."""
    var rig = web_rig()
    rig.with_skew(10)
    rig.at(2_000)
    _ = ask(rig, "d1", "daemon", _beat(Optional[UInt64](_at(rig, 10))))
    assert_equal(_skewed(rig, "d1"), 0)
    _ = ask(rig, "d1", "daemon", _beat(Optional[UInt64](_at(rig, 11))))
    assert_equal(_skewed(rig, "d1"), 1)


# Proves: `is_skewed` reads the gap either way against the bound and a heartbeat with no time as on time.
# Catches: an unsigned subtraction that wraps for a host whose clock is behind.
def test_the_gap_to_the_wall_clock_is_read_either_way() raises:
    """The gap to the wall clock is read either way."""
    assert_false(is_skewed(Optional[UInt64](), 100, 10))
    assert_false(is_skewed(Optional[UInt64](110), 100, 10))
    assert_true(is_skewed(Optional[UInt64](111), 100, 10))
    assert_false(is_skewed(Optional[UInt64](90), 100, 10))
    assert_true(is_skewed(Optional[UInt64](89), 100, 10))


# Proves: the trusted root's reason is worded only for the reasons that need attention, and a heartbeat that says nothing is
# read as none.
# Catches: a stale, missing or unparseable root worded as fine, and an unknown one worded as a fault.
def test_a_trusted_root_needs_attention_for_three_reasons_only() raises:
    """A trusted root needs attention for three reasons only."""
    assert_equal(
        TrustedRootSaid(Optional[UInt64](5), TrustedRootReason(TrustedRootReason.TRUSTED_ROOT_REASON_STALE)).attention().value(),
        "stale",
    )
    assert_equal(
        TrustedRootSaid(Optional[UInt64](), TrustedRootReason(TrustedRootReason.TRUSTED_ROOT_REASON_MISSING)).attention().value(),
        "missing",
    )
    assert_equal(
        TrustedRootSaid(Optional[UInt64](), TrustedRootReason(TrustedRootReason.TRUSTED_ROOT_REASON_UNPARSEABLE)).attention().value(),
        "unparseable",
    )
    assert_false(Bool(TrustedRootSaid(Optional[UInt64](), TrustedRootReason(TrustedRootReason.TRUSTED_ROOT_REASON_NONE)).attention()))
    assert_false(Bool(TrustedRootSaid().attention()))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
