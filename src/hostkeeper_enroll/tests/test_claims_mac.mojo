# =============================================================================
# test_claims_mac.mojo -- the claims of a Mac: its serial number and platform
# UUID read from the text of `ioreg`, the values refused, and an enrollment that
# posts nothing when it has no serial to claim.
# =============================================================================
#
# The port of crates/hostkeeper-enroll/tests/enroll/mac.rs. `ioreg` is a fake
# `Ioreg` that prints a text or cannot be run. The text always holds decoys
# first (keys that only begin like the two, a data line), so a reader that
# matches the front of a key takes the wrong value.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_steps._sys import IoError
from hostkeeper_steps.fakes import FakeClock

from hostkeeper_enroll.claims import ClaimsError, Ioreg, MacClaims, MacIds, parse_ioreg
from hostkeeper_enroll.enroller import Enroller
from hostkeeper_enroll.enroller_types import EnrollError, Outcome, Ports
from hostkeeper_enroll.fakes import FakeManaged, SharedEntropy, World
from hostkeeper_enroll.fakes_coordinator import FakeCoordinator, FakeWall
from hostkeeper_enroll.store import PkiDir
from hostkeeper_enroll.wire import Claims

comptime SERIAL_LINE = '"IOPlatformSerialNumber" = "C02TEST0ABCD"'
comptime UUID_LINE = '"IOPlatformUUID" = "12345678-90AB-CDEF-1234-567890ABCDEF"'


def _output(serial_line: String, uuid_line: String) -> String:
    """`ioreg` output with `serial_line` and `uuid_line` among other keys, each left out when empty."""
    var text = String(
        "+-o J314sAP  <class IOPlatformExpertDevice, id 0x100000225, registered, matched, active>\n"
        "  {\n"
        '    "IOPlatformSerialNumberX" = "DECOY0000001"\n'
        '    "serial-number" = <433032544553543041424344000000000000000000000000>\n'
        '    "manufacturer" = <"Apple Inc.">\n'
        '    "IOPlatformUUIDX" = "00000000-0000-0000-0000-000000000000"\n'
    )
    if serial_line.byte_length() > 0:
        text += "    " + serial_line + "\n"
    if uuid_line.byte_length() > 0:
        text += "    " + uuid_line + "\n"
    text += '    "model" = <"MacBookPro18,3">\n  }\n\n'
    return text^


def _serial(value: String) -> String:
    return _output('"IOPlatformSerialNumber" = ' + value, String(UUID_LINE))


def _uuid(value: String) -> String:
    return _output(String(SERIAL_LINE), '"IOPlatformUUID" = ' + value)


struct FakeIoreg(Ioreg, Movable):
    """An `ioreg` that prints `text`, or cannot be run when it has none."""

    var text: Optional[String]

    def __init__(out self, var text: Optional[String]):
        self.text = text^

    def platform_expert(self) raises IoError -> String:
        if self.text:
            return self.text.value()
        raise IoError.other("ioreg not found")


comptime _MacEnroller = Enroller[
    FakeCoordinator, PkiDir, MacClaims[FakeIoreg], SharedEntropy, FakeWall, FakeClock, FakeManaged
]
comptime _MacPorts = Ports[FakeCoordinator, PkiDir, MacClaims[FakeIoreg], SharedEntropy, FakeWall, FakeClock, FakeManaged]


def _mac_claims(text: String) -> MacClaims[FakeIoreg]:
    return MacClaims[FakeIoreg](FakeIoreg(Optional[String](text)))


def _mac_enroller(world: World, text: String) raises -> _MacEnroller:
    """An enroller of `world` whose claims are the Mac claims of `text`."""
    var ports = _MacPorts(
        world.coordinator.copy(),
        PkiDir.new(world.pki()),
        _mac_claims(text),
        world.entropy.copy(),
        world.wall.copy(),
        world.clock.copy(),
        Optional[FakeManaged](world.managed.copy()),
    )
    return _MacEnroller.open(world.settings(), ports^)


def _mac_only() -> Claims:
    var out = Claims()
    out.mac_serial = Optional[String]("C02TEST0ABCD")
    out.platform_uuid = Optional[String]("12345678-90AB-CDEF-1234-567890ABCDEF")
    return out^


def _refusal_text(text: String) raises -> String:
    """What `parse_ioreg` refuses `text` with; an error when it accepts."""
    var caught = Optional[ClaimsError]()
    try:
        _ = parse_ioreg(text)
    except e:
        caught = Optional[ClaimsError](e^)
    if not caught:
        raise Error("accepted: " + text)
    return String(caught.value())


def _repeat(text: String, count: Int) -> String:
    var out = String()
    for _ in range(count):
        out += text
    return out^


# Proves the serial and platform UUID are read from the lines of exactly those keys, whatever the case of the UUID.
# Catches a serial or UUID taken from a key that only begins like it, from a data line, or refused for its letter case.
def test_parse_ioreg_reads_serial_and_platform_uuid() raises:
    var ids = parse_ioreg(_output(String(SERIAL_LINE), String(UUID_LINE)))
    assert_true(ids == MacIds(String("C02TEST0ABCD"), String("12345678-90AB-CDEF-1234-567890ABCDEF")))
    var lower = parse_ioreg(_uuid('"abcdef01-2345-6789-abcd-ef0123456789"'))
    assert_equal(lower.platform_uuid, "abcdef01-2345-6789-abcd-ef0123456789")


# Proves an enrollment of a Mac with no serial, an empty one or one that is not a quoted string stops with the reason and
# never calls the coordinator. Catches a request posted for a Mac that has nothing to claim.
def test_ioreg_output_without_a_serial_or_with_an_empty_one_stops_enrollment() raises:
    var names = List[String]()
    names.append("mac_no_serial")
    names.append("mac_empty_serial")
    names.append("mac_unquoted_serial")
    var texts = List[String]()
    texts.append(_output(String(), String(UUID_LINE)))
    texts.append(_output('"IOPlatformSerialNumber" = ""', String(UUID_LINE)))
    texts.append(_output('"IOPlatformSerialNumber" = C02TEST0ABCD', String(UUID_LINE)))
    var messages = List[String]()
    messages.append("the host's claims: ioreg output has no IOPlatformSerialNumber")
    messages.append("the host's claims: ioreg output has an empty IOPlatformSerialNumber")
    messages.append("the host's claims: ioreg output has a malformed IOPlatformSerialNumber")
    for i in range(3):
        var world = World.new(names[i])
        var enroller = _mac_enroller(world, texts[i])
        var refused = Optional[EnrollError]()
        try:
            _ = enroller.run_once()
        except e:
            refused = Optional[EnrollError](e^)
        assert_true(Bool(refused))
        assert_equal(refused.value().kind, EnrollError.CLAIMS)
        assert_equal(String(refused.value()), messages[i])
        assert_equal(len(world.coordinator.enrolls()), 0)
        assert_equal(len(world.coordinator.polls()), 0)


# Proves a Mac's claims carry its serial and platform UUID and no Linux field, and that the request the coordinator
# receives carries the same. Catches Linux fields filled on a Mac, a Mac field lost on the way to the request, or a serial
# and UUID that are not the request's claims.
def test_mac_claims_carry_serial_and_platform_uuid_and_no_linux_fields() raises:
    var claims = _mac_claims(_output(String(SERIAL_LINE), String(UUID_LINE))).claims()
    assert_true(claims == _mac_only())

    var world = World.new("mac_claims_request")
    var enroller = _mac_enroller(world, _output(String(SERIAL_LINE), String(UUID_LINE)))
    assert_equal(enroller.run_once().kind, Outcome.PENDING)
    var enrolls = world.coordinator.enrolls()
    assert_equal(len(enrolls), 1)
    assert_true(enrolls[0].claims == _mac_only())


# Proves each value the parser must refuse is refused with its own text, the longest serial is accepted, and an `ioreg`
# that cannot be run is reported. Catches a value accepted, or reported as another kind of fault, and an `ioreg` that
# cannot be run being hidden.
def test_parse_ioreg_refuses_each_malformed_value() raises:
    var long = _repeat("A", 65)
    var twice = _output(String(SERIAL_LINE) + "\n    " + String(SERIAL_LINE), String(UUID_LINE))
    var texts = List[String]()
    var messages = List[String]()
    texts.append(_output(String(SERIAL_LINE), String()))
    messages.append("ioreg output has no IOPlatformUUID")
    texts.append(twice^)
    messages.append("ioreg output has more than one IOPlatformSerialNumber")
    texts.append(_uuid('""'))
    messages.append("ioreg output has an empty IOPlatformUUID")
    texts.append(_uuid('"   "'))
    messages.append("ioreg output has an empty IOPlatformUUID")
    var bad_uuids = List[String]()
    bad_uuids.append(String('"12345678-90AB-CDEF-1234-567890ABCDE"'))
    bad_uuids.append(String('"12345678-90AB-CDEF-1234-567890ABCDEG"'))
    bad_uuids.append(String('"1234567-890AB-CDEF-1234-567890ABCDEF"'))
    bad_uuids.append(String('"12345678-90AB-CDEF-1234-567890ABCDEF" extra'))
    for i in range(len(bad_uuids)):
        texts.append(_uuid(bad_uuids[i]))
        messages.append("ioreg output has a malformed IOPlatformUUID")
    var bad_serials = List[String]()
    bad_serials.append(String('"C02 TEST0ABC"'))
    bad_serials.append(String('"C02TEST0ABC') + chr(0xE9) + '"')
    bad_serials.append(String('"') + long + '"')
    bad_serials.append(String('"C02TEST0ABCD" extra'))
    bad_serials.append(String('C02TEST0ABCD"'))
    bad_serials.append(String('"C02TEST0ABCD'))
    for i in range(len(bad_serials)):
        texts.append(_serial(bad_serials[i]))
        messages.append("ioreg output has a malformed IOPlatformSerialNumber")
    texts.append(_serial('"  "'))
    messages.append("ioreg output has an empty IOPlatformSerialNumber")
    texts.append(String())
    messages.append("ioreg output has no IOPlatformSerialNumber")
    for i in range(len(texts)):
        assert_equal(_refusal_text(texts[i]), messages[i])

    var longest = _repeat("A", 64)
    var ids = parse_ioreg(_serial('"' + longest + '"'))
    assert_equal(ids.serial, longest)

    var unreadable = MacClaims[FakeIoreg](FakeIoreg(Optional[String]()))
    var refused = Optional[ClaimsError]()
    try:
        _ = unreadable.claims()
    except e:
        refused = Optional[ClaimsError](e^)
    assert_true(Bool(refused))
    assert_equal(refused.value().kind, ClaimsError.UNREADABLE)
    assert_equal(String(refused.value()), "ioreg could not be read: ioreg not found")


# Proves the identifiers and a claims error print their fields in a log, as the Rust Debug text does. Catches identifiers
# or an error that print as something else.
def test_mac_ids_and_a_claims_error_print_their_fields() raises:
    var ids = parse_ioreg(_output(String(SERIAL_LINE), String(UUID_LINE)))
    assert_equal(
        String(ids),
        'MacIds { serial: "C02TEST0ABCD", platform_uuid: "12345678-90AB-CDEF-1234-567890ABCDEF" }',
    )
    assert_equal(ClaimsError.missing("IOPlatformUUID").debug(), 'Missing("IOPlatformUUID")')
    assert_equal(ClaimsError.empty("IOPlatformUUID").debug(), 'Empty("IOPlatformUUID")')
    assert_equal(ClaimsError.malformed("IOPlatformUUID").debug(), 'Malformed("IOPlatformUUID")')
    assert_equal(ClaimsError.repeated("IOPlatformUUID").debug(), 'Repeated("IOPlatformUUID")')
    assert_false(ids == MacIds(String("C02TEST0ABCD"), String("00000000-0000-0000-0000-000000000000")))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
