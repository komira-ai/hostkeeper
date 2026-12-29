# =============================================================================
# names.mojo -- the names enrollment deals in.
# =============================================================================
#
# The port of crates/hostkeeper-enrollment/src/names.rs: host ids, roles,
# service names, the SHA-256 of a public key (which is also a request's id) and
# MAC addresses. Lengths are bytes. A refusal is a `BadName`, whose text is the
# Rust crate's word for word. The Rust `Debug` forms (`KeyHash(..)`,
# `MacAddress(..)`) have no counterpart: a value writes as itself. Step H10 adds `KeyHash.__lt__` and `MacAddress.__lt__`
# (byte and octet order: the Rust types derive `Ord`, and the enrollment store lists by it).
# =============================================================================

from crypto import hex_lower, sha256

from hostkeeper_enrollment._debug import debug_str


struct BadName(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """A name that does not match its grammar."""

    var what: String
    """What the name was to be: `host id`, `role`, `service name` or `MAC address`."""
    var value: String
    """The text that was refused."""
    var grammar: String
    """The grammar, as text."""

    def __init__(out self, what: String, value: String, grammar: String):
        self.what = what.copy()
        self.value = value.copy()
        self.grammar = grammar.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.what == other.what and self.value == other.value and self.grammar == other.grammar

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.what, " ", debug_str(self.value), " does not match its grammar (", self.grammar, ")")


def _is_lower_digit_dash(b: Int) -> Bool:
    return (b >= 97 and b <= 122) or (b >= 48 and b <= 57) or b == 45


def _is_portable(b: Int) -> Bool:
    """A POSIX portable filename character (POSIX.1-2017, 3.282): `A-Z a-z 0-9 . _ -`."""
    return (b >= 97 and b <= 122) or (b >= 65 and b <= 90) or (b >= 48 and b <= 57) or b == 46 or b == 95 or b == 45


def _matches_dns_label(text: String, max: Int) -> Bool:
    """Whether `text` is 1 to `max` bytes of `a-z0-9-` that neither starts nor ends with `-`."""
    var bytes = text.as_bytes()
    var count = len(bytes)
    if count < 1 or count > max:
        return False
    for i in range(count):
        if not _is_lower_digit_dash(Int(bytes[i])):
            return False
    return bytes[0] != 45 and bytes[count - 1] != 45


struct HostId(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """A host's id: a DNS label, `^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$`. A certificate names its host as `host:<id>`."""

    comptime GRAMMAR = "1 to 63 of a-z, 0-9 and -, not starting or ending with -"
    """The grammar, as the refusal states it."""

    var _id: String

    def __init__(out self, *, _checked: String):
        """For `parse` alone, with an id that keeps the grammar."""
        self._id = _checked.copy()

    @staticmethod
    def parse(text: String) raises BadName -> HostId:
        """`text` as a host id, or `BadName` when it does not match `GRAMMAR`."""
        if _matches_dns_label(text, 63):
            return HostId(_checked=text)
        raise BadName(String("host id"), text, String(Self.GRAMMAR))

    def as_str(self) -> String:
        """The id as text."""
        return self._id.copy()

    def __eq__(self, other: Self) -> Bool:
        return self._id == other._id

    def __ne__(self, other: Self) -> Bool:
        return self._id != other._id

    def __lt__(self, other: Self) -> Bool:
        return self._id < other._id

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self._id)


struct Role(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """A role: 1 to 32 bytes of `a-z0-9-`, not starting or ending with `-`."""

    comptime GRAMMAR = "1 to 32 of a-z, 0-9 and -, not starting or ending with -"
    """The grammar, as the refusal states it."""

    var _role: String

    def __init__(out self, *, _checked: String):
        """For `parse` alone, with a role that keeps the grammar."""
        self._role = _checked.copy()

    @staticmethod
    def parse(text: String) raises BadName -> Role:
        """`text` as a role, or `BadName` when it does not match `GRAMMAR`."""
        if _matches_dns_label(text, 32):
            return Role(_checked=text)
        raise BadName(String("role"), text, String(Self.GRAMMAR))

    def as_str(self) -> String:
        """The role as text."""
        return self._role.copy()

    def __eq__(self, other: Self) -> Bool:
        return self._role == other._role

    def __ne__(self, other: Self) -> Bool:
        return self._role != other._role

    def __lt__(self, other: Self) -> Bool:
        return self._role < other._role

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self._role)


struct ServiceName(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """A service name: `^[A-Za-z0-9_][A-Za-z0-9._-]{0,254}$`, the POSIX portable filename characters, 1 to 255 bytes,
    not beginning with `-` or `.`. The same rule as `hostkeeper_config`'s; this package depends on no other of the
    repository, so it holds its own copy.
    """

    comptime GRAMMAR = "1 to 255 of A-Z, a-z, 0-9, ., _ and -, not beginning with - or ."
    """The grammar, as the refusal states it."""

    var _name: String

    def __init__(out self, *, _checked: String):
        """For `parse` alone, with a name that keeps the grammar."""
        self._name = _checked.copy()

    @staticmethod
    def parse(text: String) raises BadName -> ServiceName:
        """`text` as a service name, or `BadName` when it does not match `GRAMMAR`."""
        var bytes = text.as_bytes()
        var ok = len(bytes) >= 1 and len(bytes) <= 255 and bytes[0] != 45 and bytes[0] != 46
        if ok:
            for i in range(len(bytes)):
                if not _is_portable(Int(bytes[i])):
                    ok = False
                    break
        if ok:
            return ServiceName(_checked=text)
        raise BadName(String("service name"), text, String(Self.GRAMMAR))

    def as_str(self) -> String:
        """The name as text."""
        return self._name.copy()

    def __eq__(self, other: Self) -> Bool:
        return self._name == other._name

    def __ne__(self, other: Self) -> Bool:
        return self._name != other._name

    def __lt__(self, other: Self) -> Bool:
        return self._name < other._name

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self._name)


def _hex_value(b: Int, upper: Bool) -> Int:
    """The value of the hex digit `b` (lower case, and upper case when `upper`), or -1."""
    if b >= 48 and b <= 57:
        return b - 48
    if b >= 97 and b <= 102:
        return b - 87
    if upper and b >= 65 and b <= 70:
        return b - 55
    return -1


struct KeyHash(Copyable, Equatable, Movable, Writable):
    """The SHA-256 of a DER SubjectPublicKeyInfo. A request's id is the key hash of its CSR's key, computed by the
    store, never taken from the client.
    """

    var _bytes: List[UInt8]

    def __init__(out self, *, _checked: List[UInt8]):
        """For this module alone, with exactly 32 bytes."""
        self._bytes = _checked.copy()

    @staticmethod
    def of_spki(spki_der: Span[UInt8, _]) -> KeyHash:
        """The SHA-256 of `spki_der` (komira's `crypto`)."""
        var digest = sha256(spki_der)
        var out = List[UInt8]()
        for i in range(32):
            out.append(digest[i])
        return KeyHash(_checked=out)

    @staticmethod
    def from_bytes(bytes: Span[UInt8, _]) -> Optional[KeyHash]:
        """The hash whose bytes are `bytes`, which must be exactly 32."""
        if len(bytes) != 32:
            return Optional[KeyHash]()
        var out = List[UInt8]()
        for i in range(32):
            out.append(bytes[i])
        return Optional[KeyHash](KeyHash(_checked=out))

    @staticmethod
    def from_hex(text: String) -> Optional[KeyHash]:
        """The hash spelled as 64 lower-case hex digits. Upper-case digits are no hash: only the one spelling
        `to_hex` gives is.
        """
        var chars = text.as_bytes()
        if len(chars) != 64:
            return Optional[KeyHash]()
        var out = List[UInt8]()
        for i in range(32):
            var high = _hex_value(Int(chars[2 * i]), False)
            var low = _hex_value(Int(chars[2 * i + 1]), False)
            if high < 0 or low < 0:
                return Optional[KeyHash]()
            out.append(UInt8(high * 16 + low))
        return Optional[KeyHash](KeyHash(_checked=out))

    def as_bytes(self) -> List[UInt8]:
        """The 32 bytes."""
        return self._bytes.copy()

    def to_hex(self) -> String:
        """The 64 lower-case hex digits: the spelling of file names and of the poll message."""
        return hex_lower(Span(self._bytes))

    def equals_in_constant_time(self, other: KeyHash) -> Bool:
        """Whether `other` is the same hash, compared over all 32 bytes whatever they hold, so the time it takes says
        nothing of where two hashes differ.
        """
        var differ = UInt8(0)
        for i in range(32):
            differ |= self._bytes[i] ^ other._bytes[i]
        return differ == 0

    def __eq__(self, other: Self) -> Bool:
        return self.equals_in_constant_time(other)

    def __ne__(self, other: Self) -> Bool:
        return not self.equals_in_constant_time(other)

    def __lt__(self, other: Self) -> Bool:
        """Whether this hash sorts before `other`: by the 32 bytes from the first (the order of the Rust `derive(Ord)`; the
        store lists its requests in it)."""
        for i in range(32):
            if self._bytes[i] != other._bytes[i]:
                return self._bytes[i] < other._bytes[i]
        return False

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.to_hex())


struct MacAddress(Copyable, Equatable, Movable, Writable):
    """A MAC address: six octets. It reads as six pairs of hex digits separated all by `:` or all by `-`, or as twelve
    hex digits with no separator, in either case (`AA-BB-CC-DD-EE-FF`, `aa:bb:cc:dd:ee:ff`, `aabbccddeeff`), and is
    written in one spelling, lower-case and colon-separated, so two spellings of one address compare equal.
    """

    comptime GRAMMAR = "six pairs of hex digits separated all by : or all by -, or twelve hex digits"
    """The grammar, as the refusal states it."""

    var _octets: List[UInt8]

    def __init__(out self, *, _checked: List[UInt8]):
        """For `parse` alone, with exactly six octets."""
        self._octets = _checked.copy()

    @staticmethod
    def parse(text: String) raises BadName -> MacAddress:
        """`text` as a MAC address, or `BadName` when it does not match `GRAMMAR`."""
        var bytes = text.as_bytes()
        var digits = List[UInt8]()
        var separated = len(bytes) == 17 and (bytes[2] == 58 or bytes[2] == 45)
        var good = True
        if separated:
            var separator = bytes[2]
            for i in range(17):
                if (i % 3 == 2) != (bytes[i] == separator):
                    good = False
                    break
                if bytes[i] != separator:
                    digits.append(bytes[i])
        else:
            for i in range(len(bytes)):
                digits.append(bytes[i])
        if good and len(digits) == 12:
            var octets = List[UInt8]()
            for pair in range(6):
                var high = _hex_value(Int(digits[2 * pair]), True)
                var low = _hex_value(Int(digits[2 * pair + 1]), True)
                if high < 0 or low < 0:
                    good = False
                    break
                octets.append(UInt8(high * 16 + low))
            if good:
                return MacAddress(_checked=octets)
        raise BadName(String("MAC address"), text, String(Self.GRAMMAR))

    def octets(self) -> List[UInt8]:
        """The six octets."""
        return self._octets.copy()

    def is_universal_unicast(self) -> Bool:
        """Whether the address was assigned by the maker of the interface: a unicast address (the low bit of the first
        octet clear) that is universally administered (the next bit clear). A locally administered address (a bridge,
        a veth, a virtual machine's) is made up on the host and may repeat on another, so it binds no host.
        """
        if self._octets[0] & 0b11 != 0:
            return False
        for i in range(6):
            if self._octets[i] != 0:
                return True
        return False

    def __eq__(self, other: Self) -> Bool:
        return self._octets == other._octets

    def __ne__(self, other: Self) -> Bool:
        return self._octets != other._octets

    def __lt__(self, other: Self) -> Bool:
        """Whether this address sorts before `other`: by the six octets from the first (the order of the Rust `derive(Ord)`,
        which sorts the MACs a host claims)."""
        for i in range(6):
            if self._octets[i] != other._octets[i]:
                return self._octets[i] < other._octets[i]
        return False

    def write_to(self, mut writer: Some[Writer]):
        for i in range(6):
            if i > 0:
                writer.write(":")
            var one = List[UInt8]()
            one.append(self._octets[i])
            writer.write(hex_lower(Span(one)))
