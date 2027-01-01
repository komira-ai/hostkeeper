# =============================================================================
# repository_stage.mojo -- the stage of a repository version in the daemon: the order's checks, the version staged into an empty
# directory, `target.json` beside it, sealed and published.
# =============================================================================
#
# The port of `Repository::stage`, `stage_with`, `fill_sealed` and `stage_failed` of crates/hostkeeper-daemon/src/repository.rs
# (lines 456 to 575), as free functions over `RepositoryParts`: `Repository` forwards to them.
#
# The version is the sealed one on the host when it is sealed for the same entry (another entry is `target_changed`), or the one
# the installer's `stage` fills into an empty staging directory, with the entry written beside it as `target.json`, made durable,
# sealed and published as any version is (`hostkeeper_install.version_fill.stage_filled`). The error of every step is the order's
# reply: a failure of the installer is `stage_failed` (said in the log with its detail), a version on the host for another entry
# is `target_changed`, `target.json` that cannot be written or read is `release_unreadable`, a refusal of the package store is
# the one `fetch_failed` gives, and the unpack's own failures are refused with their tokens (`unpack_refusal`).
#
# Deviations from the Rust:
#   * `Result<Staged, Reply>` is `raises Reply -> Staged`; `fetch_failed: &dyn Fn(PackageError) -> Reply` is a `FetchFailed`.
#   * The closures `same` and `fill` of `stage_filled` are `TargetSame` and `TargetFill`, which implement the traits `SameCheck` and
#     `FillTree` of `version_fill`. Their error there is a text (`CallerError`), so the `StageFailure` itself is put in a
#     `FailureSlot` the three share, and `fill_sealed` takes it out when `stage_filled` ends with the caller's error: the Rust
#     matches on `FillError::Fill(StageFailure::...)`. The installer's fill is the `StageFill` of `InstallerFill`, the one the `.pkg`
#     fill of the Mac is another of (`PkgFill`).
#   * The sealed entry and the order's are equal when their proto3 canonical JSON is (`target.to_json`): the generated entry has no
#     field-wise equality. A field the JSON leaves out as its default is the same entry as one that is not set.
#   * A `macos-pkg` entry is staged by `PkgFill` (the package fetched by its pin, then the installer's `stage`), through the same
#     `fill_sealed`; on a host with no `macos-pkg` ports it is `stage_failed` with the `io_error` of `NO_MACOS_PKG`.
#   * The order is made over the one backend there is (`Apt`, `order_of`): `native.backend` names no other.
# =============================================================================

from std.memory import ArcPointer
from sync import SpinMutex

from hostkeeper_config.daemon import Sha256Hex
from hostkeeper_config.names import ServiceName, Version
from hostkeeper_hook import Class as HookClass, Phase, Verdict
from hostkeeper_install.macos_order import Order as PkgOrder
from hostkeeper_install.repository import Order
from hostkeeper_install.repository_outcome import Failure, Outcome, Reason
from hostkeeper_install.version_fill import CallerError, FillError, FillOrder, FillTree, SameCheck, stage_filled
from hostkeeper_install.version_fs import HostFs
from hostkeeper_proto.release import Target
from hostkeeper_steps.artifact import Staged

from hostkeeper_daemon.alerts import alert_line, warn_line
from hostkeeper_daemon.macos_pkg import MacosPkgPorts
from hostkeeper_daemon.packages import Pinned
from hostkeeper_daemon.ports import DaemonPorts
from hostkeeper_daemon.refusal import Refusal
from hostkeeper_daemon.reply import Reply
from hostkeeper_daemon.repository_parts import RepositoryParts
from hostkeeper_daemon.repository_ports import ALERT_STAGE_FAILED, REASON_TARGET_CHANGED
from hostkeeper_daemon.repository_pkg import pkg_installer, pkg_order, pkg_ports
from hostkeeper_daemon.repository_switch import installer_of, order_of
from hostkeeper_daemon.repository_verdict import FetchFailed, Native, StageFailure, StageFetchFailed, finished, unpack_refusal
from hostkeeper_daemon.target import read as read_target, to_json, write as write_target


struct _SlotCell(Movable):
    var lock: SpinMutex
    var failure: Optional[StageFailure]

    def __init__(out self):
        self.lock = SpinMutex()
        self.failure = Optional[StageFailure]()


struct FailureSlot(Copyable, Movable):
    """Where the check and the fill of a stage leave the `StageFailure` they refused with, for the `CallerError` (a text) they
    raise to `stage_filled`. A handle: its copies are one slot."""

    var _cell: ArcPointer[_SlotCell]

    def __init__(out self):
        self._cell = ArcPointer[_SlotCell](_SlotCell())

    def put(self, var failure: StageFailure):
        """Keeps `failure`, in place of an earlier one."""
        self._cell[].lock.lock()
        self._cell[].failure = Optional[StageFailure](failure^)
        self._cell[].lock.unlock()

    def take(self) -> Optional[StageFailure]:
        """The failure kept, taken; none when there is none."""
        self._cell[].lock.lock()
        var found = self._cell[].failure.copy()
        self._cell[].failure = Optional[StageFailure]()
        self._cell[].lock.unlock()
        return found^


def _refuse(slot: FailureSlot, var failure: StageFailure) -> CallerError:
    """The `CallerError` of `failure`, which is kept in `slot`."""
    var text = String(failure)
    slot.put(failure^)
    return CallerError(text)


trait StageFill(Copyable, Deinitable, Movable):
    """What fills the empty staging directory of a version: the installer's `stage`, or the Mac's `.pkg` fetch (step H29)."""

    def fill(self, stage: String) raises StageFailure:
        """Writes the version into the real path `stage`; refuses with the reason it could not be staged."""
        ...


struct InstallerFill[P: DaemonPorts](StageFill, Copyable, Movable):
    """The fill of the repository installer of the service: its `stage` of the order, in the staging directory."""

    var parts: RepositoryParts[Self.P]
    var service: ServiceName
    var order: Order

    def __init__(out self, var parts: RepositoryParts[Self.P], var service: ServiceName, var order: Order):
        self.parts = parts^
        self.service = service^
        self.order = order^

    def fill(self, stage: String) raises StageFailure:
        var installer = installer_of(self.parts, self.service)
        try:
            _ = installer.stage(self.order, stage)
        except failure:
            raise StageFailure.installer(failure^)


struct TargetSame(SameCheck, Copyable, Movable):
    """The check of a version that is on the host: it is sealed for the same entry as the order's."""

    var service: ServiceName
    var version: Version
    var entry: Target
    var slot: FailureSlot

    def __init__(out self, var service: ServiceName, var version: Version, var entry: Target, var slot: FailureSlot):
        self.service = service^
        self.version = version^
        self.entry = entry^
        self.slot = slot^

    def check(self, dir: String) raises CallerError:
        """The `target.json` of `dir` is the order's entry, field for field; another entry is `Changed`, one that cannot be
        read `Target`."""
        var failure = Optional[StageFailure]()
        try:
            var sealed = read_target(dir)
            if not sealed or to_json(sealed.value()) != to_json(self.entry):
                failure = Optional[StageFailure](
                    StageFailure.changed(
                        self.version.as_str()
                        + " of "
                        + self.service.as_str()
                        + " is on the host for another entry than the order's"
                    )
                )
        except e:
            failure = Optional[StageFailure](StageFailure.target_error(e^))
        if failure:
            raise _refuse(self.slot, failure.take())


struct TargetFill[W: StageFill](FillTree, Copyable, Movable):
    """The fill of a staging directory: `work`'s, then the order's entry written beside it as `target.json`."""

    var work: Self.W
    var entry: Target
    var slot: FailureSlot

    def __init__(out self, var work: Self.W, var entry: Target, var slot: FailureSlot):
        self.work = work^
        self.entry = entry^
        self.slot = slot^

    def fill(self, stage: String) raises CallerError:
        var failure = Optional[StageFailure]()
        try:
            self.work.fill(stage)
        except e:
            failure = Optional[StageFailure](e^)
        if failure:
            raise _refuse(self.slot, failure.take())
        try:
            write_target(stage, self.entry)
        except e:
            failure = Optional[StageFailure](StageFailure.target_error(e^))
        if failure:
            raise _refuse(self.slot, failure.take())


def stage_failed[P: DaemonPorts](parts: RepositoryParts[P], service: ServiceName, failure: Failure) -> Reply:
    """The verdict of a stage of `service` that ended with `failure` (`finished`), said in the log with its detail: at error level
    for a failure, at warn level for a deferral."""
    var detail = "service=" + service.as_str() + ": " + String(failure)
    if failure.reason().outcome() == Outcome.FAILED:
        parts.log.line(alert_line(ALERT_STAGE_FAILED, detail))
    else:
        parts.log.line(warn_line(ALERT_STAGE_FAILED, detail))
    return finished(failure)


def _reply_of[
    P: DaemonPorts, F: FetchFailed
](
    parts: RepositoryParts[P], service: ServiceName, error: FillError, slot: FailureSlot, fetch_failed: F
) -> Reply:
    """The order's reply to the way `stage_filled` failed."""
    if error.kind == FillError.UNPACK:
        return Reply.refused(unpack_refusal(error.unpack), String(error.unpack))
    var failure = slot.take()
    if not failure:
        return Reply.refused(Refusal.RELEASE_UNREADABLE, String(error.caller))
    var cause = failure.take()
    if cause.kind == StageFailure.INSTALLER:
        return stage_failed(parts, service, cause.failure.value())
    if cause.kind == StageFailure.CHANGED:
        return Reply.finished(
            Verdict.failed(Phase.BEFORE_COMMIT, HookClass.RELEASE), Optional[String](String(REASON_TARGET_CHANGED)), False
        )
    if cause.kind == StageFailure.TARGET:
        return Reply.refused(Refusal.RELEASE_UNREADABLE, String(cause.target.value()))
    return fetch_failed.reply(cause.fetch.value())


def fill_sealed[
    P: DaemonPorts, W: StageFill, F: FetchFailed
](
    parts: RepositoryParts[P],
    service: ServiceName,
    version: Version,
    digest: Sha256Hex,
    entry: Target,
    var work: W,
    fetch_failed: F,
) raises Reply -> Staged:
    """The sealed version directory of `entry` for `service` at `version`, whose package has `digest`: the one on the host when
    it is sealed for the same entry (another entry is `target_changed`), or one staged by `work` into an empty staging directory,
    the entry written beside it as `target.json`, sealed and published. The error is the order's reply."""
    var slot = FailureSlot()
    var fill_order = FillOrder(service.copy(), version.copy(), digest.copy())
    var packages: HostFs
    try:
        packages = HostFs.open(parts.ports.packages_dir, parts.ports.owner)
    except e:
        raise Reply.refused(Refusal.PACKAGE_IO_ERROR, String(e))
    var dir: String
    try:
        var filled = stage_filled(
            fill_order,
            packages^,
            TargetSame(service.copy(), version.copy(), entry.copy(), slot.copy()),
            TargetFill[W](work^, entry.copy(), slot.copy()),
        )
        dir = filled.dir.copy()
    except e:
        raise _reply_of(parts, service, e, slot, fetch_failed)
    try:
        return Staged.seal(dir)
    except e:
        raise Reply.refused(Refusal.RELEASE_UNREADABLE, String(e))


def pin_digest(pin: String) raises Reply -> Sha256Hex:
    """The order's pin as the SHA-256 the seal records; a pin that is none is `order_invalid`."""
    var digest = Sha256Hex.parse(pin)
    if not digest:
        raise Reply.refused(Refusal.ORDER_INVALID, "the entry's digest is no SHA-256")
    return digest.take()


struct PkgFill[P: DaemonPorts](StageFill, Copyable, Movable):
    """The fill of the staging directory of a `macos-pkg` entry: the package fetched by its pin, then the installer's `stage` of
    it into the directory."""

    var parts: RepositoryParts[Self.P]
    var service: ServiceName
    var entry: Target
    var order: PkgOrder

    def __init__(
        out self, var parts: RepositoryParts[Self.P], var service: ServiceName, var entry: Target, var order: PkgOrder
    ):
        self.parts = parts^
        self.service = service^
        self.entry = entry^
        self.order = order^

    def fill(self, stage: String) raises StageFailure:
        var pinned: Pinned
        try:
            pinned = self.parts.packages.pinned(self.service, self.entry)
        except e:
            raise StageFailure.of_fetch(e^)
        var ports: MacosPkgPorts
        try:
            ports = pkg_ports(self.parts)
        except failure:
            raise StageFailure.installer(failure^)
        try:
            pkg_installer(self.parts, ports).stage(self.order, pinned.path(), stage)
        except failure:
            raise StageFailure.installer(Failure.from_pkg(failure))


def _stage_pkg[
    P: DaemonPorts, F: FetchFailed
](
    parts: RepositoryParts[P], service: ServiceName, version: Version, entry: Target, fetch_failed: F
) raises Reply -> Staged:
    """The sealed version directory of a `macos-pkg` entry: the order made first (a host with no ports, or an entry the order
    refuses, is the stage's failure), then the package fetched by its pin and staged by the installer."""
    var pair: Tuple[PkgOrder, Sha256Hex]
    try:
        _ = pkg_ports(parts)
        pair = pkg_order(service, version, entry)
    except failure:
        raise stage_failed(parts, service, failure)
    return fill_sealed(
        parts,
        service,
        version,
        pair[1],
        entry,
        PkgFill[P](parts.copy(), service.copy(), entry.copy(), pair[0].copy()),
        fetch_failed,
    )


def stage_with[
    P: DaemonPorts, F: FetchFailed
](
    parts: RepositoryParts[P],
    native: Native,
    service: ServiceName,
    version: Version,
    entry: Target,
    fetch_failed: F,
) raises Reply -> Staged:
    """`stage`, with `fetch_failed` the reply to a refusal of the package store (a force keeps its class)."""
    if native.kind == Native.MACOS_PKG:
        return _stage_pkg(parts, service, version, entry, fetch_failed)
    var order: Order
    try:
        order = order_of(parts, service, version, entry)
    except failure:
        raise stage_failed(parts, service, failure)
    var digest = pin_digest(order.pin)
    return fill_sealed(
        parts,
        service,
        version,
        digest,
        entry,
        InstallerFill[P](parts.copy(), service.copy(), order^),
        fetch_failed,
    )


def stage[
    P: DaemonPorts
](parts: RepositoryParts[P], native: Native, service: ServiceName, version: Version, entry: Target) raises Reply -> Staged:
    """The sealed version directory of `entry` for `service` at `version`, staged by its native installer `native` when it is
    not on the host. The error is the order's reply; a refusal of the package store (the fetch of a `.pkg`) is refused with its
    token."""
    return stage_with(parts, native, service, version, entry, StageFetchFailed())
