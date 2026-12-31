# =============================================================================
# claims.mojo -- the claims a host makes about itself in its enrollment request:
# its machine id, its DMI product serial and uuid, the link-layer addresses of its
# network interfaces, and the MAC address of its BMC (`bmc`).
# =============================================================================
#
# The port of crates/hostkeeper-enroll/src/claims.rs, without the BMC part (that
# is `bmc`). On a Mac the claims are the serial number and the platform UUID that
# `ioreg` reports.
#
# Claims help an operator recognise a machine. They are not proof and authorise
# nothing: an operator approves a request by the SHA-256 of its key, never by its
# claims (design section 5.7, step 2). On Linux a claim that cannot be read (a
# virtual machine without DMI data, a daemon that is not root, a missing file, a
# host with no BMC or a BMC that refuses) is absent, never an error:
# `LinuxClaims` never raises. On a Mac the serial and the platform UUID are
# required: a missing or malformed value is a `ClaimsError` that stops enrollment
# before any request is posted, and no placeholder takes its place.
#
# Where the port differs: a `LinuxClaims` takes the type of its BMC reader as a
# parameter (`LinuxClaims[NoIpmi]` has none), a source keeps its reader by value,
# and what the Rust `Debug` printed is `write_to`.
# =============================================================================

from hostkeeper_config.debug_text import debug_str
from hostkeeper_steps._sys import IoError, join, list_names, read_text

from hostkeeper_enroll.bmc import Ipmi, bmc_mac
from hostkeeper_enroll.wire import Claims

comptime _SERIAL_KEY = "IOPlatformSerialNumber"
"""The key of a Mac's serial number in `ioreg` output."""

comptime _UUID_KEY = "IOPlatformUUID"
"""The key of a Mac's platform UUID in `ioreg` output."""

comptime _MAX_SERIAL = 64
"""The longest serial number accepted."""

comptime _NO_ADDRESS = "00:00:00:00:00:00"
"""The address a loopback interface reports; not a claim."""


trait ClaimsSource(Deinitable, Movable):
    """Where the claims come from."""

    def claims(self) raises ClaimsError -> Claims:
        ...


struct ClaimsError(Copyable, Movable, Writable):
    """Why a Mac's claims could not be made."""

    comptime UNREADABLE: Int = 0
    comptime MISSING: Int = 1
    comptime EMPTY: Int = 2
    comptime MALFORMED: Int = 3
    comptime REPEATED: Int = 4

    var kind: Int
    var io: Optional[IoError]
    """Why `ioreg` could not be read, for `UNREADABLE`."""
    var key: String
    """The `ioreg` key the other kinds name."""

    def __init__(out self, kind: Int, var io: Optional[IoError], var key: String):
        self.kind = kind
        self.io = io^
        self.key = key^

    @staticmethod
    def unreadable(why: IoError) -> Self:
        return Self(Self.UNREADABLE, Optional[IoError](why.copy()), String())

    @staticmethod
    def missing(key: String) -> Self:
        return Self(Self.MISSING, Optional[IoError](), key)

    @staticmethod
    def empty(key: String) -> Self:
        return Self(Self.EMPTY, Optional[IoError](), key)

    @staticmethod
    def malformed(key: String) -> Self:
        return Self(Self.MALFORMED, Optional[IoError](), key)

    @staticmethod
    def repeated(key: String) -> Self:
        return Self(Self.REPEATED, Optional[IoError](), key)

    def debug(self) -> String:
        """What the Rust `Debug` of the error writes: the kind and its key, as in `Missing("IOPlatformUUID")`."""
        if self.kind == Self.UNREADABLE:
            return String("Unreadable(") + String(self.io.value()) + ")"
        var name = String("Repeated")
        if self.kind == Self.MISSING:
            name = String("Missing")
        elif self.kind == Self.EMPTY:
            name = String("Empty")
        elif self.kind == Self.MALFORMED:
            name = String("Malformed")
        return name + "(" + debug_str(self.key) + ")"

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.UNREADABLE:
            writer.write("ioreg could not be read: ", self.io.value())
        elif self.kind == Self.MISSING:
            writer.write("ioreg output has no ", self.key)
        elif self.kind == Self.EMPTY:
            writer.write("ioreg output has an empty ", self.key)
        elif self.kind == Self.MALFORMED:
            writer.write("ioreg output has a malformed ", self.key)
        else:
            writer.write("ioreg output has more than one ", self.key)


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
        writer.write(
            "MacIds { serial: ",
            debug_str(self.serial),
            ", platform_uuid: ",
            debug_str(self.platform_uuid),
            " }",
        )


def _is_space(b: UInt8) -> Bool:
    return b == 0x20 or (b >= 0x09 and b <= 0x0D)


def _trim(text: String) -> String:
    """`text` without the white space at both ends."""
    var bytes = text.as_bytes()
    var lo = 0
    var hi = len(bytes)
    while lo < hi and _is_space(bytes[lo]):
        lo += 1
    while hi > lo and _is_space(bytes[hi - 1]):
        hi -= 1
    return String(unsafe_from_utf8=bytes[lo:hi])


def _lines(text: String) -> List[String]:
    """The lines of `text`: split at each line feed, a carriage return before it dropped, as `str::lines`."""
    var bytes = text.as_bytes()
    var out = List[String]()
    var start = 0
    var count = len(bytes)
    while start < count:
        var end = start
        while end < count and bytes[end] != 0x0A:
            end += 1
        var stop = end
        if stop > start and bytes[stop - 1] == 0x0D:
            stop -= 1
        out.append(String(unsafe_from_utf8=bytes[start:stop]))
        start = end + 1
    return out^


def _value_of(text: String, key: String) raises ClaimsError -> String:
    """The text between the double quotes of the one line `"<key>" = "<value>"` of `text`."""
    var prefix = String('"') + key + String('" = ')
    var found = List[String]()
    var lines = _lines(text)
    for i in range(len(lines)):
        var line = _trim(lines[i])
        if line.startswith(prefix):
            found.append(String(line[byte = prefix.byte_length() : line.byte_length()]))
    if len(found) == 0:
        raise ClaimsError.missing(key)
    if len(found) > 1:
        raise ClaimsError.repeated(key)
    var rest = found[0].copy()
    if not rest.startswith('"'):
        raise ClaimsError.malformed(key)
    var quoted = String(rest[byte=1 : rest.byte_length()])
    var close = quoted.find('"').or_else(-1)
    if close < 0:
        raise ClaimsError.malformed(key)
    var value = String(quoted[byte=0:close])
    var after = quoted.byte_length() - close - 1
    if after != 0:
        raise ClaimsError.malformed(key)
    if _trim(value).byte_length() == 0:
        raise ClaimsError.empty(key)
    return value^


def _is_hex(b: UInt8) -> Bool:
    return (b >= 48 and b <= 57) or (b >= 65 and b <= 70) or (b >= 97 and b <= 102)


def parse_ioreg(text: String) raises ClaimsError -> MacIds:
    """The identifiers in `text`, the output of `ioreg -rd1 -c IOPlatformExpertDevice`, whose relevant lines look like
    `    "IOPlatformSerialNumber" = "C02ABCDEFGH1"`. Each key must be on exactly one line with a double-quoted value and
    nothing after it.
    """
    var serial = _value_of(text, String(_SERIAL_KEY))
    var serial_bytes = serial.as_bytes()
    var serial_ok = len(serial_bytes) >= 1 and len(serial_bytes) <= _MAX_SERIAL
    for i in range(len(serial_bytes)):
        var b = serial_bytes[i]
        var alnum = (b >= 48 and b <= 57) or (b >= 65 and b <= 90) or (b >= 97 and b <= 122)
        if not alnum:
            serial_ok = False
    if not serial_ok:
        raise ClaimsError.malformed(String(_SERIAL_KEY))
    var uuid = _value_of(text, String(_UUID_KEY))
    var uuid_bytes = uuid.as_bytes()
    var uuid_ok = len(uuid_bytes) == 36
    if uuid_ok:
        for i in range(36):
            var b = uuid_bytes[i]
            if i == 8 or i == 13 or i == 18 or i == 23:
                if b != 45:
                    uuid_ok = False
            elif not _is_hex(b):
                uuid_ok = False
    if not uuid_ok:
        raise ClaimsError.malformed(String(_UUID_KEY))
    return MacIds(serial, uuid)


trait Ioreg(Deinitable, Movable):
    """What `ioreg` prints for the platform expert device."""

    def platform_expert(self) raises IoError -> String:
        """The text `ioreg -rd1 -c IOPlatformExpertDevice` prints. No implementation that runs `ioreg` is in this
        package; the daemon's macOS construction is to provide one."""
        ...


struct MacClaims[I: Ioreg](ClaimsSource):
    """The claims of a Mac: its serial number and platform UUID, read through `Ioreg`."""

    var ioreg: Self.I

    def __init__(out self, var ioreg: Self.I):
        self.ioreg = ioreg^

    def claims(self) raises ClaimsError -> Claims:
        var text = String()
        try:
            text = self.ioreg.platform_expert()
        except e:
            raise ClaimsError.unreadable(e)
        var ids = parse_ioreg(text)
        var made = Claims()
        made.mac_serial = Optional[String](ids.serial.copy())
        made.platform_uuid = Optional[String](ids.platform_uuid.copy())
        return made^


def _read_claim(path: String) -> Optional[String]:
    """The trimmed text of `path`; `None` when it cannot be read, is not UTF-8 or is blank."""
    try:
        var value = _trim(read_text(path))
        if value.byte_length() == 0:
            return Optional[String]()
        return Optional[String](value^)
    except:
        return Optional[String]()


def _sorted_unique(var values: List[String]) -> List[String]:
    """`values` sorted bytewise, without duplicates."""
    # Insertion sort: a host has a handful of interfaces.
    for i in range(1, len(values)):
        var j = i
        while j > 0 and values[j] < values[j - 1]:
            var held = values[j].copy()
            values[j] = values[j - 1].copy()
            values[j - 1] = held^
            j -= 1
    var out = List[String]()
    for i in range(len(values)):
        if len(out) == 0 or out[len(out) - 1] != values[i]:
            out.append(values[i].copy())
    return out^


def _addresses(net: String) -> List[String]:
    """The addresses in `<net>/<interface>/address`, sorted, without duplicates and without the all-zero address of a
    loopback interface."""
    var found = List[String]()
    try:
        var names = list_names(net)
        for i in range(len(names)):
            var address = _read_claim(join(join(net, names[i]), "address"))
            if address and address.value() != String(_NO_ADDRESS):
                found.append(address.value())
    except:
        return List[String]()
    return _sorted_unique(found^)


struct LinuxClaims[I: Ipmi](ClaimsSource, Equatable, Writable):
    """The claims of a Linux host, read from the files it is given and, when it has a reader, from its BMC."""

    var machine_id: String
    var product_serial: String
    var product_uuid: String
    var net: String
    var ipmi: Optional[Self.I]

    def __init__(
        out self,
        var machine_id: String,
        var product_serial: String,
        var product_uuid: String,
        var net: String,
    ):
        """The claims read from `machine_id`, `product_serial` and `product_uuid`, and from the `address` file of each
        directory in `net`; no BMC reader."""
        self.machine_id = machine_id^
        self.product_serial = product_serial^
        self.product_uuid = product_uuid^
        self.net = net^
        self.ipmi = Optional[Self.I]()

    @staticmethod
    def new(machine_id: String, product_serial: String, product_uuid: String, net: String) -> Self:
        return Self(machine_id.copy(), product_serial.copy(), product_uuid.copy(), net.copy())

    def with_ipmi(var self, var ipmi: Self.I) -> Self:
        """These claims, with the BMC's MAC asked of `ipmi`."""
        self.ipmi = Optional[Self.I](ipmi^)
        return self^

    @staticmethod
    def host() -> Self:
        """The host's own files: `/etc/machine-id`, `/sys/class/dmi/id/product_serial`,
        `/sys/class/dmi/id/product_uuid` and `/sys/class/net`, with no BMC reader."""
        return Self(
            String("/etc/machine-id"),
            String("/sys/class/dmi/id/product_serial"),
            String("/sys/class/dmi/id/product_uuid"),
            String("/sys/class/net"),
        )

    def has_ipmi(self) -> Bool:
        """Whether the source has a BMC reader."""
        return Bool(self.ipmi)

    def claims(self) raises ClaimsError -> Claims:
        var made = Claims()
        made.machine_id = _read_claim(self.machine_id)
        made.product_serial = _read_claim(self.product_serial)
        made.product_uuid = _read_claim(self.product_uuid)
        made.network_addresses = _addresses(self.net)
        if self.ipmi:
            made.bmc_mac = bmc_mac(self.ipmi.value())
        return made^

    def __eq__(self, other: Self) -> Bool:
        """Two sources are the same when they read the same files and both have a BMC reader or neither has."""
        return (
            self.machine_id == other.machine_id
            and self.product_serial == other.product_serial
            and self.product_uuid == other.product_uuid
            and self.net == other.net
            and Bool(self.ipmi) == Bool(other.ipmi)
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "LinuxClaims { machine_id: ",
            debug_str(self.machine_id),
            ", product_serial: ",
            debug_str(self.product_serial),
            ", product_uuid: ",
            debug_str(self.product_uuid),
            ", net: ",
            debug_str(self.net),
            ", ipmi: ",
            "true" if Bool(self.ipmi) else "false",
            " }",
        )
