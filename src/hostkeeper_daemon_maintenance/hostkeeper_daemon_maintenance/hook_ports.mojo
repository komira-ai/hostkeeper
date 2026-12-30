# =============================================================================
# hook_ports.mojo -- what the maintenance hook asks of its host besides the kinds: the run record and the reboot.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/maintenance_hook/ports.rs (lines 1-98): `KindState`, `RecordError`, the trait
# `RunRecord`, `RebootError`, the trait `Rebooter` and `Unwired` (a host that keeps no run record and has no reboot wired).
# `hook_store.StoreRecord` is the production record; `FakeRecord` of `testing_hook` is the test's.
#
# Deviations from the Rust: the enums are structs over a tag; `KindState` holds its boot id (the boot the reboot was asked
# in) as an Optional in one field for `REBOOT_UNDER_WAY` and `APPLIED_AFTER_REBOOT`; the ports are handles (copies share
# what they hold). `StoreRecord` never answers `APPLIED_AFTER_REBOOT` (its `applied` clears the boot): `verify`'s arm for it
# is reachable through a fake only, as in the Rust.
# =============================================================================

from hostkeeper_config import debug_str
from hostkeeper_steps.clock import BootId

from hostkeeper_daemon_maintenance.hook_params import Kind


struct KindState(Copyable, Equatable, Movable, Writable):
    """How far the run record holds one kind of the run."""

    comptime PENDING: Int = 0
    comptime REBOOT_UNDER_WAY: Int = 1
    comptime APPLIED: Int = 2
    comptime APPLIED_AFTER_REBOOT: Int = 3
    var tag: Int
    """Which state this is."""
    var boot: Optional[BootId]
    """`REBOOT_UNDER_WAY`: the boot the reboot was asked in; `APPLIED_AFTER_REBOOT`: the boot it was asked in (`asked_in`)."""

    def __init__(out self, tag: Int, var boot: Optional[BootId]):
        self.tag = tag
        self.boot = boot^

    @staticmethod
    def pending() -> Self:
        """Nothing done yet."""
        return Self(Self.PENDING, None)

    @staticmethod
    def reboot_under_way(var boot: BootId) -> Self:
        """The kind's reboot was asked for in `boot`."""
        return Self(Self.REBOOT_UNDER_WAY, Optional[BootId](boot^))

    @staticmethod
    def applied() -> Self:
        """The kind is applied."""
        return Self(Self.APPLIED, None)

    @staticmethod
    def applied_after_reboot(var asked_in: BootId) -> Self:
        """The kind is applied, after a reboot asked for in `asked_in`."""
        return Self(Self.APPLIED_AFTER_REBOOT, Optional[BootId](asked_in^))

    def __eq__(self, other: Self) -> Bool:
        if self.tag != other.tag:
            return False
        if Bool(self.boot) != Bool(other.boot):
            return False
        if self.boot:
            return self.boot.value() == other.boot.value()
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Rust Debug: `Pending`, `RebootUnderWay { boot: .. }`, `Applied`, `AppliedAfterReboot { asked_in: .. }`, the boot id
        written as a quoted string."""
        if self.tag == Self.PENDING:
            writer.write("Pending")
        elif self.tag == Self.APPLIED:
            writer.write("Applied")
        elif self.tag == Self.REBOOT_UNDER_WAY:
            writer.write("RebootUnderWay { boot: ", self._boot_text(), " }")
        else:
            writer.write("AppliedAfterReboot { asked_in: ", self._boot_text(), " }")

    def _boot_text(self) -> String:
        if self.boot:
            return debug_str(self.boot.value().as_str())
        return String("None")


struct RecordError(Copyable, Equatable, Movable, Writable):
    """Why the run record could not be read or written."""

    comptime FAILED: Int = 0
    comptime NOT_WIRED: Int = 1
    var kind: Int
    """`FAILED` or `NOT_WIRED`."""
    var text: String
    """`FAILED`: why."""

    def __init__(out self, kind: Int, text: String):
        self.kind = kind
        self.text = text.copy()

    @staticmethod
    def failed(text: String) -> Self:
        """The record could not be read or written, for `text`."""
        return Self(Self.FAILED, text)

    @staticmethod
    def not_wired() -> Self:
        """This host keeps no run record."""
        return Self(Self.NOT_WIRED, String())

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.text == other.text

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """"the run record failed: {text}" / "this host keeps no run record yet"."""
        if self.kind == Self.FAILED:
            writer.write("the run record failed: ", self.text)
        else:
            writer.write("this host keeps no run record yet")


trait RunRecord(Copyable, Deinitable, Movable):
    """The run record the hook keeps: how far each kind of the run is."""

    def state(self, run_id: String, kind: Kind) raises RecordError -> KindState:
        """The state of `kind` in the record of `run_id`."""
        ...

    def reboot_under_way(self, run_id: String, kind: Kind, boot: BootId) raises RecordError:
        """Records that `kind`'s reboot was asked for in `boot`."""
        ...

    def applied(self, run_id: String, kind: Kind, version: String) raises RecordError:
        """Records `kind` applied (the version the host runs; the store keeps none)."""
        ...


struct RebootError(Copyable, Equatable, Movable, Writable):
    """Why the reboot could not be asked for."""

    comptime FAILED: Int = 0
    comptime NOT_WIRED: Int = 1
    var kind: Int
    """`FAILED` or `NOT_WIRED`."""
    var text: String
    """`FAILED`: why."""

    def __init__(out self, kind: Int, text: String):
        self.kind = kind
        self.text = text.copy()

    @staticmethod
    def failed(text: String) -> Self:
        """The reboot could not be asked for, for `text`."""
        return Self(Self.FAILED, text)

    @staticmethod
    def not_wired() -> Self:
        """This host has no reboot wired."""
        return Self(Self.NOT_WIRED, String())

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.text == other.text

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """"the reboot failed: {text}" / "this host has no reboot wired yet"."""
        if self.kind == Self.FAILED:
            writer.write("the reboot failed: ", self.text)
        else:
            writer.write("this host has no reboot wired yet")


trait Rebooter(Copyable, Deinitable, Movable):
    """The host's reboot."""

    def reboot(self) raises RebootError:
        """Asks the host to reboot."""
        ...


struct Unwired(RunRecord, Rebooter, Copyable, Movable):
    """A host that keeps no run record and has no reboot wired."""

    def __init__(out self):
        pass

    def state(self, run_id: String, kind: Kind) raises RecordError -> KindState:
        """`KindState.pending()`."""
        return KindState.pending()

    def reboot_under_way(self, run_id: String, kind: Kind, boot: BootId) raises RecordError:
        """Raises `RecordError.not_wired()`."""
        raise RecordError.not_wired()

    def applied(self, run_id: String, kind: Kind, version: String) raises RecordError:
        """Raises `RecordError.not_wired()`."""
        raise RecordError.not_wired()

    def reboot(self) raises RebootError:
        """Raises `RebootError.not_wired()`."""
        raise RebootError.not_wired()
