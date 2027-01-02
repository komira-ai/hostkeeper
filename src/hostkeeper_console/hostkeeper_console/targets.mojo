# =============================================================================
# targets.mojo -- the console targets file (`--console-targets-file`, optional): an address the coordinator dials for a device,
# by the device's MAC.
# =============================================================================
#
# The port of crates/hostkeeper-console/src/targets.rs. A BMC the file names is dialled at that address alone (an override); any
# other BMC at the address its host's daemon reports or the coordinator's neighbour table holds. A Mac is dialled only at the
# address it names. The file is `[[target]]` tables with `mac` and `address`, both strings; a MAC and an address are each named
# once; the port is the device's (623 for a BMC, 5900 for a Mac). The address rules are `address.mojo`'s.
#
# Differences from the Rust: as `operators.mojo`: the text of a TOML error is not the toml crate's. The entries are kept in
# the order of the file (the file is at most 1 MiB), not by MAC.
# =============================================================================

from hostkeeper_config.debug_text import debug_str
from hostkeeper_enrollment.names import MacAddress

from hostkeeper_console.address import Address
from hostkeeper_console.read_error import ReadError, read_text
from hostkeeper_console.toml_shape import (
    ShapeError,
    entries_of,
    get_of,
    keys_of,
    missing_field,
    parse_document,
    string_of,
    unknown_field,
)

comptime FLAG: StaticString = "--console-targets-file"
"""The flag that names the file, which error texts name instead of its path."""

comptime MAX_FILE_BYTES: UInt64 = 1 << 20
"""The longest file read."""


struct TargetsError(Copyable, Equatable, Movable, Writable):
    """Why the file is refused. The text names the flag, never the path."""

    comptime READ = 0
    """The file could not be read (`read_error` says why)."""
    comptime PARSE = 1
    """The text is not TOML of `[[target]]` entries with `mac` and `address`."""
    comptime MAC = 2
    """An entry's MAC is no MAC address."""
    comptime ADDRESS = 3
    """An entry's address is neither an IP address nor a DNS name."""
    comptime REPEATED_MAC = 4
    """Two entries name one MAC."""
    comptime REPEATED_ADDRESS = 5
    """Two entries name one address."""

    var kind: Int
    var text: String
    """The whole message."""
    var read_error: Optional[ReadError]
    """For `READ`, the reason."""

    def __init__(out self, kind: Int, text: String, read_error: Optional[ReadError] = Optional[ReadError]()):
        self.kind = kind
        self.text = text.copy()
        self.read_error = read_error.copy()

    @staticmethod
    def of_read(error: ReadError) -> Self:
        return Self(Self.READ, String(error), Optional[ReadError](error.copy()))

    @staticmethod
    def parse(why: String) -> Self:
        return Self(Self.PARSE, String(FLAG, ": ", why))

    @staticmethod
    def mac(index: Int, mac: String) -> Self:
        return Self(Self.MAC, String(FLAG, ": target ", index, ": ", debug_str(mac), " is not a MAC address"))

    @staticmethod
    def address(index: Int, address: String) -> Self:
        return Self(
            Self.ADDRESS,
            String(FLAG, ": target ", index, ": ", debug_str(address), " is not an IP address or a DNS name"),
        )

    @staticmethod
    def repeated_mac(mac: MacAddress) -> Self:
        return Self(Self.REPEATED_MAC, String(FLAG, ": the MAC ", mac, " is named twice"))

    @staticmethod
    def repeated_address(address: Address) -> Self:
        return Self(Self.REPEATED_ADDRESS, String(FLAG, ": the address ", address, " is named twice"))

    def __eq__(self, other: Self) -> Bool:
        if self.kind != other.kind or self.text != other.text:
            return False
        if Bool(self.read_error) != Bool(other.read_error):
            return False
        if self.read_error:
            return self.read_error.value() == other.read_error.value()
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.text)


struct Targets(Copyable, Equatable, Movable, Sized):
    """The targets of the file: an address for each MAC it names."""

    var _macs: List[MacAddress]
    var _addresses: List[Address]

    def __init__(out self):
        self._macs = List[MacAddress]()
        self._addresses = List[Address]()

    @staticmethod
    def parse(text: String) raises TargetsError -> Self:
        """The targets of the file's text `text`: refused when the text is not the file's TOML, an entry's MAC or address does
        not parse, or a MAC or an address is named twice."""
        var entries = List[Tuple[String, String]]()
        var failed = Optional[ShapeError]()
        try:
            entries = _entries(text)
        except e:
            failed = Optional[ShapeError](e^)
        if failed:
            raise TargetsError.parse(failed.value().text)
        var out = Self()
        for i in range(len(entries)):
            var index = i + 1
            var mac_text = entries[i][0].copy()
            var mac: MacAddress
            try:
                mac = MacAddress.parse(mac_text)
            except:
                raise TargetsError.mac(index, mac_text)
            var parsed = Address.parse(entries[i][1])
            if not parsed:
                raise TargetsError.address(index, entries[i][1])
            var address = parsed.take()
            for k in range(len(out._macs)):
                if out._macs[k] == mac:
                    raise TargetsError.repeated_mac(mac)
            for k in range(len(out._addresses)):
                if out._addresses[k] == address:
                    raise TargetsError.repeated_address(address)
            out._macs.append(mac^)
            out._addresses.append(address^)
        return out^

    @staticmethod
    def read(path: String) raises TargetsError -> Self:
        """The targets of the file at `path`: refused when it cannot be read, is over `MAX_FILE_BYTES` or not UTF-8, or its
        text is refused as `parse` refuses it."""
        var text: String
        try:
            text = read_text(path, String(FLAG), MAX_FILE_BYTES)
        except e:
            raise TargetsError.of_read(e)
        return Self.parse(text)

    def address_of(self, mac: MacAddress) -> Optional[Address]:
        """The address of the device whose MAC is `mac`, if the file gives one."""
        for i in range(len(self._macs)):
            if self._macs[i] == mac:
                return Optional[Address](self._addresses[i].copy())
        return Optional[Address]()

    def __len__(self) -> Int:
        """How many targets the file names."""
        return len(self._macs)

    def __eq__(self, other: Self) -> Bool:
        if len(self._macs) != len(other._macs):
            return False
        for i in range(len(self._macs)):
            var found = other.address_of(self._macs[i])
            if not found or found.value() != self._addresses[i]:
                return False
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def _entries(text: String) raises ShapeError -> List[Tuple[String, String]]:
    """The `[[target]]` entries of the file, in file order, once the whole document is held to its shape."""
    var document = parse_document(text.as_bytes())
    var tables = entries_of(document, String("target"))
    var known = List[String]()
    known.append(String("mac"))
    known.append(String("address"))
    var out = List[Tuple[String, String]]()
    for t in range(len(tables)):
        var mac = Optional[String]()
        var address = Optional[String]()
        var keys = keys_of(tables[t])
        for i in range(len(keys)):
            if keys[i] == "mac":
                mac = Optional[String](string_of(get_of(tables[t], keys[i])))
            elif keys[i] == "address":
                address = Optional[String](string_of(get_of(tables[t], keys[i])))
            else:
                raise unknown_field(keys[i], known)
        if not mac:
            raise missing_field(String("mac"))
        if not address:
            raise missing_field(String("address"))
        out.append((mac.take(), address.take()))
    return out^
