# =============================================================================
# sessions.mojo -- the signed-in sessions of the operator's browser, held in memory.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/session.rs (`Sessions`, `SessionView`). FOUNDATION SHELL: the fields and the
# constructor below are the contract the `Api` is built over (api.mojo); the sessions work of this step adds the operations
# (`open`, `find`, `clear_must_change`, `close`, `close_user`, `csrf_matches`, the idle and the absolute expiry, the cap) and
# may add private fields; it keeps every name here.
#
# Time: `created` and `last_seen` are UNIX seconds read from `Api.unix_now()` (the stores' wall clock), as the Rust reads its
# `UnixClock`: a test steps that clock back and forth (`rig.unix.set(...)`), and the elapsed time saturates at 0 as the Rust does
# (a clock that stepped back keeps a session alive and never ends it). `must_change_until` is unix seconds too.
#
# Differences from the Rust (stated in the design page, "What step H11 settled"): the sessions are held in memory, not in the Postgres rows (`PgLoginRows`), so a
# restart signs every operator out. A session holds the digest of its cookie value, never the value.
# =============================================================================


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
