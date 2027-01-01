# =============================================================================
# test_hardware_calls.mojo -- the coordinator's two calls over the hardware event log (hardware_calls.mojo): `Hardware.Log` (its
# order, pages and refusals) and the write of a host's records (stamped with the host, the boot, the time and the machine's serial).
# =============================================================================
#
# Ports the tests of crates/hostkeeper-coordinator/src/hardware_log_tests.rs that drive a call: `pages_walk_the_whole_log_once_in_order`,
# `the_log_refuses_a_caller_and_a_request_it_does_not_take`, `a_log_that_fails_is_store_failed_and_a_write_to_it_fails`,
# `a_hosts_records_are_written_stamped_and_answered_whole` and `a_health_that_breaks_a_bound_writes_nothing`. Each test's coordinator
# reads a fixed time; none reads a clock.
#
# Not ported: the gRPC tests of crates/hostkeeper-coordinator/src/grpc/tests/hardware.rs (`the_log_answers_a_hosts_records_with_its_machines_serial`,
# `the_log_refuses_with_the_status_of_each_refusal`, `a_coordinator_started_again_answers_the_log_it_kept`): they drive the transport
# (step H11's). The hardware_files_tests.rs and config_state_hardware_tests.rs tests are of the file store (Decision D5).
#
# New: `the_serial_of_the_inventory_record_a_host_matches_is_stamped` (the Rust tests of the serial run over the transport) and
# `a_refusal_is_the_number_of_its_value` (the refusal's number and text).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from proto_codec import encode_proto

from hostkeeper_wire import HostId
from hostkeeper_proto.hardware import HardwareLogRequest, HardwareRecord, HardwareRefusal
from hostkeeper_proto.host_health import HardwareComponent, HardwareEvent, HardwareSeverity, HostHealth

from hostkeeper_coordinator_fleet.caller import Caller

from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.ops_store import Write

from hostkeeper_coordinator_groups.claims import Claims
from hostkeeper_coordinator_groups.seams import EnrolledHost
from hostkeeper_coordinator_groups.testing import FakeEnrolled, GroupsRig, caller
from hostkeeper_coordinator_groups.testing_inventory import record as inventory_record

from hostkeeper_coordinator_alerts.hardware_calls import HardwareRefused, hardware_log, machine_serial, write_hardware_events
from hostkeeper_coordinator_alerts.hardware_log import HardwareLog, HardwareLogError, MemoryLog
from hostkeeper_coordinator_alerts.testing_hardware import (
    Broken,
    NOW,
    event,
    every,
    health,
    host,
    key,
    keys,
    mixed,
    request,
)
from hostkeeper_coordinator_alerts.testing_health import repeat


def _asked[L: HardwareLog](log: L, who: Caller, asked: HardwareLogRequest) raises -> Int:
    """The number of the refusal `asked` gets, 0 when it is answered."""
    try:
        _ = hardware_log(who, log, asked)
    except refused:
        return refused.number
    return 0


def _events(*ids: String) -> List[HardwareEvent]:
    var out = List[HardwareEvent]()
    for id in ids:
        out.append(event(id))
    return out^


# Proves: `Hardware.Log` pages through the whole log in its order, every record once: pages of 2 of 5 records give 2, 2 and 1, each with
# the token of its last record but the last page, whose token is empty; a page whose token names a time shared by other records goes on
# with the lower keys of that time.
# Catches: a record lost or listed twice at a page's edge, above all between records of one time, and a last page that still gives a
# token.
def test_pages_walk_the_whole_log_once_in_order() raises:
    var log = MemoryLog()
    log.write(mixed())
    var token = String()
    var seen = List[String]()
    var sizes = List[Int]()
    while True:
        var asked = request()
        asked.limit = 2
        asked.page_token = token.copy()
        var page = hardware_log(caller(), log, asked)
        sizes.append(len(page.records))
        for i in range(len(page.records)):
            seen.append(key(page.records[i].host_id, page.records[i].event.value().event_id))
        if page.next_page_token == "":
            break
        token = page.next_page_token.copy()
    assert_equal(sizes, [2, 2, 1])
    assert_equal(seen, keys(every(log)))
    var first = hardware_log(caller(), log, request())
    assert_equal(len(first.records), 5)
    assert_equal(first.next_page_token, "")


# Proves: `Hardware.Log` refuses a caller that is no operator (`unauthorized`, and `forbidden` for CI) and a request it cannot read as a
# query (`invalid_request`): a host id that is no node id, a serial an inventory record cannot hold (empty, a space, over 64 bytes), a
# component or a severity this release does not know, and a page token it did not give.
# Catches: a log read for a caller that may not read it, and a filter it does not know taken as none, which would list every record.
def test_the_log_refuses_a_caller_and_a_request_it_does_not_take() raises:
    var log = MemoryLog()
    assert_equal(_asked(log, Caller.anonymous(), request()), HardwareRefusal.HARDWARE_REFUSAL_UNAUTHORIZED)
    assert_equal(_asked(log, Caller.ci(), request()), HardwareRefusal.HARDWARE_REFUSAL_FORBIDDEN)
    var bad = List[HardwareLogRequest]()
    var bad_host = request()
    bad_host.host_id = Optional[String]("Host_A")
    bad.append(bad_host^)
    var serials: List[String] = ["", "SN 1", repeat("S", 65)]
    for i in range(len(serials)):
        var bad_serial = request()
        bad_serial.serial = Optional[String](serials[i].copy())
        bad.append(bad_serial^)
    var bad_component = request()
    bad_component.component = HardwareComponent(99)
    bad.append(bad_component^)
    var bad_severity = request()
    bad_severity.severity = HardwareSeverity(99)
    bad.append(bad_severity^)
    var bad_token = request()
    bad_token.page_token = "not a token"
    bad.append(bad_token^)
    for i in range(len(bad)):
        assert_equal(_asked(log, caller(), bad[i]), HardwareRefusal.HARDWARE_REFUSAL_INVALID_REQUEST, String(i))
    assert_equal(_asked(log, caller(), request()), 0)


def _write_failure(rig: GroupsRig, log: Broken, who: HostId) -> String:
    """Why a write of one record to `log` fails, with the mark `STORE` ahead of the text when it is the store's."""
    try:
        write_hardware_events(rig.c.core, FakeEnrolled(), log, who, health(_events("e1")))
    except why:
        if why.kind != HardwareLogError.STORE:
            return String("not the store's: ") + String(why)
        return String(why)
    return String()


# Proves: a log that cannot be read is `store_failed` to `Hardware.Log`, and one that cannot be written is the store's error to a write.
# Catches: a failed read answered as an empty log, and a failed write answered as written (the daemon would drop records the log never
# held).
def test_a_log_that_fails_is_store_failed_and_a_write_to_it_fails() raises:
    var rig = GroupsRig()
    var log = Broken()
    assert_equal(_asked(log, caller(), request()), HardwareRefusal.HARDWARE_REFUSAL_STORE_FAILED)
    assert_equal(_write_failure(rig, log, host("host-a")), "the hardware event log could not be written: the disk is gone")


def _listed(log: MemoryLog) raises -> List[HardwareRecord]:
    return hardware_log(caller(), log, request()).records.copy()


# Proves: a host's records are written with the host, the boot of its health, the coordinator's time and no serial for a host no inventory
# record matches (no enrollment here), and are answered by `Hardware.Log` with every field the daemon sent; written again, they are the
# same records, first had at the first time.
# Catches: a field of the daemon's record dropped or moved on its way through the log, and a repeat that moves `observed_unix`.
def test_a_hosts_records_are_written_stamped_and_answered_whole() raises:
    var rig = GroupsRig()
    rig.unix.set(NOW)
    var log = MemoryLog()
    var enrolled = FakeEnrolled()
    var sent = health(_events("sel:01a4@1790000000"))
    write_hardware_events(rig.c.core, enrolled, log, host("host-a"), sent)
    var expected = HardwareRecord(
        "host-a", String(), NOW, "b7c1", String(), Optional[HardwareEvent](event("sel:01a4@1790000000"))
    )
    var listed = _listed(log)
    assert_equal(len(listed), 1)
    assert_equal(encode_proto(listed[0]), encode_proto(expected))
    rig.unix.set(NOW + 99)
    write_hardware_events(rig.c.core, enrolled, log, host("host-a"), sent)
    var again = _listed(log)
    assert_equal(len(again), 1)
    assert_equal(encode_proto(again[0]), encode_proto(expected))


def _refused(rig: GroupsRig, log: MemoryLog, who: HostId, beat: HostHealth) -> Bool:
    """Whether `beat` is refused for a bound."""
    try:
        write_hardware_events(rig.c.core, FakeEnrolled(), log, who, beat)
    except why:
        return why.kind == HardwareLogError.REFUSED
    return False


# Proves: a health that breaks a bound (7 records, one more than a heartbeat holds, or a record with no `event_id`) writes none of its
# records, and one with no record writes nothing.
# Catches: a refused health partly written, which the daemon would send again whole.
def test_a_health_that_breaks_a_bound_writes_nothing() raises:
    var rig = GroupsRig()
    var log = MemoryLog()
    assert_true(_refused(rig, log, host("host-a"), health(_events("e0", "e1", "e2", "e3", "e4", "e5", "e6"))))
    assert_true(_refused(rig, log, host("host-a"), health(_events("e1", ""))))
    write_hardware_events(rig.c.core, FakeEnrolled(), log, host("host-a"), health(List[HardwareEvent]()))
    assert_equal(len(every(log)), 0)
    var text = String()
    try:
        write_hardware_events(rig.c.core, FakeEnrolled(), log, host("host-a"), health(_events("e1", "")))
    except why:
        text = String(why)
    assert_equal(text, "the host's health is refused: events.event_id is empty")


# Proves: a host enrolled with claims that match one inventory record has that record's serial stamped on its records, a host no record
# matches has none, and an enrollment that cannot be read is the store's error and writes nothing.
# Catches: a serial taken from another host's record, a record that names a serial for a host no record matches, and a store error
# swallowed.
def test_the_serial_of_the_inventory_record_a_host_matches_is_stamped() raises:
    var rig = GroupsRig()
    var open = rig.c.core.ops.open_change(Write.BEFORE_MEMORY)
    open.state.inventory.append(inventory_record("host-a", List[String](), String(), "C02XYZ"))
    _ = rig.c.core.ops.land(open^, AuditEntry.new("test", "seed"))
    var enrolled = FakeEnrolled()
    var matching = EnrolledHost("host-a", "web", String())
    matching.claims = Claims(List[String](), String(), "c02xyz")
    enrolled.enroll_host(matching^)
    enrolled.enroll("host-b", "web", String())
    assert_equal(machine_serial(rig.c.core, enrolled, host("host-a")), "C02XYZ")
    assert_equal(machine_serial(rig.c.core, enrolled, host("host-b")), "")
    assert_equal(machine_serial(rig.c.core, enrolled, host("host-z")), "")
    var log = MemoryLog()
    write_hardware_events(rig.c.core, enrolled, log, host("host-a"), health(_events("e1")))
    assert_equal(every(log)[0].machine_serial, "C02XYZ")
    enrolled.break_reads()
    var text = String()
    try:
        _ = machine_serial(rig.c.core, enrolled, host("host-a"))
    except why:
        text = String(why)
    assert_equal(text, "the hardware event log could not be written: the enrollment store is lost")


# Proves: a refusal carries the number of the value of `HardwareRefusal` and writes it as text.
# Catches: a refusal that loses the number the transport maps to a status.
def test_a_refusal_is_the_number_of_its_value() raises:
    var refused = HardwareRefused(HardwareRefusal.HARDWARE_REFUSAL_STORE_FAILED)
    assert_equal(refused.number, 4)
    assert_equal(String(refused), "refused 4")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
