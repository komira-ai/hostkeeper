# =============================================================================
# verbs_clear_record.mojo -- `clear_record` (design sections 4.1 and 7; two-programs.md section 3.2): set aside a step record
# that cannot be read, so that orders run for the service again.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/verbs/clear_record.rs. A coordinator's order, the `clear_record` case of
# `hostkeeper.agent.v1`'s `Order` (`run`). The executor dispatches the order before anything reads the record, so a record that
# does not read never refuses it. On a host the coordinator cannot reach, root stops the daemon and renames the record by hand
# (docs/admin.md): that rename is the whole of what this verb does.
#
# Under the service's lock, never waited for (`busy` when held). Only a record that does not read (`RecordError.CORRUPT`) is
# cleared. An absent record, one that reads in any state, and one of a newer schema are refused `record_reads` and not touched: a
# record that reads is the runner's or `abort`'s to finish, and a newer one belongs to a newer hostkeeper.
#
# Clearing is one rename of `step-record.json` to `CORRUPT_FILE` (an earlier one is replaced) and a directory fsync, so that the
# operator, or a bug report, can still read what broke. Nothing else is touched: not the params file, not the held halt, not the
# package directory, not another service. The next order of the service starts at generation 1. A unit the lost record had
# started is not stopped: the record that named it cannot be read.
#
# Deviations from the Rust:
#   * `Result<X, Refused>` is `raises Refused -> X`; `map_or_else(Reply::from, ok)` is a `try/except` (`Reply.of_refused`).
#   * The directory fsync is `hostkeeper_steps._sys.fsync_dir`, where Rust opens the directory and calls `sync_all`.
#   * Mojo ends a value after its last use: the lock guard is ended explicitly on the success path (`guard^.release()`).
# =============================================================================

from hostkeeper_config.names import ServiceName
from hostkeeper_hook import Verdict
from hostkeeper_steps._sys import IoError, fsync_dir, join, rename
from hostkeeper_steps.record import RECORD_FILE, Loaded
from hostkeeper_steps.record_store import RecordError

from hostkeeper_daemon.ctx import Ctx
from hostkeeper_daemon.locks import Holder, ServiceGuard
from hostkeeper_daemon.ports import DaemonPorts
from hostkeeper_daemon.refusal import Refusal
from hostkeeper_daemon.reply import Refused, Reply

comptime CORRUPT_FILE = "step-record.json.corrupt"
"""The name a cleared record is kept under, beside where it was."""

comptime REASON_RECORD_CLEARED = "record_cleared"
"""The reason of the verdict of a `clear_record` order that set the record aside."""


@fieldwise_init
struct Cleared(Copyable, Equatable, Movable):
    """A record that was cleared."""

    var why: String
    """Why it did not read."""

    def __eq__(self, other: Self) -> Bool:
        return self.why == other.why

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def run[P: DaemonPorts](ctx: Ctx[P], service: ServiceName) -> Reply:
    """The coordinator's `clear_record` order: `Finished{Succeeded, record_cleared}` once the record is set aside, the refusal
    otherwise (`busy`, `record_reads`, `store_failed`). Its verdict is reported at the version the service runs; why the record
    did not read is not in it, and `CORRUPT_FILE` keeps the bytes."""
    try:
        _ = clear_record(ctx, service)
    except refused:
        return Reply.of_refused(refused)
    return Reply.finished(Verdict.succeeded(False), Optional[String](String(REASON_RECORD_CLEARED)), False)


def _reads(service: ServiceName, what: String) -> Refused:
    """The refusal of a record that is not corrupt: `what` says how it is."""
    return Refused(
        Refusal.RECORD_READS,
        "the step record of " + service.as_str() + " " + what + "; only a corrupt one is cleared",
    )


def clear_record[P: DaemonPorts](ctx: Ctx[P], service: ServiceName) raises Refused -> Cleared:
    """Clears the corrupt step record of `service`."""
    var guard: ServiceGuard
    try:
        guard = ctx.locks.take_for(service, Holder.clear_record())
    except held:
        raise Refused(Refusal.BUSY, service.as_str() + " is locked by " + String(held.holder))
    var loaded = Optional[Loaded]()
    var why = String()
    try:
        loaded = Optional[Loaded](ctx.store(service).load())
    except e:
        if e.kind != RecordError.CORRUPT:
            raise Refused(Refusal.STORE_FAILED, String(e))
        why = e.text.copy()
    if loaded:
        ref found = loaded.value()
        if found.kind == Loaded.ABSENT:
            raise _reads(service, "is absent")
        if found.kind == Loaded.CURRENT:
            raise _reads(service, "reads")
        raise _reads(service, "has schema " + String(found.schema) + ", of a newer hostkeeper")
    try:
        set_aside(ctx, service)
    except e:
        raise Refused(Refusal.STORE_FAILED, String(e))
    guard^.release()
    return Cleared(why^)


def set_aside[P: DaemonPorts](ctx: Ctx[P], service: ServiceName) raises IoError:
    """Renames the record to `CORRUPT_FILE`, durably."""
    var dir = ctx.service_dir(service)
    rename(join(dir, String(RECORD_FILE)), join(dir, String(CORRUPT_FILE)))
    fsync_dir(dir)
