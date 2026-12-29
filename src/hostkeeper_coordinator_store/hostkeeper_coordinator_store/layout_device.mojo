# =============================================================================
# layout_device.mojo -- the lab's network devices.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/layout/device.rs: `Segment`, `Device` with its serde forms, the rule of
# each field (`check`) and the judgement of the devices of a layout (`judge_devices`), and `valid_notes`
# (inventory.rs), which the notes rule uses. A device is placed like an inventory entry (its subject is
# `inventory:<id>`); its id is `net.<n>`. The changes of a layout (`with_device`, `without_device`) are not ported.
# =============================================================================

from json import JsonValue

from hostkeeper_enrollment.names import MacAddress

from hostkeeper_coordinator_store._json import (
    JsonError,
    ObjectWriter,
    invalid_type,
    req_string,
    string_or,
    struct_object,
    unknown_variant,
    variant_name,
    field_names,
    required,
)
from hostkeeper_coordinator_store.errors_layout import LayoutError
from hostkeeper_coordinator_store.layout_types import (
    MAX_NAME_CHARS,
    is_name,
    trim_white_space,
)
from hostkeeper_coordinator_store.ordered import OrderedMap, OrderedSet

comptime MAX_DEVICES: Int = 256
"""The most network devices the layout holds."""
comptime MAX_DEVICE_PATH: Int = 48
"""The most bytes of a console device's path."""
comptime MAX_NOTES: Int = 256
"""The most bytes of a device's notes (inventory.rs `MAX_NOTES`)."""


struct Segment(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """What a network device carries: the BMC network or the data network (written `bmc` and `data`)."""

    var _index: Int
    comptime BMC = Segment(0)
    comptime DATA = Segment(1)

    def __init__(out self, index: Int):
        self._index = index

    def word(self) -> String:
        """The segment's spelling in JSON."""
        if self._index == 0:
            return String("bmc")
        return String("data")

    def __eq__(self, other: Self) -> Bool:
        return self._index == other._index

    def __ne__(self, other: Self) -> Bool:
        return self._index != other._index

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.word())


struct Device(Copyable, Equatable, Movable):
    """A network device, as the layout keeps it. `id` (`net.<n>`) is the key of the record and is not in its JSON."""

    var id: String
    var name: String
    """1 to `MAX_NAME_CHARS` characters of the cluster name's set; unique."""
    var role: Segment
    """What it carries."""
    var console_host: String
    """The host the console cable ends at; empty for none."""
    var console_device: String
    """The console port on that host (`/dev/ttyUSB0`); empty for none."""
    var management_mac: String
    """The management interface's MAC, lower-case colon-separated; empty for none."""
    var notes: String
    """0 to 256 bytes; empty for none."""

    def __init__(
        out self,
        id: String,
        name: String,
        role: Segment,
        console_host: String,
        console_device: String,
        management_mac: String,
        notes: String,
    ):
        self.id = id.copy()
        self.name = name.copy()
        self.role = role
        self.console_host = console_host.copy()
        self.console_device = console_device.copy()
        self.management_mac = management_mac.copy()
        self.notes = notes.copy()

    def __eq__(self, other: Self) -> Bool:
        return (
            self.id == other.id
            and self.name == other.name
            and self.role == other.role
            and self.console_host == other.console_host
            and self.console_device == other.console_device
            and self.management_mac == other.management_mac
            and self.notes == other.notes
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def to_json(self, by_key: Bool) -> JsonValue:
        """The record as JSON: `name`, `role`, and each of `console_host`, `console_device`, `management_mac` and
        `notes` that is not empty (`by_key`: members in key order, as `serde_json::to_value`; else in field order)."""
        var w = ObjectWriter(by_key)
        w.put_string("name", self.name)
        w.put_string("role", self.role.word())
        if self.console_host.byte_length() > 0:
            w.put_string("console_host", self.console_host)
        if self.console_device.byte_length() > 0:
            w.put_string("console_device", self.console_device)
        if self.management_mac.byte_length() > 0:
            w.put_string("management_mac", self.management_mac)
        if self.notes.byte_length() > 0:
            w.put_string("notes", self.notes)
        return w^.build()


def read_segment(value: JsonValue) raises JsonError -> Segment:
    """A segment read from a `serde_json::Value`: the string `bmc` or `data` (or an object of that one key)."""
    if not value.is_string() and not value.is_object():
        raise invalid_type(value, "string or map")
    var word = variant_name(value)
    if word == "bmc":
        return Segment.BMC
    if word == "data":
        return Segment.DATA
    raise unknown_variant(word, field_names("bmc data"))


def read_device(value: JsonValue) raises JsonError -> Device:
    """A device read from a `serde_json::Value` (a member it does not know is skipped; the console, MAC and notes
    default to empty)."""
    var obj = struct_object(
        value, "struct Device", "name role console_host? console_device? management_mac? notes?", False
    )
    var name = req_string(obj, "name", False)
    var role = read_segment(required(obj, "role", False))
    var console_host = string_or(obj, "console_host", String(), False)
    var console_device = string_or(obj, "console_device", String(), False)
    var management_mac = string_or(obj, "management_mac", String(), False)
    var notes = string_or(obj, "notes", String(), False)
    return Device(String(), name, role, console_host, console_device, management_mac, notes)


# =============================================================================
# The rules of a device.
# =============================================================================


def is_device_id(id: String) -> Bool:
    """Whether `id` is `net.` and one to nine digits."""
    if not id.startswith("net."):
        return False
    var bytes = id.as_bytes()
    var digits = len(bytes) - 4
    if digits < 1 or digits > 9:
        return False
    for i in range(4, len(bytes)):
        if bytes[i] < 48 or bytes[i] > 57:
            return False
    return True


def is_host(host: String) -> Bool:
    """Whether `host` is a host id: a DNS label of `a-z`, `0-9` and `-`, not edged by `-`."""
    var bytes = host.as_bytes()
    var n = len(bytes)
    if n < 1 or n > 63:
        return False
    for i in range(n):
        var b = bytes[i]
        if not ((b >= 97 and b <= 122) or (b >= 48 and b <= 57) or b == 45):
            return False
    return bytes[0] != 45 and bytes[n - 1] != 45


def is_console_device(path: String) -> Bool:
    """Whether `path` is a console device: `/dev/` and a name of letters, digits and `. _ - /`, 48 bytes at most."""
    if path.byte_length() > MAX_DEVICE_PATH or not path.startswith("/dev/"):
        return False
    var bytes = path.as_bytes()
    if len(bytes) == 5:
        return False
    var previous_dot = False
    for i in range(5, len(bytes)):
        var b = bytes[i]
        var letter = (b >= 65 and b <= 90) or (b >= 97 and b <= 122)
        var digit = b >= 48 and b <= 57
        if not (letter or digit or b == 46 or b == 95 or b == 45 or b == 47):
            return False
        if b == 46 and previous_dot:
            return False
        previous_dot = b == 46
    return True


def valid_notes(text: String) -> Optional[String]:
    """The notes `text` trimmed, if they are notes: at most 256 bytes, line breaks (`\\n`) allowed and no other control
    character. A caller passes text that is not empty once trimmed."""
    var trimmed = trim_white_space(text)
    if trimmed.byte_length() > MAX_NOTES:
        return Optional[String]()
    for c in trimmed.codepoints():
        var cp = c.to_u32()
        if cp != 10 and (cp < 0x20 or (cp >= 0x7F and cp <= 0x9F)):
            return Optional[String]()
    return Optional[String](trimmed^)


def _invalid(id: String, why: String) -> LayoutError:
    return LayoutError.invalid(String("the device ") + id + ": " + why)


def _check(id: String, mut device: Device) raises LayoutError:
    """Checks one device and puts it in its one spelling (its id, its MAC, its notes)."""
    if not is_device_id(id):
        raise _invalid(id, "an id is net.<n>")
    device.id = id.copy()
    if not is_name(device.name):
        raise _invalid(
            id,
            String("the name is 1 to ") + String(MAX_NAME_CHARS) + " of letters, digits, space, . _ -",
        )
    if (device.console_host.byte_length() == 0) != (device.console_device.byte_length() == 0):
        raise _invalid(id, "give the console's host and device together, or neither")
    var console_ok = device.console_host.byte_length() == 0 or (
        is_host(device.console_host) and is_console_device(device.console_device)
    )
    if not console_ok:
        raise _invalid(id, "the console is a host id and a device under /dev/ (letters, digits, . _ - /)")
    if device.management_mac.byte_length() > 0:
        try:
            var mac = MacAddress.parse(device.management_mac)
            device.management_mac = String(mac)
        except:
            raise _invalid(id, "the management MAC is not a MAC")
    if trim_white_space(device.notes).byte_length() > 0:
        var kept = valid_notes(device.notes)
        if not kept:
            raise _invalid(id, "notes are at most 256 bytes, no control character but the line break")
        device.notes = kept.take()
    else:
        device.notes = String()


def judge_devices(var devices: OrderedMap[Device]) raises LayoutError -> OrderedMap[Device]:
    """The devices, each checked (and in its one spelling), with no two sharing a name."""
    if len(devices) > MAX_DEVICES:
        raise LayoutError.capacity(String(MAX_DEVICES) + " devices")
    var names = OrderedSet()
    for i in range(len(devices)):
        var device = devices.value_at(i)
        _check(devices.key_at(i), device)
        if not names.insert(device.name):
            raise LayoutError.name_taken(device.name)
        devices.set_value_at(i, device^)
    return devices^
