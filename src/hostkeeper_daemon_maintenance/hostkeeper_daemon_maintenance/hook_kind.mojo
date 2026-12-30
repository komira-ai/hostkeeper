# =============================================================================
# hook_kind.mojo -- the work of one kind of maintenance, what its steps answer, and the stub a kind is until its work is written.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/maintenance_hook/kind.rs (lines 1-99): `REASON_UNSUPPORTED_KIND`, `Cutover`,
# `KindError`, the trait `MaintenanceKind` and `Unsupported`. Added: `PrepareStage` (the seam of `LinuxKind`'s stage, which
# the Rust holds as a concrete type).
#
# Deviations from the Rust:
#   * a Mojo trait has no default method: `restart` is written by every kind; it answers `False` where the Rust default
#     answered `None` ("this kind has no restart of its own: the host's rebooter reboots"), `True` where the Rust answered
#     `Some(Ok(()))` (the kind restarted the host itself), and raises where it answered `Some(Err(e))`;
#   * `Cutover` and `KindError` are structs over a tag (the Rust enums); `KindError.reason` is a String (Rust `&'static str`):
#     `hook.token` turns a reason that is no token into `kind_failed` when the report is made.
# =============================================================================

from hostkeeper_config import debug_str

from hostkeeper_daemon_maintenance.hook_params import Kind, MaintainParams

comptime REASON_UNSUPPORTED_KIND = "unsupported_kind"
"""The reason of a kind this host has no work for."""


struct Cutover(Copyable, Equatable, Movable, Writable):
    """What a kind's `cutover` did: applied (and the version the host runs), or needs a reboot."""

    var needs_reboot: Bool
    """The kind needs a reboot before it is applied."""
    var version: String
    """`Applied`: the version the host now runs."""

    def __init__(out self, needs_reboot: Bool, version: String):
        self.needs_reboot = needs_reboot
        self.version = version.copy()

    @staticmethod
    def applied(version: String) -> Self:
        """Applied: the host runs `version`."""
        return Self(False, version)

    @staticmethod
    def reboot_needed() -> Self:
        """The kind needs a reboot."""
        return Self(True, String())

    def __eq__(self, other: Self) -> Bool:
        return self.needs_reboot == other.needs_reboot and self.version == other.version

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Rust Debug: `Applied { version: "26.2" }` / `NeedsReboot`."""
        if self.needs_reboot:
            writer.write("NeedsReboot")
        else:
            writer.write("Applied { version: ", debug_str(self.version), " }")


struct KindError(Copyable, Equatable, Movable, Writable):
    """Why a kind's step did not succeed: deferred (exit 75, nothing touched) or failed."""

    var is_deferred: Bool
    """Deferred (the kind touched nothing) rather than failed."""
    var reason: String
    """A short reason (a token, or the report says `kind_failed`)."""
    var detail: String
    """What the reason is about."""

    def __init__(out self, is_deferred: Bool, reason: String, detail: String):
        self.is_deferred = is_deferred
        self.reason = reason.copy()
        self.detail = detail.copy()

    @staticmethod
    def deferred(reason: String, detail: String) -> Self:
        """Nothing was touched; the host may be tried again."""
        return Self(True, reason, detail)

    @staticmethod
    def failed(reason: String, detail: String) -> Self:
        """The step failed."""
        return Self(False, reason, detail)

    @staticmethod
    def unsupported(kind: Kind) -> Self:
        """`failed(REASON_UNSUPPORTED_KIND, "{kind} is not supported on this host")`."""
        return Self.failed(String(REASON_UNSUPPORTED_KIND), String(kind, " is not supported on this host"))

    def __eq__(self, other: Self) -> Bool:
        return (
            self.is_deferred == other.is_deferred and self.reason == other.reason and self.detail == other.detail
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """"deferred, {reason}: {detail}" / "failed, {reason}: {detail}"."""
        if self.is_deferred:
            writer.write("deferred, ", self.reason, ": ", self.detail)
        else:
            writer.write("failed, ", self.reason, ": ", self.detail)


trait MaintenanceKind(Copyable, Deinitable, Movable):
    """The work of one kind on one platform (design 5.2 steps 1, 3, 4); every method gets the run's parameters."""

    def prepare(self, params: MaintainParams) raises KindError:
        """Stage while the host serves; a shortfall is `deferred`."""
        ...

    def cutover(self, params: MaintainParams) raises KindError -> Cutover:
        """Apply on the drained host; run once per run."""
        ...

    def restart(self, params: MaintainParams) raises KindError -> Bool:
        """The reboot a `Cutover.reboot_needed()` asked for, when the kind makes it itself: True when under way, False when
        the host's rebooter must (no restart of its own); raises when it failed."""
        ...

    def after_reboot(self, params: MaintainParams) raises KindError -> String:
        """After the reboot: the version the host runs, or why the kind did not take."""
        ...

    def verify(self, params: MaintainParams) raises KindError:
        """Before the host is put back: what was due is no longer due."""
        ...


trait PrepareStage(Copyable, Deinitable, Movable):
    """A kind's staging step (the `Stage` of `stage` implements it, `NoStage` of `linux_kinds` is the empty one; `LinuxKind`
    holds one)."""

    def run(self, params: MaintainParams) raises KindError:
        """Stage what the run will install."""
        ...


struct Unsupported(MaintenanceKind, Copyable, Equatable, Movable):
    """A kind whose work on this platform is not written: every step raises `KindError.unsupported`."""

    var kind: Kind
    """The kind that has no work."""

    def __init__(out self, kind: Kind):
        self.kind = kind

    def prepare(self, params: MaintainParams) raises KindError:
        raise KindError.unsupported(self.kind)

    def cutover(self, params: MaintainParams) raises KindError -> Cutover:
        raise KindError.unsupported(self.kind)

    def restart(self, params: MaintainParams) raises KindError -> Bool:
        """False: no restart of its own."""
        return False

    def after_reboot(self, params: MaintainParams) raises KindError -> String:
        raise KindError.unsupported(self.kind)

    def verify(self, params: MaintainParams) raises KindError:
        raise KindError.unsupported(self.kind)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind

    def __ne__(self, other: Self) -> Bool:
        return self.kind != other.kind
