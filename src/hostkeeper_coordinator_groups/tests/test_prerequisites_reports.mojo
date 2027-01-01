# =============================================================================
# test_prerequisites_reports.mojo -- what a daemon reports of the host prerequisites and the set a heartbeat's answer carries.
# =============================================================================
#
# Ports `the_last_report_of_a_daemon_that_announces_the_feature_is_kept`, `a_report_of_a_daemon_that_did_not_announce_the_feature_is_ignored`,
# `a_report_that_breaks_a_rule_is_dropped_counted_and_the_last_one_kept`, `the_texts_of_a_report_are_cut_on_a_character_boundary`,
# `a_report_that_keeps_the_rules_is_kept_as_it_is_and_an_unknown_status_with_it`, `a_forgotten_host_has_no_report`,
# `a_host_of_a_listed_group_is_sent_its_groups_set`, `nothing_is_sent_without_the_feature_on_both_sides_and_a_file`,
# `a_host_of_an_unlisted_group_or_of_none_is_sent_the_empty_set`, `a_set_is_sent_until_the_host_reports_it_held_or_refused`,
# `a_changed_file_is_sent_at_the_next_heartbeat` and `a_host_whose_record_cannot_be_read_is_sent_nothing_for_that_heartbeat` of
# crates/hostkeeper-coordinator/src/prerequisites_tests.rs, and `prerequisites_v1_is_acted_on`, a function of that file which
# http_tests/features.rs calls and which is no #[test] of its own. Not ported: `the_feature_is_advertised`
# is asserted of the fleet's feature list (tests/test_features.mojo of the fleet package) and here by the sending itself;
# `a_retired_host_has_no_report` needs the retirement of a host and its final report, which are the operator's and the
# enrollment's later rows (H10, H11). The dropped-fact log line is not read (the logger has no capture here); the count is.
# Differences: a daemon's report is compared field by field (`same_report`).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.agent import HeartbeatRequest, PrerequisiteState, PrerequisiteStatus, PrerequisitesRefusal, PrerequisitesReport
from hostkeeper_wire import HostId
from hostkeeper_wire.prerequisites import digest as wire_digest

from hostkeeper_coordinator_fleet.testing import who

from hostkeeper_coordinator_groups.prerequisites import (
    FEATURE,
    HostPrerequisites,
    Reload,
    Set,
    hear_prerequisites,
    kept,
    prerequisites_for,
)
from hostkeeper_coordinator_groups.testing_host_groups import World
from hostkeeper_coordinator_groups.testing_prerequisites import (
    EMPTY_DIGEST,
    XCODE,
    Scratch,
    announcing,
    group,
    holding,
    listed,
    names,
    refusing,
    said,
    same_report,
    state,
    with_states,
)

comptime _PRESENT = PrerequisiteStatus.PREREQUISITE_STATUS_PRESENT
comptime _FAILED = PrerequisiteStatus.PREREQUISITE_STATUS_FAILED


def _a() -> String:
    return String("a") * 64


def _b() -> String:
    return String("b") * 64


def _none() -> Optional[PrerequisitesReport]:
    return Optional[PrerequisitesReport]()


def _some(var report: PrerequisitesReport) -> Optional[PrerequisitesReport]:
    return Optional[PrerequisitesReport](report^)


def _hear(mut world: World, mut held: HostPrerequisites, host: String, role: String, report: Optional[PrerequisitesReport]) raises:
    hear_prerequisites(world.rig.c, held, who(host, role), announcing(report))


def _sent(
    mut world: World, held: HostPrerequisites, host: String, role: String, request: HeartbeatRequest
) raises -> Optional[Set]:
    var proto = prerequisites_for(world.rig.c, world.seams, held, world.enrolled, who(host, role), request)
    if not proto:
        return Optional[Set]()
    var set = Set(proto.value().names.copy())
    if set.digest != proto.value().digest:
        raise Error("the digest sent is not the digest of the names")
    return Optional[Set](set^)


def _held_of(text: String, mut dir: Scratch) raises -> HostPrerequisites:
    return HostPrerequisites.from_file(dir.write("host-prerequisites.toml", text))


# Proves: the report of a daemon that announces the feature is kept as it says, the last one replacing the one before; a heartbeat of
# such a daemon that carries none counts as the empty report; and the report is the host's own: another host has none.
# Catches: a report lost, one that does not replace the older, and a daemon that announced the feature and never reported held as one
# that sent nothing.
def test_the_last_report_of_a_daemon_that_announces_the_feature_is_kept() raises:
    var world = World()
    var held = HostPrerequisites()
    var failed = state(XCODE, _FAILED)
    failed.reason = "softwareupdate --list exited 1"
    failed.failures = 2
    failed.next_try_unix = 1_800_000_000
    failed.seen_unix = 1_799_999_000
    var states = List[PrerequisiteState]()
    states.append(failed^)
    var report = PrerequisitesReport(
        _a(), Optional[PrerequisitesRefusal](PrerequisitesRefusal(_b(), "prerequisite 2 is prerequisite 1 again")), states^
    )
    _hear(world, held, "d1", "daemon", _some(report.copy()))
    assert_true(same_report(held.report_of(HostId.parse("d1")).value(), report))
    _hear(world, held, "d1", "daemon", _some(holding(String("c") * 64)))
    assert_true(same_report(held.report_of(HostId.parse("d1")).value(), holding(String("c") * 64)))
    _hear(world, held, "d1", "daemon", _none())
    assert_true(same_report(held.report_of(HostId.parse("d1")).value(), holding("")))
    assert_false(Bool(held.report_of(HostId.parse("d2"))))
    assert_equal(held.host_count(), 1)
    assert_equal(world.rig.c.core.extras_dropped("prerequisites"), 0)


# Proves: a daemon that does not announce the feature has its report ignored, however it is written, and a host that never announced
# it has none kept.
# Catches: a report of an older daemon or of a different protocol kept and used to hold a set back.
def test_a_report_of_a_daemon_that_did_not_announce_the_feature_is_ignored() raises:
    var world = World()
    var held = HostPrerequisites()
    hear_prerequisites(world.rig.c, held, who("d1", "daemon"), said(names("heartbeat-v2"), _some(holding(_a()))))
    hear_prerequisites(world.rig.c, held, who("d1", "daemon"), said(List[String](), _some(holding(_a()))))
    assert_false(Bool(held.report_of(HostId.parse("d1"))))
    assert_equal(world.rig.c.core.extras_dropped("prerequisites"), 0)


# Proves: a report that breaks a rule is dropped, counted under `prerequisites` and logged as a dropped fact, and the report read
# before is kept: a digest that is not 64 lower-case hex characters (short, upper case), a refusal whose digest is no digest, a
# refusal with no reason, 17 states, a state whose name is not a prerequisite name, an empty name and a name twice; a valid report
# after them is kept again.
# Catches: a malformed report that replaces a good one, so that a host is sent a set it holds again and again, or one that is not
# counted.
def test_a_report_that_breaks_a_rule_is_dropped_counted_and_the_last_one_kept() raises:
    var world = World()
    var held = HostPrerequisites()
    var good = holding(_a())
    _hear(world, held, "d1", "daemon", _some(good.copy()))
    var seventeen = List[PrerequisiteState]()
    var sixteen = List[PrerequisiteState]()
    for n in range(17):
        seventeen.append(state("p" + String(n), _PRESENT))
        if n < 16:
            sixteen.append(state("p" + String(n), _PRESENT))
    var twice = List[PrerequisiteState]()
    twice.append(state(XCODE, _PRESENT))
    twice.append(state("other", _PRESENT))
    twice.append(state(XCODE, _PRESENT))
    var upper = List[PrerequisiteState]()
    upper.append(state("Xcode", _PRESENT))
    var empty_name = List[PrerequisiteState]()
    empty_name.append(state("", _PRESENT))
    var bad = List[PrerequisitesReport]()
    bad.append(holding("abc"))
    bad.append(holding(String("A") * 64))
    bad.append(refusing(_a(), "short", "a reason"))
    bad.append(refusing(_a(), _b(), ""))
    bad.append(with_states(_a(), seventeen))
    bad.append(with_states(_a(), upper))
    bad.append(with_states(_a(), empty_name))
    bad.append(with_states(_a(), twice))
    for n in range(len(bad)):
        _hear(world, held, "d1", "daemon", _some(bad[n].copy()))
        assert_true(same_report(held.report_of(HostId.parse("d1")).value(), good))
        assert_equal(world.rig.c.core.extras_dropped("prerequisites"), UInt64(n + 1))
    var full = with_states(_a(), sixteen)
    _hear(world, held, "d1", "daemon", _some(full.copy()))
    assert_true(same_report(held.report_of(HostId.parse("d1")).value(), full))


# Proves: the version of a state is cut to 64 bytes and its reason and a refusal's reason to 256 bytes, each at a character boundary
# (a two-byte character that would straddle the cut is dropped whole), and shorter texts and exact-length ones are kept whole.
# Catches: a reader that keeps a long text a daemon wrote, and a cut that splits a character.
def test_the_texts_of_a_report_are_cut_on_a_character_boundary() raises:
    var long_reason = String("x") * 255 + "\u00e9\u00e9"
    var long_version = String("9") * 63 + "\u00e9\u00e9"
    var cut = state(XCODE, _PRESENT)
    cut.version = long_version
    cut.reason = long_reason
    cut.failures = 4
    cut.next_try_unix = 77
    cut.seen_unix = 55
    var states = List[PrerequisiteState]()
    states.append(cut^)
    var said_report = PrerequisitesReport(
        _a(), Optional[PrerequisitesRefusal](PrerequisitesRefusal(_b(), long_reason.copy())), states^
    )
    var report = kept(said_report).value().copy()
    assert_equal(report.refused.value().reason, String("x") * 255)
    assert_equal(report.states[0].version, String("9") * 63)
    assert_equal(report.states[0].reason, String("x") * 255)
    assert_equal(report.states[0].failures, 4)
    assert_equal(report.states[0].next_try_unix, 77)
    assert_equal(report.states[0].seen_unix, 55)

    var exact = state(XCODE, _FAILED)
    exact.version = String("v") * 64
    exact.reason = String("y") * 256
    var exact_states = List[PrerequisiteState]()
    exact_states.append(exact^)
    said_report.states = exact_states^
    var whole = kept(said_report).value().copy()
    assert_equal(whole.states[0].version, String("v") * 64)
    assert_equal(whole.states[0].reason, String("y") * 256)


# Proves: a status value this release does not know is kept as it came, and so is the one it knows; a report is kept as it is
# written when it keeps every rule: the empty report, a digest of 64 lower-case hex characters, a refusal with a digest and a reason,
# and states of every status.
# Catches: unknown data refused (a newer daemon's report dropped), and a valid report changed on its way in.
def test_a_report_that_keeps_the_rules_is_kept_as_it_is_and_an_unknown_status_with_it() raises:
    var every = List[PrerequisiteState]()
    for n in range(7):
        every.append(state("p" + String(n), n))
    var newer = List[PrerequisiteState]()
    newer.append(state("newer", 4242))
    var reports = List[PrerequisitesReport]()
    reports.append(holding(""))
    reports.append(holding(String("0123456789abcdef") * 4))
    reports.append(
        PrerequisitesReport(
            _a(),
            Optional[PrerequisitesRefusal](PrerequisitesRefusal(_b(), "prerequisite 1 is not a prerequisite name")),
            every^,
        )
    )
    reports.append(with_states("", newer))
    for i in range(len(reports)):
        var found = kept(reports[i])
        assert_true(Bool(found))
        assert_true(same_report(found.value(), reports[i]))


# Proves: a host's report is forgotten when the host is, and a report of another host is not.
# Catches: the reports of retired hosts kept for as long as the coordinator runs.
def test_a_forgotten_host_has_no_report() raises:
    var world = World()
    var held = HostPrerequisites()
    _hear(world, held, "d1", "daemon", _none())
    _hear(world, held, "d2", "daemon", _none())
    held.forget(HostId.parse("d1"))
    assert_false(Bool(held.report_of(HostId.parse("d1"))))
    assert_true(Bool(held.report_of(HostId.parse("d2"))))


# Proves: a daemon that announces the feature, of a group the file lists, is sent that group's names and their digest, whole.
# Catches: a set that is not sent, or sent with the digest of another set.
def test_a_host_of_a_listed_group_is_sent_its_groups_set() raises:
    var world = World()
    var dir = Scratch()
    var held = _held_of(group("mac-build", names(XCODE)) + group("web", List[String]()), dir)
    var one = _sent(world, held, "d1", "mac-build", announcing(_none()))
    assert_true(one.value() == Set(names(XCODE)))
    assert_equal(one.value().digest, wire_digest(names(XCODE)))
    var web = _sent(world, held, "d2", "web", announcing(_none()))
    assert_equal(len(web.value().names), 0)
    dir.finish()


# Proves: nothing is sent to a daemon that does not announce the feature (the same daemon that does is sent the set), to any daemon
# when this coordinator does not advertise the feature, and to any daemon when no file was given.
# Catches: a field an older daemon refuses, a feature acted on without being offered, and a set sent by a coordinator no one gave a
# file.
def test_nothing_is_sent_without_the_feature_on_both_sides_and_a_file() raises:
    var world = World()
    var dir = Scratch()
    var held = _held_of(group("mac-build", names(XCODE)), dir)
    assert_true(Bool(_sent(world, held, "d1", "mac-build", announcing(_none()))))
    assert_false(Bool(_sent(world, held, "d1", "mac-build", said(names("heartbeat-v2"), _none()))))
    assert_false(Bool(_sent(world, held, "d1", "mac-build", said(List[String](), _none()))))
    world.rig.c.core.features = names("heartbeat-v2")
    assert_false(Bool(_sent(world, held, "d1", "mac-build", announcing(_none()))))
    var none = World()
    assert_false(Bool(_sent(none, HostPrerequisites(), "d1", "mac-build", announcing(_none()))))
    dir.finish()


# Proves: a host whose group the file does not list is sent the empty set, with the digest of no names, and so is a host approved in
# no group; a group listed with no names is sent the same.
# Catches: a group taken out of the file that keeps its set on its hosts, and a host in no group sent another group's set.
def test_a_host_of_an_unlisted_group_or_of_none_is_sent_the_empty_set() raises:
    var world = World()
    var dir = Scratch()
    var held = _held_of(group("mac-build", names(XCODE)) + group("web", List[String]()), dir)
    var unlisted = _sent(world, held, "d1", "storage", announcing(_none()))
    assert_equal(len(unlisted.value().names), 0)
    assert_equal(unlisted.value().digest, EMPTY_DIGEST)
    var none = _sent(world, held, "d1", "web", announcing(_none()))
    assert_equal(none.value().digest, EMPTY_DIGEST)
    world.enrolled.enroll("s1", "ungrouped", "")
    var ungrouped = _sent(world, held, "s1", "mac-build", announcing(_none()))
    assert_equal(len(ungrouped.value().names), 0)
    assert_equal(ungrouped.value().digest, EMPTY_DIGEST)
    dir.finish()


# Proves: once a host's report holds the set's digest it is sent nothing; a report that holds another digest, the empty one, or a
# refusal of another set is sent the set again; a report that refused this set is sent nothing, and so is one that holds it while it
# also refused another.
# Catches: a set sent at every heartbeat, one never sent to a host that holds another, and a refused set sent again and again.
def test_a_set_is_sent_until_the_host_reports_it_held_or_refused() raises:
    var world = World()
    var dir = Scratch()
    var held = _held_of(group("mac-build", names(XCODE)), dir)
    var set = wire_digest(names(XCODE))
    var reports = List[PrerequisitesReport]()
    var resent = List[Bool]()
    reports.append(holding(""))
    resent.append(True)
    reports.append(holding(_a()))
    resent.append(True)
    reports.append(holding(set))
    resent.append(False)
    reports.append(refusing("", _a(), "prerequisite 1 breaks a rule"))
    resent.append(True)
    reports.append(refusing("", set, "prerequisite 1 breaks a rule"))
    resent.append(False)
    reports.append(refusing(set, _a(), "prerequisite 1 breaks a rule"))
    resent.append(False)
    for n in range(len(reports)):
        _hear(world, held, "d1", "mac-build", _some(reports[n].copy()))
        var answer = _sent(world, held, "d1", "mac-build", announcing(_none()))
        assert_equal(Bool(answer), resent[n])
    dir.finish()


# Proves: after a reload that changes a group's set, a host that reported the old set is sent the new one at its next heartbeat, and
# nothing again once it reports the new digest; a group taken out of the file is sent the empty set.
# Catches: a change of the file that no host hears of until the coordinator restarts.
def test_a_changed_file_is_sent_at_the_next_heartbeat() raises:
    var world = World()
    var dir = Scratch()
    var held = _held_of(group("mac-build", List[String]()), dir)
    _hear(world, held, "d1", "mac-build", _some(holding(EMPTY_DIGEST)))
    assert_false(Bool(_sent(world, held, "d1", "mac-build", announcing(_none()))))
    _ = dir.write("host-prerequisites.toml", group("mac-build", names(XCODE)))
    assert_true(held.reload() == Reload.APPLIED)
    var answer = _sent(world, held, "d1", "mac-build", announcing(_none()))
    assert_true(answer.value().names == names(XCODE))
    _hear(world, held, "d1", "mac-build", _some(holding(answer.value().digest)))
    assert_false(Bool(_sent(world, held, "d1", "mac-build", announcing(_none()))))
    _ = dir.write("host-prerequisites.toml", "")
    assert_true(held.reload() == Reload.APPLIED)
    var taken = _sent(world, held, "d1", "mac-build", announcing(_none()))
    assert_equal(len(taken.value().names), 0)
    assert_equal(taken.value().digest, EMPTY_DIGEST)
    dir.finish()


# Proves: a host whose record the enrollment store cannot read is sent nothing at that heartbeat, and the set once it reads again.
# Catches: a set sent to a group guessed from the certificate, or a heartbeat failed, when the record cannot be read.
def test_a_host_whose_record_cannot_be_read_is_sent_nothing_for_that_heartbeat() raises:
    var world = World()
    var dir = Scratch()
    var held = _held_of(group("storage", names(XCODE)), dir)
    world.enroll("s1")
    assert_true(Bool(_sent(world, held, "s1", "storage", announcing(_none()))))
    world.enrolled.break_reads()
    assert_false(Bool(_sent(world, held, "s1", "storage", announcing(_none()))))
    world.enrolled.mend()
    assert_true(Bool(_sent(world, held, "s1", "storage", announcing(_none()))))
    dir.finish()


# Proves: `prerequisites-v1` is acted on: a daemon that announces it is sent its group's set, and the same daemon that does not
# announce it is sent none.
# Catches: `prerequisites-v1` advertised and not acted on.
def test_prerequisites_v1_is_acted_on() raises:
    var world = World()
    var dir = Scratch()
    var held = _held_of(group("mac-build", names(XCODE)), dir)
    assert_equal(String(FEATURE), "prerequisites-v1")
    assert_true(Bool(_sent(world, held, "d1", "mac-build", announcing(_none()))))
    assert_false(Bool(_sent(world, held, "d1", "mac-build", said(names("heartbeat-v2"), _none()))))
    dir.finish()


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
