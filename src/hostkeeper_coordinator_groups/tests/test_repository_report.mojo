# =============================================================================
# test_repository_report.mojo -- what a daemon's report of the repositories is judged by, and what is kept of a bad one.
# =============================================================================
#
# Ports of crates/hostkeeper-coordinator/src/repository_push_tests.rs: a_report_is_read_within_its_rules_and_its_reason_is_cut_at_a_boundary
# and a_bad_report_is_dropped_and_the_one_before_is_kept. The others of that file are test_repository_push.mojo's and
# test_repository_needed.mojo's.
#
# Differences: the count of dropped facts is read from `extras_dropped("repositories")` of the fleet's core where the Rust reads
# it from `status`, which is step H11's.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.agent import RepositoriesReport

from hostkeeper_coordinator_groups.repository_report import MAX_REASON, Refused, Report, report_of
from hostkeeper_coordinator_groups.testing_repositories import (
    beats_saying,
    digest_of,
    hex,
    put,
    refusal,
    refusing,
    report,
    rig_on,
    seeded_fake,
    set_for,
)

from hostkeeper_coordinator_fleet.testing_releases import komira


def _reason(text: String) -> Optional[String]:
    var read = report_of(refusing(refusal(hex("b"), text)))
    if read and read.value().refused:
        return Optional[String](read.value().refused.value().reason.copy())
    return Optional[String]()


# Proves: a daemon's report is read when its digest is empty with generation 0 or 64 lower-case hex with a generation, its refusal
# when it has a 64-hex digest and a reason of 1 to 256 bytes, a longer reason cut at a character boundary (a two-byte character on
# the limit is dropped whole) and no more; each other report is none: a digest with generation 0, a generation without a digest, an
# upper-case or short digest, a refusal with no reason or a bad digest.
# Catches: a report that breaks a rule kept, or a good one dropped, or a reason that is cut in the middle of a character (which
# would not be text).
def test_a_report_is_read_within_its_rules_and_its_reason_is_cut_at_a_boundary() raises:
    var empty = report_of(report(0, ""))
    assert_true(empty and empty.value() == Report())
    var good = report_of(report(4, hex("a"))).value().copy()
    assert_equal(good.generation, 4)
    assert_equal(good.digest, hex("a"))
    var bad = List[RepositoriesReport]()
    bad.append(report(0, hex("a")))
    bad.append(report(3, ""))
    bad.append(report(1, "A" * 64))
    bad.append(report(1, "a" * 63))
    bad.append(report(1, "a" * 65))
    for i in range(len(bad)):
        assert_false(Bool(report_of(bad[i])))

    var kept = report_of(refusing(refusal(hex("b"), "the key is absent"))).value().copy()
    assert_true(kept.refused.value() == Refused(hex("b"), "the key is absent"))
    assert_false(Bool(report_of(refusing(refusal(hex("b"), "")))))
    assert_false(Bool(report_of(refusing(refusal("abc", "why")))))
    assert_false(Bool(report_of(refusing(refusal("B" * 64, "why")))))
    var exact = "x" * MAX_REASON
    assert_equal(_reason(exact).value(), exact)
    assert_equal(_reason(exact + "y").value(), exact)
    # 255 bytes, then a two-byte character that crosses the limit.
    var straddling = "x" * (MAX_REASON - 1) + chr(0xE9)
    assert_equal(_reason(straddling).value(), "x" * (MAX_REASON - 1))
    var fits = "x" * (MAX_REASON - 2) + chr(0xE9)
    assert_equal(_reason(fits).value(), fits)


# Proves: a report that breaks a rule is dropped, counted as the dropped fact `repositories`, and the one read before is kept, so a
# set already in force is not sent again.
# Catches: a bad report that resets what the coordinator knows of the host.
def test_a_bad_report_is_dropped_and_the_one_before_is_kept() raises:
    var rig = rig_on(seeded_fake())
    _ = put(rig, komira(1))
    var first = digest_of(komira(1))
    beats_saying(rig, Optional[RepositoriesReport](report(1, first)))
    assert_false(Bool(set_for(rig, "d1")))
    beats_saying(rig, Optional[RepositoriesReport](report(0, first)))
    assert_false(Bool(set_for(rig, "d1")), "the good report stands")
    assert_equal(rig.c.core.extras_dropped("repositories"), 1)


# Proves: a bad report from a host that never reported leaves it holding no set (the default report), so the set is sent.
# Catches: a host whose first report is bad that is sent nothing for ever.
def test_a_bad_first_report_leaves_the_host_holding_no_set() raises:
    var rig = rig_on(seeded_fake())
    _ = put(rig, komira(1))
    beats_saying(rig, Optional[RepositoriesReport](report(0, hex("a"))))
    assert_true(Bool(set_for(rig, "d1")))
    assert_equal(rig.c.core.extras_dropped("repositories"), 1)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
