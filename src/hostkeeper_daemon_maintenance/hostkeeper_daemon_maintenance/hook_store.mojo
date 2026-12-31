# =============================================================================
# hook_store.mojo -- the hook's run record on disk: the maintenance record beside the parameters file.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/maintenance_hook/store.rs (lines 1-130): `StoreRecord` (a `RunRecord` over a
# `MaintenanceStore`) and `record_kind`. Added: `HostRecord`, the record a host's hook is built with: a `StoreRecord` when the
# parameters are a file, none when they come from standard input; the traits of `hook_ports` have no `dyn`, so one type
# answers both (`Unwired`'s answers when empty: a state of pending, a write refused as not wired).
#
# `StoreRecord.state` answers `APPLIED` when the kind's progress is applied, else `REBOOT_UNDER_WAY` when a boot id is kept,
# else `PENDING`; a write loads the record of the run, changes the kind's progress and saves it; a failure is
# `RecordError.failed` of the store's text. `applied` clears the reboot's boot id and keeps no version (the record has no field for it).
#
# Deviations from the Rust: `beside_params` takes the parameters path as a String; the directory of a bare file name is "."
# (Rust: the empty path, which `MaintenanceStore::new` opens as the working directory); "" , "/" and "-" give none.
# `change` is one private method taking the new boot id or the applied flag in place of a closure.
# =============================================================================

from hostkeeper_steps.clock import BootId
from hostkeeper_steps.maintenance_record import Kind as RecordKind
from hostkeeper_steps.maintenance_record import MaintenanceRecord
from hostkeeper_steps.maintenance_store import MaintenanceLoaded, MaintenanceStore

from hostkeeper_daemon_maintenance.hook_input import STDIN_PARAMS
from hostkeeper_daemon_maintenance.hook_params import Kind
from hostkeeper_daemon_maintenance.hook_ports import KindState, RecordError, RunRecord


def record_kind(kind: Kind) -> RecordKind:
    """The run record's word for a hook kind (`RecordKind(kind.value - 1)`: both are in cutover order)."""
    return RecordKind(kind.value - 1)


def _parent_of(path: String) -> Optional[String]:
    """`Path::parent` of `path`, with "." for a bare name: none for "" and "/"."""
    var bytes = path.as_bytes()
    var end = len(bytes)
    while end > 1 and bytes[end - 1] == UInt8(0x2F):
        end -= 1
    if end == 0 or (end == 1 and bytes[0] == UInt8(0x2F)):
        return None
    var cut = -1
    for i in range(end):
        if bytes[i] == UInt8(0x2F):
            cut = i
    if cut < 0:
        return Optional[String](String("."))
    var stop = cut
    while stop > 0 and bytes[stop - 1] == UInt8(0x2F):
        stop -= 1
    if stop == 0:
        return Optional[String](String("/"))
    return Optional[String](String(path[byte=:stop]))


struct StoreRecord(RunRecord, Copyable, Movable):
    """The run record in a maintenance directory."""

    var _store: MaintenanceStore

    def __init__(out self, var store: MaintenanceStore):
        self._store = store^

    @staticmethod
    def beside_params(params: String) -> Optional[StoreRecord]:
        """The record in the directory of the `params` file; none for "-" (`STDIN_PARAMS`), "", and "/"."""
        if params == String(STDIN_PARAMS):
            return None
        var dir = _parent_of(params)
        if not dir:
            return None
        return Optional[StoreRecord](StoreRecord(MaintenanceStore(dir.value())))

    def _load(self, run_id: String) raises RecordError -> MaintenanceRecord:
        """The record of `run_id`: a failure names what is wrong with the record on disk."""
        var loaded: MaintenanceLoaded
        try:
            loaded = self._store.load()
        except e:
            raise RecordError.failed(String(e))
        if loaded.kind == MaintenanceLoaded.CURRENT:
            var record = loaded.record.value().copy()
            if record.run_id == run_id:
                return record^
            raise RecordError.failed(String("the run record holds run ", record.run_id, ", not ", run_id))
        if loaded.kind == MaintenanceLoaded.ABSENT:
            raise RecordError.failed("there is no run record")
        raise RecordError.failed(String("the run record has schema ", loaded.schema, ", of a newer hostkeeper"))

    def _change(
        self, run_id: String, kind: Kind, reboot: Optional[BootId], applied: Bool
    ) raises RecordError:
        """Loads the record of `run_id`, sets the kind's progress (applied, its reboot no longer under way; else the reboot
        under way in `reboot`) and saves it."""
        var record = self._load(run_id)
        var wanted = record_kind(kind)
        var at = -1
        for i in range(len(record.kinds)):
            if record.kinds[i].kind == wanted:
                at = i
                break
        if at < 0:
            raise RecordError.failed(String("the run record has no kind ", kind))
        if applied:
            record.kinds[at].applied = True
            record.kinds[at].reboot_under_way = None
        else:
            record.kinds[at].reboot_under_way = reboot.copy()
        try:
            self._store.save(record)
        except e:
            raise RecordError.failed(String(e))

    def state(self, run_id: String, kind: Kind) raises RecordError -> KindState:
        """Loads the record of `run_id` and reads the kind's progress (a kind not in the record is pending)."""
        var record = self._load(run_id)
        var wanted = record_kind(kind)
        for i in range(len(record.kinds)):
            if record.kinds[i].kind == wanted:
                if record.kinds[i].applied:
                    return KindState.applied()
                if record.kinds[i].reboot_under_way:
                    return KindState.reboot_under_way(record.kinds[i].reboot_under_way.value().copy())
                return KindState.pending()
        return KindState.pending()

    def reboot_under_way(self, run_id: String, kind: Kind, boot: BootId) raises RecordError:
        """Sets the kind's reboot under way and saves."""
        self._change(run_id, kind, Optional[BootId](boot.copy()), False)

    def applied(self, run_id: String, kind: Kind, version: String) raises RecordError:
        """Sets the kind applied, its reboot no longer under way, and saves."""
        self._change(run_id, kind, None, True)


struct HostRecord(RunRecord, Copyable, Movable):
    """A host's run record: the `StoreRecord` of a parameters file, or none (a hook whose parameters came from standard input)."""

    var _inner: Optional[StoreRecord]

    def __init__(out self, var inner: Optional[StoreRecord]):
        self._inner = inner^

    def is_wired(self) -> Bool:
        """Whether there is a record."""
        return Bool(self._inner)

    def state(self, run_id: String, kind: Kind) raises RecordError -> KindState:
        """The store's answer; pending when none."""
        if self._inner:
            return self._inner.value().state(run_id, kind)
        return KindState.pending()

    def reboot_under_way(self, run_id: String, kind: Kind, boot: BootId) raises RecordError:
        """The store's write; `RecordError.not_wired()` when none."""
        if not self._inner:
            raise RecordError.not_wired()
        self._inner.value().reboot_under_way(run_id, kind, boot)

    def applied(self, run_id: String, kind: Kind, version: String) raises RecordError:
        """The store's write; `RecordError.not_wired()` when none."""
        if not self._inner:
            raise RecordError.not_wired()
        self._inner.value().applied(run_id, kind, version)
