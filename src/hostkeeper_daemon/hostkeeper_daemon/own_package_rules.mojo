# =============================================================================
# own_package_rules.mojo -- the pure rules of hostkeeper's own package, the leaf the context imports.
# =============================================================================
#
# The part of crates/hostkeeper-daemon/src/own_package.rs that needs nothing of the daemon:
# the reasons and alert of the own package's `activate`, `deferred` (which `place` calls),
# `at_version`, `has_version` and the result `OwnActivate`. The functions that read the
# daemon's context (`deferred_at`, `needs_activate`, `activate_pending`, `adopt`) are
# `own_package.mojo`, above `ctx`.
#
# Deviations from the Rust: `DEFER_SECS` (which the Rust re-exports from `repository`) is
# defined here once, and `Accept` (the Rust `&dyn Fn(&str) -> bool` of `adopt`) is a trait with
# `AtVersion` as its one implementation, the closure `adopt` builds; `deferred` takes a `Bool`
# for the Rust's `Option<&Target>` (`place` passes `Bool(entry)`: whether a `target.json` was read)
# and a `PlacedRecord`; `OWN_PACKAGE` doubles as `SELF_SERVICE` (`order_types`) which this leaf
# cannot import, both being the text `hostkeeper`.
# =============================================================================

from hostkeeper_config.debug_text import debug_str
from hostkeeper_hook import Class
from hostkeeper_placed.store import PlacedRecord
from hostkeeper_steps._sys import IoError, list_names
from hostkeeper_steps.record import Activated

comptime REASON_ACTIVATE_PENDING = "activate_pending"
"""The reason of the `Deferred` an order for hostkeeper's version gets while the `activate` of its package waits."""

comptime ALERT_OWN_PACKAGE = "own_package"
"""The alert of an `activate` of hostkeeper's own package that deferred, failed, or could not be recorded, and of an adoption
that could not be done."""

comptime OWN_PACKAGE = "hostkeeper"
"""The package hostkeeper's own `.deb` installs (and the name of the service)."""

comptime REASON_RELEASE_UNREADABLE = "release_unreadable"
"""The reason a release of hostkeeper that cannot be read is reported with."""

comptime DEFER_SECS: UInt64 = 60
"""How long the coordinator waits before it offers a deferred order again."""

comptime _CURRENT = "current"
comptime _PREVIOUS = "previous"
comptime _SEAL_SUFFIX = ".seal"


def deferred(staged: Bool, record: PlacedRecord) -> Bool:
    """Whether an update of hostkeeper itself to a version staged as `staged` (a `target.json` was read; false for a tree this
    daemon did not stage) leaves its switch to the new binary: a native version, or a host where `record` names an installer of
    hostkeeper (it runs from its native package)."""
    return staged or Bool(record.installer_of(OWN_PACKAGE))


def at_version(found: String, own: String) -> Bool:
    """Whether the package version `found` is the release `own`: the same text, or it with a Debian revision
    (`<own>-<revision>`)."""
    if not found.startswith(own):
        return False
    var rest = String(found[byte=own.byte_length() : found.byte_length()])
    return rest.byte_length() == 0 or rest.startswith("-")


def has_version(dir: String) raises IoError -> Bool:
    """Whether the service directory `dir` of the packages directory holds a version: any entry but its links, seals and the
    leftovers of a stage (names that start with `.`). A missing directory holds none; another failure to read it raises."""
    var names = List[String]()
    try:
        names = list_names(dir)
    except error:
        if error.kind == IoError.NOT_FOUND:
            return False
        raise error^
    for i in range(len(names)):
        var name = names[i].copy()
        var version = not (
            name.startswith(".") or name.endswith(_SEAL_SUFFIX) or name == _CURRENT or name == _PREVIOUS
        )
        if version:
            return True
    return False


trait Accept(Copyable, Movable, Deinitable):
    """Says whether a package version found on the host is the release hostkeeper runs (`adopt`'s `accept` closure)."""

    def accepts(self, found: String) -> Bool:
        """Whether `found` is accepted."""
        ...


struct AtVersion(Accept, Copyable, Movable):
    """The `|found| at_version(found, &own)` closure of `adopt`."""

    var own: String
    """The release hostkeeper runs."""

    def __init__(out self, own: String):
        self.own = own.copy()

    def accepts(self, found: String) -> Bool:
        return at_version(found, self.own)


struct OwnActivate(Copyable, Equatable, Movable, Writable):
    """How an `activate` of hostkeeper's own package went."""

    comptime ENDED: Int = 0
    """It ended, and the record says so."""
    comptime DEFERRED: Int = 1
    """It is to be tried again: the package manager was busy (`reason`), or the host's files failed (`io_error`). The record
    still waits for it."""

    var kind: Int
    """`ENDED` or `DEFERRED`."""
    var activated: Activated
    """`ENDED`: how it ended."""
    var reason: String
    """`DEFERRED`: why."""
    var detail: String
    """`DEFERRED`: the text of why."""

    def __init__(out self, kind: Int, var activated: Activated, reason: String, detail: String):
        self.kind = kind
        self.activated = activated^
        self.reason = reason.copy()
        self.detail = detail.copy()

    @staticmethod
    def ended(var activated: Activated) -> Self:
        """The activate ended as `activated`."""
        return Self(Self.ENDED, activated^, String(), String())

    @staticmethod
    def deferred(reason: String, detail: String) -> Self:
        """The activate is to be tried again, for `reason`, described by `detail`."""
        return Self(Self.DEFERRED, Activated.succeeded(Optional[String]()), reason, detail)

    def __eq__(self, other: Self) -> Bool:
        if self.kind != other.kind:
            return False
        if self.kind == Self.ENDED:
            return self.activated == other.activated
        return self.reason == other.reason and self.detail == other.detail

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """As Rust's `Debug` writes it: `Ended(Succeeded { reason: None })`, `Ended(Failed { class: Release, reason: "x" })`
        or `Deferred { reason: "busy", detail: "..." }`."""
        if self.kind == Self.DEFERRED:
            writer.write(
                "Deferred { reason: ", debug_str(self.reason), ", detail: ", debug_str(self.detail), " }"
            )
        elif self.activated.kind == Activated.SUCCEEDED:
            if self.activated.reason:
                writer.write("Ended(Succeeded { reason: Some(", debug_str(self.activated.reason.value()), ") })")
            else:
                writer.write("Ended(Succeeded { reason: None })")
        else:
            var class_name = "Environment" if self.activated.class_ == Class.ENVIRONMENT else "Release"
            writer.write("Ended(Failed { class: ", class_name, ", reason: ")
            if self.activated.reason:
                writer.write(debug_str(self.activated.reason.value()))
            writer.write(" })")
