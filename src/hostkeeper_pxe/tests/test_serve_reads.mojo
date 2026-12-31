# =============================================================================
# test_serve_reads.mojo -- the answer set as each answer reads it, end to end: a read that fails gives the empty set for that
# answer and the next answer reads again; and the records, hosts and pending requests the coordinator holds, with `--reinstall`,
# decide which MACs are answered.
# =============================================================================
#
# The port of crates/hostkeeper-pxe/src/serve/tests/reads.rs (a_failed_read_answers_nothing_and_the_next_answer_reads_again,
# a_failed_read_in_router_mode_gives_the_local_disk_menu, reinstall_answers_an_enrolled_host,
# a_pending_request_or_a_held_host_id_leaves_the_record_out, a_shared_mac_or_a_platform_with_no_boot_set_is_not_answered,
# proxy_mode_refuses_a_record_whose_platform_disagrees_with_the_firmware,
# a_record_stating_a_platform_not_installed_is_left_out_while_the_rest_are_answered,
# a_record_whose_window_is_not_open_is_not_answered_unless_reinstalled).
#
# Where this differs from the Rust: the fake coordinator is refused with a gRPC status number (16 is Unauthenticated, 14
# Unavailable), and the inventory is changed by reading it back, editing a record and setting it again.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.agent import Platform as ProtoPlatform
from hostkeeper_proto.enrollment import HostHeld, InventoryRecord, PendingEnrollment, RecordState
from hostkeeper_pxe_seed.inputs import LinuxPlatform
from hostkeeper_pxe_seed.menu import LOCAL_DISK_MENU

from hostkeeper_pxe.serve_fake import inventory_record, pending_request
from hostkeeper_pxe.serve_kit import (
    ENROLLED,
    NOW,
    RECORDED,
    Client,
    Kit,
    Running,
    dhcp,
    octets,
    options,
    tftp_read,
)

comptime PXE = "PXEClient:Arch:00007:UNDI:003016"
comptime UNAUTHENTICATED = 16
comptime UNAVAILABLE = 14


def pxe() -> Optional[String]:
    return Optional[String](PXE)


def text_of(bytes: List[UInt8]) -> String:
    return String(unsafe_from_utf8=Span(bytes))


def start(kit: Kit, firmware: Client, mode: String, extra: List[String] = List[String]()) raises -> Running:
    """A run of `kit` in `mode` with `extra`, whose offers go to `firmware`."""
    return Running(kit.args(mode, firmware.local(), extra))


def discover(mut run: Running, firmware: Client, mac: String, arch: Int) raises -> String:
    """Sends a PXE DISCOVER of `mac` stating `arch`, and returns the line it is logged with."""
    firmware.send_to(dhcp(1, mac, pxe(), Optional[Int](arch), None), run.dhcp)
    return run.wait(String("DHCPDISCOVER from ", mac))


def unanswered(mac: String, why: String) -> String:
    """The line of a DISCOVER of `mac` at architecture 7 that got no answer, for `why`."""
    return String(
        NOW, " dhcp: DHCPDISCOVER from ", mac, ", architecture 7, PXEClient, on the DHCP port: no answer: ", why
    )


def offered(mac: String) -> String:
    """The line of a DISCOVER of `mac` at architecture 7 that got the x86-64 offer."""
    return String(
        NOW,
        " dhcp: DHCPDISCOVER from ",
        mac,
        ", architecture 7, PXEClient, on the DHCP port: proxy offer sent, boot file hostkeeper/shimx64.efi (linux-x86_64)",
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


def seen_has(run: Running, text: String) -> Bool:
    for line in run.seen:
        if line == text:
            return True
    return False


def test_a_failed_read_answers_nothing_and_the_next_answer_reads_again() raises:
    """Proves that while the coordinator refuses the token, a proxy DISCOVER of the recorded MAC gets no offer, the failed read
    is logged, and the answer is made from the empty set; that once the coordinator answers again, the next DISCOVER reads
    again and gets the offer; and that an answer that does not parse (a record holding a MAC that is not one) also gives the
    empty set, logged. Catches an answer made from an earlier read's set (an enrolled host installed from a stale list), and a
    server that stops reading after one failure."""
    var kit = Kit("reads-failed")
    var firmware = Client()
    var run = start(kit, firmware, "proxy")
    kit.fake().set_refuse(UNAUTHENTICATED, "unauthorized")
    var line = discover(run, firmware, RECORDED, 7)
    assert_equal(line, unanswered(RECORDED, "not in the answer set: no record holds it"))
    var failed = String()
    for i in range(len(run.seen)):
        var candidate = run.seen[len(run.seen) - 1 - i]
        if "could not be read" in candidate:
            failed = candidate
            break
    assert_equal(
        failed,
        String(
            NOW,
            " the coordinator could not be read (Enrollment.ListRecords: Unauthenticated: unauthorized): this answer is"
            " made from the empty answer set",
        ),
    )

    kit.fake().set_refuse(-1, String())
    assert_equal(discover(run, firmware, RECORDED, 7), offered(RECORDED))
    var offer = firmware.receive()
    assert_equal(text_of(options(offer[0]).get(67)), "hostkeeper/shimx64.efi")

    var records = kit.fake().records()
    records.append(inventory_record("bad-1", one("zz"), False))
    kit.fake().set_records(records^)
    assert_equal(
        discover(run, firmware, RECORDED, 7), unanswered(RECORDED, "not in the answer set: no record holds it")
    )
    assert_true(
        seen_has(
            run,
            String(
                NOW,
                " the coordinator could not be read (Enrollment.ListRecords: the record bad-1 holds \"zz\", which is not"
                " a MAC): this answer is made from the empty answer set",
            ),
        ),
    )
    var end = run^.stop()
    assert_true(end.ok(), end.why())
    assert_false(firmware.waiting(), "only one offer was sent")
    kit.alive()


def test_a_failed_read_in_router_mode_gives_the_local_disk_menu() raises:
    """Proves that in router mode a menu read while the coordinator refuses the token is the local-disk menu, with the failed
    read logged before it. Catches a router-mode menu that installs from an answer set it could not read."""
    var kit = Kit("reads-router")
    var firmware = Client()
    var run = start(kit, firmware, "router")
    kit.fake().set_refuse(UNAVAILABLE, "down")
    var menu = tftp_read(run.tftp, String("/grub/hostkeeper/x86_64/", RECORDED))
    assert_true(menu.ok)
    assert_equal(text_of(menu.file), LOCAL_DISK_MENU)
    var line = run.wait("menu grub/")
    var at = len(run.seen) - 1
    assert_equal(
        run.seen[at - 1],
        String(
            NOW,
            " the coordinator could not be read (Enrollment.ListRecords: Unavailable: down): this answer is made from the"
            " empty answer set",
        ),
    )
    assert_equal(
        line,
        String(
            NOW,
            " menu grub/hostkeeper/x86_64/",
            RECORDED,
            ": local disk: ",
            RECORDED,
            ": not in the answer set: no record holds it",
        ),
    )
    var end = run^.stop()
    assert_true(end.ok(), end.why())
    kit.alive()


def test_reinstall_answers_an_enrolled_host() raises:
    """Proves that `--reinstall old-1` puts the enrolled host's record back in the answer set: the start says so, its MAC gets
    the proxy offer and the install menu as host `old-1`, though a host is enrolled against the record and its host id is held
    as approved. Catches a reinstall that needs the record removed first, and one the opt-in does not reach."""
    var kit = Kit("reads-reinstall")
    var firmware = Client()
    var run = start(kit, firmware, "proxy", two("--reinstall", "old-1"))
    assert_equal(
        run.wait("--reinstall old-1"),
        String(NOW, " --reinstall old-1: its record is installed even while a host or a pending request holds it"),
    )
    assert_equal(discover(run, firmware, ENROLLED, 7), offered(ENROLLED))
    var offer = firmware.receive()
    var mac = octets(ENROLLED)
    for i in range(6):
        assert_equal(offer[0][28 + i], mac[i])
    var menu = tftp_read(run.tftp, String("/grub/hostkeeper/x86_64/", ENROLLED))
    assert_true(menu.ok)
    assert_true(text_of(menu.file) != LOCAL_DISK_MENU)
    assert_equal(
        run.wait("menu grub/"),
        String(NOW, " menu grub/hostkeeper/x86_64/", ENROLLED, ": install linux-x86_64 as host old-1"),
    )
    var end = run^.stop()
    assert_true(end.ok(), end.why())
    kit.alive()


def hold(kit: Kit, held: Int) raises:
    """Sets the host-held state of the first record."""
    var records = kit.fake().records()
    records[0].host_held = HostHeld(held)
    kit.fake().set_records(records^)


def test_a_pending_request_or_a_held_host_id_leaves_the_record_out() raises:
    """Proves that a pending request that matches the record of `new-1` leaves its MAC out, naming the request, unless
    `--reinstall new-1` names it; and so does a `host_held` of the record other than `NONE` (retired, approved with no
    heartbeat since the coordinator started, denied, or not said), though the record is not enrolled and no `Hosts.List` is
    read. Catches a machine installed and waiting for approval that is wiped at its next reboot, and a retired host's record
    installed after a coordinator restart forgot the host."""
    var kit = Kit("reads-pending")
    var pending = List[PendingEnrollment]()
    pending.append(pending_request("req-1", "new-1"))
    kit.fake().set_pending(pending^)
    var firmware = Client()
    var run = start(kit, firmware, "proxy")
    assert_equal(
        discover(run, firmware, RECORDED, 7),
        unanswered(
            RECORDED, "not in the answer set: the record of host new-1: the pending request req-1 matches it"
        ),
    )
    kit.fake().set_pending(List[PendingEnrollment]())
    var helds: List[Int] = [
        HostHeld.HOST_HELD_RETIRED,
        HostHeld.HOST_HELD_APPROVED,
        HostHeld.HOST_HELD_DENIED,
        HostHeld.HOST_HELD_UNSPECIFIED,
    ]
    var whys: List[String] = [
        "that id is retired",
        "a host is approved as that id",
        "that id is denied, its retirement not final yet",
        "the coordinator does not say whether a host holds that id",
    ]
    for i in range(4):
        hold(kit, helds[i])
        assert_equal(
            discover(run, firmware, RECORDED, 7),
            unanswered(RECORDED, String("not in the answer set: the record of host new-1: ", whys[i])),
        )
    var end = run^.stop()
    assert_true(end.ok(), end.why())
    assert_false(firmware.waiting())

    hold(kit, HostHeld.HOST_HELD_NONE)
    var again = List[PendingEnrollment]()
    again.append(pending_request("req-1", "new-1"))
    kit.fake().set_pending(again^)
    var second_firmware = Client()
    var second = start(kit, second_firmware, "proxy", two("--reinstall", "new-1"))
    assert_equal(discover(second, second_firmware, RECORDED, 7), offered(RECORDED))
    var offer = second_firmware.receive()
    assert_equal(text_of(options(offer[0]).get(67)), "hostkeeper/shimx64.efi")
    var second_end = second^.stop()
    assert_true(second_end.ok(), second_end.why())
    kit.alive()


def test_a_shared_mac_or_a_platform_with_no_boot_set_is_not_answered() raises:
    """Proves that a MAC two records hold is left out, naming both, and that a firmware stating arm64 (11) when only
    linux-x86_64 is sealed gets no offer, naming the platform with no boot set. Catches a MAC given one of two records'
    installs at random, and an arm64 machine sent a boot file this server does not have."""
    var kit = Kit("reads-shared", [LinuxPlatform.X86_64])
    var records = kit.fake().records()
    records.append(inventory_record("twin-1", one(RECORDED), False))
    kit.fake().set_records(records^)
    var firmware = Client()
    var run = start(kit, firmware, "proxy")
    assert_equal(
        discover(run, firmware, RECORDED, 7),
        unanswered(RECORDED, "not in the answer set: the records of hosts new-1, twin-1 hold the same MAC"),
    )
    var kept = List[InventoryRecord]()
    for record in kit.fake().records():
        if record.host_id != "twin-1":
            kept.append(record.copy())
    kit.fake().set_records(kept^)
    assert_equal(
        discover(run, firmware, RECORDED, 11),
        String(
            NOW,
            " dhcp: DHCPDISCOVER from ",
            RECORDED,
            ", architecture 11, PXEClient, on the DHCP port: no answer: ",
            RECORDED,
            " is linux-arm64, which has no boot set",
        ),
    )
    var end = run^.stop()
    assert_true(end.ok(), end.why())
    assert_false(firmware.waiting())
    kit.alive()


def state_platform(kit: Kit, host: String, platform: Int) raises:
    """Sets the platform the fake coordinator states for the record of `host`."""
    var records = kit.fake().records()
    for i in range(len(records)):
        if records[i].host_id == host:
            records[i].platform = ProtoPlatform(platform)
    kit.fake().set_records(records^)


def test_proxy_mode_refuses_a_record_whose_platform_disagrees_with_the_firmware() raises:
    """Proves that in proxy mode a record whose platform (from the coordinator) disagrees with the architecture the DISCOVER
    states gets no proxy offer, and the log names the record's host id and both platforms; that the record stating the
    platform of the firmware is offered its shim; and that a record with no platform takes the firmware's: the exact refusal
    line, and that the offer follows the record's platform agreement. Catches a machine recorded as arm64 installed as x86-64
    because the firmware said so."""
    var kit = Kit("reads-disagree")
    state_platform(kit, "new-1", ProtoPlatform.PLATFORM_LINUX_ARM64)
    var firmware = Client()
    var run = start(kit, firmware, "proxy")
    assert_equal(
        discover(run, firmware, RECORDED, 7),
        unanswered(
            RECORDED,
            String(
                "host new-1: the record of ",
                RECORDED,
                " is linux-arm64, and its firmware states linux-x86_64",
            ),
        ),
    )
    assert_equal(
        discover(run, firmware, RECORDED, 11),
        String(
            NOW,
            " dhcp: DHCPDISCOVER from ",
            RECORDED,
            ", architecture 11, PXEClient, on the DHCP port: proxy offer sent, boot file hostkeeper/shimaa64.efi"
            " (linux-arm64)",
        ),
    )
    state_platform(kit, "new-1", ProtoPlatform.PLATFORM_UNSPECIFIED)
    assert_equal(discover(run, firmware, RECORDED, 7), offered(RECORDED))
    var end = run^.stop()
    assert_true(end.ok(), end.why())
    kit.alive()


def test_a_record_stating_a_platform_not_installed_is_left_out_while_the_rest_are_answered() raises:
    """Proves that a record stating a platform this server does not install (Darwin, or a number a newer coordinator sends)
    gets no offer in proxy mode and the local-disk menu in router mode, each logged with the record's host id and the value,
    while the other record of the same read is still answered: one odd record does not empty the answer set, and is never
    installed. Catches a read that fails on an unknown platform number, and a Darwin record installed."""
    var kit = Kit("reads-odd")
    var records = kit.fake().records()
    records[0].platform = ProtoPlatform(ProtoPlatform.PLATFORM_DARWIN_ARM64)
    records[1].platform = ProtoPlatform(99)
    records[1].enrolled = False
    records[1].host_held = HostHeld(HostHeld.HOST_HELD_NONE)
    records.append(inventory_record("ok-1", one("52:54:00:00:00:03"), False))
    kit.fake().set_records(records^)
    var firmware = Client()
    var run = start(kit, firmware, "proxy")
    assert_equal(
        discover(run, firmware, RECORDED, 7),
        unanswered(
            RECORDED,
            "not in the answer set: the record of host new-1 states the platform PLATFORM_DARWIN_ARM64, which is not"
            " installed",
        ),
    )
    assert_equal(
        discover(run, firmware, ENROLLED, 7),
        unanswered(
            ENROLLED,
            "not in the answer set: the record of host old-1 states the platform the number 99, which is not installed",
        ),
    )
    assert_equal(discover(run, firmware, "52:54:00:00:00:03", 7), offered("52:54:00:00:00:03"))
    var end = run^.stop()
    assert_true(end.ok(), end.why())

    var router_firmware = Client()
    var router = start(kit, router_firmware, "router")
    var menu = tftp_read(router.tftp, String("/grub/hostkeeper/x86_64/", RECORDED))
    assert_true(menu.ok)
    assert_equal(text_of(menu.file), LOCAL_DISK_MENU)
    assert_equal(
        router.wait("menu grub/"),
        String(
            NOW,
            " menu grub/hostkeeper/x86_64/",
            RECORDED,
            ": local disk: ",
            RECORDED,
            ": not in the answer set: the record of host new-1 states the platform PLATFORM_DARWIN_ARM64, which is not"
            " installed",
        ),
    )
    var router_end = router^.stop()
    assert_true(router_end.ok(), router_end.why())
    kit.alive()


def set_state(kit: Kit, state: Int) raises:
    """Sets the window state of the first record."""
    var records = kit.fake().records()
    records[0].state = RecordState(state)
    kit.fake().set_records(records^)


def test_a_record_whose_window_is_not_open_is_not_answered_unless_reinstalled() raises:
    """Proves that a record whose window is `CLOSED`, `USED` or `UNSPECIFIED` leaves its MAC out, naming the state; that
    `OPEN` is offered; and that `--reinstall new-1` serves a closed or a used record. Catches a machine installed after its
    record's window ended or its approval was used, and `--reinstall` held back by the window."""
    var kit = Kit("reads-window")
    var firmware = Client()
    var run = start(kit, firmware, "proxy")
    assert_equal(discover(run, firmware, RECORDED, 7), offered(RECORDED))
    _ = firmware.receive()
    var states: List[Int] = [
        RecordState.RECORD_STATE_CLOSED, RecordState.RECORD_STATE_USED, RecordState.RECORD_STATE_UNSPECIFIED
    ]
    var whys: List[String] = [
        "its approval window is closed",
        "an approval used it",
        "the coordinator does not say whether its approval window is open",
    ]
    for i in range(3):
        set_state(kit, states[i])
        assert_equal(
            discover(run, firmware, RECORDED, 7),
            unanswered(RECORDED, String("not in the answer set: the record of host new-1: ", whys[i])),
        )
    var end = run^.stop()
    assert_true(end.ok(), end.why())
    assert_false(firmware.waiting())

    for state in [RecordState.RECORD_STATE_CLOSED, RecordState.RECORD_STATE_USED]:
        set_state(kit, state)
        var again = Client()
        var reinstalled = start(kit, again, "proxy", two("--reinstall", "new-1"))
        assert_equal(discover(reinstalled, again, RECORDED, 7), offered(RECORDED))
        var offer = again.receive()
        assert_equal(text_of(options(offer[0]).get(67)), "hostkeeper/shimx64.efi")
        var stopped = reinstalled^.stop()
        assert_true(stopped.ok(), stopped.why())
    kit.alive()


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
