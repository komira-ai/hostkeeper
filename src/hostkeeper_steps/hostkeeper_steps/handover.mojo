# =============================================================================
# handover.mojo -- the hand-over of the updater's own update, read at a binary's
# start (docs/design/two-programs.md, section 4.3).
# =============================================================================
#
# The port of crates/hostkeeper-steps/src/handover.rs.
#
# A hand-over is the way a later release updates the updater: it stages the new
# binary as `versions/<N>`, points the link `next` of the binary directory at it, and
# only then writes the record as waiting for the restart into `N` (the `next` of `AwaitingRestart`
# set, a start count of 0), and exits; `current` is not moved. The unit then starts the
# binary `current` names, the old one. This module is what every binary's start reads
# of it, before the daemon reads its configuration (`at_start`):
#
#  1. it is not `N`, the record waits for `N`, `next` names `versions/<N>` and it starts (an
#     executable file, or a runnable directory: `runnable.mojo`), and the count is below
#     `HAND_OVER_TRIES`: the count is raised, written and synced, and the caller execs the
#     program of `versions/<N>` by its own path with its own arguments (`AtStart.EXEC`);
#  2. it is `N`: nothing is written here (`AtStart.SETTLES`); its settlement under the
#     state directory's lock finishes the switch, confirms `Succeeded`, and only then
#     removes `next` (`selfupdate.settle_with`);
#  3. it is not `N` and step 1 does not apply (the count has reached `HAND_OVER_TRIES`,
#     `next` is missing, names another version, or `versions/<N>` does not start): `N` goes on the local list of bad versions, the update is settled `Failed`
#     after the commit, of class release, `REASON_SELF_UPDATE_FALLBACK`, and `next` is
#     removed (`AtStart.FELL_BACK`). An exec that returned is settled the same way
#     (`exec_failed`). Nothing was switched, so nothing switches back, and no wait is
#     left standing.
#
# A wait without the `next` of `AwaitingRestart`, written the old way by a release that switched
# `current` first, is none of these: the start leaves it to the settlement, which settles
# it as it always did. A record a newer binary wrote is never changed.
#
# NO EXEC HAPPENS IN THIS PACKAGE. `at_start` only decides: it durably raises the count
# and answers `AtStart.exec(binary, starts)`; the daemon (crates/hostkeeper-daemon/src/
# handover.rs, its own port) makes the `execve` of `binary` with its own arguments, in the
# same process, with the state directory's lock closed on exec, and calls `exec_failed` when
# the exec returns.
#
# Deviations from the Rust:
#   * `AtStart` is a struct with a `kind` and the data of `EXEC` (`binary`, `starts`),
#     built by `AtStart.not_pending()`, `settles()`, `exec(binary, starts)`, `fell_back()`.
#   * `NEXT` is `layout.NEXT_LINK` (the link's name lives in `layout.mojo`, which the
#     settlement and `Layout` both need), and `hand_over_failed` returns the `Settled`
#     and raises the `SelfUpdateError` of `layout.mojo`, where the Rust has them in
#     `selfupdate`.
#   * The record lock is taken with `RecordLock.lock` and `unlock` around the work of
#     `raise` (the Rust `store.hold()` guard).
# =============================================================================

from hostkeeper_config import debug_str

from hostkeeper_steps.bad import BadVersions
from hostkeeper_steps.layout import Layout, NEXT_LINK, SelfUpdateError, Settled
from hostkeeper_steps.record import AwaitingRestart, Loaded, Settlement
from hostkeeper_steps.record_store import RecordStore

comptime NEXT = NEXT_LINK
"""The link of the binary directory that names the binary a hand-over waits to start."""

comptime HAND_OVER_TRIES: UInt32 = 3
"""The starts of the new binary a hand-over makes before it settles the update `Failed`: the binary `current` names execs
`next` while the count is below this."""


struct AtStart(Copyable, Equatable, Movable, Writable):
    """What the start of a binary does about a hand-over (`at_start`)."""

    comptime NOT_PENDING: Int = 0
    """No hand-over waits: no record, a record of a newer binary, no wait, or a wait written the old way. Nothing was
    written."""
    comptime SETTLES: Int = 1
    """This binary is the version the hand-over waits for (step 2): its settlement confirms it. Nothing was written."""
    comptime EXEC: Int = 2
    """Step 1: the count is raised to `starts` and written; the caller execs `binary` (the program of `versions/<N>`,
    `Layout.program_path`, by its own path, not through `next`) with its own arguments, and calls `exec_failed` if the exec
    returns."""
    comptime FELL_BACK: Int = 3
    """Step 3: the update is settled `Failed`, its version is bad here, and `next` is removed."""
    var kind: Int
    """Which."""
    var binary: String
    """`EXEC`: the binary to exec."""
    var starts: UInt32
    """`EXEC`: the count, as written."""

    def __init__(out self, kind: Int, binary: String, starts: UInt32):
        self.kind = kind
        self.binary = binary.copy()
        self.starts = starts

    @staticmethod
    def not_pending() -> Self:
        """No hand-over waits."""
        return Self(Self.NOT_PENDING, String(), UInt32(0))

    @staticmethod
    def settles() -> Self:
        """This binary is the one waited for."""
        return Self(Self.SETTLES, String(), UInt32(0))

    @staticmethod
    def exec(binary: String, starts: UInt32) -> Self:
        """Exec `binary`; the count is `starts`."""
        return Self(Self.EXEC, binary, starts)

    @staticmethod
    def fell_back() -> Self:
        """The update was settled `Failed`."""
        return Self(Self.FELL_BACK, String(), UInt32(0))

    def __eq__(self, other: Self) -> Bool:
        if self.kind != other.kind:
            return False
        if self.kind == Self.EXEC:
            return self.binary == other.binary and self.starts == other.starts
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """As Rust's `Debug` writes it."""
        if self.kind == Self.NOT_PENDING:
            writer.write("NotPending")
        elif self.kind == Self.SETTLES:
            writer.write("Settles")
        elif self.kind == Self.EXEC:
            writer.write("Exec { binary: ", debug_str(self.binary), ", starts: ", self.starts, " }")
        else:
            writer.write("FellBack")


def pending(store: RecordStore) raises SelfUpdateError -> Optional[AwaitingRestart]:
    """The hand-over the record of `store` waits for, when it waits for one: a wait that carries the `next` of `AwaitingRestart`.
    Reads only; a record that is absent, newer, or waits the old way or not at all gives none."""
    var loaded: Loaded
    try:
        loaded = store.load()
    except e:
        raise SelfUpdateError.from_record(e)
    if loaded.kind != Loaded.CURRENT:
        return None
    var rec = loaded.record.take()
    var wait = rec.progress.awaiting_restart.copy()
    if wait and wait.value().next:
        return wait^
    return None


def at_start(layout: Layout, store: RecordStore, running: String) raises SelfUpdateError -> AtStart:
    """At the start of a binary of version `running`, before the daemon reads its configuration: steps 1 to 3 of the module
    for the binary directory `layout` and the record of `store`. The caller holds the state directory's lock, so that no
    daemon writes the record meanwhile."""
    var lock = store.lock()
    lock.lock()
    var decided: Optional[AtStart]
    try:
        decided = _raise(layout, store, running)
    except e:
        lock.unlock()
        raise e^
    lock.unlock()
    if decided:
        return decided.take()
    _ = hand_over_failed(layout, store)
    return AtStart.fell_back()


def _raise(layout: Layout, store: RecordStore, running: String) raises SelfUpdateError -> Optional[AtStart]:
    """Under the record lock: `NOT_PENDING` or `SETTLES` with nothing written, or step 1 with the count raised; none when
    step 3 applies."""
    var loaded: Loaded
    try:
        loaded = store.load()
    except e:
        raise SelfUpdateError.from_record(e)
    if loaded.kind != Loaded.CURRENT:
        return Optional[AtStart](AtStart.not_pending())
    var rec = loaded.record.take()
    if not rec.progress.awaiting_restart or not rec.progress.awaiting_restart.value().next:
        return Optional[AtStart](AtStart.not_pending())
    var awaiting = rec.progress.awaiting_restart.take()
    if awaiting.version == running:
        return Optional[AtStart](AtStart.settles())
    var starts = UInt32(0)
    if awaiting.starts:
        starts = awaiting.starts.value()
    if starts >= HAND_OVER_TRIES or not _startable(layout, awaiting):
        return None
    starts += 1
    awaiting.starts = Optional[UInt32](starts)
    var binary: String
    try:
        binary = layout.program_path(awaiting.version)
    except e:
        raise SelfUpdateError.from_io(e)
    rec.progress.awaiting_restart = Optional[AwaitingRestart](awaiting^)
    try:
        store.save(rec)
    except e:
        raise SelfUpdateError.from_record(e)
    return Optional[AtStart](AtStart.exec(binary, starts))


def _startable(layout: Layout, awaiting: AwaitingRestart) -> Bool:
    """Whether the hand-over of `awaiting` can start its binary: the wait and the link `next` both name its version, and
    `versions/<version>` starts (an executable file or a runnable directory, `Layout.check_binary`). A link that cannot be
    read starts nothing."""
    var named = Bool(awaiting.next) and awaiting.next.value() == awaiting.version
    var linked = False
    try:
        var now = layout.next()
        linked = Bool(now) and now.value() == awaiting.version
    except:
        linked = False
    var executable = True
    try:
        layout.check_binary(awaiting.version)
    except:
        executable = False
    return named and linked and executable


def exec_failed(layout: Layout, store: RecordStore) raises SelfUpdateError -> Settled:
    """The exec of step 1 returned: the binary that runs is not the new one, and step 3 settles the update `Failed` at once
    (`AtStart.FELL_BACK`); `Settled.NOT_PENDING` when no hand-over waits any more."""
    return hand_over_failed(layout, store)


def hand_over_failed(layout: Layout, store: RecordStore) raises SelfUpdateError -> Settled:
    """Step 3 for the hand-over the record of `store` waits for: its version on the list of bad versions first, so that a
    crash never loses the mark, then the record `Failed` (its order id kept for the verdict), then `next` removed.
    `Settled.NOT_PENDING`, and nothing written, when no hand-over waits."""
    var awaiting = pending(store)
    if not awaiting:
        return Settled.NOT_PENDING
    try:
        var bad = BadVersions.load(store.dir())
        _ = bad.add(awaiting.value().version)
    except e:
        raise SelfUpdateError.from_bad(e)
    try:
        _ = store.settle_awaiting_restart(Settlement.FELL_BACK)
    except e:
        raise SelfUpdateError.from_record(e)
    try:
        layout.remove_next()
    except e:
        raise SelfUpdateError.from_io(e)
    return Settled.FELL_BACK
