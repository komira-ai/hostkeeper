# =============================================================================
# ioreg_ids.mojo -- the identifiers of a Mac as `ioreg -rd1 -c IOPlatformExpertDevice` reports them.
# =============================================================================
#
# The port of `parse_ioreg`, `value_of` and `MacIds` of crates/hostkeeper-enroll/src/claims.rs (lines 62 to 120), which the
# collector `macos` reads the hardware serial through. Step H18 ports that crate; this is the part the maintenance look needs, and
# `hostkeeper_enroll` can import it from here.
#
# The relevant lines look like `    "IOPlatformSerialNumber" = "C02ABCDEFGH1"`: each key must be on exactly one line with a
# double-quoted value and nothing after it. The serial is one to 64 ASCII letters and digits; the UUID is 36 characters in the
# 8-4-4-4-12 form of hex digits.
#
# Deviations from the Rust: `ClaimsError` is the String it displays (`ioreg output has no <KEY>`, `has an empty <KEY>`, `has a
# malformed <KEY>`, `has more than one <KEY>`), raised from `parse_ioreg`; the lines are those of `hostkeeper_install._text.lines`.
#
# Not ported: `ClaimsSource`, `ClaimsError::Unreadable`, `Ioreg` and `MacClaims` (the claims of the enrollment, step H18).
# =============================================================================

from hostkeeper_install._text import lines, trim

from hostkeeper_daemon_maintenance.texts import split_once, strip_prefix

comptime SERIAL_KEY = "IOPlatformSerialNumber"
"""The key of a Mac's serial number in `ioreg` output."""
comptime UUID_KEY = "IOPlatformUUID"
"""The key of a Mac's platform UUID in `ioreg` output."""
comptime MAX_SERIAL: Int = 64
"""The longest serial number accepted."""


struct MacIds(Copyable, Equatable, Movable, Writable):
    """The identifiers of a Mac, as `ioreg` reports them."""

    var serial: String
    """`IOPlatformSerialNumber`: one to 64 ASCII letters and digits."""
    var platform_uuid: String
    """`IOPlatformUUID`: 36 characters in the 8-4-4-4-12 form of hex digits."""

    def __init__(out self, serial: String, platform_uuid: String):
        self.serial = serial.copy()
        self.platform_uuid = platform_uuid.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.serial == other.serial and self.platform_uuid == other.platform_uuid

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("MacIds(", self.serial, ", ", self.platform_uuid, ")")


def _is_alnum(b: UInt8) -> Bool:
    return (
        (b >= UInt8(ord("0")) and b <= UInt8(ord("9")))
        or (b >= UInt8(ord("a")) and b <= UInt8(ord("z")))
        or (b >= UInt8(ord("A")) and b <= UInt8(ord("Z")))
    )


def _is_hex(b: UInt8) -> Bool:
    return (
        (b >= UInt8(ord("0")) and b <= UInt8(ord("9")))
        or (b >= UInt8(ord("a")) and b <= UInt8(ord("f")))
        or (b >= UInt8(ord("A")) and b <= UInt8(ord("F")))
    )


def _value_of(text: String, key: String) raises String -> String:
    """The text between the double quotes of the one line `"<key>" = "<value>"` of `text`."""
    var prefix = String('"', key, '" = ')
    var found = List[String]()
    var all = lines(text)
    for i in range(len(all)):
        var rest = strip_prefix(trim(all[i]), prefix)
        if rest:
            found.append(rest.value().copy())
    if len(found) == 0:
        raise "ioreg output has no " + key
    if len(found) > 1:
        raise "ioreg output has more than one " + key
    var quoted = strip_prefix(found[0], '"')
    if not quoted:
        raise "ioreg output has a malformed " + key
    var parts = split_once(quoted.value(), '"')
    if not parts:
        raise "ioreg output has a malformed " + key
    if parts.value()[1].byte_length() > 0:
        raise "ioreg output has a malformed " + key
    var value = parts.value()[0].copy()
    if trim(value).byte_length() == 0:
        raise "ioreg output has an empty " + key
    return value^


def parse_ioreg(text: String) raises String -> MacIds:
    """The identifiers in `text`, the output of `ioreg -rd1 -c IOPlatformExpertDevice`; the reason when a key is missing, empty,
    malformed or repeated."""
    var serial = _value_of(text, SERIAL_KEY)
    var serial_ok = serial.byte_length() >= 1 and serial.byte_length() <= MAX_SERIAL
    for b in serial.as_bytes():
        if not _is_alnum(b):
            serial_ok = False
    if not serial_ok:
        raise String("ioreg output has a malformed ") + SERIAL_KEY
    var uuid = _value_of(text, UUID_KEY)
    var uuid_ok = uuid.byte_length() == 36
    if uuid_ok:
        var bytes = uuid.as_bytes()
        for i in range(36):
            if i == 8 or i == 13 or i == 18 or i == 23:
                if bytes[i] != UInt8(ord("-")):
                    uuid_ok = False
            elif not _is_hex(bytes[i]):
                uuid_ok = False
    if not uuid_ok:
        raise String("ioreg output has a malformed ") + UUID_KEY
    return MacIds(serial, uuid)
