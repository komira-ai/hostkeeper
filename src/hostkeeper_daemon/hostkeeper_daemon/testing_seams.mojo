# =============================================================================
# testing_seams.mojo -- the store seams the crash tests of the daemon build.
# =============================================================================
#
# The port of `crash_at` and `crash_after_writing` of crates/hostkeeper-daemon/tests/support/mod.rs (lines 655-690). `FileChange` and
# the other constructors of `StoreSeam` (`watching`, `on_made`, `parking`) are in `ports`: Mojo has no extension methods, and
# `ports` must not import this module.
#
# Deviations from the Rust:
#   * `crash_at` takes the point alone: the point carries its number `n`, and the writes of every store the seam is given to are
#     counted by the gate (`CrashGate.across`), where the Rust keeps a counter the test passes in. The Rust `crash_at(None, count)`
#     (count the writes, stop nowhere) is `StoreSeam.crashing(CrashGate.never())`, which the tests that need it write themselves.
#   * `crash_after_writing` takes the record's path and the needle as `String`s, and its gate (`CrashGate.after_text`) stays dead
#     once it has stopped, as `crash_at`'s does; the Rust gate of this seam answers for each write on its own.
# =============================================================================

from hostkeeper_steps.record import CrashPoint
from hostkeeper_steps.record_store import CrashGate

from hostkeeper_daemon.ports import StoreSeam


def crash_at(point: CrashPoint) -> StoreSeam:
    """A seam that stops the daemon at `point`, the writes of step records counted across every store it makes. Once stopped,
    the daemon is dead: every later write fails too."""
    return StoreSeam.crashing(CrashGate.across(point))


def crash_after_writing(record_path: String, needle: String) -> StoreSeam:
    """A seam that stops the daemon after the first write of the record `record_path` whose text holds `needle`."""
    return StoreSeam.crashing(CrashGate.after_text(record_path, needle))
