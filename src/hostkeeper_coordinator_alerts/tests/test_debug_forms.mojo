# =============================================================================
# test_debug_forms.mojo -- the debug forms of the values this package holds, as they are printed in a test's failure and in a log line.
# =============================================================================
#
# Ports: none; the Rust derives `Debug` for these types, and the derived text is not asserted there.
#
# New: `the_debug_forms_name_every_field_they_show` (the text of `Slot`, `Capacity`, `Open`, `HostBaseline`, `HostBmc`, `Place` and
# `Query`, which a test reads when an assertion on one of them fails) and `an_enrollment_of_no_bmcs_notes_nothing_and_knows_no_duplicate`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_coordinator_alerts.baseline import Capacity, HostBaseline, Open, Slot
from hostkeeper_coordinator_alerts.bmc_report import HostBmc, NoBmcNotes
from hostkeeper_coordinator_alerts.hardware_record import Place, Query
from hostkeeper_coordinator_alerts.testing_hardware import host, record


# Proves: each value prints the fields that name it: a slot its locator and size, a capacity its memory and CPUs, an open assertion its
# finding, component and id, a baseline its document, a BMC its address and MAC, a place its page token, and a query only the filters it
# sets (the limit and time always).
# Catches: a debug form that prints nothing of what differs, which would leave a failed assertion unreadable.
def test_the_debug_forms_name_every_field_they_show() raises:
    assert_equal(String(Slot("DIMM D1", 16)), "Slot { DIMM D1, 16 }")
    var capacity = Capacity()
    capacity.mem_total_kib = 7
    capacity.cpus_present = 3
    assert_equal(String(capacity), "Capacity { mem_total_kib: 7, cpus_present: 3 }")
    assert_equal(String(Open("memory", "memory", "baseline:x")), "Open { memory, memory, baseline:x }")
    var baseline = HostBaseline()
    assert_equal(String(baseline), "HostBaseline " + baseline.to_json())
    assert_equal(String(HostBmc("192.0.2.12", "0c:c4:7a:00:00:01")), "HostBmc { 192.0.2.12, 0c:c4:7a:00:00:01 }")
    var place = record("host-a", "sel:01", 100, "memory", "critical").place()
    assert_equal(String(place), "Place { 100.host-a.sel:01 }")
    var bare = Query.of_limit(5)
    assert_equal(String(bare), "Query { limit: 5, since_unix: 0 }")
    var full = Query.of_limit(5)
    full.host_id = Optional[String]("host-a")
    full.serial = Optional[String]("SN-1")
    full.component = Optional[String]("memory")
    full.after = Optional[Place](place^)
    assert_equal(
        String(full),
        "Query { limit: 5, since_unix: 0, host_id: host-a, serial: SN-1, component: memory, after: 100.host-a.sel:01 }",
    )


# Proves: an enrollment of no BMCs holds no enrollment, knows no duplicate and notes nothing.
# Catches: a coordinator without an enrollment that would count every BMC report as a fault.
def test_an_enrollment_of_no_bmcs_notes_nothing_and_knows_no_duplicate() raises:
    var notes = NoBmcNotes()
    assert_true(not notes.has_enrollment())
    assert_true(not notes.is_duplicate(host("s1")))
    notes.note_bmc(host("s1"), HostBmc("192.0.2.12", "0c:c4:7a:00:00:01"))
    assert_true(not notes.is_duplicate(host("s1")))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
