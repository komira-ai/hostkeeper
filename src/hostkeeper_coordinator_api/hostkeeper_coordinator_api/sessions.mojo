# =============================================================================
# sessions.mojo -- the signed-in sessions of the operator's browser, held in memory.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/session.rs (`Sessions`, `SessionView`): `open`, `find`, `clear_must_change`, `close`,
# `close_user`, `csrf_matches`, the idle and the absolute expiry and the cap. The fields and the constructor are the contract the
# `Api` is built over (api.mojo). The session id is 32 random bytes (base64url, no padding); the table keeps only its SHA-256 and a CSRF
# token of its own, so a copy of the coordinator's memory holds no cookie that works.
#
# Time: `created` and `last_seen` are UNIX seconds read from `Api.unix_now()` (the stores' wall clock), as the Rust reads its
# `UnixClock`: a test steps that clock back and forth (`rig.unix.set(...)`), and the elapsed time saturates at 0 as the Rust does
# (a clock that stepped back keeps a session alive and never ends it). `must_change_until` is unix seconds too.
#
# A session's key (`key_of`, the Rust `Sessions::key_of`) is the digest the table keeps of its id: the handle a console stream or a terminal holds
# to the session it runs under without holding the cookie value. `is_live` asks whether a key names a live session and changes nothing (it does
# not push the idle deadline out, as asking is no use of the session); `touch` is a use of it, as a request of its cookie is.
#
# Differences from the Rust (stated in the design page, "What step H11 settled"): the sessions are held in memory, not in the Postgres rows (`PgLoginRows`), so a
# restart signs every operator out. A session holds the digest of its cookie value, never the value.
# =============================================================================


from crypto import constant_time_eq_n
from encoding import base64_url_encode_nopad

from hostkeeper_coordinator_fleet.releases import sha256_hex

from hostkeeper_coordinator_api.random import ApiRandom

comptime SECRET_BYTES: Int = 32
"""The random bytes of a session id and of a CSRF token."""


struct SessionRow(Copyable, Movable):
    """One signed-in session."""

    var id_digest: String
    """The SHA-256 of the cookie value, lower hex."""
    var username: String
    var csrf: String
    """The value the `x-hk-csrf` header must carry."""
    var must_change: Bool
    """The user must change the password before anything else."""
    var must_change_until: Optional[UInt64]
    """When a `must_change` session may no longer change the password (unix seconds)."""
    var created: UInt64
    """The unix second the session was opened."""
    var last_seen: UInt64
    """The unix second of its last use."""
    var serial: UInt64
    """The order sessions were opened in: the tie-break of the oldest-first eviction (the Rust `Entry.serial`)."""

    def __init__(
        out self,
        id_digest: String,
        username: String,
        csrf: String,
        must_change: Bool,
        must_change_until: Optional[UInt64],
        created: UInt64,
        last_seen: UInt64,
        serial: UInt64,
    ):
        self.id_digest = id_digest.copy()
        self.username = username.copy()
        self.csrf = csrf.copy()
        self.must_change = must_change
        self.must_change_until = must_change_until.copy()
        self.created = created
        self.last_seen = last_seen
        self.serial = serial


struct SessionView(Copyable, Movable):
    """What a live session says about itself: the answer of `GET /v1/session` and what a request is checked against (the Rust
    `SessionView`). The sessions work adds `csrf_matches(presented)`, a constant-time comparison."""

    var username: String
    var csrf: String
    var must_change: Bool
    var must_change_until: Optional[UInt64]

    def __init__(out self, username: String, csrf: String, must_change: Bool, must_change_until: Optional[UInt64]):
        self.username = username.copy()
        self.csrf = csrf.copy()
        self.must_change = must_change
        self.must_change_until = must_change_until.copy()

    def csrf_matches(self, presented: String) -> Bool:
        """Whether `presented` is the session's CSRF token, compared in constant time."""
        return constant_time_eq_n(self.csrf.as_bytes(), presented.as_bytes())


struct SessionError(Copyable, Equatable, Movable, Writable):
    """Why a session cannot be made."""

    comptime NO_RANDOM = 0
    """The operating system gave no random bytes."""

    var kind: Int

    def __init__(out self, kind: Int):
        self.kind = kind

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind

    def __ne__(self, other: Self) -> Bool:
        return self.kind != other.kind

    def write_to(self, mut writer: Some[Writer]):
        writer.write("no random bytes for a session id")


struct OpenedSession(Copyable, Movable):
    """A session just opened: the cookie value, the CSRF token and the view."""

    var id: String
    """The cookie value, base64url without padding; shown to the browser once."""
    var csrf: String
    var view: SessionView

    def __init__(out self, var id: String, var csrf: String, var view: SessionView):
        self.id = id^
        self.csrf = csrf^
        self.view = view^


def session_digest(id: String) -> String:
    """The SHA-256 of a cookie value as 64 lower hex characters: what the table keeps of it."""
    return sha256_hex(List[UInt8](id.as_bytes()))


def key_of(id: String) -> String:
    """The key of the session a cookie value names, whether or not one is live (the Rust `Sessions::key_of`): the digest the table
    keeps."""
    return session_digest(id)


def _secret(mut random: ApiRandom) raises SessionError -> String:
    """32 random bytes as base64url without padding."""
    var bytes = List[UInt8](length=SECRET_BYTES, fill=0)
    if not random.fill(bytes):
        raise SessionError(SessionError.NO_RANDOM)
    return base64_url_encode_nopad(Span(bytes))


struct Sessions(Movable):
    """The sessions that are open, and the limits that hold them."""

    var max_sessions: Int
    """The most sessions open at once (Rust default 256; `max(.,1)`)."""
    var idle_secs: UInt64
    """A session unused for this long is closed (default 1800)."""
    var max_secs: UInt64
    """A session open for this long is closed whatever its use (default 43200)."""
    var rows: List[SessionRow]
    var next_serial: UInt64

    def __init__(out self, max_sessions: Int = 256, idle_secs: UInt64 = 1800, max_secs: UInt64 = 43200):
        self.max_sessions = max_sessions if max_sessions > 1 else 1
        self.idle_secs = idle_secs
        self.max_secs = max_secs
        self.rows = List[SessionRow]()
        self.next_serial = 0

    def len(self) -> Int:
        """How many sessions are held, expired ones not yet forgotten included."""
        return len(self.rows)

    def _expired(self, row: SessionRow, now: UInt64) -> Bool:
        """Whether the session is past its idle or absolute deadline at `now`. The elapsed time saturates at 0, so a clock that
        stepped back keeps a session alive and never ends it."""
        var idle = now - row.last_seen if now > row.last_seen else UInt64(0)
        var lived = now - row.created if now > row.created else UInt64(0)
        return idle >= self.idle_secs or lived >= self.max_secs

    def _index_of(self, digest: String) -> Int:
        for i in range(len(self.rows)):
            if self.rows[i].id_digest == digest:
                return i
        return -1

    def open(
        mut self,
        username: String,
        must_change: Bool,
        must_change_until: Optional[UInt64],
        now: UInt64,
        mut random: ApiRandom,
    ) raises SessionError -> OpenedSession:
        """A new session for `username`, with its id (for the cookie) and its view. The id is drawn before the CSRF token; a failed
        draw leaves the table unchanged. Past the cap the session least recently used is dropped first (ties: the older, then the
        earlier made); expired sessions go before that."""
        var id = _secret(random)
        var csrf = _secret(random)
        var kept = List[SessionRow]()
        for i in range(len(self.rows)):
            if not self._expired(self.rows[i], now):
                kept.append(self.rows[i].copy())
        self.rows = kept^
        if len(self.rows) >= self.max_sessions:
            var oldest = 0
            for i in range(1, len(self.rows)):
                var a = self.rows[i].copy()
                var b = self.rows[oldest].copy()
                if (
                    a.last_seen < b.last_seen
                    or (a.last_seen == b.last_seen and a.created < b.created)
                    or (a.last_seen == b.last_seen and a.created == b.created and a.serial < b.serial)
                ):
                    oldest = i
            _ = self.rows.pop(oldest)
        self.rows.append(
            SessionRow(session_digest(id), username, csrf, must_change, must_change_until, now, now, self.next_serial)
        )
        self.next_serial += 1
        return OpenedSession(id^, csrf.copy(), SessionView(username, csrf, must_change, must_change_until))

    def is_live(self, key: String, now: UInt64) -> Bool:
        """Whether the session `key` names is held and not past its idle or absolute deadline at `now`. It changes nothing: the idle
        deadline is not pushed out and an expired row is left for the next `find` to forget."""
        var at = self._index_of(key)
        return at >= 0 and not self._expired(self.rows[at], now)

    def touch(mut self, key: String, now: UInt64) -> Bool:
        """Pushes out the idle deadline of the session `key` names, as a request of its cookie does; whether it lives. An expired one
        is forgotten."""
        var at = self._index_of(key)
        if at < 0:
            return False
        if self._expired(self.rows[at], now):
            _ = self.rows.pop(at)
            return False
        if now > self.rows[at].last_seen:
            self.rows[at].last_seen = now
        return True

    def live_keys(self, now: UInt64) -> List[String]:
        """The keys of the sessions that live at `now`, in the order they were made."""
        var out = List[String]()
        for i in range(len(self.rows)):
            if not self._expired(self.rows[i], now):
                out.append(self.rows[i].id_digest.copy())
        return out^

    def find(mut self, id: String, now: UInt64) -> Optional[SessionView]:
        """The live session of a cookie value, its idle deadline pushed out; none for an unknown, ended or expired one (which is then
        forgotten)."""
        var at = self._index_of(session_digest(id))
        if at < 0:
            return Optional[SessionView]()
        if self._expired(self.rows[at], now):
            _ = self.rows.pop(at)
            return Optional[SessionView]()
        if now > self.rows[at].last_seen:
            self.rows[at].last_seen = now
        return Optional[SessionView](self._view(at))

    def _view(self, at: Int) -> SessionView:
        ref row = self.rows[at]
        return SessionView(row.username, row.csrf, row.must_change, row.must_change_until)

    def clear_must_change(mut self, id: String, now: UInt64) -> Optional[SessionView]:
        """Clears the session's `must_change` and its deadline: the user has chosen a new password. The session's view as it is now;
        none for an unknown or expired one."""
        var at = self._index_of(session_digest(id))
        if at < 0 or self._expired(self.rows[at], now):
            return Optional[SessionView]()
        self.rows[at].must_change = False
        self.rows[at].must_change_until = Optional[UInt64]()
        return Optional[SessionView](self._view(at))

    def close(mut self, id: String) -> Bool:
        """Ends the session of a cookie value; whether there was one."""
        var at = self._index_of(session_digest(id))
        if at < 0:
            return False
        _ = self.rows.pop(at)
        return True

    def close_user(mut self, username: String, keep: Optional[String]) -> Int:
        """Ends every session of `username`, except the one whose cookie value is `keep` when it is given; how many ended."""
        var spared = Optional[String]()
        if keep:
            spared = Optional[String](session_digest(keep.value()))
        var kept = List[SessionRow]()
        var ended = 0
        for i in range(len(self.rows)):
            var row_kept = self.rows[i].username != username or (Bool(spared) and spared.value() == self.rows[i].id_digest)
            if row_kept:
                kept.append(self.rows[i].copy())
            else:
                ended += 1
        self.rows = kept^
        return ended
