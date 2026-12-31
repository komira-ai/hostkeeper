# =============================================================================
# test_serve_answers.mojo -- the answer set as a pure function of one read and of what the run knows.
# =============================================================================
#
# The port of crates/hostkeeper-pxe/src/serve/tests/answers.rs (only_free_records_are_in_the_answer_set_and_each_left_out_mac_has_its_reason,
# reinstall_sets_aside_the_host_rules_of_its_records_but_not_the_seed_fetch, the_platform_rules_of_router_mode_and_of_the_boot_sets,
# a_mac_two_records_hold_is_left_out, an_empty_read_gives_the_empty_answer_set, every_host_held_but_none_leaves_the_record_out,
# a_record_stating_a_platform_not_installed_is_left_out_whatever_the_mode_or_reinstall,
# host_of_names_the_record_in_the_set_that_holds_a_mac, only_a_record_whose_window_is_open_is_in_the_answer_set,
# the_window_is_judged_after_the_enrolled_and_held_checks), and the Mojo-only checks of the reasons' texts.
#
# Where this differs from the Rust: the maps of an answer have no key iterator, so each test asks the map for the MACs it
# expects and compares the count; `LeftOut` and the maps are compared entry by entry.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_enrollment.names import MacAddress
from hostkeeper_proto.enrollment import HostHeld, RecordState
from hostkeeper_pxe_packets.dhcp import Mode
from hostkeeper_pxe_seed.inputs import LinuxPlatform, Record as MenuRecord
from hostkeeper_wire import HostId, Platform

from hostkeeper_pxe.serve_answers import Answers, LeftOut, MenuAnswers, RunFacts, answers, packet_mac
from hostkeeper_pxe.serve_inventory import NotInstallable, Pending, Record, Snapshot


def mac(text: String) raises -> MacAddress:
    return MacAddress.parse(text)


def id(text: String) raises -> HostId:
    return HostId.parse(text)


def record(host: String, macs: List[String], platform: Optional[LinuxPlatform] = None) raises -> Record:
    var parsed = List[MacAddress]()
    for m in macs:
        parsed.append(mac(m))
    return Record(
        id(host),
        None,
        parsed^,
        False,
        HostHeld.HOST_HELD_NONE,
        RecordState.RECORD_STATE_OPEN,
        platform,
    )


def one(text: String) -> List[String]:
    var out = List[String]()
    out.append(text)
    return out^


def two(a: String, b: String) -> List[String]:
    var out = List[String]()
    out.append(a)
    out.append(b)
    return out^


def run(
    snapshot: Snapshot,
    mode: Mode,
    platforms: List[LinuxPlatform],
    reinstall: List[String],
    seeded: List[String],
) raises -> Answers:
    """The answers of `snapshot` in `mode`, with boot sets for `platforms`, `--reinstall` of `reinstall` and the MACs `seeded`
    fetched their seed."""
    var ids = List[HostId]()
    for h in reinstall:
        ids.append(id(h))
    var macs = List[MacAddress]()
    for m in seeded:
        macs.append(mac(m))
    return answers(snapshot, RunFacts(mode, platforms.copy(), ids^, macs^))


def both() -> List[LinuxPlatform]:
    return LinuxPlatform.ALL()


def inventory() raises -> Snapshot:
    """The inventory of the tests: `new-1` free, `enr-1` enrolled, `known-1` a host id the enrollment store holds as retired,
    `pend-1` matched by a pending request, `amb-1` a candidate of an ambiguous one, and `arm-1` free with the arm64 platform
    recorded."""
    var enrolled = record("enr-1", one("02:00:00:00:00:02"))
    enrolled.enrolled = True
    enrolled.host_held = HostHeld.HOST_HELD_APPROVED
    var known = record("known-1", one("02:00:00:00:00:03"))
    known.host_held = HostHeld.HOST_HELD_RETIRED
    var snapshot = Snapshot()
    snapshot.records.append(record("new-1", two("02:00:00:00:00:01", "02:00:00:00:00:11")))
    snapshot.records.append(enrolled^)
    snapshot.records.append(known^)
    snapshot.records.append(record("pend-1", one("02:00:00:00:00:04")))
    snapshot.records.append(record("amb-1", one("02:00:00:00:00:05")))
    snapshot.records.append(record("arm-1", one("02:00:00:00:00:06"), Optional[LinuxPlatform](LinuxPlatform.ARM64)))
    snapshot.pending.append(Pending("req-p", one("pend-1")))
    snapshot.pending.append(Pending("req-a", two("other-1", "amb-1")))
    return snapshot^


def assert_menus(made: Answers, expected: List[String]) raises:
    """The MACs of the menus' map are exactly `expected`, which are in MAC order."""
    assert_equal(len(made.menus), len(expected))
    for m in expected:
        assert_true(made.menus.contains(packet_mac(mac(m))), String(m, " is in the menus"))


def assert_left_out(made: Answers, expected: List[Tuple[String, LeftOut]]) raises:
    """The left-out map holds exactly `expected`."""
    assert_equal(len(made.left_out), len(expected))
    for entry in expected:
        var found = made.left_out.get(packet_mac(mac(entry[0])))
        assert_true(Bool(found), String(entry[0], " is left out"))
        assert_true(found.value() == entry[1], String(entry[0], " is left out as ", found.value()))


def assert_dhcp_macs(made: Answers, expected: List[String]) raises:
    """The DHCP answer set holds exactly `expected`."""
    assert_equal(len(made.dhcp), len(expected))
    for m in expected:
        assert_true(made.dhcp.contains(packet_mac(mac(m))), String(m, " is in the answer set"))


def why(made: Answers, text: String) raises -> String:
    return made.why_not(packet_mac(mac(text)))


def test_only_free_records_are_in_the_answer_set_and_each_left_out_mac_has_its_reason() raises:
    """Proves that in proxy mode every data MAC of the one free record is in the set with no platform, the record with arm64
    with its platform; that an enrolled record, one whose host id the coordinator knows, and one a pending request matches
    (as MATCHED or as a candidate of AMBIGUOUS) are left out, each with its reason; that every record's platform is known by
    its MACs, in the set or not; and that a MAC no record holds is "no record holds it". Catches an enrolled, retired or
    waiting machine installed at its next network boot, and a record platform lost for `hostkeeper/boot.efi`."""
    var out = run(inventory(), Mode.PROXY, both(), List[String](), List[String]())
    assert_dhcp_macs(out, ["02:00:00:00:00:01", "02:00:00:00:00:06", "02:00:00:00:00:11"])
    var none = out.dhcp.get(packet_mac(mac("02:00:00:00:00:01")))
    assert_true(Bool(none) and not none.value())
    var arm = out.dhcp.get(packet_mac(mac("02:00:00:00:00:06")))
    assert_true(Bool(arm) and Bool(arm.value()) and arm.value().value() == Platform.LINUX_ARM64)
    var second = out.dhcp.get(packet_mac(mac("02:00:00:00:00:11")))
    assert_true(Bool(second) and not second.value())
    assert_menus(out, ["02:00:00:00:00:01", "02:00:00:00:00:06", "02:00:00:00:00:11"])
    var first = out.menus.get(packet_mac(mac("02:00:00:00:00:01"))).value().copy()
    assert_true(first == MenuRecord(id("new-1"), None, None))
    var arm_menu = out.menus.get(packet_mac(mac("02:00:00:00:00:06"))).value().copy()
    assert_true(arm_menu == MenuRecord(id("arm-1"), None, Optional[LinuxPlatform](LinuxPlatform.ARM64)))
    var eleven = out.menus.get(packet_mac(mac("02:00:00:00:00:11"))).value().copy()
    assert_true(eleven == MenuRecord(id("new-1"), None, None))
    assert_equal(len(out.record_platforms), 1)
    var recorded = out.record_platforms.get(packet_mac(mac("02:00:00:00:00:06")))
    assert_true(Bool(recorded) and recorded.value() == Platform.LINUX_ARM64)
    var expected = List[Tuple[String, LeftOut]]()
    expected.append(("02:00:00:00:00:02", LeftOut.enrolled(id("enr-1"))))
    expected.append(("02:00:00:00:00:03", LeftOut.held_by(id("known-1"), HostHeld.HOST_HELD_RETIRED)))
    expected.append(("02:00:00:00:00:04", LeftOut.pending(id("pend-1"), "req-p")))
    expected.append(("02:00:00:00:00:05", LeftOut.pending(id("amb-1"), "req-a")))
    assert_left_out(out, expected)
    assert_equal(why(out, "02:00:00:00:00:02"), "the record of host enr-1: a host is enrolled against it")
    assert_equal(why(out, "02:00:00:00:00:03"), "the record of host known-1: that id is retired")
    assert_equal(why(out, "02:00:00:00:00:04"), "the record of host pend-1: the pending request req-p matches it")
    assert_equal(why(out, "02:00:00:00:00:99"), "no record holds it")


def test_reinstall_sets_aside_the_host_rules_of_its_records_but_not_the_seed_fetch() raises:
    """Proves that `--reinstall` of a host id sets aside the enrolled, known-host and pending rules for that record only,
    and that a MAC that fetched its seed in this run is left out, `--reinstall` or not. Catches a reinstall that never
    installs, one that leaks to records it does not name, and a reinstalled machine installed again at the reboot after its
    install."""
    var reinstall: List[String] = ["enr-1", "known-1", "pend-1"]
    var out = run(
        inventory(), Mode.PROXY, both(), reinstall, ["02:00:00:00:00:04", "02:00:00:00:00:11"]
    )
    assert_menus(
        out,
        ["02:00:00:00:00:01", "02:00:00:00:00:02", "02:00:00:00:00:03", "02:00:00:00:00:06"],
    )
    var expected = List[Tuple[String, LeftOut]]()
    expected.append(("02:00:00:00:00:04", LeftOut.seeded(id("pend-1"))))
    expected.append(("02:00:00:00:00:05", LeftOut.pending(id("amb-1"), "req-a")))
    expected.append(("02:00:00:00:00:11", LeftOut.seeded(id("new-1"))))
    assert_left_out(out, expected)
    assert_equal(
        why(out, "02:00:00:00:00:11"),
        "the record of host new-1: its seed was fetched in this run, so its install started",
    )


def test_the_platform_rules_of_router_mode_and_of_the_boot_sets() raises:
    """Proves that in router mode a record with no platform is left out (the router names one file for every client), that a
    record whose platform has no boot set is left out in either mode, and that a record with a platform that has one is in
    the set in router mode. Catches router mode installing a platform no one stated, and an install entry for a platform
    whose kernel this server does not hold."""
    var router = run(inventory(), Mode.ROUTER, both(), List[String](), List[String]())
    assert_menus(router, one("02:00:00:00:00:06"))
    var no_platform = router.left_out.get(packet_mac(mac("02:00:00:00:00:01")))
    assert_true(Bool(no_platform) and no_platform.value() == LeftOut.no_platform(id("new-1")))
    assert_equal(
        why(router, "02:00:00:00:00:01"), "the record of host new-1 has no platform, which router mode needs"
    )
    var x86_only = run(
        inventory(), Mode.PROXY, [LinuxPlatform.X86_64], List[String](), List[String]()
    )
    var no_set = x86_only.left_out.get(packet_mac(mac("02:00:00:00:00:06")))
    assert_true(Bool(no_set) and no_set.value() == LeftOut.no_boot_set(id("arm-1"), LinuxPlatform.ARM64))
    assert_equal(
        why(x86_only, "02:00:00:00:00:06"), "the record of host arm-1 is linux-arm64, which has no boot set here"
    )
    # The record's platform is still known for `hostkeeper/boot.efi`.
    var recorded = x86_only.record_platforms.get(packet_mac(mac("02:00:00:00:00:06")))
    assert_true(Bool(recorded) and recorded.value() == Platform.LINUX_ARM64)


def test_a_mac_two_records_hold_is_left_out() raises:
    """Proves that a MAC two records hold is left out, naming both, even when one is free and seeded nowhere. Catches a
    machine installed as one of two records the inventory confuses."""
    var snapshot = Snapshot()
    snapshot.records.append(record("a-1", one("02:00:00:00:00:21"), Optional[LinuxPlatform](LinuxPlatform.X86_64)))
    snapshot.records.append(record("b-1", one("02:00:00:00:00:21")))
    var out = run(snapshot, Mode.PROXY, both(), List[String](), List[String]())
    assert_equal(len(out.dhcp), 0)
    var expected = List[Tuple[String, LeftOut]]()
    expected.append(("02:00:00:00:00:21", LeftOut.shared_mac([id("a-1"), id("b-1")])))
    assert_left_out(out, expected)
    assert_equal(why(out, "02:00:00:00:00:21"), "the records of hosts a-1, b-1 hold the same MAC")


def test_an_empty_read_gives_the_empty_answer_set() raises:
    """Proves that the empty read gives the empty answer set: nothing in it, nothing left out. Catches an answer made from
    something other than this read."""
    var out = run(Snapshot(), Mode.PROXY, both(), List[String](), List[String]())
    assert_equal(len(out.dhcp), 0)
    assert_equal(len(out.menus), 0)
    assert_equal(len(out.record_platforms), 0)
    assert_equal(len(out.left_out), 0)
    var empty = Answers()
    assert_equal(len(empty.dhcp) + len(empty.menus) + len(empty.record_platforms) + len(empty.left_out), 0)


def test_every_host_held_but_none_leaves_the_record_out() raises:
    """Proves that every `host_held` but `NONE` leaves its record out: `APPROVED` (an approved host that may not have sent a
    heartbeat since the coordinator started), `DENIED`, `RETIRED`, and `UNSPECIFIED` (a coordinator that does not say), each
    with its reason; that `--reinstall` naming the record's host id puts it back; and that `NONE` is in the set. Catches a
    retired or silent approved host installed over because no host list showed it, and a coordinator of a release before
    `host_held` read as "no host"."""
    var held_values: List[Int] = [
        HostHeld.HOST_HELD_APPROVED,
        HostHeld.HOST_HELD_DENIED,
        HostHeld.HOST_HELD_RETIRED,
        HostHeld.HOST_HELD_UNSPECIFIED,
    ]
    var reasons: List[String] = [
        "a host is approved as that id",
        "that id is denied, its retirement not final yet",
        "that id is retired",
        "the coordinator does not say whether a host holds that id",
    ]
    for i in range(len(held_values)):
        var held_record = record("held-1", one("02:00:00:00:00:21"))
        held_record.host_held = held_values[i]
        var snapshot = Snapshot()
        snapshot.records.append(held_record^)
        var out = run(snapshot, Mode.PROXY, both(), List[String](), List[String]())
        assert_equal(len(out.dhcp), 0, String("held ", held_values[i]))
        var expected = List[Tuple[String, LeftOut]]()
        expected.append(("02:00:00:00:00:21", LeftOut.held_by(id("held-1"), held_values[i])))
        assert_left_out(out, expected)
        assert_equal(why(out, "02:00:00:00:00:21"), String("the record of host held-1: ", reasons[i]))
        var again = run(snapshot, Mode.PROXY, both(), one("held-1"), List[String]())
        assert_dhcp_macs(again, one("02:00:00:00:00:21"))
    var free = Snapshot()
    free.records.append(record("free-1", one("02:00:00:00:00:22")))
    var out = run(free, Mode.PROXY, both(), List[String](), List[String]())
    assert_equal(len(out.left_out), 0)
    assert_equal(len(out.menus), 1)


def test_a_record_stating_a_platform_not_installed_is_left_out_whatever_the_mode_or_reinstall() raises:
    """Proves that a record whose platform is one this server does not install (Darwin, or a number from a newer
    coordinator) is left out in both modes and with `--reinstall` naming it, each MAC with its reason, and that the records
    beside it are still answered: the reasons read "states the platform PLATFORM_DARWIN_ARM64" and "states the platform the
    number 99". Catches a record of an unknown platform installed as a Linux one, or one odd record emptying the set."""
    var snapshot = Snapshot()
    snapshot.records.append(record("mac-1", one("02:00:00:00:00:31")))
    snapshot.records.append(record("odd-1", one("02:00:00:00:00:32")))
    snapshot.records.append(record("arm-1", one("02:00:00:00:00:33"), Optional[LinuxPlatform](LinuxPlatform.ARM64)))
    snapshot.not_installable.append(NotInstallable(id("mac-1"), 3))
    snapshot.not_installable.append(NotInstallable(id("odd-1"), 99))
    var modes: List[Mode] = [Mode.PROXY, Mode.ROUTER, Mode.PROXY]
    var reinstalls: List[List[String]] = [List[String](), List[String](), ["mac-1", "odd-1"]]
    for i in range(3):
        var out = run(snapshot, modes[i], both(), reinstalls[i], List[String]())
        assert_equal(
            why(out, "02:00:00:00:00:31"),
            "the record of host mac-1 states the platform PLATFORM_DARWIN_ARM64, which is not installed",
        )
        assert_equal(
            why(out, "02:00:00:00:00:32"),
            "the record of host odd-1 states the platform the number 99, which is not installed",
        )
        assert_menus(out, one("02:00:00:00:00:33"))


def test_host_of_names_the_record_in_the_set_that_holds_a_mac() raises:
    """Proves the lookup the DHCP log uses to name the record of a refused disagreement: `host_of` names the host id of the
    record in the set that holds a MAC, and none for a MAC no record in the set holds. Catches a refusal logged under
    another host's id, or under an id for a MAC no record holds."""
    var snapshot = Snapshot()
    snapshot.records.append(record("free-1", one("02:00:00:00:00:41")))
    var out = run(snapshot, Mode.PROXY, both(), List[String](), List[String]())
    var found = out.host_of(packet_mac(mac("02:00:00:00:00:41")))
    assert_equal(len(found), 1)
    assert_true(found[0] == id("free-1"))
    assert_equal(len(out.host_of(packet_mac(mac("02:00:00:00:00:42")))), 0)


def test_only_a_record_whose_window_is_open_is_in_the_answer_set() raises:
    """Proves that a record whose window is not `OPEN` is left out with its reason, whatever the state: `CLOSED` (the window
    ended or never opened), `USED` (an approval used the record) and `UNSPECIFIED` (a coordinator before windows); that
    `--reinstall` naming the record's host id puts each back; and that `OPEN` is in the set. Catches a record installed over
    after its window ended or its approval was used, and a coordinator that does not say read as one that opened every
    record."""
    var states: List[Int] = [RecordState.RECORD_STATE_CLOSED, RecordState.RECORD_STATE_USED, RecordState.RECORD_STATE_UNSPECIFIED]
    var reasons: List[String] = [
        "its approval window is closed",
        "an approval used it",
        "the coordinator does not say whether its approval window is open",
    ]
    for i in range(len(states)):
        var shut = record("shut-1", one("02:00:00:00:00:31"))
        shut.state = states[i]
        var snapshot = Snapshot()
        snapshot.records.append(shut^)
        var out = run(snapshot, Mode.PROXY, both(), List[String](), List[String]())
        assert_equal(len(out.dhcp), 0, String("state ", states[i]))
        var expected = List[Tuple[String, LeftOut]]()
        expected.append(("02:00:00:00:00:31", LeftOut.closed(id("shut-1"), states[i])))
        assert_left_out(out, expected)
        assert_equal(why(out, "02:00:00:00:00:31"), String("the record of host shut-1: ", reasons[i]))
        var again = run(snapshot, Mode.PROXY, both(), one("shut-1"), List[String]())
        assert_dhcp_macs(again, one("02:00:00:00:00:31"))
        assert_equal(len(again.left_out), 0, String("state ", states[i]))
    var open = Snapshot()
    open.records.append(record("open-1", one("02:00:00:00:00:32")))
    var out = run(open, Mode.PROXY, both(), List[String](), List[String]())
    assert_equal(len(out.left_out), 0)
    assert_equal(len(out.menus), 1)


def test_the_window_is_judged_after_the_enrolled_and_held_checks() raises:
    """Proves that the window is checked after the enrolled and `host_held` checks: a closed record that is also enrolled, or
    held, is left out for the older reason, and a closed record that a pending request matches is left out as closed.
    Catches the reasons of the older checks replaced by the window's."""
    var enrolled = record("enr-1", one("02:00:00:00:00:41"))
    enrolled.enrolled = True
    enrolled.state = RecordState.RECORD_STATE_CLOSED
    var held = record("held-1", one("02:00:00:00:00:42"))
    held.host_held = HostHeld.HOST_HELD_RETIRED
    held.state = RecordState.RECORD_STATE_USED
    var waiting = record("wait-1", one("02:00:00:00:00:43"))
    waiting.state = RecordState.RECORD_STATE_CLOSED
    var snapshot = Snapshot()
    snapshot.records.append(enrolled^)
    snapshot.records.append(held^)
    snapshot.records.append(waiting^)
    snapshot.pending.append(Pending("req-w", one("wait-1")))
    var out = run(snapshot, Mode.PROXY, both(), List[String](), List[String]())
    var expected = List[Tuple[String, LeftOut]]()
    expected.append(("02:00:00:00:00:41", LeftOut.enrolled(id("enr-1"))))
    expected.append(("02:00:00:00:00:42", LeftOut.held_by(id("held-1"), HostHeld.HOST_HELD_RETIRED)))
    expected.append(("02:00:00:00:00:43", LeftOut.closed(id("wait-1"), RecordState.RECORD_STATE_CLOSED)))
    assert_left_out(out, expected)


def test_a_menus_answer_set_counts_each_question_and_answers_from_the_menus() raises:
    """Proves that the answer set a menu choice asks answers each MAC with its record and counts the questions. Catches a
    menu that is chosen from another read than the one the answer set holds."""
    var out = run(inventory(), Mode.PROXY, both(), List[String](), List[String]())
    var menus = MenuAnswers(out.menus.copy())
    var found = menus.lookup(mac("02:00:00:00:00:06"))
    assert_true(Bool(found) and found.value().host_id == id("arm-1"))
    assert_false(Bool(menus.lookup(mac("02:00:00:00:00:02"))))
    assert_equal(menus.asked, 2)


def test_the_answers_name_every_reason_of_a_mac_left_out() raises:
    """Proves the text of each reason a MAC is left out that the other tests do not reach: a record that states a platform
    the number of which is known to the protocol but not installed, and the no-boot-set and no-platform reasons. Catches a
    reason that reads another record's name."""
    assert_equal(
        String(LeftOut.no_platform(id("a-1"))), "the record of host a-1 has no platform, which router mode needs"
    )
    assert_equal(
        String(LeftOut.no_boot_set(id("a-1"), LinuxPlatform.X86_64)),
        "the record of host a-1 is linux-x86_64, which has no boot set here",
    )
    assert_equal(
        String(LeftOut.platform_not_installed(id("a-1"), 0)),
        "the record of host a-1 states the platform PLATFORM_UNSPECIFIED, which is not installed",
    )
    assert_true(LeftOut.seeded(id("a-1")) != LeftOut.enrolled(id("a-1")))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
