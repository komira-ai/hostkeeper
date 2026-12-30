# =============================================================================
# test_store_running.mojo -- what a host's daemon said it runs, and the BMC it reported: written when it changes and not
# for the time alone, kept by a second store over the same records, cleared by every approval of the host id, never
# written for a host id never approved, and the records' compatibility with the release before.
# =============================================================================
#
# Ports, over `MemoryRecords`, crates/hostkeeper-enrollment/tests/running.rs (all but the file-corruption test) and
# tests/bmc.rs (all seven; the last lines of the memory test, which write a byte into a host file, are not).
#
# Not ported, and why:
#   running.rs `a_host_file_that_cannot_be_read_is_refused_what_the_host_runs` and the end of bmc.rs
#     `a_report_that_changes_nothing_touches_no_file_until_something_changes`: they write the byte 0xff over a host file;
#     the fake holds typed records, so a record that does not decode cannot be written to it (the Postgres store's
#     `test_a_running_record_that_does_not_decode_is_refused_at_a_read_a_write_and_an_export` covers that refusal).
# Re-expressed: a store "opened again over the same files" is a second store over a copy of the records handle; "touches no
# file" is `MemoryRecords.count()` (every call to the records is counted) not moving; the files `FaultFs` failure at the
# third operation (lock, read, write) is `MemoryRecords.fail_at` at the third operation (lock, host, commit). The two
# prost "release before" structs are the bytes of the older messages built field by field, and "a reader that does not know
# the new field" is the message with that field's bytes removed.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from proto_codec import decode_proto, encode_proto

from hostkeeper_enrollment.memory_records import MemoryRecords
from hostkeeper_enrollment.record_key import Record, Seen
from hostkeeper_enrollment.records import BMC_REMEMBERED_SECS
from hostkeeper_enrollment.rows import EnrolledHost
from hostkeeper_enrollment.store_approve import approve
from hostkeeper_enrollment.store_core import EnrollmentStore
from hostkeeper_enrollment.store_issue import issue
from hostkeeper_enrollment.store_post import post
from hostkeeper_enrollment.store_reject import deny
from hostkeeper_enrollment.store_running import (
    RunningReport,
    ServiceReport,
    note_bmc,
    note_heartbeat,
    note_running,
    note_serving,
)
from hostkeeper_enrollment.testing import (
    NOW,
    HostKey,
    SettableClock,
    decision,
    fixture_ca,
    host_id,
    new_request,
    renewal_request,
)
from hostkeeper_enrollment_store.store import Host, Running, RunningBmc, RunningService

comptime Store = EnrollmentStore[MemoryRecords]


def _store(records: MemoryRecords) -> Store:
    """A store over the records: a second one over a copy of the handle is the same store opened again."""
    return Store(records.copy())


def _enroll(mut store: Store, key: HostKey, machine: String, host: String, replace: Bool) raises:
    """Posts and approves `key`'s request from `machine` as `host`, taking the id over when `replace`."""
    var id = post(store, new_request(key, machine), NOW).view.request_id.copy()
    _ = approve(store, id, key.key_hash(), decision(host, replace), NOW)


def _service(name: String, version: String, installer: String) -> ServiceReport:
    return ServiceReport(name, version, installer, Optional[String]())


def _runs(version: String, installer: String) -> RunningReport:
    """A daemon `0.2.0` running `web` at `version` with `installer`."""
    var services = List[ServiceReport]()
    services.append(_service("web", version, installer))
    return RunningReport(String("hostkeeper"), String("0.2.0"), services^)


def _two(web_installer: String, db_installer: String) -> RunningReport:
    """The daemon with the services `db` and `web`, in that order, each with the installer given."""
    var services = List[ServiceReport]()
    services.append(_service("db", "9.1", db_installer))
    services.append(_service("web", "1.0", web_installer))
    return RunningReport(String("hostkeeper"), String("0.2.0"), services^)


def _same_service(a: ServiceReport, b: ServiceReport) -> Bool:
    if a.service != b.service or a.version != b.version or a.installer != b.installer:
        return False
    if Bool(a.updating) != Bool(b.updating):
        return False
    return not Bool(a.updating) or a.updating.value() == b.updating.value()


def _same(a: RunningReport, b: RunningReport) -> Bool:
    if a.agent_name != b.agent_name or a.agent_version != b.agent_version or len(a.services) != len(b.services):
        return False
    for i in range(len(a.services)):
        if not _same_service(a.services[i], b.services[i]):
            return False
    return True


def _enrolled(mut store: Store, host: String) raises -> EnrolledHost:
    var held = store.enrolled_host(host_id(host))
    if not held:
        raise Error("not enrolled: " + host)
    return held.take()


def _assert_runs(mut store: Store, host: String, expected: RunningReport, at: UInt64, label: String) raises:
    """What `store` answers for `host`: it runs `expected`, noted at `at`."""
    var held = _enrolled(store, host)
    assert_true(Bool(held.running), label)
    assert_true(_same(held.running.value(), expected), label)
    assert_true(Bool(held.running_unix), label)
    assert_equal(held.running_unix.value(), at, label)


def _assert_nothing_run(mut store: Store, host: String, label: String) raises:
    var held = _enrolled(store, host)
    assert_false(Bool(held.running), label)
    assert_false(Bool(held.running_unix), label)


def _running_at(mut store: Store, host: String) raises -> UInt64:
    var held = _enrolled(store, host)
    if not held.running_unix:
        raise Error("no time noted for " + host)
    return held.running_unix.value()


def _noting_fails(mut store: Store, host: String, report: RunningReport, now: UInt64) raises -> Bool:
    """Whether noting what `host` runs fails with the failure the fake was told to inject."""
    try:
        note_running(store, host_id(host), report, now)
    except e:
        return "injected failure at operation" in String(e)
    return False


def _hex2(n: Int) -> String:
    var digits = "0123456789abcdef"
    var bytes = digits.as_bytes()
    return String(chr(Int(bytes[n // 16]))) + String(chr(Int(bytes[n % 16])))


def _bmc(last: Int, mac: Int) -> Optional[RunningBmc]:
    """The BMC at `192.0.2.<last>` with the MAC `0c:c4:7a:00:00:<mac>`, as a daemon reports it."""
    return Optional[RunningBmc](RunningBmc(String("192.0.2.") + String(last), String("0c:c4:7a:00:00:") + _hex2(mac), UInt64(0)))


def _assert_bmc(mut store: Store, host: String, last: Int, mac: Int, at: UInt64, label: String) raises:
    var held = _enrolled(store, host)
    assert_true(Bool(held.bmc), label)
    assert_equal(held.bmc.value().ip, String("192.0.2.") + String(last), label)
    assert_equal(held.bmc.value().mac, String("0c:c4:7a:00:00:") + _hex2(mac), label)
    assert_equal(held.bmc.value().at_unix, at, label)


def _assert_no_bmc(mut store: Store, host: String, label: String) raises:
    var held = _enrolled(store, host)
    assert_false(Bool(held.bmc), label)


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    for b in text.as_bytes():
        out.append(b)
    return out^


def _varint(mut out: List[UInt8], value: UInt64):
    var rest = value
    while rest >= 0x80:
        out.append(UInt8((rest & 0x7F) | 0x80))
        rest = rest >> 7
    out.append(UInt8(rest))


def _field_varint(mut out: List[UInt8], number: Int, value: UInt64):
    _varint(out, UInt64(number << 3))
    _varint(out, value)


def _field_bytes(mut out: List[UInt8], number: Int, value: List[UInt8]):
    _varint(out, UInt64((number << 3) | 2))
    _varint(out, UInt64(len(value)))
    for b in value:
        out.append(b)


def _scan(bytes: List[UInt8], drop: Int, mut kept: List[UInt8]) raises -> List[Int]:
    """The field numbers of the protobuf message `bytes` in order; `kept` receives the bytes of every field but `drop`."""
    var seen = List[Int]()
    var at = 0
    while at < len(bytes):
        var start = at
        var tag = 0
        var shift = 0
        while True:
            var b = Int(bytes[at])
            at += 1
            tag |= (b & 0x7F) << shift
            shift += 7
            if b & 0x80 == 0:
                break
        var wire = tag & 7
        if wire == 0:
            while Int(bytes[at]) & 0x80 != 0:
                at += 1
            at += 1
        elif wire == 2:
            var length = 0
            shift = 0
            while True:
                var b = Int(bytes[at])
                at += 1
                length |= (b & 0x7F) << shift
                shift += 7
                if b & 0x80 == 0:
                    break
            at += length
        elif wire == 1:
            at += 8
        elif wire == 5:
            at += 4
        else:
            raise Error("wire type " + String(wire) + " is not in these records")
        seen.append(tag >> 3)
        if tag >> 3 != drop:
            for i in range(start, at):
                kept.append(bytes[i])
    return seen^


def _has(numbers: List[Int], number: Int) -> Bool:
    for n in numbers:
        if n == number:
            return True
    return False


def _assert_bytes(got: List[UInt8], want: List[UInt8], label: String) raises:
    assert_equal(len(got), len(want), label)
    for i in range(len(got)):
        assert_equal(got[i], want[i], label)


# Proves: what a host runs is absent until said, written when the daemon's version, a service's version, installer or set,
# changes (each stamped with the time of the heartbeat that changed it) and not when only the time does, kept by a second
# store over the same records, not given to another host, and written beside the first heartbeat without disturbing it.
# Catches: a record that is not written; one written again for the time alone (which would write the host record at every
# heartbeat); one that keeps the time of the latest heartbeat instead of the one that changed it; a change of version,
# installer, service set or daemon that is not written; one noted for a host given to another; one kept in memory only;
# the record written over the first heartbeat.
def test_what_a_host_runs_is_written_when_it_changes_and_not_for_the_time_alone() raises:
    var records = MemoryRecords()
    var store = _store(records)
    _enroll(store, HostKey.new(), "m-1", "web-1", False)
    _enroll(store, HostKey.new(), "m-2", "web-2", False)
    var web = host_id("web-1")
    note_heartbeat(store, web, NOW + 10)
    _assert_nothing_run(store, "web-1", "nothing said yet")

    note_running(store, web, _runs("1.0", "deb"), NOW + 60)
    _assert_runs(store, "web-1", _runs("1.0", "deb"), NOW + 60, "first")
    note_running(store, web, _runs("1.0", "deb"), NOW + 75)
    assert_equal(_running_at(store, "web-1"), NOW + 60, "the time alone")

    note_running(store, web, _runs("1.1", "deb"), NOW + 90)
    _assert_runs(store, "web-1", _runs("1.1", "deb"), NOW + 90, "a new version")
    note_running(store, web, _runs("1.1", "hostkeeper-archive"), NOW + 105)
    _assert_runs(store, "web-1", _runs("1.1", "hostkeeper-archive"), NOW + 105, "a new installer")
    var more = _runs("1.1", "hostkeeper-archive")
    more.services.append(_service("db", "9.1", "deb"))
    note_running(store, web, more, NOW + 120)
    _assert_runs(store, "web-1", more, NOW + 120, "a new service")
    var newer = more.copy()
    newer.agent_version = String("0.3.0")
    note_running(store, web, newer, NOW + 135)
    _assert_runs(store, "web-1", newer, NOW + 135, "a new daemon")

    _assert_nothing_run(store, "web-2", "another host")
    var reopened = _store(records)
    _assert_runs(reopened, "web-1", newer, NOW + 135, "a second store")
    var held = _enrolled(reopened, "web-1")
    assert_true(Bool(held.first_heartbeat_unix))
    assert_equal(held.first_heartbeat_unix.value(), NOW + 10)


# Proves: a service whose installer a heartbeat could not tell (empty) keeps the installer the record held for it, a held
# installer is not given to another service, and a report that tells nothing new writes nothing.
# Catches: an unknown installer written over a known one, a held installer given to another service, and an installer that
# was never known invented.
def test_a_service_whose_installer_is_not_known_keeps_the_one_the_record_holds() raises:
    var store = _store(MemoryRecords())
    _enroll(store, HostKey.new(), "m-1", "web-1", False)
    var web = host_id("web-1")

    note_running(store, web, _two("deb", ""), NOW + 60)
    var held = _enrolled(store, "web-1")
    assert_true(_same(held.running.value(), _two("deb", "")))
    note_running(store, web, _two("", "rpm"), NOW + 75)
    _assert_runs(store, "web-1", _two("deb", "rpm"), NOW + 75, "web keeps deb, db learns rpm")
    note_running(store, web, _two("", ""), NOW + 90)
    _assert_runs(store, "web-1", _two("deb", "rpm"), NOW + 75, "nothing changed")


# Proves: a re-enrollment, by a renewal of the same host or by a new key that takes the id over, clears what the host ran
# before the approval, and what it runs is written again after it; a repost of a renewal clears nothing.
# Catches: a re-enrollment keeping what the host ran before the approval, in the record or in memory.
def test_every_approval_of_the_host_clears_what_it_runs() raises:
    var clock = SettableClock(NOW)
    var ca = fixture_ca(clock)
    var store = _store(MemoryRecords())
    var key = HostKey.new()
    _enroll(store, key, "m-1", "web-1", False)
    var web = host_id("web-1")
    note_running(store, web, _runs("1.0", "deb"), NOW + 60)

    _ = issue(store, ca, key.key_hash())
    var renewing = post(store, renewal_request(key, "m-1", "web-1"), NOW + 100)
    assert_equal(_running_at(store, "web-1"), NOW + 60, "a repost")
    _ = approve(store, renewing.view.request_id, key.key_hash(), decision("web-1", False), NOW + 100)
    _assert_nothing_run(store, "web-1", "after a renewal")
    note_running(store, web, _runs("1.0", "deb"), NOW + 200)
    assert_equal(_running_at(store, "web-1"), NOW + 200, "written again")

    _enroll(store, HostKey.new(), "m-9", "web-1", True)
    _assert_nothing_run(store, "web-1", "after a new key")
    note_running(store, web, _runs("1.0", "deb"), NOW + 300)
    assert_equal(_running_at(store, "web-1"), NOW + 300)


# Proves: a report for a host id never approved is accepted and records nothing: no host record is made for it.
# Catches: a report of a host id never approved refused, or making a host record for it.
def test_a_host_never_approved_records_nothing_it_runs() raises:
    var records = MemoryRecords()
    var store = _store(records)
    _ = post(store, new_request(HostKey.new(), "m-1"), NOW)
    note_running(store, host_id("web-1"), _runs("1.0", "deb"), NOW + 60)
    assert_false(Bool(records.host(host_id("web-1"))))


# Proves: a report that says what was said last touches the records not at all (the fake's count of calls does not move);
# one that changes something is written; a first write that fails is not remembered as written; the memory holds the last
# record only; an approval of the host id forgets it, so the next record is written.
# Catches: every report taking the store's lock and reading the host record; a host remembered as running something past a
# write that failed or past an approval; a report after a change answered from the memory of the one before it.
def test_a_report_that_changes_nothing_touches_no_record_until_something_changes() raises:
    var records = MemoryRecords()
    var store = _store(records)
    _enroll(store, HostKey.new(), "m-1", "web-1", False)
    var web = host_id("web-1")

    # Noting takes the lock (1), reads the host record (2), then writes it anew (3): that fails.
    records.fail_at(records.count() + 3)
    assert_true(_noting_fails(store, "web-1", _runs("1.0", "deb"), NOW + 50))
    _assert_nothing_run(store, "web-1", "not written")
    note_running(store, web, _runs("1.0", "deb"), NOW + 60)
    var before = records.count()
    note_running(store, web, _runs("1.0", "deb"), NOW + 75)
    assert_equal(records.count(), before, "answered from memory")
    note_running(store, web, _runs("1.1", "deb"), NOW + 90)
    assert_true(records.count() != before, "a change is written")
    assert_equal(_running_at(store, "web-1"), NOW + 90)
    before = records.count()
    note_running(store, web, _runs("1.0", "deb"), NOW + 100)
    assert_true(records.count() != before, "the memory holds the last record only")

    _enroll(store, HostKey.new(), "m-9", "web-1", True)
    note_running(store, web, _runs("1.0", "deb"), NOW + 300)
    assert_equal(_running_at(store, "web-1"), NOW + 300)


# Proves: a second store over records that already hold what the host runs reads it once and then answers from memory: the
# time noted stays that of the first write.
# Catches: a store that already holds what the host runs (a restarted coordinator's) writing it again at the first heartbeat.
def test_a_second_store_that_holds_the_record_does_not_write_it_again() raises:
    var records = MemoryRecords()
    var store = _store(records)
    _enroll(store, HostKey.new(), "m-1", "web-1", False)
    var web = host_id("web-1")
    note_running(store, web, _runs("1.0", "deb"), NOW + 60)
    var reopened = _store(records)
    note_running(reopened, web, _runs("1.0", "deb"), NOW + 500)
    assert_equal(_running_at(reopened, "web-1"), NOW + 60)


# Proves: the enrolled ids are the approved hosts that are not denied, in host-id order, and an enrolled host answers its role.
# Catches: an enrolled host listed without its role, a denied host among the enrolled ids, a host id never approved among
# them, and ids out of host-id order.
def test_the_enrolled_ids_are_the_approved_hosts_that_are_not_denied() raises:
    var store = _store(MemoryRecords())
    _enroll(store, HostKey.new(), "m-2", "web-2", False)
    _enroll(store, HostKey.new(), "m-1", "web-1", False)
    _enroll(store, HostKey.new(), "m-3", "web-3", False)
    _ = post(store, new_request(HostKey.new(), "m-4"), NOW)
    _ = deny(store, host_id("web-3"))
    var ids = store.enrolled_host_ids()
    assert_equal(len(ids), 2)
    assert_equal(ids[0].as_str(), "web-1")
    assert_equal(ids[1].as_str(), "web-2")
    var held = _enrolled(store, "web-1")
    assert_equal(held.role.as_str(), "web")


# Proves: a host record of the release before (no field 10) reads with no record of what the host runs and its other fields
# intact, and the record this release writes with what the host runs, read by a reader that knows only the older fields, is
# the older message as it was.
# Catches: a host record of the release before read with a record of what the host runs; a record that adds more than field
# 10, so one release refuses what the other wrote or writes it back changed.
def test_the_host_record_is_compatible_with_the_release_before_in_both_directions() raises:
    var before = List[UInt8]()
    _field_varint(before, 1, 1)
    _field_bytes(before, 2, _bytes("web-1"))
    var seven = List[UInt8]()
    for _ in range(32):
        seven.append(7)
    _field_bytes(before, 3, seven)
    # The binary encoder writes the fields that hold their default (machine id, duplicate, host group) too.
    _field_bytes(before, 4, List[UInt8]())
    _field_bytes(before, 5, _bytes("web"))
    _field_varint(before, 7, 0)
    _field_varint(before, 9, NOW)
    _field_bytes(before, 11, List[UInt8]())
    var read = decode_proto[Host](before.copy())
    assert_false(Bool(read.running))
    assert_true(Bool(read.first_serving_unix))
    assert_equal(read.first_serving_unix.value(), NOW)
    assert_equal(read.host_id, "web-1")

    var services = List[RunningService]()
    services.append(RunningService(String("web"), String("1.0"), String("deb"), Optional[String]()))
    var now = Host(
        UInt32(1),
        String("web-1"),
        seven.copy(),
        String(),
        String("web"),
        List[String](),
        False,
        Optional[UInt64](),
        Optional[UInt64](NOW),
        Optional[Running](
            Running(String("hostkeeper"), String("0.2.0"), services^, NOW + 60, Optional[RunningBmc]())
        ),
        String(),
        Optional[String](),
        Optional[UInt64](),
    )
    var bytes = encode_proto(now)
    var older = List[UInt8]()
    var fields = _scan(bytes, 10, older)
    assert_true(_has(fields, 10), "field 10 is on the wire")
    _assert_bytes(older, before, "the release before reads it intact")


# Proves: the version a service is updating to is written, kept by a second store, and cleared when it alone changes: a
# heartbeat that changes only `updating` (some to none, the update done) is written, with the time of that heartbeat.
# Catches: the version a service is being updated to dropped by the record (a restarted coordinator would then hold no update
# slot for it), kept in memory only, or a heartbeat that changes only `updating` swallowed by the equal-record shortcut so
# the record keeps saying the host is still updating.
def test_the_version_a_service_is_updating_to_is_written_kept_and_cleared_when_it_alone_changes() raises:
    var records = MemoryRecords()
    var store = _store(records)
    _enroll(store, HostKey.new(), "m-1", "web-1", False)
    var web = host_id("web-1")

    var updating = _runs("1.0", "deb")
    updating.services[0].updating = Optional[String]("1.1")
    note_running(store, web, updating, NOW + 10)
    _assert_runs(store, "web-1", updating, NOW + 10, "written")
    var reopened = _store(records)
    _assert_runs(reopened, "web-1", updating, NOW + 10, "kept by a second store")

    note_running(store, web, updating, NOW + 20)
    assert_equal(_running_at(store, "web-1"), NOW + 10, "the time alone")

    note_running(store, web, _runs("1.0", "deb"), NOW + 30)
    _assert_runs(store, "web-1", _runs("1.0", "deb"), NOW + 30, "only updating changed, and it is written")
    var third = _store(records)
    _assert_runs(third, "web-1", _runs("1.0", "deb"), NOW + 30, "and kept")


# Proves: a service record of the release before (no field 4) reads as not updating with its other fields intact, and the
# record this release writes while updating, read by a reader that knows only the older fields, is the older message.
# Catches: a service record of the release before read as updating, or one that this release writes refused by, or read
# changed by, an older reader.
def test_the_running_service_record_is_compatible_with_the_release_before_in_both_directions() raises:
    var before = List[UInt8]()
    _field_bytes(before, 1, _bytes("web"))
    _field_bytes(before, 2, _bytes("1.0"))
    _field_bytes(before, 3, _bytes("deb"))
    var read = decode_proto[RunningService](before.copy())
    assert_false(Bool(read.updating))
    assert_equal(read.version, "1.0")

    var now = RunningService(String("web"), String("1.0"), String("deb"), Optional[String]("1.1"))
    var bytes = encode_proto(now)
    var older = List[UInt8]()
    var fields = _scan(bytes, 4, older)
    assert_true(_has(fields, 4), "field 4 is on the wire")
    _assert_bytes(older, before, "the release before reads it intact")


# Proves: a BMC is absent until reported; it is written when the address or the MAC changes (a new address and a new MAC each
# written) and not for the time alone, stamped with the time of the report that first named it; a rewrite of what the host
# runs keeps it, and a BMC report keeps what the host runs and when it was noted; a second store over the records reads it.
# Catches: a report that is not written, one written again for the time alone, one that keeps the time of the latest heartbeat
# instead of the one that first reported it, a new address or MAC that is not written, one kept in memory only, and a BMC lost
# when what the host runs is rewritten, or what it runs lost when the BMC is.
def test_a_bmc_is_written_when_it_changes_and_kept_by_a_rewrite_of_what_the_host_runs() raises:
    var records = MemoryRecords()
    var store = _store(records)
    _enroll(store, HostKey.new(), "m-1", "web-1", False)
    var web = host_id("web-1")
    note_running(store, web, _runs("1.0", "deb"), NOW + 10)
    _assert_no_bmc(store, "web-1", "nothing reported yet")

    note_bmc(store, web, _bmc(12, 1), NOW + 20)
    note_bmc(store, web, _bmc(12, 1), NOW + 35)
    _assert_bmc(store, "web-1", 12, 1, NOW + 20, "the first report's time")

    note_running(store, web, _runs("1.1", "deb"), NOW + 50)
    _assert_bmc(store, "web-1", 12, 1, NOW + 20, "kept by a rewrite of what runs")
    _assert_runs(store, "web-1", _runs("1.1", "deb"), NOW + 50, "what runs is the rewrite")

    note_bmc(store, web, _bmc(40, 1), NOW + 65)
    _assert_bmc(store, "web-1", 40, 1, NOW + 65, "a new address")
    _assert_runs(store, "web-1", _runs("1.1", "deb"), NOW + 50, "what runs is kept")

    note_bmc(store, web, _bmc(40, 2), NOW + 80)
    var reopened = _store(records)
    _assert_bmc(reopened, "web-1", 40, 2, NOW + 80, "a new MAC, kept in the records")


# Proves: a BMC report for a host id never approved is accepted and writes no host record; one before the host runs anything
# records nothing, and is not remembered as written, so the one after the host runs something is written.
# Catches: a report of a host id never approved refused, or making a host record for it, and a report before the host runs
# anything written (as a record of a host that runs nothing) or remembered as written.
def test_no_bmc_is_recorded_before_the_host_runs_anything_or_for_a_host_never_approved() raises:
    var records = MemoryRecords()
    var store = _store(records)
    note_bmc(store, host_id("web-9"), _bmc(12, 1), NOW)
    assert_false(Bool(records.host(host_id("web-9"))))

    _enroll(store, HostKey.new(), "m-1", "web-1", False)
    var web = host_id("web-1")
    note_bmc(store, web, _bmc(12, 1), NOW + 10)
    var held = _enrolled(store, "web-1")
    assert_false(Bool(held.running))
    assert_false(Bool(held.bmc))

    note_running(store, web, _runs("1.0", "deb"), NOW + 20)
    note_bmc(store, web, _bmc(12, 1), NOW + 25)
    _assert_bmc(store, "web-1", 12, 1, NOW + 25, "written once the host runs something")


def _bmc_fails(mut store: Store, host: String, bmc: Optional[RunningBmc], now: UInt64) raises -> Bool:
    try:
        note_bmc(store, host_id(host), bmc, now)
    except e:
        return "injected failure at operation" in String(e)
    return False


# Proves: a BMC report that says what was said last touches the records not at all; one that fails at its write is not
# remembered as written; an approval of the host id forgets it, so the next report is written with its own time.
# Catches: every report taking the store's lock and reading the host record, a BMC remembered past a write that failed or past
# an approval (its next report never written).
def test_a_bmc_report_that_changes_nothing_touches_no_record_until_something_changes() raises:
    var records = MemoryRecords()
    var store = _store(records)
    _enroll(store, HostKey.new(), "m-1", "web-1", False)
    var web = host_id("web-1")
    note_running(store, web, _runs("1.0", "deb"), NOW + 10)

    # Noting takes the lock (1), reads the host record (2), then writes it anew (3): that fails.
    records.fail_at(records.count() + 3)
    assert_true(_bmc_fails(store, "web-1", _bmc(12, 1), NOW + 20))
    _assert_no_bmc(store, "web-1", "not written")
    note_bmc(store, web, _bmc(12, 1), NOW + 30)
    var before = records.count()
    note_bmc(store, web, _bmc(12, 1), NOW + 45)
    assert_equal(records.count(), before, "answered from memory")

    _enroll(store, HostKey.new(), "m-9", "web-1", True)
    note_running(store, web, _runs("1.0", "deb"), NOW + 300)
    _assert_no_bmc(store, "web-1", "an approval clears it")
    note_bmc(store, web, _bmc(12, 1), NOW + 310)
    _assert_bmc(store, "web-1", 12, 1, NOW + 310, "written again")


# Proves: a kept BMC whose address or MAC does not read is answered as no BMC (not an error), and the next report writes over
# it.
# Catches: a kept BMC whose address or MAC does not read answered as some BMC (or refusing the host's read), and then not
# written over by the next report.
def test_a_kept_bmc_that_does_not_read_is_none_and_written_over() raises:
    var bad_ips = List[String]()
    var bad_macs = List[String]()
    bad_ips.append("not an address")
    bad_macs.append("0c:c4:7a:00:00:01")
    bad_ips.append("192.0.2.12")
    bad_macs.append("0c:c4")
    for n in range(len(bad_ips)):
        var records = MemoryRecords()
        var store = _store(records)
        _enroll(store, HostKey.new(), "m-1", "web-1", False)
        var web = host_id("web-1")
        note_running(store, web, _runs("1.0", "deb"), NOW + 10)
        var host = records.host(web).value().copy()
        host.running.value().bmc = Optional[RunningBmc](RunningBmc(bad_ips[n].copy(), bad_macs[n].copy(), NOW + 5))
        var writes = List[Record]()
        writes.append(Record.of_host(web, host^))
        records.commit(List[Seen](), writes^)
        var reopened = _store(records)
        _assert_no_bmc(reopened, "web-1", bad_ips[n] + " " + bad_macs[n])
        note_bmc(reopened, web, _bmc(12, 1), NOW + 20)
        _assert_bmc(reopened, "web-1", 12, 1, NOW + 20, "written over")


# Proves: a running record of the release before (no field 5) reads with no BMC and its other fields intact, and the record
# this release writes with a BMC, read by a reader that knows only the older fields, is the older message.
# Catches: a record of the release before read with a BMC, or one that this release writes refused by, or read changed by, a
# reader that does not know field 5.
def test_the_running_record_is_compatible_with_the_release_before_in_both_directions() raises:
    var before = List[UInt8]()
    _field_bytes(before, 1, _bytes("hostkeeper"))
    _field_bytes(before, 2, _bytes("0.2.0"))
    _field_varint(before, 4, NOW)
    var read = decode_proto[Running](before.copy())
    assert_false(Bool(read.bmc))
    assert_equal(read.at_unix, NOW)

    var now = Running(
        String("hostkeeper"),
        String("0.2.0"),
        List[RunningService](),
        NOW,
        Optional[RunningBmc](RunningBmc(String("192.0.2.12"), String("0c:c4:7a:00:00:01"), NOW)),
    )
    var bytes = encode_proto(now)
    var older = List[UInt8]()
    var fields = _scan(bytes, 5, older)
    assert_true(_has(fields, 5), "field 5 is on the wire")
    _assert_bytes(older, before, "the release before reads it intact")


# Proves: a second store over records that already hold the BMC does not write the host record again for it, and the time of
# the report that first named it stays.
# Catches: a store with nothing in memory (a coordinator restarted, or another one on the same store) writing the record
# again for a BMC it already holds, or moving the time of the report that first named it.
def test_a_second_store_that_holds_the_bmc_does_not_write_it_again() raises:
    var records = MemoryRecords()
    var store = _store(records)
    _enroll(store, HostKey.new(), "m-1", "web-1", False)
    var web = host_id("web-1")
    note_running(store, web, _runs("1.0", "deb"), NOW + 10)
    note_bmc(store, web, _bmc(12, 1), NOW + 20)
    var written = encode_proto(records.host(web).value())
    var reopened = _store(records)
    note_bmc(reopened, web, _bmc(12, 1), NOW + 90)
    _assert_bytes(encode_proto(records.host(web).value()), written, "the host record is as it was")
    _assert_bmc(reopened, "web-1", 12, 1, NOW + 20, "the first report's time")


# Proves: the memory of a BMC lapses after BMC_REMEMBERED_SECS (600): one second short of it a report is answered from memory
# (no call to the records) though another writer dropped the BMC; at it, the host record is read and the BMC written again;
# a time before the memory's is not answered from it.
# Catches: a BMC remembered for ever, so that a record another writer changed (another coordinator, or a release before this
# one that dropped the BMC when it rewrote what the host runs) is never written again while the host keeps reporting the same
# BMC; and one forgotten at once (a read at every heartbeat).
def test_a_bmc_another_writer_dropped_is_written_again_once_the_memory_of_it_lapses() raises:
    var records = MemoryRecords()
    var store = _store(records)
    _enroll(store, HostKey.new(), "m-1", "web-1", False)
    var web = host_id("web-1")
    note_running(store, web, _runs("1.0", "deb"), NOW + 10)
    note_bmc(store, web, _bmc(12, 1), NOW + 20)

    var host = records.host(web).value().copy()
    host.running.value().bmc = Optional[RunningBmc]()
    var writes = List[Record]()
    writes.append(Record.of_host(web, host^))
    records.commit(List[Seen](), writes^)

    var before = records.count()
    note_bmc(store, web, _bmc(12, 1), NOW + 20 + BMC_REMEMBERED_SECS - 1)
    assert_equal(records.count(), before, "answered from memory")
    _assert_no_bmc(store, "web-1", "the other writer's record is still read")
    note_bmc(store, web, _bmc(12, 1), NOW + 20 + BMC_REMEMBERED_SECS)
    _assert_bmc(store, "web-1", 12, 1, NOW + 20 + BMC_REMEMBERED_SECS, "written again")
    assert_equal(BMC_REMEMBERED_SECS, UInt64(600))
    before = records.count()
    note_bmc(store, web, _bmc(12, 1), NOW + 5)
    assert_true(records.count() != before, "a time before the memory's is not answered from it")


# Proves: a report of no BMC, one whose address is no IP address and one whose MAC is no MAC address are each accepted and
# record nothing: no operation of the records is made for them and the host still has no BMC.
# Catches: a BMC report that is no BMC written into the host's record, or refused and so failing a heartbeat.
def test_a_bmc_report_that_names_no_bmc_no_address_or_no_mac_records_nothing() raises:
    var records = MemoryRecords()
    var store = _store(records)
    _enroll(store, HostKey.new(), "m-1", "web-1", False)
    var web = host_id("web-1")
    note_running(store, web, _runs("1.0", "deb"), NOW + 10)
    var before = records.count()
    note_bmc(store, web, Optional[RunningBmc](), NOW + 20)
    note_bmc(store, web, Optional[RunningBmc](RunningBmc(String("not an address"), String("0c:c4:7a:00:00:01"), UInt64(0))), NOW + 20)
    note_bmc(store, web, Optional[RunningBmc](RunningBmc(String("192.0.2.1"), String("not a mac"), UInt64(0))), NOW + 20)
    assert_equal(records.count(), before)
    _assert_no_bmc(store, "web-1", "none of the three reports was recorded")


# Proves: what the store remembers of each host is its own: an approval of a host id forgets what was noted of that host id
# (its first heartbeat, first serving heartbeat, what it runs and its BMC) and not of another, so the other host's later notes
# are answered from memory with no operation of the records, and the forgotten host's are written.
# Catches: an approval of one host id that makes the store forget every host, or that leaves what it noted of that host.
def test_forgetting_a_host_keeps_what_the_store_noted_of_the_others() raises:
    var records = MemoryRecords()
    var store = _store(records)
    _enroll(store, HostKey.new(), "m-1", "web-1", False)
    _enroll(store, HostKey.new(), "m-2", "web-2", False)
    var one = host_id("web-1")
    var two = host_id("web-2")
    note_heartbeat(store, one, NOW + 1)
    note_heartbeat(store, two, NOW + 1)
    note_serving(store, one, NOW + 2)
    note_serving(store, two, NOW + 2)
    note_running(store, one, _runs("1.0", "deb"), NOW + 3)
    note_running(store, two, _runs("1.0", "deb"), NOW + 3)
    note_bmc(store, one, _bmc(12, 1), NOW + 4)
    note_bmc(store, two, _bmc(13, 2), NOW + 4)

    store.forget(one)
    var before = records.count()
    note_heartbeat(store, two, NOW + 10)
    note_serving(store, two, NOW + 10)
    note_running(store, two, _runs("1.0", "deb"), NOW + 10)
    note_bmc(store, two, _bmc(13, 2), NOW + 10)
    assert_equal(records.count(), before, "the other host's notes are answered from memory")
    note_heartbeat(store, one, NOW + 10)
    assert_true(records.count() != before, "the forgotten host's note is written")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
