# =============================================================================
# inventory_window.mojo -- the approval window of an inventory record: its defaults, its limit, and how its end is chosen.
# =============================================================================
#
# The port of `RecordWindow`, `WindowAboveMax`, `DEFAULT_APPROVE_FOR_SECS` and `DEFAULT_APPROVE_MAX_SECS` of
# crates/hostkeeper-coordinator/src/inventory_window.rs (docs: the part of `inventory` that makes a record the approval of the
# host it was entered for). A record that names a host group or a role is added with a window: until the end the caller named,
# for the seconds the caller named, or for the coordinator's `--record-approve-for`, and never for longer than
# `--record-approve-max`. The window's limits live with the operations state, so they apply with or without enrollment
# (`OpsStore.with_record_window`).
#
# Differences from the Rust code: `RecordWindow::end` answers `proto::EnrollmentRefusal::InvalidWindow` for a window it
# refuses; here it raises `InvalidWindow`, which the fleet maps to that refusal (hostkeeper_proto's
# `ENROLLMENT_REFUSAL_INVALID_WINDOW`). The rest of inventory_window.rs (`state_at`, `mark_used`, `OpenRecord`) is the
# fleet's.
# =============================================================================

comptime DEFAULT_APPROVE_FOR_SECS: UInt64 = 24 * 3600
"""How long a record's window stays open when the caller names no end (`--record-approve-for`): a day."""

comptime DEFAULT_APPROVE_MAX_SECS: UInt64 = 7 * 86_400
"""The longest window a caller may ask for (`--record-approve-max`): a week."""


struct WindowAboveMax(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """A default window longer than the longest one."""

    var for_secs: UInt64
    var max_secs: UInt64

    def __init__(out self, for_secs: UInt64, max_secs: UInt64):
        self.for_secs = for_secs
        self.max_secs = max_secs

    def __eq__(self, other: Self) -> Bool:
        return self.for_secs == other.for_secs and self.max_secs == other.max_secs

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "--record-approve-for: ",
            self.for_secs,
            " seconds is longer than --record-approve-max, ",
            self.max_secs,
            " seconds: a record's default window may not outlast the longest one",
        )


struct InvalidWindow(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """A window the caller asked for that is refused (`EnrollmentRefusal::InvalidWindow`)."""

    def __init__(out self):
        pass

    def __eq__(self, other: Self) -> Bool:
        return True

    def __ne__(self, other: Self) -> Bool:
        return False

    def write_to(self, mut writer: Some[Writer]):
        writer.write("invalid_window")


struct RecordWindow(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """The default and the longest approval window of a record."""

    var _for_secs: UInt64
    var _max_secs: UInt64

    def __init__(out self):
        """The defaults: a day, and at most a week."""
        self._for_secs = DEFAULT_APPROVE_FOR_SECS
        self._max_secs = DEFAULT_APPROVE_MAX_SECS

    @staticmethod
    def new(for_secs: UInt64, max_secs: UInt64) raises WindowAboveMax -> Self:
        """The window of a default `for_secs` and a longest `max_secs`; refused when the default outlasts the longest."""
        if for_secs > max_secs:
            raise WindowAboveMax(for_secs, max_secs)
        var window = Self()
        window._for_secs = for_secs
        window._max_secs = max_secs
        return window

    def for_secs(self) -> UInt64:
        """How long a window stays open when the caller names no end."""
        return self._for_secs

    def max_secs(self) -> UInt64:
        """The longest window a caller may ask for."""
        return self._max_secs

    def end(self, until: UInt64, for_secs: UInt64, has_role: Bool, now: UInt64) raises InvalidWindow -> UInt64:
        """The end of a window for a record at `now`, from the end the caller named (`until`, 0 for none) or the seconds it
        named (`for_secs`, 0 for none): 0 for a record that names neither a group nor a role (`has_role` false) and asked
        for no window; `now` and the default for a record that asked for none; `until` when it is ahead and no further than
        the longest window, and `now` and `for_secs` when that is no more than the longest. Anything else is
        `InvalidWindow`: a window for a record that has no role, both an end and seconds, or one beyond the longest."""
        if not has_role:
            if until == 0 and for_secs == 0:
                return 0
            raise InvalidWindow()
        if until == 0 and for_secs == 0:
            return _plus(now, self._for_secs)
        if for_secs == 0 and until > now and until - now <= self._max_secs:
            return until
        if until == 0 and for_secs <= self._max_secs:
            return _plus(now, for_secs)
        raise InvalidWindow()

    def __eq__(self, other: Self) -> Bool:
        return self._for_secs == other._for_secs and self._max_secs == other._max_secs

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("RecordWindow { for_secs: ", self._for_secs, ", max_secs: ", self._max_secs, " }")


def _plus(a: UInt64, b: UInt64) -> UInt64:
    """`a + b`, saturating at the largest number."""
    if UInt64.MAX - a < b:
        return UInt64.MAX
    return a + b
