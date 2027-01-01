# =============================================================================
# ops_pending.mojo -- the operations store's memory and the changes in it that are not yet committed, and their marker.
# =============================================================================
#
# The port of the data and the helpers of crates/hostkeeper-coordinator/src/ops_pending.rs (docs/design/coordinator-storage.md,
# section 4.3); the methods of `OpsStore` that commit (`flush`, `commit_pending`, `retry_unwritten`, ...) are in ops_store.mojo,
# as a Mojo struct has its methods in one file.
#
# A memory-first change (`Write.AFTER_MEMORY`, `Write.HALT`, an operator's abort) is in memory before its commit is tried.
# Until a commit holding it lands it is *pending*: the store keeps the state as last committed beside the state in memory, with
# the audit lines not yet committed. A process that dies with a change pending starts again without it, so before the commit of
# a memory-first change is tried the store writes its marker listing the audit number of every change pending, as
# `{"unwritten":[41,42]}` (`"epoch":N` after it when the backend has an epoch), rewritten when one is added, and removes it
# once nothing is pending. A committed state whose newest ring entry is at least a listed number holds that change (commits
# land in their order); `unlanded` names the numbers it does not.
#
# Differences from the Rust code. (1) `OpsCell` is the store's memory and its pending changes behind one lock (the Rust has two
# mutexes, which nothing ever holds together); the store copies out of it and never calls out while it holds it. (2) The marker
# is written whole as the Rust `write_whole` does it: to `<marker>.new`, synced, renamed over the marker, and the directory
# synced; a failure is the text of the failing call (`marker_write`'s answer), logged by the store as the Rust logs it. (3) A
# marker is read as `Listed` (an object with `unwritten`, a list of numbers, and an optional `epoch`, no other key) or is
# `Marker.UNLISTED`; the Rust reads it with serde's `deny_unknown_fields`. (4) The tracing field `alert = "halt"` is the first
# field of the log line.
# =============================================================================

from std.memory import ArcPointer

from json import JsonValue
from libc.at_calls import at_cwd, renameat
from libc.posix_io import RawWriteFd, fsync_dir
from std.os import remove
from std.os.path import exists, islink

from log import ArgStr, ArgU64, Field, error, warn
from sync import SpinMutex

from hostkeeper_coordinator_store._json import (
    JsonError,
    ObjectWriter,
    deny_unknown,
    field_names,
    json_array,
    json_u64,
    member,
    opt_u64,
    parse_document,
    read_array,
    read_u64,
    write_text,
)
from hostkeeper_coordinator_store.audit import AuditLine
from hostkeeper_coordinator_store.ops_state import OpsState


struct OpsCell(Movable):
    """What the operations store keeps in memory: the state, the changes pending, the hook of the tests, and the number
    its next change names itself with."""

    var mutex: SpinMutex
    var current: OpsState
    var base: Optional[OpsState]
    """The state as last committed, once a change is pending."""
    var lines: List[AuditLine]
    """The audit lines of the changes pending, in their order."""
    var marked: Bool
    """Whether a marker was made and not yet removed."""
    var logged: Optional[UInt64]
    """The second a failure to commit was last logged at."""
    var rival: Optional[OpsState]
    """The state another writer left, to be taken at the start of the next change (`OpsStore.interleave`)."""
    var next_who: UInt64
    """The next number a change names itself with, to take the writers' lock."""

    def __init__(out self, var current: OpsState):
        self.mutex = SpinMutex()
        self.current = current^
        self.base = Optional[OpsState]()
        self.lines = List[AuditLine]()
        self.marked = False
        self.logged = Optional[UInt64]()
        self.rival = Optional[OpsState]()
        self.next_who = 1 << 32


struct Marker(Copyable, Equatable, Movable, Writable):
    """What the marker of changes not yet written holds when it is read: `LISTED` with the numbers it lists, or `UNLISTED`
    (it cannot be read, is cut short, or lists nothing this build reads: the empty marker of the release before)."""

    comptime UNLISTED: UInt8 = 0
    comptime LISTED: UInt8 = 1

    var kind: UInt8
    var numbers: List[UInt64]
    """The audit numbers of the changes it lists; empty for `UNLISTED`."""

    def __init__(out self, kind: UInt8, var numbers: List[UInt64]):
        self.kind = kind
        self.numbers = numbers^

    @staticmethod
    def read(path: String) -> Optional[Marker]:
        """The marker at `path`: none when there is no file; `UNLISTED` when it cannot be read or is not
        `{"unwritten": [...]}` (with an optional `epoch`); otherwise `LISTED` with its numbers."""
        if not exists(path) and not islink(path):
            return Optional[Marker]()
        var listed = _listed(path)
        if listed:
            return Optional[Marker](Marker(Self.LISTED, listed.value().numbers.copy()))
        return Optional[Marker](Marker(Self.UNLISTED, List[UInt64]()))

    @staticmethod
    def epoch_at(path: String) -> Optional[UInt64]:
        """The epoch of the database the marker at `path` was written at, when it has one."""
        var listed = _listed(path)
        if listed:
            return listed.value().epoch
        return Optional[UInt64]()

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.numbers == other.numbers

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.UNLISTED:
            writer.write("Unlisted")
        else:
            writer.write("Listed(", len(self.numbers), " numbers)")


struct _Listed(Copyable, Movable):
    var numbers: List[UInt64]
    var epoch: Optional[UInt64]

    def __init__(out self, var numbers: List[UInt64], epoch: Optional[UInt64]):
        self.numbers = numbers^
        self.epoch = epoch


def _read_listed(text: String) raises JsonError -> _Listed:
    var value = parse_document(text)
    if not value.is_object():
        raise JsonError("not an object")
    deny_unknown(value, field_names("unwritten epoch"))
    var found = member(value, "unwritten", True)
    if not found:
        raise JsonError("missing field `unwritten`")
    var items = read_array(found.take())
    var numbers = List[UInt64]()
    for i in range(len(items)):
        numbers.append(read_u64(items[i]))
    return _Listed(numbers^, opt_u64(value, "epoch", True))


def _listed(path: String) -> Optional[_Listed]:
    """What the marker at `path` lists: none when it cannot be read or is not a marker."""
    try:
        var text = String()
        with open(path, "r") as file:
            text = file.read()
        return Optional[_Listed](_read_listed(text))
    except:
        return Optional[_Listed]()


def unlanded(numbers: List[UInt64], committed: OpsState) -> List[UInt64]:
    """Of the audit numbers `numbers` a marker lists, those above the newest number of the committed state's ring: the
    changes that did not land."""
    var newest = UInt64(0)
    if len(committed.audit) > 0:
        newest = committed.audit[len(committed.audit) - 1].seq
    var out = List[UInt64]()
    for n in numbers:
        if n > newest:
            out.append(n)
    return out^


def dir_of(path: String) -> String:
    """The directory a path is in: `.` for a name with no slash, `/` for one in the root."""
    var cut = path.rfind("/").or_else(-1)
    if cut < 0:
        return String(".")
    if cut == 0:
        return String("/")
    return String(path[byte=:cut])


def marker_text(numbers: List[UInt64], epoch: Optional[UInt64]) -> String:
    """The text of a marker listing `numbers`: `{"unwritten":[41,42]}` and a newline, `"epoch":N` after the list when the
    backend has an epoch."""
    var items = List[JsonValue]()
    for n in numbers:
        items.append(json_u64(n))
    var w = ObjectWriter(False)
    w.put("unwritten", json_array(items^))
    if epoch:
        w.put_u64("epoch", epoch.value())
    return write_text(w^.build()) + "\n"


def write_marker(path: String, numbers: List[UInt64], epoch: Optional[UInt64]) -> Optional[String]:
    """Writes the marker whole: to `<path>.new`, synced, then renamed over `path`, and the directory synced. The answer is
    why it could not be, `<path>: <why>`, and none when it was."""
    var temp = path + ".new"
    var at = path
    try:
        if exists(temp) or islink(temp):
            at = temp
            remove(temp)
        at = temp
        var file = RawWriteFd.open_create_exclusive(temp)
        var text = marker_text(numbers, epoch)
        file.write_bytes(text.as_bytes())
        file.fsync()
        file.close()
        at = path
        renameat(at_cwd(), temp, at_cwd(), path)
        fsync_dir(dir_of(path))
    except e:
        return Optional[String](at + ": " + String(e))
    return Optional[String]()


# =============================================================================
# The pending changes, over the store's cell.
# =============================================================================


def pending_changes(cell: ArcPointer[OpsCell]) -> Bool:
    """Whether a change is pending: the committed state or a line is held beside memory."""
    cell[].mutex.lock()
    var pending = Bool(cell[].base) or len(cell[].lines) > 0
    cell[].mutex.unlock()
    return pending


def halt_unwritten(cell: ArcPointer[OpsCell]) -> Bool:
    """Whether a change is pending, or the marker is not yet removed."""
    cell[].mutex.lock()
    var held = Bool(cell[].base) or len(cell[].lines) > 0 or cell[].marked
    cell[].mutex.unlock()
    return held


def mark(cell: ArcPointer[OpsCell], marker: Optional[String], epoch: Optional[UInt64]):
    """Writes the marker listing the number of every change pending; a marker that cannot be made is logged, and the commit
    is tried all the same. The caller holds no lock of the cell."""
    if not marker:
        return
    cell[].mutex.lock()
    var numbers = List[UInt64]()
    for line in cell[].lines:
        numbers.append(line.seq)
    cell[].mutex.unlock()
    var failed = write_marker(marker.value(), numbers, epoch)
    if failed:
        error["the marker of changes not yet written could not be made", "hostkeeper_coordinator_store.ops"](
            Field("alert", ArgStr(String("halt"))),
            Field("path", ArgStr(marker.value().copy())),
            Field("why", ArgStr(failed.value().copy())),
        )
    cell[].mutex.lock()
    cell[].marked = True
    cell[].mutex.unlock()


def hold(
    cell: ArcPointer[OpsCell],
    marker: Optional[String],
    epoch: Optional[UInt64],
    var before: OpsState,
    var lines: List[AuditLine],
):
    """Holds a change pending: `before` is the state to commit it over when none is yet held, `lines` are its audit lines,
    and the marker lists them before the commit is tried."""
    cell[].mutex.lock()
    if not cell[].base:
        cell[].base = Optional[OpsState](before^)
    for line in lines:
        cell[].lines.append(line.copy())
    cell[].mutex.unlock()
    mark(cell, marker, epoch)


def unmark(cell: ArcPointer[OpsCell], marker: Optional[String]):
    """Removes the marker once nothing is pending; one that is not there is what is wanted, and one that cannot be removed is
    logged and stays noted."""
    cell[].mutex.lock()
    var marked = cell[].marked
    cell[].mutex.unlock()
    if not marked or not marker:
        return
    var path = marker.value().copy()
    var removed = True
    if exists(path) or islink(path):
        try:
            remove(path)
        except e:
            removed = False
            error["the marker of changes written could not be removed", "hostkeeper_coordinator_store.ops"](
                Field("path", ArgStr(path.copy())), Field("why", ArgStr(String(e)))
            )
    if removed:
        cell[].mutex.lock()
        cell[].marked = False
        cell[].mutex.unlock()


def renumber(cell: ArcPointer[OpsCell], first: Optional[UInt64]):
    """Puts the pending lines under the audit counter's numbers when the first line was numbered otherwise: the changes
    made while no edit could be begun are written under the counter's numbers, and the ring of memory follows."""
    if not first:
        return
    cell[].mutex.lock()
    if len(cell[].lines) == 0 or cell[].lines[0].seq == first.value():
        cell[].mutex.unlock()
        return
    var made = List[String]()
    var olds = List[UInt64]()
    var news = List[UInt64]()
    var seq = first.value()
    for i in range(len(cell[].lines)):
        made.append(String(cell[].lines[i].seq))
        olds.append(cell[].lines[i].seq)
        news.append(seq)
        cell[].lines[i].seq = seq
        seq += 1
    for i in range(len(cell[].current.audit)):
        for j in range(len(olds)):
            if cell[].current.audit[i].seq == olds[j]:
                cell[].current.audit[i].seq = news[j]
                break
    cell[].mutex.unlock()
    warn[
        "changes made while no edit could be begun are written under the audit counter's numbers",
        "hostkeeper_coordinator_store.ops",
    ](
        Field("alert", ArgStr(String("halt"))),
        Field("made", ArgStr(String(",").join(made))),
        Field("first", ArgU64(first.value())),
    )
