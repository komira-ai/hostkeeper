# =============================================================================
# login_limiter.mojo -- the limiter of failed logins: consecutive failures per key, a lockout, a success clears.
# =============================================================================
#
# The port of the limiter of crates/hostkeeper-coordinator/src/session.rs (`LoginLimiter`, `Failure`, `Refusal`): `locked(key, now)`
# (the peek that does not count), `failed(key, now) -> Failure`, `succeeded(key)`, `tracked()` and the bound on the keys tracked. The
# fields, `Failure` and `LimiterRefused` are the contract the `Api` and the login are built over. komira's `rate_limit` does not fit (a
# fixed window; this counts consecutive failures, a success clears the count, and a peek must not spend one), so it is ported by hand.
#
# `now` is UNIX seconds (`Api.unix_now()`), as the Rust's limiter reads its `UnixClock`. The Rust `LoginLimiter.admit` (the lock is
# checked first and takes no slot, then a hash slot) is `login.admit` of the login group, over this limiter and `Api.slots`: the
# limiter here holds no slots, so it depends on no other module.
# =============================================================================


struct Failure(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """What a failure did to the count of its name, for the audit: the log holds the first failure of a run and the lock, not every
    failure."""

    comptime FIRST = 0
    """The first failure of a run: audit `login_failed`."""
    comptime COUNTED = 1
    """A later failure under the limit, or one that arrived while the name was locked: not audited."""
    comptime LOCKED = 2
    """This failure locked the name: audit `login_locked`."""

    var kind: Int

    def __init__(out self, kind: Int):
        self.kind = kind

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind

    def __ne__(self, other: Self) -> Bool:
        return self.kind != other.kind

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.FIRST:
            writer.write("first")
        elif self.kind == Self.COUNTED:
            writer.write("counted")
        else:
            writer.write("locked")


struct LimiterRefused(Copyable, Equatable, Movable, Writable):
    """Why a login may not start (the Rust `Refusal`): either answers 429 `try_later` and starts no hash."""

    comptime LOCKED = 0
    """The name is locked; the lock ends by itself."""
    comptime BUSY = 1
    """The most hashes that may run at once are running."""

    var kind: Int

    def __init__(out self, kind: Int):
        self.kind = kind

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind

    def __ne__(self, other: Self) -> Bool:
        return self.kind != other.kind

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.LOCKED:
            writer.write("the user is locked")
        else:
            writer.write("no password hash slot is free")


struct FailureRow(Copyable, Movable):
    """What the limiter holds of one key (the Rust `Count`): a canonical user name."""

    var key: String
    var failures: Int
    """The consecutive failures."""
    var last_failure: UInt64
    """The unix second of the last failure (the Rust `last_failure`; it never moves back)."""
    var locked_until: Optional[UInt64]
    """The unix second until which the key is locked out; none for not locked."""

    def __init__(out self, key: String, failures: Int, last_failure: UInt64, locked_until: Optional[UInt64]):
        self.key = key.copy()
        self.failures = failures
        self.last_failure = last_failure
        self.locked_until = locked_until.copy()


struct LoginLimiter(Movable):
    """The failed logins, and the limits that bound them."""

    var max_failures: Int
    """Failures in a row that lock a key out (Rust default 5; `max(.,1)`)."""
    var lockout_secs: UInt64
    """How long a key stays locked out (default 900)."""
    var max_tracked: Int
    """The most keys held; a new key past it drops an unlocked entry with the oldest last failure first (default 4096; `max(.,1)`)."""
    var rows: List[FailureRow]

    def __init__(out self, max_failures: Int = 5, lockout_secs: UInt64 = 900, max_tracked: Int = 4096):
        self.max_failures = max_failures if max_failures > 1 else 1
        self.lockout_secs = lockout_secs
        self.max_tracked = max_tracked if max_tracked > 1 else 1
        self.rows = List[FailureRow]()

    def _locked_row(self, row: FailureRow, now: UInt64) -> Bool:
        """Whether the row's lock still holds at `now`."""
        return Bool(row.locked_until) and now < row.locked_until.value()

    def _index_of(self, key: String) -> Int:
        for i in range(len(self.rows)):
            if self.rows[i].key == key:
                return i
        return -1

    def locked(self, key: String, now: UInt64) -> Bool:
        """Whether `key` is locked at `now`. It spends nothing. `key` is the canonical user key: the same normalised, length-checked
        name the user lookup uses, which the caller makes."""
        var at = self._index_of(key)
        return at >= 0 and self._locked_row(self.rows[at], now)

    def tracked(self) -> Int:
        """How many names hold a count, for a test to see that old ones are forgotten."""
        return len(self.rows)

    def succeeded(mut self, key: String):
        """A successful login of `key` clears its count and its lock."""
        var at = self._index_of(key)
        if at >= 0:
            _ = self.rows.pop(at)

    def _drops_first(self, a: FailureRow, b: FailureRow, now: UInt64) -> Bool:
        """Whether `a` is dropped before `b` when the table is full: an unlocked name before a locked one, then the oldest last
        failure, then the smaller key."""
        var a_locked = self._locked_row(a, now)
        var b_locked = self._locked_row(b, now)
        if a_locked != b_locked:
            return not a_locked
        if a.last_failure != b.last_failure:
            return a.last_failure < b.last_failure
        return a.key < b.key

    def failed(mut self, key: String, now: UInt64) -> Failure:
        """Counts a failed login of `key`. The count that reaches the limit locks the name for the lockout length. The table holds at
        most `max_tracked` names; a new name past that drops an unlocked entry with the oldest last failure first, a locked one only
        when all are. A failure that arrives while the name is locked (a hash that was already running) is counted and does not move
        the lock. A count is forgotten once a lockout length has passed since its last failure, unless it is locked."""
        var kept = List[FailureRow]()
        for i in range(len(self.rows)):
            var since = now - self.rows[i].last_failure if now > self.rows[i].last_failure else UInt64(0)
            if self._locked_row(self.rows[i], now) or since < self.lockout_secs:
                kept.append(self.rows[i].copy())
        self.rows = kept^
        var at = self._index_of(key)
        if at < 0 and len(self.rows) >= self.max_tracked:
            var drop = 0
            for i in range(1, len(self.rows)):
                if self._drops_first(self.rows[i], self.rows[drop], now):
                    drop = i
            _ = self.rows.pop(drop)
        at = self._index_of(key)
        if at < 0:
            self.rows.append(FailureRow(key, 0, now, Optional[UInt64]()))
            at = len(self.rows) - 1
        if self.rows[at].locked_until and self.rows[at].locked_until.value() <= now:
            self.rows[at].failures = 0
            self.rows[at].locked_until = Optional[UInt64]()
        self.rows[at].failures += 1
        if now > self.rows[at].last_failure:
            self.rows[at].last_failure = now
        if self._locked_row(self.rows[at], now):
            return Failure(Failure.COUNTED)
        if self.rows[at].failures >= self.max_failures:
            var room = UInt64.MAX - now
            self.rows[at].locked_until = Optional[UInt64](now + (self.lockout_secs if self.lockout_secs < room else room))
            return Failure(Failure.LOCKED)
        if self.rows[at].failures == 1:
            return Failure(Failure.FIRST)
        return Failure(Failure.COUNTED)
