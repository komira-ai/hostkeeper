# =============================================================================
# identity.mojo -- who a certificate says its holder is, read from its
# subjectAltNames and from nothing else.
# =============================================================================
#
# The port of crates/hostkeeper-wire/src/identity.rs.
#
# The CA makes an updater's certificate with exactly these subjectAltNames:
#
#   - one URI `<role prefix>updater`, the certificate's role;
#   - one URI `<host-role prefix><name>`, what the host runs (any `RoleName`);
#   - one DNS name, the host's id.
#
# The two prefixes are `SanPrefixes`: `DEFAULT_ROLE_URI_PREFIX` and
# `DEFAULT_HOST_ROLE_URI_PREFIX` unless a coordinator is started with others, so
# that certificates made under other prefixes keep being read.
#
# The coordinator reads the certificate a caller presents, which TLS has already
# checked chains to the CA and may be used as a client's: a certificate of any
# other role, or one that does not name exactly one of each of the above, is no
# updater, and the caller is refused. The heartbeat's body is never asked who
# sent it. The updater reads its own certificate the same way, to know which
# host it is and what its host runs, so that neither is a flag that could
# disagree with the certificate (and neither goes in the heartbeat).
# =============================================================================

from hostkeeper_wire._debug import debug_list, debug_str
from hostkeeper_wire.names import HostId, RoleName
from hostkeeper_wire.san import SanError, names_of, uri_values_of

comptime UPDATER_ROLE: StaticString = "updater"
"""The role of an updater's certificate."""

comptime DEFAULT_ROLE_URI_PREFIX: StaticString = "urn:hostkeeper:role:"
"""How a certificate names its role, by default: this, then the role's name."""

comptime DEFAULT_HOST_ROLE_URI_PREFIX: StaticString = "urn:hostkeeper:host-role:"
"""How a certificate names its host's role, by default: this, then the role's name."""


struct PrefixError(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Why two URI prefixes cannot be a `SanPrefixes`."""

    comptime EMPTY: Int = 0
    """A prefix is empty."""
    comptime NOT_VISIBLE: Int = 1
    """A prefix has a byte that is not visible ASCII, or a space; `text` is that prefix."""
    comptime OVERLAP: Int = 2
    """The two are the same, or one starts the other, so a URI could be of both."""

    var kind: Int
    """Which refusal this is: `EMPTY`, `NOT_VISIBLE` or `OVERLAP`."""
    var text: String
    """The prefix `NOT_VISIBLE` refused; empty for the others."""

    def __init__(out self, kind: Int, text: String):
        self.kind = kind
        self.text = text.copy()

    @staticmethod
    def empty() -> Self:
        """A prefix is empty."""
        return Self(Self.EMPTY, String())

    @staticmethod
    def not_visible(prefix: String) -> Self:
        """`prefix` has a byte that is not visible ASCII, or a space."""
        return Self(Self.NOT_VISIBLE, prefix)

    @staticmethod
    def overlap() -> Self:
        """The two prefixes are the same, or one starts the other."""
        return Self(Self.OVERLAP, String())

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.text == other.text

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.EMPTY:
            writer.write("a URI prefix is empty")
        elif self.kind == Self.NOT_VISIBLE:
            writer.write("a URI prefix must be visible ASCII without spaces: ", debug_str(self.text))
        else:
            writer.write("the role prefix and the host-role prefix must differ, and neither may start the other")


def _is_visible(prefix: String) -> Bool:
    """Whether every byte of `prefix` is visible ASCII (`!` to `~`)."""
    for byte in prefix.as_bytes():
        if byte < 0x21 or byte > 0x7E:
            return False
    return True


struct SanPrefixes(Copyable, Equatable, Movable, Writable):
    """The two certificate namespaces: how a certificate names its role and its host's role."""

    var _role: String
    var _host_role: String

    def __init__(out self, *, _checked_role: String, _checked_host_role: String):
        """For `new` and `default` alone, with prefixes that keep the rules."""
        self._role = _checked_role.copy()
        self._host_role = _checked_host_role.copy()

    @staticmethod
    def new(role: String, host_role: String) raises PrefixError -> Self:
        """The pair `role` and `host_role`: each non-empty visible ASCII without spaces, the two different, and
        neither a prefix of the other (a URI is then of at most one).
        """
        var prefixes = List[String]()
        prefixes.append(role.copy())
        prefixes.append(host_role.copy())
        for prefix in prefixes:
            if len(prefix.as_bytes()) == 0:
                raise PrefixError.empty()
            if not _is_visible(prefix):
                raise PrefixError.not_visible(prefix)
        if role.startswith(host_role) or host_role.startswith(role):
            raise PrefixError.overlap()
        return Self(_checked_role=role, _checked_host_role=host_role)

    @staticmethod
    def default() -> Self:
        """`DEFAULT_ROLE_URI_PREFIX` and `DEFAULT_HOST_ROLE_URI_PREFIX`."""
        return Self(
            _checked_role=String(DEFAULT_ROLE_URI_PREFIX), _checked_host_role=String(DEFAULT_HOST_ROLE_URI_PREFIX)
        )

    def role(self) -> String:
        """The prefix of the role URI."""
        return self._role.copy()

    def host_role(self) -> String:
        """The prefix of the host-role URI."""
        return self._host_role.copy()

    def __eq__(self, other: Self) -> Bool:
        return self._role == other._role and self._host_role == other._host_role

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("SanPrefixes(", debug_str(self._role), ", ", debug_str(self._host_role), ")")


struct Identity(Copyable, Equatable, Movable, Writable):
    """An updater, as its certificate names it."""

    var host_id: HostId
    """The host."""
    var role: RoleName
    """What the host runs."""

    def __init__(out self, var host_id: HostId, var role: RoleName):
        self.host_id = host_id^
        self.role = role^

    def __eq__(self, other: Self) -> Bool:
        return self.host_id == other.host_id and self.role == other.role

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("Identity(", self.host_id, ", ", self.role, ")")


struct IdentityError(Copyable, Equatable, Movable, Writable):
    """Why a certificate is no updater's."""

    comptime NOT_A_CERTIFICATE: Int = 0
    """The bytes are not a certificate; `why` is the text of the `SanError`."""
    comptime NOT_AN_UPDATER: Int = 1
    """The certificate presents no role, several, or one that is not `updater`; `names` are the roles it names."""
    comptime HOST_ROLE_NAME: Int = 2
    """It does not name exactly one host role that is a role name; `names` are the host roles it names."""
    comptime HOST_ID: Int = 3
    """It does not name exactly one host id; `names` are the DNS names it names."""

    var kind: Int
    """Which refusal this is: one of the four above."""
    var why: String
    """For `NOT_A_CERTIFICATE`, the text of the `SanError`; empty for the others."""
    var names: List[String]
    """For the other three, what the certificate names; empty for `NOT_A_CERTIFICATE`."""

    def __init__(out self, kind: Int, why: String, names: List[String]):
        self.kind = kind
        self.why = why.copy()
        self.names = names.copy()

    @staticmethod
    def not_a_certificate(why: String) -> Self:
        """The bytes are not a certificate; `why` is the text of the `SanError`."""
        return Self(Self.NOT_A_CERTIFICATE, why, List[String]())

    @staticmethod
    def not_an_updater(names: List[String]) -> Self:
        """The roles `names` are no `updater`."""
        return Self(Self.NOT_AN_UPDATER, String(), names)

    @staticmethod
    def host_role_name(names: List[String]) -> Self:
        """The host roles `names` are not exactly one role name."""
        return Self(Self.HOST_ROLE_NAME, String(), names)

    @staticmethod
    def host_id(names: List[String]) -> Self:
        """The DNS names `names` are not exactly one host id."""
        return Self(Self.HOST_ID, String(), names)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.why == other.why and self.names == other.names

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.NOT_A_CERTIFICATE:
            writer.write("the client certificate does not parse: ", self.why)
        elif self.kind == Self.NOT_AN_UPDATER:
            writer.write("the client certificate's role is not `updater` (it names ", debug_list(self.names), ")")
        elif self.kind == Self.HOST_ROLE_NAME:
            writer.write("the client certificate must name exactly one host role (it names ", debug_list(self.names), ")")
        else:
            writer.write("the client certificate must name exactly one host id (it names ", debug_list(self.names), ")")


def _uris(der: List[UInt8], prefix: String) raises IdentityError -> List[String]:
    """`uri_values_of`, with its refusal as an `IdentityError`."""
    try:
        return uri_values_of(der, prefix)
    except e:
        # The Rust `From<SanError>` keeps the whole text of the `SanError`, its prefix included.
        raise IdentityError.not_a_certificate(String(e))


def identity_of(der: List[UInt8], prefixes: SanPrefixes) raises IdentityError -> Identity:
    """The updater a DER certificate names, under `prefixes`; `IdentityError` says why it is no updater's."""
    var roles = _uris(der, prefixes.role())
    if len(roles) != 1 or roles[0] != String(UPDATER_ROLE):
        raise IdentityError.not_an_updater(roles)
    var host_roles = _uris(der, prefixes.host_role())
    var role = Optional[RoleName]()
    if len(host_roles) == 1:
        try:
            role = Optional[RoleName](RoleName.parse(host_roles[0]))
        except:
            pass
    if not role:
        raise IdentityError.host_role_name(host_roles)
    var dns = List[String]()
    try:
        dns = names_of(der).dns()
    except e:
        raise IdentityError.not_a_certificate(String(e))
    var host_id = Optional[HostId]()
    if len(dns) == 1:
        try:
            host_id = Optional[HostId](HostId.parse(dns[0]))
        except:
            pass
    if not host_id:
        raise IdentityError.host_id(dns)
    return Identity(host_id.take(), role.take())
