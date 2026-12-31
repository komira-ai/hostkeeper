# =============================================================================
# names.mojo -- the typed words of an order and of a verdict.
# =============================================================================
#
# The port of crates/hostkeeper-link/src/names.rs. Besides service names and
# versions (those are `hostkeeper_config.names`, with the grammars of design
# 11.8): the coordinator's order id, a reason token and a package digest. Each is
# refused at construction when it leaves its grammar, and none of the grammars
# holds a `/`, a `:` or white space, so no word of an order can carry a command,
# a path or a URL.
#
# Deviations from the Rust: a constructor is `new`, a refusal is raised as the
# typed `WordError`, and `Reason.busy()` and `Reason.deferred()`, which are
# `pub(crate)` in Rust, are public here because the modules of the loop that use
# them are other modules of the package.
# =============================================================================

from hostkeeper_config import debug_str
from hostkeeper_hook import MAX_REASON_LEN, is_reason_token

comptime MAX_ORDER_ID: Int = 64
"""The most bytes of an order id."""

comptime DIGEST_LEN: Int = 64
"""The bytes of a package digest: SHA-256 as lower-case hex."""


struct WordError(Copyable, Equatable, Movable, Writable):
    """Why a word was refused."""

    comptime ORDER_ID: Int = 0
    """The text is no order id."""
    comptime REASON: Int = 1
    """The text is no reason."""
    comptime DIGEST: Int = 2
    """The text is no package digest."""

    var kind: Int
    """Which refusal this is: `ORDER_ID`, `REASON` or `DIGEST`."""
    var text: String
    """The text that was refused."""

    def __init__(out self, kind: Int, text: String):
        self.kind = kind
        self.text = text.copy()

    @staticmethod
    def order_id(text: String) -> Self:
        """The refusal of `text` as an order id."""
        return Self(Self.ORDER_ID, text)

    @staticmethod
    def reason(text: String) -> Self:
        """The refusal of `text` as a reason."""
        return Self(Self.REASON, text)

    @staticmethod
    def digest(text: String) -> Self:
        """The refusal of `text` as a package digest."""
        return Self(Self.DIGEST, text)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.text == other.text

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.ORDER_ID:
            writer.write(
                debug_str(self.text),
                " is not an order id: 1 to ",
                MAX_ORDER_ID,
                " bytes of A-Z, a-z, 0-9, `.`, `_` and `-`, not beginning with `.`",
            )
        elif self.kind == Self.REASON:
            writer.write(
                debug_str(self.text), " is not a reason: 1 to ", MAX_REASON_LEN, " bytes of a-z, 0-9 and `_`"
            )
        else:
            writer.write(debug_str(self.text), " is not a package digest: ", DIGEST_LEN, " lower-case hex digits")


def _is_order_id_byte(b: UInt8) -> Bool:
    var upper = b >= UInt8(ord("A")) and b <= UInt8(ord("Z"))
    var lower = b >= UInt8(ord("a")) and b <= UInt8(ord("z"))
    var digit = b >= UInt8(ord("0")) and b <= UInt8(ord("9"))
    return upper or lower or digit or b == UInt8(ord(".")) or b == UInt8(ord("_")) or b == UInt8(ord("-"))


struct OrderId(Copyable, Equatable, Movable, Writable):
    """The coordinator's id for an order (`Order.order_id` of `hostkeeper.agent.v1`): 1 to `MAX_ORDER_ID` bytes of `A-Z`,
    `a-z`, `0-9`, `.`, `_` and `-`, not beginning with `.`."""

    var _id: String

    def __init__(out self, *, _checked: String):
        """For `new` alone, with an id that keeps the grammar."""
        self._id = _checked.copy()

    @staticmethod
    def new(id: String) raises WordError -> OrderId:
        """The order id `id`, or the `WordError` of an id that leaves the grammar."""
        var bytes = id.as_bytes()
        var fits = len(bytes) >= 1 and len(bytes) <= MAX_ORDER_ID
        if fits and bytes[0] == UInt8(ord(".")):
            fits = False
        if fits:
            for b in bytes:
                if not _is_order_id_byte(b):
                    fits = False
        if not fits:
            raise WordError.order_id(id)
        return OrderId(_checked=id)

    def as_str(self) -> String:
        """The id as text."""
        return self._id.copy()

    def __eq__(self, other: Self) -> Bool:
        return self._id == other._id

    def __ne__(self, other: Self) -> Bool:
        return self._id != other._id

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self._id)


struct Reason(Copyable, Equatable, Movable, Writable):
    """A reason: a token of `a-z`, `0-9` and `_`, 1 to `MAX_REASON_LEN` bytes, the grammar of the hook contract
    (`drain_bound`, `busy`)."""

    var _reason: String

    def __init__(out self, *, _checked: String):
        """For `new`, `busy` and `deferred` alone, with a reason that keeps the grammar."""
        self._reason = _checked.copy()

    @staticmethod
    def new(reason: String) raises WordError -> Reason:
        """The reason `reason`, or the `WordError` of a text that is no reason token."""
        if not is_reason_token(reason):
            raise WordError.reason(reason)
        return Reason(_checked=reason)

    @staticmethod
    def busy() -> Reason:
        """`busy`: an order that arrived while another ran, and was not started."""
        return Reason(_checked="busy")

    @staticmethod
    def deferred() -> Reason:
        """`deferred`: the reason a deferral is kept under when its verdict gave none."""
        return Reason(_checked="deferred")

    def as_str(self) -> String:
        """The reason as text."""
        return self._reason.copy()

    def __eq__(self, other: Self) -> Bool:
        return self._reason == other._reason

    def __ne__(self, other: Self) -> Bool:
        return self._reason != other._reason

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self._reason)


struct PackageDigest(Copyable, Equatable, Movable, Writable):
    """The digest a package must have: SHA-256 as `DIGEST_LEN` lower-case hex digits."""

    var _digest: String

    def __init__(out self, *, _checked: String):
        """For `new` alone, with a digest that keeps the grammar."""
        self._digest = _checked.copy()

    @staticmethod
    def new(digest: String) raises WordError -> PackageDigest:
        """The digest `digest`, or the `WordError` of a text that is not `DIGEST_LEN` lower-case hex digits."""
        var bytes = digest.as_bytes()
        var fits = len(bytes) == DIGEST_LEN
        if fits:
            for b in bytes:
                var digit = b >= UInt8(ord("0")) and b <= UInt8(ord("9"))
                var hex = b >= UInt8(ord("a")) and b <= UInt8(ord("f"))
                if not (digit or hex):
                    fits = False
        if not fits:
            raise WordError.digest(digest)
        return PackageDigest(_checked=digest)

    def as_str(self) -> String:
        """The digest as text."""
        return self._digest.copy()

    def __eq__(self, other: Self) -> Bool:
        return self._digest == other._digest

    def __ne__(self, other: Self) -> Bool:
        return self._digest != other._digest

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self._digest)
