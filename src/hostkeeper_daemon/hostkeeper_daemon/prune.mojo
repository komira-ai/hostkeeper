# =============================================================================
# prune.mojo -- the prune after a confirmed switch (design sections 4.7, 5.6 step 18 and 8.7, and Q14): the ports and the
# constants. Every version directory of the service but the ones the host keeps is deleted, with its seal, under the service's
# lock.
# =============================================================================
#
# The port of the head of crates/hostkeeper-daemon/src/prune.rs (lines 55 to 112): the alert, the constants, `PruneError`, the
# `Prune` port with the host's `LayoutPrune`, and the force's lock point. The rule (what is kept) and `confirmed_switch` are
# `prune_confirm`, above `ctx`; the deletion is `hostkeeper_steps.prune`.
#
# A switch is confirmed when an update ends `Succeeded` (one with `promotion_pending` counts), or a force moves `current`,
# whatever its verdict. Those are the only two callers of `confirmed_switch`, and both hold the service's lock already: the
# port takes its guard, so a prune without it does not type-check, and it takes no other lock.
#
# Deviations from the Rust:
#   * `Prune.prune` takes the guard as `held: ServiceGuard` (borrowed), the Rust `&ServiceGuard<'_>`.
#   * The Rust `KeepAll` of `local.rs` (a `Prune` that keeps every version) is `LayoutPrune.nothing()`: `keep_all` set, so
#     there is one production implementation of the port, and the local verbs choose it with a constructor, not a second type.
#   * `ForceLockPoint` and `NoLockPoint` are as the Rust; a test that interleaves an order at the point has its own
#     implementation (`testing_prune.TestLockPoint`).
# =============================================================================

from hostkeeper_steps._sys import IoError
from hostkeeper_steps.layout import Layout
from hostkeeper_steps.prune import Protected, PruneReport, prune as prune_layout

from hostkeeper_daemon.locks import ServiceGuard

comptime ALERT_PRUNE = "prune_failed"
"""The alert of a prune that failed; the verdict of the order stands."""

comptime DEFAULT_KEEP_VERSIONS: UInt64 = 4
"""How many versions of a service a host keeps besides `current`, `previous`, the pin and what the records use, when
`--keep-versions` does not say."""

comptime MAX_KEEP_VERSIONS: UInt64 = 32
"""The most `--keep-versions` accepts."""


struct PruneError(Copyable, Equatable, Movable, Writable):
    """Why a prune failed."""

    var service: String
    """The service."""
    var why: String
    """What went wrong."""

    def __init__(out self, service: String, why: String):
        self.service = service.copy()
        self.why = why.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.service == other.service and self.why == other.why

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("the old versions of ", self.service, " could not be pruned: ", self.why)


trait Prune(Copyable, Movable, Deinitable):
    """Deletes the version directories a confirmed switch leaves behind."""

    def prune(self, layout: Layout, protect: Protected, held: ServiceGuard) raises IoError -> PruneReport:
        """Deletes every version of the package directory `layout` but the ones `current` and `previous` name, the ones
        `protect` names and the newest it keeps. `held` is the service's lock, which the caller holds for the whole call."""
        ...


struct LayoutPrune(Prune, Copyable, Movable):
    """The prune of the host: `hostkeeper_steps.prune.prune` of the layout."""

    var keep_all: Bool
    """Set by `nothing()`: the prune keeps every version and reports an empty prune (the host-local verbs)."""

    def __init__(out self):
        """The prune of the host."""
        self.keep_all = False

    @staticmethod
    def nothing() -> Self:
        """The prune that deletes nothing: a host-local `hostkeeper activate` keeps every version."""
        var out = Self()
        out.keep_all = True
        return out^

    def prune(self, layout: Layout, protect: Protected, held: ServiceGuard) raises IoError -> PruneReport:
        if self.keep_all:
            return PruneReport()
        return prune_layout(layout, protect)


trait ForceLockPoint(Copyable, Movable, Deinitable):
    """The point of a force between its switch of `current` and its prune, with the service's lock held: a test interleaves
    another order there."""

    def after_switch_before_prune(self):
        """Called once the force has switched `current`, before it prunes."""
        ...


struct NoLockPoint(ForceLockPoint, Copyable, Movable):
    """The force lock point of the host: nothing happens there."""

    def __init__(out self):
        pass

    def after_switch_before_prune(self):
        pass
