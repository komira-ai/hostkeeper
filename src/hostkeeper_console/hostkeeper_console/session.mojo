# =============================================================================
# session.mojo -- the console sessions (decisions D2, D3, D4, D11 and D12 of the console broker's design): one per host, at most a
# set number in all, each with the window in which a WebSocket must attach to it, and, once attached, the idle and total limits
# that close it.
# =============================================================================
#
# The port of crates/hostkeeper-console/src/session.rs. The table is pure: the caller passes the time, as the time since its
# start, and the session's id, which the caller draws at random, and tells it how many bytes a stream has carried so far. What the
# table holds is what `Console/List` shows; an id is never in that list.
#
# Differences from the Rust:
#   * A `Duration` is an `Int` of nanoseconds since the caller's start (`DURATION_MAX` is the Rust `Duration::MAX`), and the sum
#     of two saturates as `Duration::saturating_add` does. The coordinator converts its `--console-*-s` flags to nanoseconds
#     after clamping them, so that the product cannot overflow.
#   * The table is a list of sessions sorted by host id (the order of the Rust `BTreeMap`); it is bounded by `Bounds.max` through
#     `admit`. It holds no lock: the coordinator holds the table under its own.
#   * `attach` answers a copy of the session; `iter` is `len` and `at`.
# =============================================================================

comptime SESSION_ID_BYTES = 32
"""The bytes of a session's id: 256 bits."""

comptime DURATION_MAX: Int = 9223372036854775807
"""The longest time: what a window that never passes is."""


def saturating_add(a: Int, b: Int) -> Int:
    """`a + b`, or `DURATION_MAX` when the sum would be more."""
    if b > DURATION_MAX - a:
        return DURATION_MAX
    return a + b


struct BadSessionId(Copyable, Equatable, Movable, Writable):
    """Why text is no session id."""

    def __init__(out self):
        pass

    def __eq__(self, other: Self) -> Bool:
        return True

    def __ne__(self, other: Self) -> Bool:
        return False

    def write_to(self, mut writer: Some[Writer]):
        writer.write("a session id is 64 lower-case hex digits")


def _nibble(digit: UInt8) -> Int:
    if digit >= 48 and digit <= 57:
        return Int(digit) - 48
    if digit >= 97 and digit <= 102:
        return Int(digit) - 87
    return -1


struct SessionId(Copyable, Equatable, Movable, Writable):
    """A session's id: 256 random bits, written as 64 lower-case hex digits. It is not a credential: attaching also takes the
    bearer of the operator name that opened the session."""

    var _bytes: List[UInt8]

    def __init__(out self, bytes: List[UInt8]):
        """The id of `bytes`: the first 32 of them, and zeros for any that are missing."""
        self._bytes = List[UInt8]()
        for i in range(SESSION_ID_BYTES):
            self._bytes.append(bytes[i] if i < len(bytes) else UInt8(0))

    @staticmethod
    def filled(byte: UInt8) -> SessionId:
        """The id whose 32 bytes are all `byte`."""
        var bytes = List[UInt8]()
        for _ in range(SESSION_ID_BYTES):
            bytes.append(byte)
        return SessionId(bytes)

    @staticmethod
    def parse(text: String) raises BadSessionId -> SessionId:
        """The id `text` writes: exactly 64 lower-case hex digits."""
        var digits = text.as_bytes()
        if len(digits) != SESSION_ID_BYTES * 2:
            raise BadSessionId()
        var bytes = List[UInt8]()
        for i in range(SESSION_ID_BYTES):
            var high = _nibble(digits[2 * i])
            var low = _nibble(digits[2 * i + 1])
            if high < 0 or low < 0:
                raise BadSessionId()
            bytes.append(UInt8((high << 4) | low))
        return SessionId(bytes)

    def bytes(self) -> List[UInt8]:
        """The 32 bytes."""
        return self._bytes.copy()

    def to_hex(self) -> String:
        """The 64 lower-case hex digits."""
        var out = List[UInt8]()
        for i in range(SESSION_ID_BYTES):
            var b = Int(self._bytes[i])
            out.append(_hex_digit(b >> 4))
            out.append(_hex_digit(b & 15))
        return String(unsafe_from_utf8=Span(out))

    def debug(self) -> String:
        """The id as Rust's `{:?}` writes it: `SessionId(<hex>)`."""
        return String("SessionId(", self.to_hex(), ")")

    def __eq__(self, other: Self) -> Bool:
        return self._bytes == other._bytes

    def __ne__(self, other: Self) -> Bool:
        return self._bytes != other._bytes

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.to_hex())


def _hex_digit(value: Int) -> UInt8:
    if value < 10:
        return UInt8(48 + value)
    return UInt8(87 + value)


struct Kind(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """What a session carries."""

    comptime SERIAL = Kind(0)
    """A Linux server's serial port, over its BMC's Serial over LAN."""
    comptime SCREEN = Kind(1)
    """A Mac's screen."""

    var index: Int

    def __init__(out self, index: Int):
        self.index = index

    def as_str(self) -> String:
        """The kind's name, as the audit line writes it."""
        return String("serial") if self.index == 0 else String("screen")

    def __eq__(self, other: Self) -> Bool:
        return self.index == other.index

    def __ne__(self, other: Self) -> Bool:
        return self.index != other.index

    def write_to(self, mut writer: Some[Writer]):
        writer.write("Serial" if self.index == 0 else "Screen")


struct Attachment(Copyable, Equatable, ImplicitlyCopyable, Movable):
    """The WebSocket attached to a session."""

    var at: Int
    """When it attached, as the time since the caller's start."""
    var active_at: Int
    """When a byte last crossed the stream either way, as far as the caller told (`Sessions.observe`); at first, when it
    attached."""
    var moved: UInt64
    """The bytes the stream had carried, both ways together, when the caller last told."""

    def __init__(out self, at: Int, active_at: Int, moved: UInt64):
        self.at = at
        self.active_at = active_at
        self.moved = moved

    def __eq__(self, other: Self) -> Bool:
        return self.at == other.at and self.active_at == other.active_at and self.moved == other.moved

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct Session(Copyable, Equatable, Movable):
    """An open session."""

    var id: SessionId
    var host_id: String
    """The host's id."""
    var kind: Kind
    """What it carries."""
    var opened_by: String
    """The operator name that opened it."""
    var opened_unix: UInt64
    """When it was opened, in unix seconds."""
    var opened_at: Int
    """When it was opened, as the time since the caller's start."""
    var reason: String
    """The reason it was opened with."""
    var attachment: Optional[Attachment]
    """The WebSocket attached to it, once one is."""

    def __init__(
        out self,
        id: SessionId,
        host_id: String,
        kind: Kind,
        opened_by: String,
        opened_unix: UInt64,
        opened_at: Int,
        reason: String,
        attachment: Optional[Attachment] = Optional[Attachment](),
    ):
        self.id = id.copy()
        self.host_id = host_id.copy()
        self.kind = kind
        self.opened_by = opened_by.copy()
        self.opened_unix = opened_unix
        self.opened_at = opened_at
        self.reason = reason.copy()
        self.attachment = attachment

    def __eq__(self, other: Self) -> Bool:
        if Bool(self.attachment) != Bool(other.attachment):
            return False
        if self.attachment and self.attachment.value() != other.attachment.value():
            return False
        return (
            self.id == other.id
            and self.host_id == other.host_id
            and self.kind == other.kind
            and self.opened_by == other.opened_by
            and self.opened_unix == other.opened_unix
            and self.opened_at == other.opened_at
            and self.reason == other.reason
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct Refused(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Why a session cannot be opened."""

    comptime BUSY = Refused(0)
    """The host has a session (`console_busy`)."""
    comptime FULL = Refused(1)
    """The table holds as many sessions as it allows (`too_many_sessions`)."""

    var index: Int

    def __init__(out self, index: Int):
        self.index = index

    def token(self) -> String:
        """The refusal's token."""
        return String("console_busy") if self.index == 0 else String("too_many_sessions")

    def __eq__(self, other: Self) -> Bool:
        return self.index == other.index

    def __ne__(self, other: Self) -> Bool:
        return self.index != other.index

    def write_to(self, mut writer: Some[Writer]):
        writer.write("Busy" if self.index == 0 else "Full")


struct AttachRefused(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Why a WebSocket cannot attach to a session."""

    comptime NO_SESSION = AttachRefused(0)
    """No session has the id, or its window to be attached has passed."""
    comptime NOT_OPENER = AttachRefused(1)
    """Another operator name opened the session."""
    comptime ATTACHED = AttachRefused(2)
    """A WebSocket is attached to it already."""

    var index: Int

    def __init__(out self, index: Int):
        self.index = index

    def __eq__(self, other: Self) -> Bool:
        return self.index == other.index

    def __ne__(self, other: Self) -> Bool:
        return self.index != other.index

    def write_to(self, mut writer: Some[Writer]):
        writer.write("NoSession" if self.index == 0 else ("NotOpener" if self.index == 1 else "Attached"))


struct Limit(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Which limit closes an attached session."""

    comptime IDLE = Limit(0)
    """No byte crossed the stream for the idle limit."""
    comptime TOTAL = Limit(1)
    """The stream has been attached for the total limit."""

    var index: Int

    def __init__(out self, index: Int):
        self.index = index

    def __eq__(self, other: Self) -> Bool:
        return self.index == other.index

    def __ne__(self, other: Self) -> Bool:
        return self.index != other.index

    def write_to(self, mut writer: Some[Writer]):
        writer.write("Idle" if self.index == 0 else "Total")


struct Bounds(Copyable, Equatable, ImplicitlyCopyable, Movable):
    """The table's bounds: `--console-max-sessions`, `--console-attach-s`, `--console-idle-s` and `--console-total-s`."""

    var max: Int
    """The most sessions at once, attached or not."""
    var window: Int
    """How long a session waits to be attached."""
    var idle: Int
    """How long an attached stream may carry no byte either way."""
    var total: Int
    """How long a stream may stay attached."""

    def __init__(out self, max: Int, window: Int, idle: Int, total: Int):
        self.max = max
        self.window = window
        self.idle = idle
        self.total = total

    def __eq__(self, other: Self) -> Bool:
        return (
            self.max == other.max
            and self.window == other.window
            and self.idle == other.idle
            and self.total == other.total
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct Sessions(Copyable, Movable, Sized):
    """The open sessions, by host id."""

    var _sessions: List[Session]
    """The sessions, sorted by host id."""
    var _bounds: Bounds

    def __init__(out self, bounds: Bounds):
        """An empty table within `bounds`."""
        self._sessions = List[Session]()
        self._bounds = bounds

    def window(self) -> Int:
        """The window in which a session must be attached."""
        return self._bounds.window

    def bounds(self) -> Bounds:
        """The table's bounds."""
        return self._bounds

    def __len__(self) -> Int:
        """How many sessions the table holds."""
        return len(self._sessions)

    def at(self, index: Int) -> Session:
        """The session at `index` of the sessions by host id (a copy)."""
        return self._sessions[index].copy()

    def _find_host(self, host_id: String) -> Int:
        for i in range(len(self._sessions)):
            if self._sessions[i].host_id == host_id:
                return i
        return -1

    def _find_id(self, id: SessionId) -> Int:
        for i in range(len(self._sessions)):
            if self._sessions[i].id == id:
                return i
        return -1

    def admit(self, host_id: String) raises Refused:
        """Whether a session of `host_id` can be opened now. The caller writes the session's audit line between this and
        `insert`, holding the table all the while. An attached session counts against the most as an unattached one does: each
        WebSocket upgraded for the console holds one. Raises `Refused`: the host has a session, or the table is full."""
        if self._find_host(host_id) >= 0:
            raise Refused.BUSY
        if len(self._sessions) >= self._bounds.max:
            raise Refused.FULL

    def insert(mut self, session: Session):
        """Holds `session`, which `admit` admitted (one of the host's, if it had one, is replaced)."""
        var at = self._find_host(session.host_id)
        if at >= 0:
            self._sessions[at] = session.copy()
            return
        var place = len(self._sessions)
        for i in range(len(self._sessions)):
            if session.host_id < self._sessions[i].host_id:
                place = i
                break
        self._sessions.insert(place, session.copy())

    def attach(mut self, id: SessionId, by: String, now: Int) raises AttachRefused -> Session:
        """Attaches a WebSocket of the operator `by` to the session `id` at `now`, and answers the session. The checks, in
        order: the session exists, `by` opened it, it is not attached, and its window has not passed (a session whose window has
        passed is no session, even before `expire` ends it)."""
        var at = self._find_id(id)
        if at < 0:
            raise AttachRefused.NO_SESSION
        # Another operator learns nothing of the session's state.
        if self._sessions[at].opened_by != by:
            raise AttachRefused.NOT_OPENER
        if self._sessions[at].attachment:
            raise AttachRefused.ATTACHED
        if now >= saturating_add(self._sessions[at].opened_at, self._bounds.window):
            raise AttachRefused.NO_SESSION
        self._sessions[at].attachment = Optional[Attachment](Attachment(now, now, 0))
        return self._sessions[at].copy()

    def observe(mut self, host_id: String, moved: UInt64, now: Int):
        """Tells the table that the stream of the session of `host_id` has carried `moved` bytes so far, both ways together, as
        of `now`: when that is more than it was last told, a byte crossed, and the session was active at `now`."""
        var at = self._find_host(host_id)
        if at < 0 or not self._sessions[at].attachment:
            return
        var attachment = self._sessions[at].attachment.value()
        if moved != attachment.moved:
            attachment.moved = moved
            attachment.active_at = now
            self._sessions[at].attachment = Optional[Attachment](attachment)

    def due(self, now: Int) -> List[Tuple[String, Limit]]:
        """The attached sessions a limit closes at `now`, by host id, with the limit: the total limit first when both are
        reached. The sessions stay in the table until their stream has ended and the caller removes them."""
        var out = List[Tuple[String, Limit]]()
        for i in range(len(self._sessions)):
            var limit = self._limit_of(i, now)
            if limit:
                out.append((self._sessions[i].host_id.copy(), limit.value()))
        return out^

    def _limit_of(self, index: Int, now: Int) -> Optional[Limit]:
        if not self._sessions[index].attachment:
            return Optional[Limit]()
        var attachment = self._sessions[index].attachment.value()
        if now >= saturating_add(attachment.at, self._bounds.total):
            return Optional[Limit](Limit.TOTAL)
        if now >= saturating_add(attachment.active_at, self._bounds.idle):
            return Optional[Limit](Limit.IDLE)
        return Optional[Limit]()

    def expire(mut self, now: Int) -> List[Session]:
        """Ends and answers every session not attached within its window by `now`, by host id."""
        var ended = List[Session]()
        var kept = List[Session]()
        for i in range(len(self._sessions)):
            var session = self._sessions[i].copy()
            if not session.attachment and now >= saturating_add(session.opened_at, self._bounds.window):
                ended.append(session^)
            else:
                kept.append(session^)
        self._sessions = kept^
        return ended^

    def close(mut self, host_id: String) -> Optional[Session]:
        """Ends and answers the session of `host_id`, if it has one."""
        var at = self._find_host(host_id)
        if at < 0:
            return Optional[Session]()
        return Optional[Session](self._sessions.pop(at))

    def remove(mut self, id: SessionId) -> Optional[Session]:
        """Ends and answers the session `id`, if it is still in the table: the end of an attached stream removes its own session
        and never a later one of the same host."""
        var at = self._find_id(id)
        if at < 0:
            return Optional[Session]()
        return Optional[Session](self._sessions.pop(at))

    def get(self, host_id: String) -> Optional[Session]:
        """The session of `host_id`, if it has one."""
        var at = self._find_host(host_id)
        if at < 0:
            return Optional[Session]()
        return Optional[Session](self._sessions[at].copy())
