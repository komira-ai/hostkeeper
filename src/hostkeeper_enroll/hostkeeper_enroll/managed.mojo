# =============================================================================
# managed.mojo -- a one-time nonce left in the managed preferences of the domain
# `dev.hostkeeper.enrollment`.
# =============================================================================
#
# The port of crates/hostkeeper-enroll/src/managed.rs. The coordinator's MDM that
# wrote it was removed (docs/design/coordinator-mdm.md) and the coordinator now
# ignores a nonce, so a Mac that has none posts none.
#
# A profile whose one payload sets two keys of that domain: `nonce`, the 32 bytes
# as data, and `request_id`, the request's key hash as 64 lower-case hex digits.
# macOS writes the effective preferences of the domain to `MANAGED_ENROLLMENT`, a
# property list, binary or XML, whose top-level dictionary holds the keys. Keys
# other than the two are ignored.
#
# `ManagedPreferences` is the port the enroller reads the file through, in each
# step that enrolls; `ManagedFile` is its implementation over the file, which it
# accepts only when the trusted account (root) owns it and no one else can write
# it (`trust.read_trusted`). `read_nonce` turns the bytes into a `ManagedNonce`. A
# file that is missing, untrusted or malformed is never an error of the step: the
# request stays pending for an operator.
#
# `MacNonce` itself is in `wire` (an `EnrollRequest` carries one), `NoManaged` is
# the type of an enroller that has no managed preferences (its `read` is never
# called: the enroller holds `None`).
# =============================================================================

from plist import PlistKind, PlistValue, read_plist

from hostkeeper_enroll.trust import TrustError, read_trusted
from hostkeeper_enroll.wire import MAC_NONCE_BYTES, MacNonce, RequestId

comptime MANAGED_ENROLLMENT = "/Library/Managed Preferences/dev.hostkeeper.enrollment.plist"
"""Where macOS writes the managed preferences of `dev.hostkeeper.enrollment`. Its path, owner and mode are to be checked
on a device (not checked on a device)."""


struct ManagedNonce(Copyable, Equatable, Movable, Writable):
    """What the managed preferences say: a nonce, and the request it was issued for."""

    var request_id: RequestId
    var nonce: MacNonce

    def __init__(out self, request_id: RequestId, var nonce: MacNonce):
        self.request_id = request_id
        self.nonce = nonce^

    def __eq__(self, other: Self) -> Bool:
        return self.request_id == other.request_id and self.nonce == other.nonce

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write('ManagedNonce { request_id: RequestId("', self.request_id, '"), nonce: ', self.nonce, " }")


struct ManagedError(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Why the managed preferences hold no nonce the enroller can use. No kind carries a byte of the file."""

    comptime NOT_PLIST: Int = 0
    comptime NOT_DICTIONARY: Int = 1
    comptime MISSING: Int = 2
    comptime NONCE_NOT_DATA: Int = 3
    comptime NONCE_LENGTH: Int = 4
    comptime REQUEST_ID: Int = 5

    var kind: Int
    var key: String
    """The key a `MISSING` kind names."""
    var length: Int
    """The length of a `NONCE_LENGTH` kind."""

    def __init__(out self, kind: Int, key: String, length: Int):
        self.kind = kind
        self.key = key.copy()
        self.length = length

    @staticmethod
    def not_plist() -> Self:
        return Self(Self.NOT_PLIST, String(), 0)

    @staticmethod
    def not_dictionary() -> Self:
        return Self(Self.NOT_DICTIONARY, String(), 0)

    @staticmethod
    def missing(key: String) -> Self:
        return Self(Self.MISSING, key, 0)

    @staticmethod
    def nonce_not_data() -> Self:
        return Self(Self.NONCE_NOT_DATA, String(), 0)

    @staticmethod
    def nonce_length(length: Int) -> Self:
        return Self(Self.NONCE_LENGTH, String(), length)

    @staticmethod
    def request_id() -> Self:
        return Self(Self.REQUEST_ID, String(), 0)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.key == other.key and self.length == other.length

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.NOT_PLIST:
            writer.write("not a property list")
        elif self.kind == Self.NOT_DICTIONARY:
            writer.write("not a dictionary at its top level")
        elif self.kind == Self.MISSING:
            writer.write("no ", self.key, " key")
        elif self.kind == Self.NONCE_NOT_DATA:
            writer.write("its nonce is not data")
        elif self.kind == Self.NONCE_LENGTH:
            writer.write("its nonce has ", self.length, " bytes, not ", MAC_NONCE_BYTES)
        else:
            writer.write("its request_id is not 64 lower-case hex digits")


trait ManagedPreferences(Deinitable, Movable):
    """The managed preferences of `dev.hostkeeper.enrollment`, as the bytes of their file."""

    def read(self) raises TrustError -> List[UInt8]:
        """The file's bytes, once it is judged trusted; an error when it is missing, not a regular file, not the trusted
        account's, writable by another, or unreadable."""
        ...


struct ManagedFile(Copyable, Equatable, ManagedPreferences, Movable):
    """`ManagedPreferences` over a file that the account `trusted_uid` must own and that only it may write: on a Mac,
    `MANAGED_ENROLLMENT` and root."""

    var path: String
    var trusted_uid: UInt32

    def __init__(out self, path: String, trusted_uid: UInt32):
        self.path = path.copy()
        self.trusted_uid = trusted_uid

    @staticmethod
    def host() -> Self:
        """The Mac's own: `MANAGED_ENROLLMENT`, owned by root."""
        return Self(String(MANAGED_ENROLLMENT), UInt32(0))

    def read(self) raises TrustError -> List[UInt8]:
        return read_trusted(self.path, self.trusted_uid)

    def __eq__(self, other: Self) -> Bool:
        return self.path == other.path and self.trusted_uid == other.trusted_uid

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct NoManaged(ManagedPreferences):
    """The type of an enroller with no managed preferences (Linux): it holds `None`, so `read` is never called."""

    def __init__(out self):
        pass

    def read(self) raises TrustError -> List[UInt8]:
        raise TrustError.not_regular()


def read_nonce(bytes: Span[UInt8, _]) raises ManagedError -> ManagedNonce:
    """The nonce and request id of the managed preferences in `bytes`; see the module header."""
    var value = PlistValue(PlistKind.DICTIONARY)
    try:
        value = read_plist(bytes)
    except:
        raise ManagedError.not_plist()
    if value.kind() != PlistKind.DICTIONARY:
        raise ManagedError.not_dictionary()
    if not value.has("nonce"):
        raise ManagedError.missing(String("nonce"))
    var data = List[UInt8]()
    var is_data = False
    try:
        ref nonce_value = value.get("nonce")
        if nonce_value.kind() == PlistKind.DATA:
            data = nonce_value.as_data()
            is_data = True
    except:
        is_data = False
    if not is_data:
        raise ManagedError.nonce_not_data()
    var nonce = MacNonce.new(data)
    if not nonce:
        raise ManagedError.nonce_length(len(data))
    if not value.has("request_id"):
        raise ManagedError.missing(String("request_id"))
    var request_id = Optional[RequestId]()
    try:
        ref id_value = value.get("request_id")
        if id_value.kind() == PlistKind.STRING:
            request_id = RequestId.parse(id_value.as_string())
    except:
        request_id = Optional[RequestId]()
    if not request_id:
        raise ManagedError.request_id()
    return ManagedNonce(request_id.value(), nonce.take())
