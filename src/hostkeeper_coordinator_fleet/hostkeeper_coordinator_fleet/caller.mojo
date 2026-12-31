# =============================================================================
# caller.mojo -- who calls, and the checks every operator call makes first.
# =============================================================================
#
# The port of the leaf types of crates/hostkeeper-coordinator/src/operator.rs (`Caller`, `Denied`, `valid_reason`,
# `optional_reason`, `actor_of`, `entry_proto`, the `From<Denied>` and `From<OpsError>` of the refusals) and of tokens.rs
# (`TokenName`, `Operator`). A transport authenticates the bearer and hands the call a `Caller`: an operator (a token of
# the tokens file, an API token acting as its owner, or a signed-in user), a CI token (which reaches none of the
# operator's calls: `forbidden`), or none (`unauthorized`). The tokens file, the bearer lookup and the calls themselves
# are later steps'.
#
# Differences from the Rust:
# - `TokenNameError` is the store's (errors_accounts.mojo), which already has the Rust texts; `TokenName.parse` raises it.
# - `Denied` converts to the refusal of any service's enum with `refusal_of[R]`, over the proto enum's number
#   (`UNAUTHORIZED` is 1 and `FORBIDDEN` 2 in every one of them), where the Rust has one `From<Denied>` for each.
# - `hosts_refusal_of` is the `From<OpsError>` of `HostsRefusal` alone; the others come with the calls of their services.
# - `optional_reason` answers a value with a `valid` flag (the Rust is generic over the error it returns).
# - `valid_reason` trims ASCII whitespace; Rust's `trim` trims Unicode whitespace.
# =============================================================================

from hostkeeper_proto.entry import Actor
from hostkeeper_proto.entry import AuditEntry as ProtoEntry
from hostkeeper_proto.operator import HostsRefusal
from proto_codec import ProtoEnum
from log import ArgStr, Field, error

from hostkeeper_coordinator_store.audit import AuditBy, AuditEntry
from hostkeeper_coordinator_store.errors import OpsError
from hostkeeper_coordinator_store.errors_accounts import TokenNameError

from hostkeeper_coordinator_fleet.consts import (
    CI,
    COORDINATOR,
    INVENTORY_APPROVER,
    MAX_LABEL_BYTES,
    MAX_REASON_BYTES,
    MDM_GATE_ACTOR,
    MDM_NONCE_ACTOR,
)


def label(text: String) -> Bool:
    """Whether `text` is 1 to 32 bytes of `a-z`, `0-9` and `-` (`ops::label`)."""
    var bytes = text.as_bytes()
    if len(bytes) < 1 or len(bytes) > MAX_LABEL_BYTES:
        return False
    for i in range(len(bytes)):
        var c = Int(bytes[i])
        var lower = c >= 97 and c <= 122
        var digit = c >= 48 and c <= 57
        if not (lower or digit or c == 45):
            return False
    return True


struct TokenName(Copyable, Equatable, Movable, Writable):
    """The name of an operator token: 1 to 32 bytes of `a-z`, `0-9` and `-`, other than the names the audit uses for
    changes that are not an operator's."""

    var _name: String

    def __init__(out self, *, _checked: String):
        """For `parse` alone, with a text that is a name."""
        self._name = _checked.copy()

    @staticmethod
    def parse(text: String) raises TokenNameError -> Self:
        """The token name `text` is, or why it is none."""
        if not label(text):
            raise TokenNameError.grammar()
        var reserved = List[String]()
        reserved.append(String(COORDINATOR))
        reserved.append(String(CI))
        reserved.append(String(MDM_NONCE_ACTOR))
        reserved.append(String(INVENTORY_APPROVER))
        reserved.append(String(MDM_GATE_ACTOR))
        for i in range(len(reserved)):
            if reserved[i] == text:
                raise TokenNameError.reserved(reserved[i])
        return Self(_checked=text)

    def as_str(self) -> String:
        """The name as text."""
        return self._name.copy()

    def __eq__(self, other: Self) -> Bool:
        return self._name == other._name

    def __ne__(self, other: Self) -> Bool:
        return self._name != other._name

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self._name)


struct Operator(AuditBy, Copyable, Equatable, Movable, Writable):
    """Who an operator's credential acts as: the name every check of what the operator may do reads and the audit records
    as `by`, and the API token it called with, if it did, which the audit records as `api_token`. A signed-in user and a
    token of the tokens file act as their own name, with no API token; an API token acts as the user who owns it."""

    var _name: TokenName
    var _api_token: Optional[TokenName]

    def __init__(out self, var name: TokenName, var api_token: Optional[TokenName]):
        self._name = name^
        self._api_token = api_token^

    @staticmethod
    def named(var name: TokenName) -> Self:
        """The operator `name`, with no API token: a signed-in user, or a token of the tokens file."""
        return Self(name^, Optional[TokenName]())

    @staticmethod
    def with_token(var owner: TokenName, var token: TokenName) -> Self:
        """The user `owner`, calling with their API token `token` (`Operator::by_token`)."""
        return Self(owner^, Optional[TokenName](token^))

    def name(self) -> String:
        """The name the operator acts as."""
        return self._name.as_str()

    def api_token(self) -> Optional[String]:
        """The API token the operator called with, if any."""
        if not self._api_token:
            return Optional[String]()
        return Optional[String](self._api_token.value().as_str())

    def by_name(self) -> String:
        return self.name()

    def by_token(self) -> Optional[String]:
        return self.api_token()

    def __eq__(self, other: Self) -> Bool:
        return self._name == other._name and self._api_token == other._api_token

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self._name)


struct Denied(Copyable, Equatable, Movable, Writable):
    """Why a caller may not make an operator's call."""

    comptime UNAUTHORIZED: Int = 1
    """No operator token, and no CI token either."""
    comptime FORBIDDEN: Int = 2
    """A CI token."""

    var kind: Int

    def __init__(out self, kind: Int):
        self.kind = kind

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind

    def __ne__(self, other: Self) -> Bool:
        return self.kind != other.kind

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.FORBIDDEN:
            writer.write("forbidden")
        else:
            writer.write("unauthorized")


struct Caller(Copyable, Movable):
    """Who calls, as the transport found the bearer."""

    comptime OPERATOR: UInt8 = 0
    """An operator: a token of the tokens file, an API token acting as its owner, or a signed-in user."""
    comptime CI: UInt8 = 1
    """A CI token the allow-list accepts: it reaches none of the operator's calls."""
    comptime ANONYMOUS: UInt8 = 2
    """No bearer, or one that is no token."""

    var kind: UInt8
    var _operator: Optional[Operator]

    def __init__(out self, kind: UInt8, var operator: Optional[Operator]):
        self.kind = kind
        self._operator = operator^

    @staticmethod
    def of_operator(var operator: Operator) -> Self:
        """The caller that is `operator`."""
        return Self(Self.OPERATOR, Optional[Operator](operator^))

    @staticmethod
    def ci() -> Self:
        """The caller that is a CI token."""
        return Self(Self.CI, Optional[Operator]())

    @staticmethod
    def anonymous() -> Self:
        """The caller that is none."""
        return Self(Self.ANONYMOUS, Optional[Operator]())

    def operator(self) raises Denied -> Operator:
        """The operator, whose name every check reads and the audit records the change under, with the API token it
        called with; `forbidden` for a CI token and `unauthorized` for none."""
        if self.kind == Self.OPERATOR:
            return self._operator.value().copy()
        if self.kind == Self.CI:
            raise Denied(Denied.FORBIDDEN)
        raise Denied(Denied.UNAUTHORIZED)


def refusal_of[R: ProtoEnum](denied: Denied) -> R:
    """The value of the refusal enum `R` that says `denied`: every service's enum numbers `unauthorized` 1 and
    `forbidden` 2 (the `From<Denied>` each Rust refusal has)."""
    return R.from_number(denied.kind)


def hosts_refusal_of(why: OpsError) -> HostsRefusal:
    """The refusal of `Hosts` for a change that could not be written: `audit_unavailable` when its audit line could not
    be appended, `store_failed` for any other failure (`From<OpsError> for HostsRefusal`)."""
    error["an operator's change could not be written: nothing changed", "hostkeeper_coordinator_fleet.caller"](Field("why", ArgStr(String(why))))
    if why.kind == OpsError.AUDIT_UNAVAILABLE:
        return HostsRefusal(HostsRefusal.HOSTS_REFUSAL_AUDIT_UNAVAILABLE)
    return HostsRefusal(HostsRefusal.HOSTS_REFUSAL_STORE_FAILED)


def _is_control(text: String, at: Int) -> Bool:
    """Whether the byte of `text` at `at` starts a control character (Unicode category Cc): U+0000 to U+001F, U+007F, or
    U+0080 to U+009F, which UTF-8 writes `C2 80` to `C2 9F`."""
    var bytes = text.as_bytes()
    var c = Int(bytes[at])
    if c < 0x20 or c == 0x7F:
        return True
    return c == 0xC2 and at + 1 < len(bytes) and Int(bytes[at + 1]) >= 0x80 and Int(bytes[at + 1]) <= 0x9F


def valid_reason(text: String) -> Optional[String]:
    """The reason `text` trimmed, if it is one: 1 to 256 bytes with no control character."""
    var trimmed = String(text.strip())
    var count = len(trimmed.as_bytes())
    if count == 0 or count > MAX_REASON_BYTES:
        return Optional[String]()
    for i in range(count):
        if _is_control(trimmed, i):
            return Optional[String]()
    return Optional[String](trimmed^)


@fieldwise_init
struct OptionalReason(Copyable, Movable):
    """The reason of a call whose reason may be left out."""

    var valid: Bool
    """Whether `text` was blank or a reason: false is the call's `invalid` refusal."""
    var reason: Optional[String]
    """The reason, none for a blank text."""


def optional_reason(text: String) -> OptionalReason:
    """The reason of a call whose reason may be left out: none for `text` empty once trimmed, else `valid_reason`, or not
    `valid` when it is not one."""
    if len(text.strip().as_bytes()) == 0:
        return OptionalReason(True, Optional[String]())
    var reason = valid_reason(text)
    return OptionalReason(Bool(reason), reason^)


def actor_of(by: String) -> Actor:
    """The actor of a change made by `by`: the coordinator, CI, or an operator's token."""
    if by == String(COORDINATOR):
        return Actor(Actor.ACTOR_COORDINATOR)
    if by == String(CI):
        return Actor(Actor.ACTOR_CI)
    return Actor(Actor.ACTOR_OPERATOR)


def entry_proto(entry: AuditEntry) -> ProtoEntry:
    """`entry` as `hostkeeper.operator.v1` says it, without its time: the answer of the call that made it."""
    return ProtoEntry(
        entry.seq,
        actor_of(entry.by),
        entry.action.copy(),
        entry.service.copy(),
        entry.node_id.copy(),
        entry.reason.copy(),
        Optional[UInt64](),
        Optional[String](entry.by.copy()),
        entry.host_group.copy(),
        entry.api_token.copy(),
    )
