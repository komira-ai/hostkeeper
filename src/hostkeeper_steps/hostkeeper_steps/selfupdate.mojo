# =============================================================================
# selfupdate.mojo -- the updater's own update: the follow-on that hands over to
# the new binary, and the settlement the next start makes.
# =============================================================================
#
# The port of `follow_on`, `settle`, `settle_with` and `settle_activating` of
# crates/hostkeeper-steps/src/selfupdate.rs (docs/design/hostkeeper-design.md, 6.6).
# The `Layout` they work on, `Settled` and `SelfUpdateError` are `layout.mojo`.
#
# The updater is updated like any service, but never inside the trial it guards. After
# the update of the release has run its steps and `verify` has succeeded, a follow-on
# step (`follow_on`) hands over to the new updater binary (docs/design/two-programs.md,
# 4.3): it stages the binary beside the old, points the link `next` at it, writes in the
# step record that the update waits for the restart (`AwaitingRestart`, with its `next`
# and a start count of 0), and tells the caller to reply and exit cleanly. `current` is
# not moved. The unit starts `current` of the binary directory and has `Restart=always`,
# so that clean exit starts the old binary again, which execs the new one while the start
# count lasts (`handover.mojo`); three starts of the new binary that do not reach its
# settlement settle the update `Failed`, and the old binary runs. Nothing is switched
# before the new binary has run, so nothing is switched back.
#
# The record says `Succeeded` only once the new binary has run: the step runner of the
# update holds its success back, the record waits for the restart (`done` at `cleanup`,
# with `AwaitingRestart`), and the binary that starts next settles it (`settle`): the new
# one finishes the switch (`previous` to the old `current`, then `current` to itself) and
# confirms it `Succeeded`, and any other closes it `Failed` after the commit, of class
# release, `REASON_SELF_UPDATE_FALLBACK`, and adds the version to the local list of bad
# versions (`bad.mojo`). A wait without the `next` of `AwaitingRestart`, the record shape of the
# releases before the hand-over, is settled by the same function: the new binary confirms
# it when `current` names it, and any other binary closes it `Failed`.
#
# Deviations from the Rust:
#   * The `before_confirm` closure of `settle_with` and `settle_activating` is a trait
#     parameter, `BeforeConfirm` (`before_confirm(mut self)` raises a `SelfUpdateError`);
#     `NoBeforeConfirm` is the closure that does nothing, which `settle` passes. The
#     conformer holds what the closure captured.
#   * `follow_on` takes the binary's path as a `String` and the order id as an
#     `Optional[String]`. It is a function of eight arguments, as in the Rust (a struct
#     for the eight would have this one caller).
#   * The record lock is taken with `RecordLock.lock` and `unlock` around the work the
#     Rust does under `store.hold()`.
#   * `Settled` and `SelfUpdateError` are in `layout.mojo` (see its header).
#
# Since step H33 (docs/design/mojo-hostkeeper.md) a version of the binary directory is an executable file or a runnable
# directory (`runnable.mojo`): the follow-on stages a runnable directory when the release has `lib/` beside its binary, and
# compares a version in place with `Layout.holds`.
# =============================================================================

from hostkeeper_hook import VerdictKind

from hostkeeper_steps._sys import IoError
from hostkeeper_steps.artifact import Staged
from hostkeeper_steps.bad import BadVersions
from hostkeeper_steps.handover import hand_over_failed
from hostkeeper_steps.layout import Layout, SelfUpdateError, Settled
from hostkeeper_steps.record import AwaitingRestart, Finished, Loaded, Record, Settlement, State
from hostkeeper_steps.record_store import RecordStore


struct FollowOn(Equatable, ImplicitlyCopyable, Writable):
    """What the caller does after `follow_on`."""

    var _value: Int

    comptime RESTART = FollowOn(0)
    """The new binary is staged, `next` points at it and the record waits for the restart: reply, then exit with status 0."""
    comptime NOT_NEEDED = FollowOn(1)
    """This updater already is that version, or the update did not succeed: carry on."""

    def __init__(out self, value: Int):
        self._value = value

    def __eq__(self, other: Self) -> Bool:
        return self._value == other._value

    def __ne__(self, other: Self) -> Bool:
        return self._value != other._value

    def write_to(self, mut writer: Some[Writer]):
        """As Rust's `Debug` writes it."""
        if self._value == 0:
            writer.write("Restart")
        else:
            writer.write("NotNeeded")


trait BeforeConfirm(Movable, Deinitable):
    """The work a settlement does before it confirms the new binary, with the switch done and the wait still in the
    record: it must be safe to run again, as a crash after it and before the confirmation repeats it."""

    def before_confirm(mut self) raises SelfUpdateError:
        """Does the work; an error stops the settlement with the wait standing."""
        ...


struct NoBeforeConfirm(BeforeConfirm, Copyable, Movable):
    """Nothing to do before a confirmation (`settle`)."""

    def __init__(out self):
        pass

    def before_confirm(mut self) raises SelfUpdateError:
        pass


def _remove_next(layout: Layout) raises SelfUpdateError:
    """Removes the link `next`, as `Layout.remove_next` does; its error is a `SelfUpdateError`."""
    try:
        layout.remove_next()
    except e:
        raise SelfUpdateError.from_io(e)


def _settle_record(store: RecordStore, outcome: Settlement) raises SelfUpdateError:
    """Settles the update that waits for the restart as `outcome` says (`RecordStore.settle_awaiting_restart`)."""
    try:
        _ = store.settle_awaiting_restart(outcome)
    except e:
        raise SelfUpdateError.from_record(e)


def _unfinished_update(store: RecordStore, version: String) raises SelfUpdateError -> Record:
    """The record of `store` when it holds an unfinished update to `version`."""
    var loaded: Loaded
    try:
        loaded = store.load()
    except e:
        raise SelfUpdateError.from_record(e)
    if loaded.kind != Loaded.CURRENT:
        raise SelfUpdateError.no_update(version)
    var rec = loaded.record.take()
    if rec.state.is_finished() or rec.target_version != version:
        raise SelfUpdateError.no_update(version)
    return rec^


def _await_restart_locked(store: RecordStore, awaiting: AwaitingRestart) raises SelfUpdateError:
    """The work of `_await_restart`, the record lock held."""
    var rec = _unfinished_update(store, awaiting.version)
    if rec.progress.awaiting_restart and rec.progress.awaiting_restart.value() == awaiting:
        return
    rec.progress.awaiting_restart = Optional[AwaitingRestart](awaiting.copy())
    try:
        store.save(rec)
    except e:
        raise SelfUpdateError.from_record(e)


def _await_restart(store: RecordStore, awaiting: AwaitingRestart) raises SelfUpdateError:
    """Under the record lock, marks the unfinished update to `awaiting.version` as waiting for the restart; a record that
    already says so is not written again."""
    var lock = store.lock()
    lock.lock()
    try:
        _await_restart_locked(store, awaiting)
    except e:
        lock.unlock()
        raise e^
    lock.unlock()


def _finish_running_locked(store: RecordStore, version: String, finished: Finished) raises SelfUpdateError:
    """The work of `_finish_running`, the record lock held."""
    var rec: Record
    try:
        rec = _unfinished_update(store, version)
    except e:
        if e.kind == SelfUpdateError.NO_UPDATE:
            return
        raise e^
    rec.progress.awaiting_restart = None
    rec.state = State.finished(finished.verdict.copy(), finished.reason.copy())
    try:
        store.save(rec)
    except e:
        raise SelfUpdateError.from_record(e)


def _finish_running(store: RecordStore, version: String, finished: Finished) raises SelfUpdateError:
    """Under the record lock, finishes the unfinished update to `version`, which this binary is, as `finished` says; a
    record of anything else is left as it is."""
    var lock = store.lock()
    lock.lock()
    try:
        _finish_running_locked(store, version, finished)
    except e:
        lock.unlock()
        raise e^
    lock.unlock()


def follow_on(
    finished: Finished,
    store: RecordStore,
    layout: Layout,
    running: String,
    version: String,
    release: Staged,
    binary: String,
    order_id: Optional[String],
) raises SelfUpdateError -> FollowOn:
    """The follow-on step of an update whose steps ended: when it succeeded and this updater (version `running`) is not
    `version`, hands over to the updater binary of the verified release `release` (docs/design/two-programs.md, 4.3):
    stages it as `version`, points the link `next` at it, and only then writes in the record of `store` that the update
    waits for the restart (`AwaitingRestart`, the `next` of `AwaitingRestart` set, a start count of 0). `current` is not moved: the
    unit starts the binary it names, which execs `next` while the count lasts (`handover.mojo`), and the new binary's start
    finishes the switch and confirms. When this updater already is `version`, the binary that runs is the new one, and an
    unfinished record of the update to it is finished `Succeeded` here.

    `binary` is the binary's path inside the release, relative and of plain names; it is taken only through
    `Staged.check` and `Staged.check_libs`: when the release has `lib/` beside it, the program is a runnable directory, staged
    as one (`Layout.stage_runnable`), and a file otherwise (`Layout.stage`). So a release that changed since it was sealed, or
    a path that leaves it, stages nothing, writes nothing and points no link. There is no way to give this a file of no
    verified release.

    `order_id` is the coordinator's id of the order the update runs for, kept in the wait (`AwaitingRestart.order_id`) so
    that the binary that settles it can report its verdict.

    A version `current` or `previous` already names (a return to the binary before) is not staged again: it is handed over
    to when it holds the verified binary and its libraries (`Layout.holds`: a file for a program of one file, a runnable
    directory of the same bytes for one with libraries), and refused, with nothing changed, when it does not.

    The record must hold the update to `version` unfinished: the step runner held its success back, so the restart
    interrupts nothing and no binary reads the update as succeeded before the new one has run (`SelfUpdateError.NO_UPDATE`
    otherwise, with nothing handed over). The link is made before the record is written, so that a crash between the two
    leaves a link and no wait, which the next start removes (`settle_with`); a record that cannot be written takes the link
    back. It is safe to call again after a crash."""
    if finished.verdict.kind != VerdictKind.SUCCEEDED:
        return FollowOn.NOT_NEEDED
    if running == version:
        _finish_running(store, version, finished)
        return FollowOn.NOT_NEEDED
    var new_binary: String
    try:
        new_binary = release.check(binary)
    except e:
        raise SelfUpdateError.from_artifact(e)
    var libs: List[String]
    try:
        libs = release.check_libs(binary)
    except e:
        raise SelfUpdateError.from_artifact(e)
    _ = _unfinished_update(store, version)
    var placed: Bool
    try:
        placed = layout.in_place(version)
    except e:
        raise SelfUpdateError.from_io(e)
    if placed:
        var same: Bool
        try:
            same = layout.holds(version, new_binary, libs)
        except e:
            raise SelfUpdateError.from_io(e)
        if not same:
            raise SelfUpdateError.from_io(
                IoError.own(
                    IoError.ALREADY_EXISTS,
                    "the version in place holds another binary than the verified release",
                )
            )
    else:
        try:
            if len(libs) == 0:
                layout.stage(version, new_binary)
            else:
                layout.stage_runnable(version, new_binary, libs)
        except e:
            raise SelfUpdateError.from_io(e)
    try:
        layout.set_next(version)
    except e:
        raise SelfUpdateError.from_io(e)
    var awaiting = AwaitingRestart(
        version.copy(),
        finished.verdict.promotion_pending,
        order_id.copy(),
        Optional[String](version.copy()),
        Optional[UInt32](UInt32(0)),
    )
    try:
        _await_restart(store, awaiting)
    except e:
        # The record waits for nothing, so that a resend runs the follow-on again; the link goes, as the next start would
        # remove it.
        try:
            layout.remove_next()
        except:
            pass
        raise e^
    return FollowOn.RESTART


def settle(layout: Layout, store: RecordStore, running: String) raises SelfUpdateError -> Settled:
    """At the start of a binary of version `running`: settles the update of the record of `store` that waits for the
    restart, if there is one (`settle_with` with nothing to do before a confirmation)."""
    var nothing = NoBeforeConfirm()
    return settle_activating(layout, store, running, nothing, False)


def settle_with[
    B: BeforeConfirm
](layout: Layout, store: RecordStore, running: String, mut before_confirm: B) raises SelfUpdateError -> Settled:
    """At the start of a binary of version `running`: settles the update of the record of `store` that waits for the
    restart (design section 6.6).

    - No update waits (`Settled.NOT_PENDING`): a link `next` of `layout` is removed (a hand-over that crashed between the
      link and the wait, or a confirmation between its write and the removal), and nothing else is written. A record a
      newer binary wrote is left as it is, and so is `next`.
    - A hand-over waits (the `next` of `AwaitingRestart` set, docs/design/two-programs.md, 4.3), and its version is `running`: the
      switch is finished (`Layout.switch`: `previous` to the old `current`, then `current` to `running`, nothing when
      `current` names it already), then `before_confirm` runs, the record is rewritten `Succeeded` in one write, and only
      then is `next` removed (`Settled.CONFIRMED`). A crash at any point leaves the wait, and the next start of this binary
      does the rest.
    - A hand-over waits for another version: the hand-over's step 3 (`handover.mojo`): the version is bad here, the record
      `Failed`, `next` removed (`Settled.FELL_BACK`).
    - A wait written the old way (no `next`), whose version is `running`, with `current` of `layout` naming it: the new
      binary runs. `before_confirm` runs first, then the record is rewritten `Succeeded` in one write (`Settled.CONFIRMED`).
      A crash between the two leaves the record waiting, and the next start confirms again, so `before_confirm` must be
      safe to run again.
    - Otherwise the binary that runs is not the new one: the version is added to the list of bad versions in the store's
      directory (`BadVersions`), then the record is rewritten `Failed` after the commit, of class release,
      `REASON_SELF_UPDATE_FALLBACK` (`Settled.FELL_BACK`). The list is written first, so that a crash between the two never
      loses the mark.

    Once settled the record waits for nothing, so a second call writes nothing."""
    return settle_activating(layout, store, running, before_confirm, False)


def settle_activating[
    B: BeforeConfirm
](
    layout: Layout, store: RecordStore, running: String, mut before_confirm: B, activate: Bool
) raises SelfUpdateError -> Settled:
    """`settle_with`, where a confirmation of the new binary, when `activate` is set, leaves the `activate` of its own
    native package still to be done (docs/design/packages-native.md, section 10.4, step 5): the wait is replaced in one
    write by `Progress.activate` (`Settlement.ACTIVATE`) instead of `Succeeded`, and the record stays unfinished until the
    caller's `activate` ends it (`RecordStore.settle_activate`). The result is `Settled.CONFIRMED` either way; a fallback is
    settled as `settle_with` does."""
    var confirm = Settlement.CONFIRMED
    if activate:
        confirm = Settlement.ACTIVATE
    var loaded: Loaded
    try:
        loaded = store.load()
    except e:
        raise SelfUpdateError.from_record(e)
    if loaded.kind == Loaded.NEWER:
        return Settled.NOT_PENDING
    var awaiting = Optional[AwaitingRestart]()
    if loaded.kind == Loaded.CURRENT:
        var rec = loaded.record.take()
        if rec.progress.awaiting_restart:
            awaiting = rec.progress.awaiting_restart.take()
    if not awaiting:
        _remove_next(layout)
        return Settled.NOT_PENDING
    var wait = awaiting.take()
    if wait.next:
        return _settle_hand_over(layout, store, running, wait, before_confirm, confirm)
    var current: Optional[String]
    try:
        current = layout.current()
    except e:
        raise SelfUpdateError.from_io(e)
    if wait.version == running and Bool(current) and current.value() == running:
        before_confirm.before_confirm()
        _settle_record(store, confirm)
        return Settled.CONFIRMED
    try:
        var bad = BadVersions.load(store.dir())
        _ = bad.add(wait.version)
    except e:
        raise SelfUpdateError.from_bad(e)
    _settle_record(store, Settlement.FELL_BACK)
    return Settled.FELL_BACK


def _settle_hand_over[
    B: BeforeConfirm
](
    layout: Layout,
    store: RecordStore,
    running: String,
    awaiting: AwaitingRestart,
    mut before_confirm: B,
    confirm: Settlement,
) raises SelfUpdateError -> Settled:
    """The settlement of a hand-over that waits for `awaiting` (`settle_with`)."""
    if awaiting.version != running:
        return hand_over_failed(layout, store)
    try:
        layout.switch(running)
    except e:
        raise SelfUpdateError.from_io(e)
    before_confirm.before_confirm()
    _settle_record(store, confirm)
    _remove_next(layout)
    return Settled.CONFIRMED
