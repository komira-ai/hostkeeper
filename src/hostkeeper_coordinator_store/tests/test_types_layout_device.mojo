# =============================================================================
# test_types_layout_device.mojo -- the network devices of the layout.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/layout/device_tests.rs: `each_field_of_a_device_is_checked` (every refusal
# word for word, the name taken, the 256 devices, the ids), `the_file_and_the_records_hold_the_devices` (the devices
# written and read back, a layout with none, a device that breaks a rule, an unknown role, the records read as
# strictly) and the spelling half of `a_device_is_added_under_the_next_id_and_replaced_by_its_id` (the MAC in one
# spelling, the notes trimmed). Skipped, because they test logic that is not ported:
# `a_device_is_placed_as_an_inventory_entry_and_goes_with_its_placement` (`with_device`, `without_device`,
# `with_placement`), and the next-id and replace halves of the first test. The device's own record is read from JSON, as
# the store reads it.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from json import JsonValue

from hostkeeper_coordinator_store._json import parse_document, write_text
from hostkeeper_coordinator_store.errors_layout import LayoutError
from hostkeeper_coordinator_store.layout import Layout, Record, Records
from hostkeeper_coordinator_store.layout_device import Segment, valid_notes
from hostkeeper_coordinator_store.layout_types import trim_white_space


def rec(key: String, text: String) -> Record:
    """A record of a table; a text that is no JSON is a `null` record, which the test's assertions then fail on."""
    try:
        return Record(key, parse_document(text))
    except:
        return Record(key, JsonValue.null())


def one(key: String, text: String) -> List[Record]:
    var out = List[Record]()
    out.append(rec(key, text))
    return out^


def stored(why: String) -> String:
    return String("layout: ") + why + "; the coordinator does not guess where the hosts stand, so fix or remove the file to start"


def rep(text: String, n: Int) -> String:
    var out = String()
    for _ in range(n):
        out += text
    return out^


def esc(text: String) -> String:
    """`text` as the body of a JSON string (a quote, a backslash, a line break, a tab and a control character)."""
    var out = String()
    for c in text.codepoints():
        var cp = Int(c.to_u32())
        if cp == 34:
            out += '\\"'
        elif cp == 92:
            out += "\\\\"
        elif cp == 10:
            out += "\\n"
        elif cp == 9:
            out += "\\t"
        elif cp == 7:
            out += "\\u0007"
        elif cp == 0x85:
            out += "\\u0085"
        elif cp == 0xA0:
            out += "\\u00a0"
        elif cp == 0x3000:
            out += "\\u3000"
        else:
            out += chr(cp)
    return out^


def device(name: String, console_host: String, console_device: String, mac: String, notes: String) -> String:
    """A device record as text, the empty fields left out."""
    var text = String('{"name": "') + esc(name) + '", "role": "data"'
    if console_host.byte_length() > 0:
        text += String(', "console_host": "') + esc(console_host) + '"'
    if console_device.byte_length() > 0:
        text += String(', "console_device": "') + esc(console_device) + '"'
    if mac.byte_length() > 0:
        text += String(', "management_mac": "') + esc(mac) + '"'
    if notes.byte_length() > 0:
        text += String(', "notes": "') + esc(notes) + '"'
    return text + "}"


def read_one(id: String, text: String) raises LayoutError -> Layout:
    return Layout.of_records(
        "layout",
        String(),
        List[Record](),
        List[Record](),
        List[Record](),
        Records(one(id, text), List[Record](), List[Record]()),
    )


def invalid_of(text: String) raises -> String:
    """The refusal of the device record `text` under `net.1`, or `(accepted)`."""
    try:
        _ = read_one("net.1", text)
    except e:
        return String(e)
    return String("(accepted)")


def refused(why: String) -> String:
    return stored(String("the device net.1: ") + why)


# Proves a device's name is 1 to 32 characters of the cluster name's set. Catches an empty name, a slash, or a 33rd
# character.
def test_a_devices_name_is_the_short_plain_kind() raises:
    var bad = List[String]()
    bad.append("")
    bad.append("bad/name")
    bad.append(rep("n", 33))
    for i in range(len(bad)):
        assert_equal(
            invalid_of(device(bad[i], "", "", "", "")),
            refused("the name is 1 to 32 of letters, digits, space, . _ -"),
        )
    var held = read_one("net.1", device(rep("n", 32), "", "", "", ""))
    assert_equal(held.devices.get("net.1").value().id, "net.1")
    assert_equal(held.devices.get("net.1").value().role, Segment.DATA)


# Proves the console's host and device are given together or not at all, the host is a host id (a DNS label of a-z, 0-9
# and `-`, not edged by `-`, 63 bytes at most) and the device is a path under /dev/ (letters, digits and `. _ - /`, no
# `..`, 48 bytes at most). Catches a console half-given, a host that is no DNS label, or a path that leaves /dev/.
def test_the_console_is_a_host_and_a_device_together() raises:
    var together = "give the console's host and device together, or neither"
    assert_equal(invalid_of(device("sw", "node-1", "", "", "")), refused(together))
    assert_equal(invalid_of(device("sw", "", "/dev/ttyS0", "", "")), refused(together))
    var form = "the console is a host id and a device under /dev/ (letters, digits, . _ - /)"
    var hosts = List[String]()
    var paths = List[String]()
    hosts.append("Node_1")
    paths.append("/dev/ttyS0")
    hosts.append("-node")
    paths.append("/dev/ttyS0")
    hosts.append("node-")
    paths.append("/dev/ttyS0")
    hosts.append(rep("n", 64))
    paths.append("/dev/ttyS0")
    hosts.append("node-1")
    paths.append("ttyS0")
    hosts.append("node-1")
    paths.append("/dev/")
    hosts.append("node-1")
    paths.append("/dev/../etc/passwd")
    hosts.append("node-1")
    paths.append("/dev/tty S0")
    hosts.append("node-1")
    paths.append(String("/dev/") + rep("t", 44))
    for i in range(len(hosts)):
        assert_equal(invalid_of(device("sw", hosts[i], paths[i], "", "")), refused(form))
    var ok = read_one("net.1", device("sw", "node-1", "/dev/serial/by-id/usb-1.0_x", "", ""))
    assert_equal(ok.devices.get("net.1").value().console_device, "/dev/serial/by-id/usb-1.0_x")
    _ = read_one("net.1", device("sw", rep("n", 63), String("/dev/") + rep("t", 43), "", ""))
    _ = read_one("net.1", device("sw", "n", "/dev/tty.1", "", ""))


# Proves the management MAC is read in any spelling and kept in one (lower-case, colon-separated), and a text that is no
# MAC is refused. Catches a MAC kept as typed, so two spellings of one address differ.
def test_the_management_mac_is_kept_in_one_spelling() raises:
    var held = read_one("net.1", device("sw", "", "", "AA-BB-CC-DD-EE-FF", ""))
    assert_equal(held.devices.get("net.1").value().management_mac, "aa:bb:cc:dd:ee:ff")
    var plain = read_one("net.1", device("sw", "", "", "AABBCCDDEEFF", ""))
    assert_equal(plain.devices.get("net.1").value().management_mac, "aa:bb:cc:dd:ee:ff")
    assert_equal(invalid_of(device("sw", "", "", "aa:bb", "")), refused("the management MAC is not a MAC"))


# Proves the notes are trimmed, blank notes are none, a line break is allowed, a control character or more than 256
# bytes is refused, and white space at the ends is what Rust's `trim` takes (a no-break space, an ideographic space,
# U+0085) while a control character inside is not. Catches notes kept padded, a bell in a note, or a note the table
# cannot hold.
def test_the_notes_are_trimmed_and_hold_no_control_character_but_the_line_break() raises:
    var notes = "notes are at most 256 bytes, no control character but the line break"
    assert_equal(
        read_one("net.1", device("sw", "", "", "", "  top of rack \n")).devices.get("net.1").value().notes,
        "top of rack",
    )
    assert_equal(invalid_of(device("sw", "", "", "", rep("x", 257))), refused(notes))
    assert_equal(invalid_of(device("sw", "", "", "", String("a") + chr(7) + "b")), refused(notes))
    assert_equal(read_one("net.1", device("sw", "", "", "", rep("x", 256))).devices.get("net.1").value().notes, rep("x", 256))
    assert_equal(read_one("net.1", device("sw", "", "", "", "a\nb")).devices.get("net.1").value().notes, "a\nb")
    assert_equal(read_one("net.1", device("sw", "", "", "", " \n ")).devices.get("net.1").value().notes, "")
    assert_equal(
        read_one("net.1", device("sw", "", "", "", chr(0xA0) + "x" + chr(0x3000) + chr(0x85))).devices.get("net.1").value().notes, "x"
    )
    assert_equal(invalid_of(device("sw", "", "", "", String("a") + chr(0x85) + "b")), refused(notes))
    assert_equal(trim_white_space(" é "), "é")
    assert_equal(trim_white_space("   "), "")
    assert_equal(trim_white_space(""), "")
    assert_true(valid_notes("ok").value() == "ok")
    assert_false(Bool(valid_notes("a\tb")))


# Proves a device whose name another has is `NameTaken`, more than 256 devices is `Capacity` (256 is in), and an id that
# is not `net.<n>` is refused. Catches two switches of one name, an unbounded list, or an id the coordinator never makes.
def test_the_devices_of_a_layout_differ_in_name_and_number_at_most_256_under_net_ids() raises:
    var twins = List[Record]()
    twins.append(rec("net.1", device("sw", "", "", "", "")))
    twins.append(rec("net.2", device("sw", "", "", "", "")))
    var refused_1 = False
    try:
        _ = Layout.of_records(
            "layout", "", List[Record](), List[Record](), List[Record](), Records(twins^, List[Record](), List[Record]())
        )
    except e:
        refused_1 = True
        assert_equal(String(e), stored('the name "sw" is taken'))
    assert_true(refused_1)
    var many = List[Record]()
    for n in range(1, 257):
        many.append(rec(String("net.") + String(n), device(String("sw-") + String(n), "", "", "", "")))
    var full = Layout.of_records(
        "layout", "", List[Record](), List[Record](), List[Record](), Records(many.copy(), List[Record](), List[Record]())
    )
    assert_equal(len(full.devices), 256)
    many.append(rec("net.257", device("one-more", "", "", "", "")))
    var refused_2 = False
    try:
        _ = Layout.of_records(
            "layout", "", List[Record](), List[Record](), List[Record](), Records(many^, List[Record](), List[Record]())
        )
    except e:
        refused_2 = True
        assert_equal(String(e), stored("the layout holds at most 256 devices"))
    assert_true(refused_2)
    var ids = List[String]()
    ids.append("switch-1")
    ids.append("net.")
    ids.append("net.1234567890")
    ids.append("net.x")
    ids.append("1")
    for i in range(len(ids)):
        var refused_3 = False
        try:
            _ = read_one(ids[i], device("sw", "", "", "", ""))
        except e:
            refused_3 = True
            assert_equal(String(e), stored(String("the device ") + ids[i] + ": an id is net.<n>"))
        assert_true(refused_3)
    _ = read_one("net.123456789", device("sw", "", "", "", ""))


# Proves the devices are written under `devices` with each empty field left out and read back equal, an old layout with
# none reads as none and writes none, a device that breaks a rule is refused naming the place, a role no build knows is
# refused with serde's words, and the devices list by name. Catches devices that do not survive a restart, or an old
# layout the new build cannot start on.
def test_the_records_hold_the_devices() raises:
    var held = read_one("net.1", '{"name": "sw", "role": "data", "console_host": "node-3", "console_device": "/dev/ttyUSB0"}')
    assert_equal(
        write_text(held.devices.get("net.1").value().to_json(False)),
        '{"name":"sw","role":"data","console_host":"node-3","console_device":"/dev/ttyUSB0"}',
    )
    assert_equal(write_text(held.to_json()), '{"devices":{"net.1":' + write_text(held.devices.get("net.1").value().to_json(False)) + "}}")
    assert_false("devices" in write_text(Layout().to_json()))
    assert_equal(invalid_of('{"name": "", "role": "bmc"}'), refused("the name is 1 to 32 of letters, digits, space, . _ -"))
    assert_equal(
        invalid_of('{"name": "x", "role": "optical"}'),
        stored("the record net.1: unknown variant `optical`, expected `bmc` or `data`"),
    )
    assert_equal(invalid_of('{"name": "x", "role": 5}'), stored("the record net.1: invalid type: integer `5`, expected string or map"))
    assert_equal(invalid_of('{"name": "x"}'), stored("the record net.1: missing field `role`"))
    assert_equal(invalid_of('{"name": 5}'), stored("the record net.1: invalid type: integer `5`, expected a string"))
    assert_equal(read_one("net.1", '{"name": "x", "role": {"bmc": null}}').devices.get("net.1").value().role, Segment.BMC)
    var by_name = List[Record]()
    by_name.append(rec("net.1", '{"name": "b", "role": "bmc"}'))
    by_name.append(rec("net.2", '{"name": "a", "role": "data"}'))
    var two = Layout.of_records(
        "database:lab", "", List[Record](), List[Record](), List[Record](), Records(by_name^, List[Record](), List[Record]())
    )
    var list = two.device_list()
    assert_equal(list[0].id, "net.2")
    assert_equal(list[1].id, "net.1")
    assert_equal(String(list[1].role), "bmc")
    assert_equal(write_text(list[0].to_json(True)), '{"name":"a","role":"data"}')


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
