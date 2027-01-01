# =============================================================================
# device_edit.mojo -- the changes of the lab's layout that touch its network devices.
# =============================================================================
#
# The port of the `impl Layout` of crates/hostkeeper-coordinator/src/layout/device.rs (`with_device`, `without_device`); the
# device, its limits and the rules it is judged by are the coordinator store's (layout_device.mojo). See layout_edit.mojo for
# how the Rust's methods of `Layout` are written here.
# =============================================================================

from hostkeeper_coordinator_store.errors_layout import LayoutError
from hostkeeper_coordinator_store.layout import Layout
from hostkeeper_coordinator_store.layout_device import Device
from hostkeeper_coordinator_store.layout_types import Kind, Subject

from hostkeeper_coordinator_groups.layout_edit import Made, extras_of, parse_u64, rebuilt
from hostkeeper_coordinator_groups.sled_edit import release


def with_device(layout: Layout, id: String, var device: Device) raises LayoutError -> Made[Device]:
    """The layout with a device added (`id` empty: the next id, one more than the highest) or the device `id` replaced by
    `device`, and the device as kept. Raises `UNKNOWN_DEVICE`: `id` names none; any other: the result breaks a rule."""
    var extras = extras_of(layout)
    var key = id.copy()
    if id.byte_length() == 0:
        var highest = UInt64(0)
        var keys = layout.devices.keys()
        for i in range(len(keys)):
            if keys[i].startswith("net."):
                var n = parse_u64(String(keys[i][byte=4 : keys[i].byte_length()]))
                if n and n.value() > highest:
                    highest = n.value()
        var following = highest
        if highest != UInt64(0xFFFFFFFFFFFFFFFF):
            following = highest + 1
        key = String("net.") + String(following)
    elif not layout.devices.contains(id):
        raise LayoutError.unknown_device(id)
    _ = extras.devices.insert(key, device^)
    var next = rebuilt(layout, extras^, layout.rows.copy(), layout.racks.copy())
    var kept = next.devices.get(key).value().copy()
    return Made[Device](next^, kept^)


def without_device(layout: Layout, id: String) raises LayoutError -> Layout:
    """The layout without the device `id` and without its placement. Raises `UNKNOWN_DEVICE`: it is not held."""
    var extras = extras_of(layout)
    if not extras.devices.remove(id):
        raise LayoutError.unknown_device(id)
    release(extras, Subject(Kind.INVENTORY, id).key(), String())
    return rebuilt(layout, extras^, layout.rows.copy(), layout.racks.copy())
