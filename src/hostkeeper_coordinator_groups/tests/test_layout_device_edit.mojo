# =============================================================================
# test_layout_device_edit.mojo -- the changes of the layout's network devices.
# =============================================================================
#
# Ports `a_device_is_added_under_the_next_id_and_replaced_by_its_id`, `each_field_of_a_device_is_checked` and
# `a_device_is_placed_as_an_inventory_entry_and_goes_with_its_placement` of crates/hostkeeper-coordinator/src/layout/
# device_tests.rs, over `with_device`, `without_device` and the placement changes.
#
# Not ported: `the_file_and_the_records_hold_the_devices` (the layout file and the records of `lab_devices`: the coordinator
# store's tests/test_types_layout_device.mojo reads the records, and the file is the files backend's, a later step).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_store.errors_layout import LayoutError
from hostkeeper_coordinator_store.layout import Layout
from hostkeeper_coordinator_store.layout_device import MAX_DEVICES, Device, Segment
from hostkeeper_coordinator_store.layout_sled import Extras, Sled, SledItem
from hostkeeper_coordinator_store.layout_types import Kind, Placement, Rack, Row, Subject
from hostkeeper_coordinator_store.ordered import OrderedMap

from hostkeeper_coordinator_groups.device_edit import with_device, without_device
from hostkeeper_coordinator_groups.layout_edit import with_name, with_next_row, with_rack
from hostkeeper_coordinator_groups.operator_layout import placement_of
from hostkeeper_coordinator_groups.sled_edit import placement, with_placement
from hostkeeper_coordinator_groups.testing_layout import kind_of, plain_device, refused_device, refused_placement


def _rack_layout() raises -> Layout:
    var made = with_next_row(Layout())
    return with_rack(made.layout, String(), made.kept.id, 24).layout.copy()


def _invalid(layout: Layout, d: Device) raises -> String:
    """The words of the `INVALID` refusal of the device `d`."""
    var why = refused_device(layout, String(), d)
    assert_equal(kind_of(why), Int(LayoutError.INVALID))
    return why.value().name.copy()


# Proves: a device is added under the next `net.<n>` id (1, then one past the highest, so a gap is not reused downward), its
# MAC is kept in one spelling and its notes trimmed, and an id it is given replaces every field of that device.
# Catches: a second device that takes the first's id, or a MAC kept as typed.
def test_a_device_is_added_under_the_next_id_and_replaced_by_its_id() raises:
    var typed = plain_device("sw")
    typed.management_mac = String("AA-BB-CC-DD-EE-FF")
    typed.notes = String("  top of rack \n")
    var first = with_device(Layout(), String(), typed.copy())
    assert_equal(first.kept.id, "net.1")
    assert_equal(first.kept.management_mac, "aa:bb:cc:dd:ee:ff")
    assert_equal(first.kept.notes, "top of rack")
    var second = with_device(first.layout, String(), plain_device("sw-2"))
    assert_equal(second.kept.id, "net.2")
    var without = without_device(second.layout, String("net.1"))
    var third = with_device(without, String(), plain_device("sw-3"))
    assert_equal(third.kept.id, "net.3")

    var bmc = plain_device("sw")
    bmc.role = Segment.BMC
    var replaced = with_device(second.layout, String("net.1"), bmc.copy())
    assert_equal(replaced.kept.id, "net.1")
    assert_true(replaced.kept.role == Segment.BMC)
    assert_equal(replaced.kept.management_mac.byte_length(), 0)
    assert_equal(len(replaced.layout.device_list()), 2)
    assert_equal(replaced.layout.devices.get(String("net.2")).value().name, "sw-2")
    assert_false(Bool(replaced.layout.devices.get(String("net.9"))))


# Proves: each field's rule is refused with the field named: the name's set and length, the console's host and device together
# and each in its form, the MAC, the notes' length and control characters; and a device whose name another has is `NAME_TAKEN`,
# one past 256 is `CAPACITY`, an id that is not `net.<n>` is invalid, and an unknown id is `UNKNOWN_DEVICE`.
# Catches: a field a switch could carry that a console or a file would choke on later.
def test_each_field_of_a_device_is_checked() raises:
    var layout = Layout()
    assert_true("the name" in _invalid(layout, plain_device("")))
    assert_true("the name" in _invalid(layout, plain_device("bad/name")))
    assert_true("the name" in _invalid(layout, plain_device(String("n") * 33)))
    assert_equal(kind_of(refused_device(layout, String(), plain_device(String("n") * 32))), -1)

    var together = String("give the console's host and device together")
    var only_host = plain_device("sw")
    only_host.console_host = String("node-1")
    assert_true(together in _invalid(layout, only_host))
    var only_device = plain_device("sw")
    only_device.console_device = String("/dev/ttyS0")
    assert_true(together in _invalid(layout, only_device))
    var form = String("the console is a host id")
    var hosts = List[String]()
    var paths = List[String]()
    hosts.append(String("Node_1"))
    paths.append(String("/dev/ttyS0"))
    hosts.append(String("-node"))
    paths.append(String("/dev/ttyS0"))
    hosts.append(String("node-"))
    paths.append(String("/dev/ttyS0"))
    hosts.append(String("n") * 64)
    paths.append(String("/dev/ttyS0"))
    hosts.append(String("node-1"))
    paths.append(String("ttyS0"))
    hosts.append(String("node-1"))
    paths.append(String("/dev/"))
    hosts.append(String("node-1"))
    paths.append(String("/dev/../etc/passwd"))
    hosts.append(String("node-1"))
    paths.append(String("/dev/tty S0"))
    hosts.append(String("node-1"))
    paths.append(String("/dev/") + String("t") * 44)
    for i in range(len(hosts)):
        var d = plain_device("sw")
        d.console_host = hosts[i].copy()
        d.console_device = paths[i].copy()
        assert_true(form in _invalid(layout, d))
    var console = plain_device("sw")
    console.console_host = String("node-1")
    console.console_device = String("/dev/serial/by-id/usb-1.0_x")
    var ok = with_device(layout, String(), console.copy())
    assert_equal(ok.kept.console_device, "/dev/serial/by-id/usb-1.0_x")

    var mac = plain_device("sw")
    mac.management_mac = String("aa:bb")
    assert_true("MAC" in _invalid(layout, mac))
    var long_notes = plain_device("sw")
    long_notes.notes = String("x") * 257
    assert_true("notes" in _invalid(layout, long_notes))
    var bell = plain_device("sw")
    bell.notes = String("a") + chr(7) + "b"
    assert_true("notes" in _invalid(layout, bell))
    var line = plain_device("sw")
    line.notes = String("a\nb")
    assert_equal(with_device(layout, String(), line.copy()).kept.notes, "a\nb")
    var blank = plain_device("sw")
    blank.notes = String(" \n ")
    assert_equal(with_device(layout, String(), blank.copy()).kept.notes.byte_length(), 0)

    var held = with_device(layout, String(), plain_device("sw")).layout.copy()
    var taken = refused_device(held, String(), plain_device("sw"))
    assert_equal(kind_of(taken), Int(LayoutError.NAME_TAKEN))
    assert_equal(taken.value().name, "sw")
    var unknown = refused_device(held, String("net.7"), plain_device("other"))
    assert_equal(kind_of(unknown), Int(LayoutError.UNKNOWN_DEVICE))
    assert_equal(unknown.value().name, "net.7")
    var removed = Optional[LayoutError]()
    try:
        _ = without_device(held, String("net.7"))
    except e:
        removed = Optional[LayoutError](e^)
    assert_equal(kind_of(removed), Int(LayoutError.UNKNOWN_DEVICE))

    var many = OrderedMap[Device]()
    for n in range(1, MAX_DEVICES + 1):
        _ = many.insert(String("net.") + String(n), plain_device(String("sw-") + String(n)))
    var full = Layout.build(
        Extras(many^, OrderedMap[Sled](), OrderedMap[SledItem]()),
        String(),
        OrderedMap[Row](),
        OrderedMap[Rack](),
        OrderedMap[Placement](),
    )
    assert_equal(kind_of(refused_device(full, String(), plain_device("one-more"))), Int(LayoutError.CAPACITY))
    var bad_ids = List[String]()
    bad_ids.append(String("switch-1"))
    bad_ids.append(String("net."))
    bad_ids.append(String("net.1234567890"))
    bad_ids.append(String("net.x"))
    bad_ids.append(String("1"))
    for i in range(len(bad_ids)):
        var one = OrderedMap[Device]()
        _ = one.insert(bad_ids[i], plain_device("sw"))
        var refused = Optional[LayoutError]()
        try:
            _ = Layout.build(
                Extras(one^, OrderedMap[Sled](), OrderedMap[SledItem]()),
                String(),
                OrderedMap[Row](),
                OrderedMap[Rack](),
                OrderedMap[Placement](),
            )
        except e:
            refused = Optional[LayoutError](e^)
        assert_equal(kind_of(refused), Int(LayoutError.INVALID))


# Proves: a device is placed by the inventory subject of its id like a server entry, shares no U with another placement, keeps
# its place and its record across a change of another part of the layout (a rename, a new row), and removing it takes its
# placement with it while another subject's placement stays.
# Catches: a device lost by an edit of the layout that does not touch it, a placement left for a device that is gone, or a
# switch that may sit on a server's U.
def test_a_device_is_placed_as_an_inventory_entry_and_goes_with_its_placement() raises:
    var made = with_device(_rack_layout(), String(), plain_device("sw"))
    var switch = Subject(Kind.INVENTORY, made.kept.id)
    var layout = with_placement(made.layout, placement_of(switch, String("rack-1"), 24, 1)).layout.copy()
    var server = Subject(Kind.INVENTORY, "node-1")
    assert_equal(
        kind_of(refused_placement(layout, placement_of(server, String("rack-1"), 24, 1))), Int(LayoutError.OVERLAP)
    )
    layout = with_placement(layout, placement_of(server, String("rack-1"), 1, 1)).layout.copy()

    var renamed = with_name(layout, String("Lab"))
    renamed = with_next_row(renamed).layout.copy()
    assert_equal(len(renamed.device_list()), 1)
    assert_true(Bool(placement(renamed, switch)))

    var removed = without_device(renamed, switch.id)
    assert_equal(len(removed.device_list()), 0)
    assert_false(Bool(placement(removed, switch)))
    assert_true(Bool(placement(removed, server)))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
