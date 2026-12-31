# =============================================================================
# login_limiter.mojo -- the limiter of failed logins: consecutive failures per key, a lockout, a success clears.
# =============================================================================
#
# The port of the limiter of crates/hostkeeper-coordinator/src/session.rs (`LoginLimiter`, `Failure`, `Refusal`). FOUNDATION SHELL:
# the fields, `Failure` and `LimiterRefused` are the contract the `Api` and the login are built over; the sessions work of this step
# adds the operations `locked(key, now)` (the peek that does not count), `failed(key, now) -> Failure`, `succeeded(key)`, `tracked()`
# and the bound on the keys tracked, and keeps every name here. komira's `rate_limit` does not fit (a fixed window; this counts
# consecutive failures, a success clears the count, and a peek must not spend one), so it is ported by hand.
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
