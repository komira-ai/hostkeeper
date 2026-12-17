# =============================================================================
# test_manifest_readiness.mojo -- `Manifest.readiness`: its bounds, its dependence
# on a health URL, and the policy read from it.
# =============================================================================
#
# The port of crates/hostkeeper-release/tests/manifest/readiness.rs.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.release import Manifest, Readiness
from hostkeeper_release import (
    ManifestError,
    ReadinessPolicy,
    check_manifest,
    readiness_of,
)
from hostkeeper_testkit import LINUX, placed_manifest, web


def _with(after: UInt64, max: Optional[UInt32]) -> Manifest:
    var m = placed_manifest()
    m.readiness = Optional[Readiness](Readiness(after, max))
    return m^


def _refusal(m: Manifest) raises -> ManifestError:
    """The error `m` is refused with; raises when it is taken."""
    var caught = Optional[ManifestError]()
    var _a0 = web()
    var _a1 = LINUX()
    try:
        check_manifest(_a0, _a1, m)
    except e:
        caught = Optional[ManifestError](e)
    if not caught:
        raise Error("the manifest was taken")
    return caught.take()


def _assert_passes(m: Manifest, label: String = "") raises:
    try:
        check_manifest(web(), LINUX(), m)
    except e:
        raise Error(String("refused: ") + String(e) + " " + label)


# Proves a manifest without readiness passes and has no restart policy.
# Catches a missing readiness refused, or a policy invented for a manifest without one.
def test_a_manifest_without_readiness_passes_and_asks_no_restart() raises:
    var m = placed_manifest()
    _assert_passes(m)
    assert_false(Bool(readiness_of(m)))


# Proves restart_after_secs takes 60 and 3600 and refuses 0, 59 and 3601 with the value
# in the message.
# Catches either end of the range off by one, or the value missing from the message.
def test_restart_after_secs_takes_60_to_3600_and_refuses_the_values_beside_them() raises:
    var oks: List[UInt64] = [60, 3600]
    for i in range(len(oks)):
        _assert_passes(_with(oks[i], Optional[UInt32]()), String(oks[i]))
    var bads: List[UInt64] = [0, 59, 3601]
    for i in range(len(bads)):
        var bad = bads[i]
        var e = _refusal(_with(bad, Optional[UInt32]()))
        assert_equal(e.kind, ManifestError.READINESS_RESTART_AFTER, msg=String(bad))
        assert_equal(
            String(e),
            String("readiness.restart_after_secs is ") + String(bad) + ", not 60 to 3600",
            msg=String(bad),
        )


# Proves max_restarts_per_hour takes 1 and 12 and refuses 0 and 13 with the value in
# the message.
# Catches either end of the range off by one, or the value missing from the message.
def test_max_restarts_per_hour_takes_1_to_12_and_refuses_the_values_beside_them() raises:
    var oks: List[UInt32] = [1, 12]
    for i in range(len(oks)):
        _assert_passes(_with(300, Optional[UInt32](oks[i])), String(oks[i]))
    var bads: List[UInt32] = [0, 13]
    for i in range(len(bads)):
        var bad = bads[i]
        var e = _refusal(_with(300, Optional[UInt32](bad)))
        assert_equal(e.kind, ManifestError.READINESS_MAX_RESTARTS, msg=String(bad))
        assert_equal(
            String(e),
            String("readiness.max_restarts_per_hour is ") + String(bad) + ", not 1 to 12",
            msg=String(bad),
        )


# Proves a readiness without a health_url is refused before its bounds are read, so a
# restart_after_secs of 1 reports the missing URL, not the bound.
# Catches a restart decided by a URL that is not there, or the bounds judged first.
def test_readiness_without_a_health_url_is_refused() raises:
    var m = _with(300, Optional[UInt32]())
    m.health_url = Optional[String]()
    var e = _refusal(m)
    assert_equal(e.kind, ManifestError.READINESS_WITHOUT_HEALTH_URL)
    assert_equal(String(e), "readiness needs a health_url; the restart is decided by it")
    m.readiness = Optional[Readiness](Readiness(1, Optional[UInt32]()))
    var again = _refusal(m)
    assert_equal(again.kind, ManifestError.READINESS_WITHOUT_HEALTH_URL)
    assert_equal(String(again), "readiness needs a health_url; the restart is decided by it")


# Proves the policy takes 3 restarts an hour when the manifest gives none, and the given
# number otherwise.
# Catches a wrong default, or a given number ignored.
def test_the_policy_applies_the_default_of_3_restarts_an_hour() raises:
    var by_default = readiness_of(_with(300, Optional[UInt32]()))
    assert_true(Bool(by_default))
    assert_true(by_default.value() == ReadinessPolicy(300, 3))
    var given = readiness_of(_with(60, Optional[UInt32](12)))
    assert_true(Bool(given))
    assert_true(given.value() == ReadinessPolicy(60, 12))


# Proves a zero bound that a manifest check would refuse gives no policy.
# Catches a caller restarting on a zero interval or a zero budget.
def test_a_zero_bound_gives_no_policy() raises:
    assert_false(Bool(readiness_of(_with(0, Optional[UInt32]()))))
    assert_false(Bool(readiness_of(_with(300, Optional[UInt32](0)))))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
