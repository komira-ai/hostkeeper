# =============================================================================
# test_operator_layout_devices.mojo -- the network device calls of `Layout` of the operator API.
# =============================================================================
#
# Ports `a_network_device_is_added_placed_replaced_and_removed_with_its_placement` and
# `a_refused_device_changes_nothing_and_writes_no_audit_line` of crates/hostkeeper-coordinator/src/operator_layout_tests.rs, over
# the groups' rig.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_proto.layout import LayoutRefusal, NetworkRole, PutLayoutDeviceRequest, RemoveLayoutDeviceRequest

from hostkeeper_coordinator_groups.operator_layout import (
    layout_add_row,
    layout_place,
    layout_put_device,
    layout_put_rack,
    layout_remove_device,
)
from hostkeeper_coordinator_groups.testing import GroupsRig, caller
from hostkeeper_coordinator_groups.testing_calls import (
    add_row,
    audit_actions,
    entry_subject,
    get,
    place_at,
    rack_of,
    number_of,
    remove_device,
    switch,
)

comptime _R = LayoutRefusal


def device_refusal(rig: GroupsRig, request: PutLayoutDeviceRequest) -> Int:
    var number = -1
    try:
        _ = layout_put_device(rig.c, caller(), request)
    except why:
        number = number_of(why)
    return number


def remove_device_refusal(rig: GroupsRig, request: RemoveLayoutDeviceRequest) -> Int:
    var number = -1
    try:
        _ = layout_remove_device(rig.c, caller(), request)
    except why:
        number = number_of(why)
    return number

comptime _BMC = NetworkRole.NETWORK_ROLE_BMC
comptime _DATA = NetworkRole.NETWORK_ROLE_DATA


# Proves: a network device is added, read back by `Get` (by name) with every field, replaced by its id, placed with `Place` under
# the inventory subject of its id, and removed together with its placement; each write answers the device and an audit entry named
# `layout_device_put` or `layout_device_remove` about `device` (an add) or the id, with the operator's reason or "layout edit".
# Catches: a device the page cannot read back, a placement left behind by a removed device, or a write that is not audited.
def test_a_network_device_is_added_placed_replaced_and_removed_with_its_placement() raises:
    var rig = GroupsRig()
    _ = layout_add_row(rig.c, caller(), add_row())
    _ = layout_put_rack(rig.c, caller(), rack_of(String("row-1"), 24))

    var request = switch(String("bmc-switch"), _BMC)
    request.console_host = String("node-3")
    request.console_device = String("/dev/ttyUSB0")
    request.management_mac = String("AA-BB-CC-DD-EE-FF")
    request.notes = String("uplink 1")
    request.reason = String("new switch")
    var added = layout_put_device(rig.c, caller(), request)
    var device = added.device.value().copy()
    assert_equal(device.id, "net.1")
    assert_equal(device.name, "bmc-switch")
    assert_equal(device.role.value, _BMC)
    assert_equal(device.console_host, "node-3")
    assert_equal(device.console_device, "/dev/ttyUSB0")
    assert_equal(device.management_mac, "aa:bb:cc:dd:ee:ff")
    assert_equal(device.notes, "uplink 1")
    assert_equal(added.entry.value().reason.value(), "new switch")
    var data = layout_put_device(rig.c, caller(), switch(String("data-switch"), _DATA)).device.value().copy()
    assert_equal(data.id, "net.2")
    var listed = get(rig).devices.copy()
    assert_equal(len(listed), 2)
    assert_equal(listed[0].name, "bmc-switch")
    assert_equal(listed[1].name, "data-switch")

    _ = layout_place(rig.c, caller(), place_at(entry_subject("net.1"), String("rack-1"), 24, 1))
    var again = switch(String("core-bmc"), _BMC)
    again.id = String("net.1")
    var replaced = layout_put_device(rig.c, caller(), again).device.value().copy()
    assert_equal(replaced.name, "core-bmc")
    assert_equal(replaced.console_host, "")
    assert_equal(len(get(rig).placements), 1)

    var removed = layout_remove_device(rig.c, caller(), remove_device(String("net.1")))
    assert_equal(removed.entry.value().reason.value(), "layout edit")
    var read = get(rig)
    assert_equal(len(read.devices), 1)
    assert_equal(len(read.placements), 0)
    var got = audit_actions(rig)
    var want = List[String]()
    want.append(String("layout_device_put device"))
    want.append(String("layout_device_put device"))
    want.append(String("layout_place inventory:net.1"))
    want.append(String("layout_device_put net.1"))
    want.append(String("layout_device_remove net.1"))
    assert_equal(len(got), 2 + len(want))
    for i in range(len(want)):
        assert_equal(got[2 + i], want[i])


# Proves: a device with no role or a role this build does not know, a bad field, a taken name and an id the layout does not hold
# are `invalid_request`, `invalid_request`, `name_taken` and `unknown_device`, each changing nothing and writing no audit line; a
# reason with a control character is `invalid_request` before anything is judged.
# Catches: a refused device that is half kept, or an audit line for a change that did not happen.
def test_a_refused_device_changes_nothing_and_writes_no_audit_line() raises:
    var rig = GroupsRig()
    _ = layout_put_device(rig.c, caller(), switch(String("sw"), _DATA))
    var lines = len(rig.fake.audit())
    assert_equal(device_refusal(rig, switch(String("x"), 0)), _R.LAYOUT_REFUSAL_INVALID_REQUEST)
    assert_equal(device_refusal(rig, switch(String("x"), 77)), _R.LAYOUT_REFUSAL_INVALID_REQUEST)
    assert_equal(device_refusal(rig, switch(String(), _BMC)), _R.LAYOUT_REFUSAL_INVALID_REQUEST)
    assert_equal(device_refusal(rig, switch(String("sw"), _BMC)), _R.LAYOUT_REFUSAL_NAME_TAKEN)
    var unknown = switch(String("other"), _BMC)
    unknown.id = String("net.9")
    assert_equal(device_refusal(rig, unknown), _R.LAYOUT_REFUSAL_UNKNOWN_DEVICE)
    var reasoned = switch(String("other"), _BMC)
    reasoned.reason = String("a\x07")
    assert_equal(device_refusal(rig, reasoned), _R.LAYOUT_REFUSAL_INVALID_REQUEST)
    assert_equal(remove_device_refusal(rig, remove_device(String("net.9"))), _R.LAYOUT_REFUSAL_UNKNOWN_DEVICE)
    assert_equal(len(get(rig).devices), 1)
    assert_equal(len(rig.fake.audit()), lines)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
