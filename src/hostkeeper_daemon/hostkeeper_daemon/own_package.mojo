# =============================================================================
# own_package.mojo -- hostkeeper's own native package: the activate after the new binary confirmed itself, and the adoption.
# =============================================================================
#
# The port of the functions of crates/hostkeeper-daemon/src/own_package.rs (lines 82-250) that read the daemon's context:
# `deferred_at`, `needs_activate`, `activate_pending` (with its private `activate`, `unreadable`, `native` and `of_failure`) and
# `adopt` (docs/design/packages-native.md, section 10.4). The pure rules (`deferred`, `at_version`, `has_version`, `OwnActivate`,
# the reasons and the alert) are `own_package_rules`, the leaf below `ctx`; this module sits above `ctx` and `selfupdate`
# imports it (its `_activated` calls `activate_pending`).
#
# The new binary, once it confirmed itself, finds the version it runs not yet `current` in the packages directory
# (`needs_activate`): its confirmation leaves the `activate` pending in the step record, and `activate_pending` does it: the
# installer's `activate` (`apt-get install hostkeeper=<V>`, the hold, the `run` units' enablement links, `daemon-reload`, the
# record) and `current`. The adoption (`adopt`) records, at start, the package a host set up from the `.deb` holds.
#
# Deviations from the Rust:
#   * The `String` errors of `deferred_at` and `adopt` are `OwnPackageError` (one `text` field); `needs_activate`'s
#     `io::Error::other(text)` is `IoError.other(text)`.
#   * `Apt` (the `&dyn Backend` of `adopt`) is `Backend(Backend.APT)`; the `accept` closure is `AtVersion` (a `Accept`).
#   * The two `Class` types are kept apart by an alias: the installer's `InstallClass` is mapped to the hook's `Class`.
#   * `Path::is_dir` is `stat_follow` and a directory kind; any error reads as "not a directory".
#   * `adopt` is `adopt_service` of the name `SELF_SERVICE`: the name is an argument so that the refusal of a name that is not a
#     service name (which the one constant never meets) is run by a test.
# =============================================================================

from libc.path_calls import FileKind

from hostkeeper_config.names import ServiceName, Version
from hostkeeper_hook import Class
from hostkeeper_install.repository_backend import Backend
from hostkeeper_install.repository_outcome import Class as InstallClass, DRIFT_REPAIRED, Failure, Outcome, Reason
from hostkeeper_placed.store import PlacedRecord
from hostkeeper_proto.release import Target
from hostkeeper_release.installer import Installer
from hostkeeper_steps._sys import IoError, join
from hostkeeper_steps.record import Activated, Loaded

from hostkeeper_daemon._sys import stat_follow
from hostkeeper_daemon.ctx import Ctx
from hostkeeper_daemon.installed import CURRENT, linked_version
from hostkeeper_daemon.order_types import SELF_SERVICE
from hostkeeper_daemon.own_package_rules import (
    ALERT_OWN_PACKAGE,
    DEFER_SECS,
    OWN_PACKAGE,
    REASON_RELEASE_UNREADABLE,
    AtVersion,
    OwnActivate,
    deferred,
    has_version,
)
from hostkeeper_daemon.ports import DaemonPorts
from hostkeeper_daemon.repository_verdict import native_of_entry
from hostkeeper_daemon.target import read as read_target


struct OwnPackageError(Copyable, Movable, Writable):
    """The `String` error of `deferred_at` and `adopt`: what went wrong, in words."""

    var text: String
    """What went wrong."""

    def __init__(out self, text: String):
        self.text = text.copy()

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.text)


def deferred_at[P: DaemonPorts](ctx: Ctx[P], dir: String) raises OwnPackageError -> Bool:
    """`deferred` for the version directory `dir` of hostkeeper on the host of `ctx`: whether its `target.json` reads and
    names a staged entry, or `placed.json` names an installer of hostkeeper."""
    var staged = False
    try:
        staged = Bool(read_target(dir))
    except e:
        raise OwnPackageError(String(e))
    var record: PlacedRecord
    try:
        record = ctx.placer().store().load()
    except e:
        raise OwnPackageError(String(e))
    return deferred(staged, record)


def _is_dir(path: String) -> Bool:
    """Whether `path` is a directory, a link followed (`Path::is_dir`)."""
    try:
        var meta = stat_follow(path)
        return Bool(meta) and meta.value().kind == FileKind.DIRECTORY
    except:
        return False


def needs_activate[P: DaemonPorts](ctx: Ctx[P], running: String) raises IoError -> Bool:
    """Whether the binary of version `running`, confirming itself, has its own package still to activate: its version is staged
    in the packages directory, its switch was left to it (`deferred_at`), and `current` there does not name it yet."""
    var dir = join(join(ctx.dirs.packages, SELF_SERVICE), running)
    if not _is_dir(dir):
        return False
    var left: Bool
    try:
        left = deferred_at(ctx, dir)
    except e:
        raise IoError.other(String(e))
    var current: Optional[String]
    try:
        current = ctx.placer().current(SELF_SERVICE)
    except e:
        raise IoError.other(String(e))
    var names_it = Bool(current) and current.value() == running
    return left and not names_it


def _unreadable() -> OwnActivate:
    """The end of an `activate` whose version cannot be read."""
    return OwnActivate.ended(Activated.failed(Class.RELEASE, String(REASON_RELEASE_UNREADABLE)))


def _native[
    P: DaemonPorts
](ctx: Ctx[P], service: ServiceName, version: Version, dir: String, entry: Target) -> OwnActivate:
    """The `activate` of a native version: the installer's."""
    var repository = ctx.repository()
    _ = repository.take_repaired(service)
    try:
        repository.activate_installed(service, version, dir, entry)
    except failure:
        return _of_failure(failure)
    var reason = Optional[String]()
    if repository.take_repaired(service):
        reason = Optional[String](String(DRIFT_REPAIRED))
    return OwnActivate.ended(Activated.succeeded(reason^))


def _of_failure(failure: Failure) -> OwnActivate:
    """What a failed `activate` of hostkeeper's own package is: a failure of the host's files, and one the installer defers, are
    tried again; any other ends the update `Failed`."""
    var reason = failure.reason()
    if reason == Reason.IO_ERROR or reason.outcome() == Outcome.DEFERRED:
        return OwnActivate.deferred(reason.token(), failure.detail())
    var class_ = Class.RELEASE
    if reason.class_of() == InstallClass.ENVIRONMENT:
        class_ = Class.ENVIRONMENT
    return OwnActivate.ended(Activated.failed(class_, reason.token()))


def _activate[P: DaemonPorts](ctx: Ctx[P], service: ServiceName, version: String) -> OwnActivate:
    """One try of the `activate` of `version` of hostkeeper's own package. A version that cannot be read as one, whose
    `target.json` or manifest does not read, or staged for an installer this daemon has no steps of, will not read on any try: it
    ends the update `Failed`, of class release, `REASON_RELEASE_UNREADABLE`, and orders of hostkeeper run again."""
    var parsed: Version
    try:
        parsed = Version.parse(version)
    except:
        return _unreadable()
    var dir = join(join(ctx.dirs.packages, service.as_str()), parsed.as_str())
    try:
        var entry = read_target(dir)
        if Bool(entry) and Bool(native_of_entry(entry.value())):
            return _native(ctx, service, parsed, dir, entry.value())
    except:
        pass
    return _unreadable()


def _alert[P: DaemonPorts](ctx: Ctx[P], service: ServiceName, detail: String):
    """An alert of the own package, naming the service."""
    ctx.alert(String(ALERT_OWN_PACKAGE), "service=" + service.as_str() + ": " + detail)


def activate_pending[P: DaemonPorts](ctx: Ctx[P], service: ServiceName) -> Optional[OwnActivate]:
    """The `activate` of hostkeeper's own package (`service`) the step record waits for, done and recorded; none when the record
    waits for none (or cannot be read: the order path and the start say why). A failed `activate` writes the installer's record
    whole again (`unpend`) so that the heartbeat reports the drift; every end that could not be recorded is an alert."""
    var store = ctx.store(service)
    var loaded: Loaded
    try:
        loaded = store.load()
    except:
        return Optional[OwnActivate]()
    if loaded.kind != Loaded.CURRENT:
        return Optional[OwnActivate]()
    var rec = loaded.record.take()
    if not rec.progress.activate:
        return Optional[OwnActivate]()
    var pending = rec.progress.activate.take()
    var ended = _activate(ctx, service, pending.version)
    if ended.kind == OwnActivate.ENDED:
        var activated = ended.activated.copy()
        if activated.kind == Activated.FAILED:
            try:
                _ = ctx.repository().unpend(service)
            except error:
                _alert(ctx, service, "the record of the failed activate: " + String(error))
        try:
            _ = store.settle_activate(activated)
        except error:
            _alert(ctx, service, "the end of the activate was not recorded: " + String(error))
        if activated.kind == Activated.FAILED:
            var why = String()
            if activated.reason:
                why = activated.reason.value()
            _alert(ctx, service, "the activate of " + pending.version + " failed: " + why)
    else:
        _alert(
            ctx,
            service,
            "the activate of "
            + pending.version
            + " is tried again in "
            + String(DEFER_SECS)
            + "s: "
            + ended.reason
            + ": "
            + ended.detail,
        )
    return Optional[OwnActivate](ended^)


def adopt[P: DaemonPorts](ctx: Ctx[P]) raises OwnPackageError -> Optional[String]:
    """The adoption of hostkeeper's own package at the start: the version adopted, none when there is nothing to adopt (the host
    does not announce `apt`, hostkeeper's installer is recorded, a version of hostkeeper is in the packages directory, or the package
    is not installed whole at the version that runs)."""
    return adopt_service(ctx, String(SELF_SERVICE))


def adopt_service[P: DaemonPorts](ctx: Ctx[P], name: String) raises OwnPackageError -> Optional[String]:
    """`adopt` for the service `name`, which is hostkeeper's own (`SELF_SERVICE`) at every call of the daemon: the name is an
    argument so that a name that is not a service name, which `adopt` cannot meet, is refused as an error."""
    var announces_apt = False
    var announced = ctx.installers()
    for i in range(len(announced)):
        if announced[i] == Installer.APT:
            announces_apt = True
    if not announces_apt:
        return Optional[String]()
    var record: PlacedRecord
    try:
        record = ctx.placer().store().load()
    except e:
        raise OwnPackageError(String(e))
    if record.installer_of(name):
        return Optional[String]()
    var service: ServiceName
    try:
        service = ServiceName.parse(name)
    except e:
        raise OwnPackageError(String(e))
    var packaged = join(ctx.dirs.packages, name)
    var held: Bool
    try:
        held = has_version(packaged)
    except e:
        raise OwnPackageError(String(e))
    if held or Bool(linked_version(ctx.dirs.packages, service, CURRENT)):
        return Optional[String]()
    var own = String(ctx.own_version)
    try:
        return ctx.repository().adopt(Backend(Backend.APT), service, OWN_PACKAGE, AtVersion(own))
    except failure:
        raise OwnPackageError(String(failure))
