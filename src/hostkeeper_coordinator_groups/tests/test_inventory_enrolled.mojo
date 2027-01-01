# =============================================================================
# test_inventory_enrolled.mojo -- the inventory record the coordinator writes for a host enrolled without one.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/enrollment/tests/recorded.rs (the module is inventory_enrolled.rs): the record written
# at an operator's approval of a host no record matches (a Mac of the bootstrap package, by its serial; a server, by its
# universally administered MACs), and at the start for every host enrolled before that no record matches; never beside a record
# that matches, holds the host id, a MAC or the serial; once however often it runs; and a host's place moved to its new record.
# Differences: the approval itself (the operator's call, the request it approves and the host's `Hosts.Get`) is the enrollment's,
# step H10, so the tests call `record_approved` with the host the enrollment fake holds as approved, and `record_unrecorded` at
# the start. Ported in part: `a_mac_approved_with_no_record_is_recorded_from_its_claims` is ported without its last assertion, that
# a second key claiming the Mac's serial waits for an operator, matched to the record (the approval's). Not ported: the approvals
# that name a rack or take over a host id (`an_approval_with_a_rack_places_the_record_it_writes`), which are the approval's. The
# store that refuses the layout alone is not a switch of the fake backend, so the move that cannot be made is a backend that
# refuses every commit once the record is written; an enrollment store that cannot be read is the fake's `break_reads`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.fake import audit_failure, store_failure
from hostkeeper_coordinator_store.layout import Layout
from hostkeeper_coordinator_store.errors_layout import LayoutError
from hostkeeper_coordinator_store.layout_types import Kind, Subject

from hostkeeper_coordinator_groups.claims import Claims
from hostkeeper_coordinator_groups.seams import EnrolledHost
from hostkeeper_coordinator_groups.inventory_calls import show_inventory
from hostkeeper_coordinator_groups.inventory_enrolled import (
    MAC_NOTES,
    NOTES,
    WHEN_APPROVED,
    WHEN_START,
    claimed_record,
    place_with_record,
    record_approved,
    record_unrecorded,
    when_reason,
)
from hostkeeper_coordinator_groups.inventory_match import RecordIndex
from hostkeeper_coordinator_groups.layout_store import LayoutEdit
from hostkeeper_coordinator_groups.sled_edit import placement
from hostkeeper_coordinator_groups.testing_inventory import (
    Inv,
    add_of,
    blank_host,
    enrolled_by,
    shown,
    strs,
)
from hostkeeper_coordinator_groups.testing_layout import host, placed, small, subject

comptime DATA = "0c:c4:7a:00:00:02"
"""A server's data MAC, universally administered."""
comptime BMC = "0c:c4:7a:00:00:01"
"""The server's BMC MAC."""
comptime BRIDGE = "02:42:ac:11:00:02"
"""A locally administered MAC (a container bridge's), which no record is written with."""
comptime SERIAL = "C02X1"


struct _Install(LayoutEdit):
    """The layout a test starts from: the edit that replaces the held layout."""

    var layout: Layout

    def __init__(out self, var layout: Layout):
        self.layout = layout^

    def apply(mut self, held: Layout) raises LayoutError -> Layout:
        return self.layout.copy()


def _mac(host_id: String) raises -> EnrolledHost:
    """A Mac of the bootstrap package approved as `host_id`: it claims its serial and nothing else."""
    return enrolled_by(host_id, Claims(List[String](), "", SERIAL), 1_800_000_100)


def _server(host_id: String, var addresses: List[String], bmc: String) raises -> EnrolledHost:
    """A server approved as `host_id` that claims `addresses` and the BMC MAC `bmc`."""
    return enrolled_by(host_id, Claims(addresses^, bmc), 1_800_000_100)


def _records(mut inv: Inv) raises -> String:
    """Every record as `host:by:macs:bmc:serial:notes:added:until;`."""
    var all = inv.list(0, "")
    var text = String()
    for i in range(len(all.records)):
        var r = all.records[i].copy()
        text += r.host_id + ":" + r.added_by + ":"
        for j in range(len(r.data_macs)):
            text += r.data_macs[j] + ","
        text += ":" + r.bmc_mac + ":" + r.serial + ":" + r.notes + ":" + String(r.added_unix) + ":" + String(r.approve_until_unix) + ";"
    return text^


def _written(host_id: String, macs: String, bmc: String, serial: String, notes: String, at: UInt64) -> String:
    """`_records`' text of a record the coordinator wrote at `at`: closed and with no role."""
    return host_id + ":coordinator:" + macs + ":" + bmc + ":" + serial + ":" + notes + ":" + String(at) + ":0;"


def _record_adds(world_audit: List[AuditEntry], skip: Int) -> String:
    """The `record_add` entries after the first `skip`, as `by:node:reason;`."""
    var out = String()
    for i in range(skip, len(world_audit)):
        if world_audit[i].action == "record_add":
            out += world_audit[i].by + ":" + world_audit[i].node_id.value() + ":" + world_audit[i].reason.or_else("") + ";"
    return out^


def _where(layout: Layout, who: Subject) -> String:
    """Where `who` stands in `layout`: its rack, lowest U and slot, or `none`."""
    var found = placement(layout, who)
    if not found:
        return String("none")
    return found.value().sled.rack + "/" + String(found.value().sled.u) + "/" + String(found.value().item.slot)


def _install(mut inv: Inv, var layout: Layout) raises:
    """The layout of the rig is `layout`."""
    var edit = _Install(layout^)
    inv.w.rig.c.layout.change(edit)


# Proves: a Mac that came through the bootstrap package (it claims its serial, and no record holds the serial), approved, is
# recorded from its claims: the record of its host id has its serial, no MAC, no group nor role, no window (closed), is added by
# `coordinator` with the notes that say it was recorded at enrollment and is a Mac, and is the record the Mac is enrolled against;
# the audit holds `record_add` by `coordinator` naming the serial. The host inventory of the Mac answers the record.
# Catches: the bootstrap Macs missing from the inventory (the record never written), a record written without its serial (which
# then matches nothing), and a record that names a group or has a window, which would approve a stranger claiming the serial.
def test_a_mac_approved_with_no_record_is_recorded_from_its_claims() raises:
    var inv = Inv()
    var now = inv.start()
    inv.w.enrolled.enroll_host(_mac("mac-1"))
    var before = len(inv.w.audit())
    assert_true(record_approved(inv.w.rig.c, inv.w.enrolled, "mac-1"))
    assert_equal(_records(inv), _written("mac-1", "", "", SERIAL, MAC_NOTES, now))
    assert_equal(
        _record_adds(inv.w.audit(), before),
        "coordinator:mac-1:" + when_reason(WHEN_APPROVED) + "; serial " + SERIAL + ";",
    )
    var shown_host = blank_host("mac-1")
    show_inventory(shown_host, inv.w.enrolled.enrolled_host("mac-1"), RecordIndex(inv.w.rig.c.core.ops.state().inventory.copy()))
    assert_equal(shown_host.inventory_record_id, "mac-1")
    assert_equal(shown_host.serial, SERIAL)
    assert_equal(inv.list(0, "").records[0].enrolled_host_id, "mac-1")


# Proves: a server approved with no record that matches it is recorded from its claims: its universally administered data MACs
# (not a bridge's locally administered MAC, nor an address that is no MAC, nor its BMC MAC), its BMC MAC, no serial, and the notes
# that say it was recorded at enrollment; the host is then enrolled against that record.
# Catches: a made-up MAC recorded (it repeats on other hosts and would refuse their records), the BMC MAC recorded as a data MAC,
# and a record the host does not match afterwards.
def test_a_server_approved_with_no_record_is_recorded_with_its_universal_macs() raises:
    var inv = Inv()
    var now = inv.start()
    inv.w.enrolled.enroll_host(_server("web-1", strs(DATA, BRIDGE, "192.0.2.5", BMC), BMC))
    assert_true(record_approved(inv.w.rig.c, inv.w.enrolled, "web-1"))
    assert_equal(_records(inv), _written("web-1", DATA + ",", BMC, "", NOTES, now))
    assert_equal(inv.list(0, "").records[0].enrolled_host_id, "web-1")


# Proves: an approval of a host a record matches writes no other record (the record stays as the operator added it, and the audit
# holds no `record_add` by `coordinator`); and a host whose claims hold neither a Mac serial nor a universally administered MAC is
# recorded by nothing.
# Catches: a second record written beside the one that matched, and a record written with neither a MAC nor a serial, which no host
# could match.
def test_a_matched_host_and_a_host_that_claims_nothing_recordable_get_no_record() raises:
    var inv = Inv()
    _ = inv.add(add_of("db-1", strs(DATA), ""))
    inv.w.enrolled.enroll_host(_server("db-1", strs(DATA), ""))
    inv.w.enrolled.enroll_host(_server("w-2", strs(BRIDGE), ""))
    var before = len(inv.w.audit())
    assert_false(record_approved(inv.w.rig.c, inv.w.enrolled, "db-1"))
    assert_false(record_approved(inv.w.rig.c, inv.w.enrolled, "w-2"))
    var all = inv.list(0, "").records.copy()
    assert_equal(len(all), 1)
    assert_equal(all[0].host_id, "db-1")
    assert_equal(all[0].added_by, "operator")
    assert_equal(_record_adds(inv.w.audit(), before), "")


# Proves: a host whose claims give a record that another record refuses is left without a record: a MAC another record holds
# (`record_conflict`: that record holds another BMC MAC, so it does not match the host), and a host id a record of other MACs holds
# (`record_exists`). Neither record is changed.
# Catches: a record written beside one that holds its MAC or its name, which would break the one-record-per-MAC and per-host-id
# rules every match rests on.
def test_a_claim_another_record_holds_leaves_the_host_unrecorded() raises:
    var inv = Inv()
    _ = inv.add(add_of("other", strs(DATA), "0c:c4:7a:00:00:a1"))
    _ = inv.add(add_of("w-3", strs("0c:c4:7a:00:00:31"), ""))
    inv.w.enrolled.enroll_host(_server("w-2", strs(DATA), BMC))
    inv.w.enrolled.enroll_host(_server("w-3", strs("0c:c4:7a:00:00:32"), ""))
    var held = _records(inv)
    var before = len(inv.w.audit())
    assert_false(record_approved(inv.w.rig.c, inv.w.enrolled, "w-2"))
    assert_false(record_approved(inv.w.rig.c, inv.w.enrolled, "w-3"))
    assert_equal(_records(inv), held)
    assert_equal(_record_adds(inv.w.audit(), before), "")


# Proves: at the start (`record_unrecorded`) every host enrolled before, approved without a record (a Mac by its serial, a server
# by its MACs), is recorded from its claims with the reason that says it was recorded at the start, and a host a record matches is
# not; the count answered is the records written; a second start writes nothing and audits nothing.
# Catches: the four bootstrap Macs enrolled before this release kept out of the inventory, a record written twice (or a second
# audit line) at each start, and a recorded host recorded again.
def test_the_start_records_every_enrolled_host_without_one_once() raises:
    var inv = Inv()
    var now = inv.start()
    _ = inv.add(add_of("db-1", strs(DATA), ""))
    inv.w.enrolled.enroll_host(_mac("mac-1"))
    inv.w.enrolled.enroll_host(_server("web-2", strs("0c:c4:7a:00:00:22"), ""))
    inv.w.enrolled.enroll_host(_server("db-1", strs(DATA), ""))
    var before = len(inv.w.audit())
    assert_equal(record_unrecorded(inv.w.rig.c, inv.w.enrolled), 2)
    var all = inv.list(0, "").records.copy()
    assert_equal(len(all), 3)
    assert_equal(all[0].host_id, "db-1")
    assert_equal(all[0].added_by, "operator")
    assert_true(all[0].enrolled)
    assert_equal(all[1].host_id, "mac-1")
    assert_equal(all[1].added_by, "coordinator")
    assert_true(all[1].enrolled)
    assert_equal(all[2].host_id, "web-2")
    assert_equal(all[2].added_by, "coordinator")
    assert_true(all[2].enrolled)
    assert_equal(
        _records(inv),
        String("db-1:operator:", DATA, ",:::", "", ":", all[0].added_unix, ":", all[0].approve_until_unix, ";")
        + _written("mac-1", "", "", SERIAL, MAC_NOTES, now)
        + _written("web-2", "0c:c4:7a:00:00:22,", "", "", NOTES, now),
    )
    assert_equal(
        _record_adds(inv.w.audit(), before),
        "coordinator:mac-1:" + when_reason(WHEN_START) + "; serial " + SERIAL + ";"
        + "coordinator:web-2:" + when_reason(WHEN_START) + "; data 0c:c4:7a:00:00:22;",
    )
    var after = len(inv.w.audit())
    assert_equal(record_unrecorded(inv.w.rig.c, inv.w.enrolled), 0)
    assert_equal(len(inv.w.audit()), after, "nothing audited")


# Proves: a host the layout places as itself (`host:<id>`) that the start records has its place moved to the record
# (`inventory:<id>`), on the same sled and slot, audited `layout_place` by `coordinator`; a start that records nothing moves
# nothing.
# Catches: a placed Mac shown unplaced, with its old place left as a server that is gone, once its record is written (the lab view
# joins a host with a record by the record's key).
def test_a_host_placed_as_itself_has_its_place_moved_to_its_new_record() raises:
    var inv = Inv()
    _install(inv, placed(small(), host("mac-1"), "rack-1", 3, 1))
    inv.w.enrolled.enroll_host(_mac("mac-1"))
    var before = len(inv.w.audit())
    assert_equal(record_unrecorded(inv.w.rig.c, inv.w.enrolled), 1)
    var layout = inv.w.rig.c.layout.snapshot()
    assert_equal(_where(layout, subject("mac-1")), "rack-1/3/0")
    assert_equal(_where(layout, host("mac-1")), "none")
    var log = inv.w.audit()
    assert_equal(log[len(log) - 1].by, "coordinator")
    assert_equal(log[len(log) - 1].action, "layout_place")
    assert_equal(log[len(log) - 1].reason.value(), "moved from host:mac-1 to its record")
    assert_true(len(log) > before)
    assert_equal(record_unrecorded(inv.w.rig.c, inv.w.enrolled), 0)
    assert_equal(_where(inv.w.rig.c.layout.snapshot(), subject("mac-1")), "rack-1/3/0")


# Proves: an approval whose host is placed as itself and recorded without a rack moves the place to the record, as the start does
# (the record is written, then the place moved).
# Catches: the move made only at the start, so a host approved again in a running coordinator is shown unplaced until the next
# start.
def test_an_approval_without_a_rack_moves_the_place_to_the_record() raises:
    var inv = Inv()
    _install(inv, placed(small(), host("mac-1"), "rack-1", 4, 1))
    inv.w.enrolled.enroll_host(_mac("mac-1"))
    assert_true(record_approved(inv.w.rig.c, inv.w.enrolled, "mac-1"))
    place_with_record(inv.w.rig.c, "mac-1")
    var layout = inv.w.rig.c.layout.snapshot()
    assert_equal(_where(layout, subject("mac-1")), "rack-1/4/0")
    assert_equal(_where(layout, host("mac-1")), "none")
    assert_equal(inv.list(0, "").records[0].serial, SERIAL)


# Proves: a record the store cannot write leaves the approval standing and the host without a record, so the next start writes
# it; a place the layout cannot move leaves the record written and the place as it was, and the next start does not move it (the
# host is recorded); a move whose audit line cannot be kept is still made.
# Catches: an approval refused, or a start stopped, because the inventory or the layout could not be written, and a record or a move
# half made.
def test_a_store_that_refuses_the_record_or_the_move_leaves_the_rest_standing() raises:
    var inv = Inv()
    _install(inv, placed(small(), host("mac-1"), "rack-1", 3, 1))
    inv.w.enrolled.enroll_host(_mac("mac-1"))
    inv.w.enrolled.enroll_host(_server("web-2", strs(DATA), ""))
    inv.w.rig.fake.refuse_ops(store_failure())
    assert_false(record_approved(inv.w.rig.c, inv.w.enrolled, "web-2"))
    assert_equal(record_unrecorded(inv.w.rig.c, inv.w.enrolled), 0)
    assert_equal(len(inv.w.rig.c.core.ops.state().inventory), 0)

    inv.w.rig.fake.heal()
    assert_true(record_approved(inv.w.rig.c, inv.w.enrolled, "mac-1"))
    inv.w.rig.fake.refuse(store_failure())
    place_with_record(inv.w.rig.c, "mac-1")
    var layout = inv.w.rig.c.layout.snapshot()
    assert_equal(_where(layout, host("mac-1")), "rack-1/3/0")
    assert_equal(_where(layout, subject("mac-1")), "none")
    inv.w.rig.fake.heal()
    assert_equal(record_unrecorded(inv.w.rig.c, inv.w.enrolled), 1, "web-2 only: mac-1 is recorded")
    assert_equal(_where(inv.w.rig.c.layout.snapshot(), host("mac-1")), "rack-1/3/0")

    inv.w.rig.fake.refuse_lines(audit_failure())
    place_with_record(inv.w.rig.c, "mac-1")
    var moved = inv.w.rig.c.layout.snapshot()
    assert_equal(_where(moved, subject("mac-1")), "rack-1/3/0")
    assert_equal(_where(moved, host("mac-1")), "none")


# Proves: when the enrollment store cannot be read, an approval writes no record and a start writes none and answers 0; once the
# store reads again, a start records both hosts.
# Catches: a failed read taken for "no host enrolled" that records nothing silently forever (the next start writes the records).
def test_an_unreadable_enrollment_store_writes_no_record() raises:
    var inv = Inv()
    inv.w.enrolled.enroll_host(_mac("mac-1"))
    inv.w.enrolled.enroll_host(_server("web-2", strs(DATA), ""))
    inv.w.enrolled.break_reads()
    assert_false(record_approved(inv.w.rig.c, inv.w.enrolled, "web-2"))
    assert_equal(record_unrecorded(inv.w.rig.c, inv.w.enrolled), 0)
    assert_equal(len(inv.w.rig.c.core.ops.state().inventory), 0)
    inv.w.enrolled.mend()
    assert_equal(record_unrecorded(inv.w.rig.c, inv.w.enrolled), 2)
    assert_equal(len(inv.w.rig.c.core.ops.state().inventory), 2)


# Proves: the edges of what a record is written from: a BMC MAC that is not universally administered is left out (the data MAC
# recorded alone); of more than 16 universally administered data MACs the record holds the 16 lowest; a Mac whose claimed serial
# is not one a record may hold (a space in it) gets no record, nor do its data MACs give it one.
# Catches: a made-up BMC MAC recorded, a record refused for having more MACs than a record holds, and a record a Mac never matches
# (it is matched by its serial alone).
def test_the_record_takes_what_a_record_may_hold_and_no_more() raises:
    var inv = Inv()
    var now = inv.start()
    inv.w.enrolled.enroll_host(_server("web-1", strs(DATA), "02:00:00:00:00:01"))
    var ports = List[String]()
    var sixteen = String()
    for n in range(17):
        var text = String("0c:c4:7a:00:01:") + String("0123456789abcdef"[byte = n // 16]) + String("0123456789abcdef"[byte = n % 16])
        ports.append(text)
        if n < 16:
            sixteen += text + ","
    inv.w.enrolled.enroll_host(_server("web-2", ports^, ""))
    var bad = Claims(strs("0c:c4:7a:00:00:33"), "", "C02 X1")
    inv.w.enrolled.enroll_host(enrolled_by("mac-3", bad^, 1_800_000_100))
    for host_id in ["web-1", "web-2", "mac-3"]:
        _ = record_approved(inv.w.rig.c, inv.w.enrolled, String(host_id))
    assert_equal(
        _records(inv), _written("web-1", DATA + ",", "", "", NOTES, now) + _written("web-2", sixteen, "", "", NOTES, now)
    )
    assert_false(Bool(claimed_record("mac-3", Claims(strs("0c:c4:7a:00:00:33"), "", "C02 X1"), now)))


# Proves: a host the layout places as itself that an approval leaves without a record (it claims nothing a record holds) keeps its
# place as itself, and so does one the start cannot record; moving the place of a host whose host id no record holds changes
# nothing.
# Catches: a host's place handed to a record that does not exist, which shows the host unplaced.
def test_a_host_left_without_a_record_keeps_its_place() raises:
    var inv = Inv()
    _install(inv, placed(small(), host("w-1"), "rack-1", 2, 1))
    inv.w.enrolled.enroll_host(_server("w-1", strs(BRIDGE), ""))
    assert_false(record_approved(inv.w.rig.c, inv.w.enrolled, "w-1"))
    assert_equal(record_unrecorded(inv.w.rig.c, inv.w.enrolled), 0)
    place_with_record(inv.w.rig.c, "w-1")
    assert_equal(len(inv.w.rig.c.core.ops.state().inventory), 0)
    var layout = inv.w.rig.c.layout.snapshot()
    assert_equal(_where(layout, host("w-1")), "rack-1/2/0")
    assert_equal(_where(layout, subject("w-1")), "none")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
