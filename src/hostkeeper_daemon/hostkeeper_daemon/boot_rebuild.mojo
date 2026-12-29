# =============================================================================
# boot_rebuild.mojo -- the start pass's rebuild of an update from its step record, and the outcomes it ends with.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/boot.rs, lines 287-466: the order of the update a step record holds unfinished, rebuilt
# from the record, its params file and the sealed version directory `packages/<service>/<version>`, with the service's lock it
# runs under (`rebuild`); the outcome of a run of the step runner (`ran`), of a force the start ran again (`forced`) and of a record
# that cannot be written (`journal`); and why an update cannot be rebuilt (`NotRebuilt`): a release that is not the one the record
# verified halts the update, one that cannot be read now holds it.
#
# `current_version` and `boot_params` (Rust lines 486-525) are the leaf `boot_params`.
#
# Deviations from the Rust:
#   * `Result<X, NotRebuilt>` is `raises NotRebuilt -> X`; the Rust enum `NotRebuilt` is a struct with a `kind` and the text.
#   * `Params::read` (a params file read back) has no counterpart in komira's `Params`, so `_read_params` reads the file with the
#     TOML parser and makes the checks `Params::parse` makes, in its order, with its texts: the keys are scalars, the ceiling and the
#     drain deadline whole numbers that are not negative, `updater.after_force` a boolean, the reserved text keys text, then
#     `Params.validate`. The text of a syntax error is the TOML parser's own.
#   * `ran` takes the `WatchEnd` (the Rust `Result<Finished, RunError>`), the type a watcher's thread ends with.
#   * `previous_release()` and `previous_version()` of the Rust `Params` are `Params.get(...)` of the reserved key, as text.
# =============================================================================

from hostkeeper_config.debug_text import debug_str
from hostkeeper_config.manifest import Expected, Hook, Manifest
from hostkeeper_config.names import ServiceName, Version
from hostkeeper_config.platform import Platform
from hostkeeper_hook import (
    AFTER_FORCE_KEY,
    ARTIFACT_DIGEST_KEY,
    DRAIN_DEADLINE_KEY,
    PREVIOUS_RELEASE_KEY,
    PREVIOUS_VERSION_KEY,
    PROMOTION_CEILING_KEY,
    RUN_ID_KEY,
    SERVICE_KEY,
    STAGED_RELEASE_KEY,
    TARGET_VERSION_KEY,
    Params,
    Scalar,
    VerdictKind,
)
from hostkeeper_steps._sys import join, read_text
from hostkeeper_steps.artifact import ArtifactError, Staged
from hostkeeper_steps.order import Bounds, PreviousHook, RunError, UpdateOrder
from hostkeeper_steps.record import Finished, Record

from toml import TomlError, TomlKind, TomlValue, parse_toml

from hostkeeper_daemon.alerts import ALERT_JOURNAL, ALERT_UNSTOPPABLE
from hostkeeper_daemon.boot_types import Outcome
from hostkeeper_daemon.ctx import Ctx
from hostkeeper_daemon.locks import Package
from hostkeeper_daemon.order_types import HookedVerb, PackageDigest
from hostkeeper_daemon.ports import DaemonPorts
from hostkeeper_daemon.refusal import Refusal
from hostkeeper_daemon.reply import Reply
from hostkeeper_daemon.selfupdate_consts import builtin_steps
from hostkeeper_daemon.target_manifest import manifest as manifest_of
from hostkeeper_daemon.target_manifest import previous_hook
from hostkeeper_daemon.verbs_update import interrupted
from hostkeeper_daemon.watchers import WatchEnd


struct NotRebuilt(Copyable, Movable, Writable):
    """Why an update could not be rebuilt from its record."""

    comptime CHANGED: Int = 0
    """The release is not the one the record verified: the update halts."""
    comptime UNRESUMABLE: Int = 1
    """Something it needs cannot be read now: the update is held."""

    var kind: Int
    """Which."""
    var text: String
    """What is wrong."""

    def __init__(out self, kind: Int, text: String):
        self.kind = kind
        self.text = text.copy()

    @staticmethod
    def changed(text: String) -> Self:
        """The release changed."""
        return Self(Self.CHANGED, text)

    @staticmethod
    def unresumable(text: String) -> Self:
        """Something cannot be read."""
        return Self(Self.UNRESUMABLE, text)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.text)


struct Rebuilt(Copyable, Movable):
    """The order of a rebuilt update, and the package its service's lock is taken for."""

    var order: UpdateOrder
    var package: Package

    def __init__(out self, var order: UpdateOrder, var package: Package):
        self.order = order^
        self.package = package^


def sealed_error(error: ArtifactError) -> NotRebuilt:
    """A release that cannot be read now is held; one that is not what was verified halts."""
    if error.kind == ArtifactError.IO:
        return NotRebuilt.unresumable(String(error))
    return NotRebuilt.changed(String(error))


def journal[P: DaemonPorts](ctx: Ctx[P], service: ServiceName, error: String) -> Outcome:
    """The record of `service` cannot be written: an alert, and the outcome that runs no hook."""
    ctx.alert(String(ALERT_JOURNAL), "service=" + service.as_str() + ": " + error)
    return Outcome.journal_unavailable(error)


def forced(service: ServiceName, reply: Reply) -> Outcome:
    """The outcome of a force the start pass ran again: its verdict, or why it did not reach one."""
    if reply.kind == Reply.FINISHED:
        return Outcome.finished_with(Finished(reply.verdict.copy(), reply.reason.copy()))
    var refusal = Refusal.BUSY
    var asked = reply.refusal()
    if asked:
        refusal = asked.value()
    return Outcome.interrupted(
        refusal, "service=" + service.as_str() + ": the force reached no verdict: " + String(reply)
    )


def bounds_of(hook: Hook) -> Bounds:
    """The bounds of a manifest's `[hook]`, as an order of it has them."""
    ref timeouts = hook.timeout_secs
    var prepare: UInt64 = 0
    if timeouts.prepare:
        # `prepare = 0`: the runner bounds it by its ceiling (`PREPARE_CEILING_SECS`).
        prepare = timeouts.prepare.value()
    var ceiling = UInt64.MAX
    if hook.promotion_ceiling_secs:
        # No ceiling otherwise: the watcher runs until `verify` passes without the flag, or fails.
        ceiling = hook.promotion_ceiling_secs.value()
    return Bounds(
        prepare,
        timeouts.cutover,
        timeouts.verify,
        timeouts.rollback,
        timeouts.cleanup,
        hook.verify_deadline_secs,
        ceiling,
        hook.cleanup_retries,
        hook.rollback_defer_secs(),
    )


def _same_digest(a: Optional[String], b: Optional[String]) -> Bool:
    """Whether two optional digests are both none or both the same."""
    if Bool(a) != Bool(b):
        return False
    return not Bool(a) or a.value() == b.value()


def _scalar(value: TomlValue) raises TomlError -> Optional[Scalar]:
    """`value` as a params scalar, none when it is not a boolean, an integer, a float or a string."""
    var kind = value.kind()
    if kind == TomlKind.BOOLEAN:
        return Optional[Scalar](Scalar.boolean(value.as_bool()))
    if kind == TomlKind.INTEGER:
        return Optional[Scalar](Scalar.integer(value.as_int()))
    if kind == TomlKind.FLOAT:
        return Optional[Scalar](Scalar.float(value.as_float()))
    if kind == TomlKind.STRING:
        return Optional[Scalar](Scalar.text(value.as_string()))
    return Optional[Scalar]()


def _whole(params: Params, key: String) -> Bool:
    """Whether the value under `key` is a whole number that is not negative (`Params::get_u64`)."""
    var value = params.get(key)
    if not value:
        return False
    var number = value.value().as_integer()
    return Bool(number) and number.value() >= 0


def _read_params(path: String) raises String -> Params:
    """The params file at `path` as the updater wrote it, read back (`Params::read`)."""
    var text: String
    try:
        text = read_text(path)
    except error:
        raise String("cannot read the params file: " + String(error))
    var keys = List[String]()
    var scalars = List[Optional[Scalar]]()
    try:
        var table = parse_toml(text.as_bytes())
        keys = table.keys()
        # Rust's table is a `BTreeMap`: the first fault is the first in byte order.
        for i in range(1, len(keys)):
            var at = i
            while at > 0 and keys[at] < keys[at - 1]:
                var held = keys[at].copy()
                keys[at] = keys[at - 1].copy()
                keys[at - 1] = held^
                at -= 1
        for i in range(len(keys)):
            scalars.append(_scalar(table.get(keys[i])))
    except bad:
        raise String("the params file is not a TOML table: " + String(bad.message))
    var params = Params()
    for i in range(len(keys)):
        if not scalars[i]:
            raise String("params key " + debug_str(keys[i]) + " is not a scalar (a dotted key must be quoted)")
        params.insert(keys[i], scalars[i].value())
    if params.get(PROMOTION_CEILING_KEY) and not _whole(params, String(PROMOTION_CEILING_KEY)):
        raise String(PROMOTION_CEILING_KEY) + " must be a whole number of seconds, not negative"
    if params.get(DRAIN_DEADLINE_KEY) and not _whole(params, String(DRAIN_DEADLINE_KEY)):
        raise String(DRAIN_DEADLINE_KEY) + " must be a whole number of seconds since the Unix epoch, not negative"
    var after_force = params.get(AFTER_FORCE_KEY)
    if after_force and not after_force.value().as_bool():
        raise String(AFTER_FORCE_KEY) + " must be a boolean"
    var text_keys: List[String] = [
        String(ARTIFACT_DIGEST_KEY),
        String(STAGED_RELEASE_KEY),
        String(PREVIOUS_RELEASE_KEY),
        String(TARGET_VERSION_KEY),
        String(PREVIOUS_VERSION_KEY),
        String(SERVICE_KEY),
        String(RUN_ID_KEY),
    ]
    for i in range(len(text_keys)):
        var value = params.get(text_keys[i])
        if value and not value.value().as_text():
            raise String("reserved key " + debug_str(text_keys[i]) + " must be text")
    try:
        params.validate()
    except invalid:
        raise String(invalid)
    return params^


def _text_of(params: Params, key: String) -> Optional[String]:
    """The text under the reserved `key`, none when it is absent."""
    var value = params.get(key)
    if value:
        return value.value().as_text()
    return Optional[String]()


def rebuild[P: DaemonPorts](ctx: Ctx[P], service: ServiceName, rec: Record) raises NotRebuilt -> Rebuilt:
    """The order of the update `rec` holds, rebuilt from the record, its params file and the sealed version directory
    `packages/<service>/<version>`, with the service's lock it runs under. The staged release and the one it replaces must still
    have the digests the record verified."""
    var version: Version
    try:
        version = Version.parse(rec.target_version)
    except bad:
        raise NotRebuilt.unresumable(String(bad))
    var digest = PackageDigest.new(rec.tarball_digest)
    if not digest:
        raise NotRebuilt.unresumable("the step record's package digest is not 64 lower-case hex digits")
    var dir = join(join(ctx.dirs.packages, service.as_str()), version.as_str())
    var staged: Staged
    try:
        staged = Staged.seal(dir)
    except bad:
        raise sealed_error(bad)
    var params: Params
    try:
        params = _read_params(rec.params)
    except why:
        raise NotRebuilt.unresumable(why)
    var previous_dir = _text_of(params, String(PREVIOUS_RELEASE_KEY))
    var previous_version = _text_of(params, String(PREVIOUS_VERSION_KEY))
    var previous = Optional[Staged]()
    var previous_found = Optional[String]()
    if previous_dir:
        try:
            var sealed = Staged.seal(previous_dir.value())
            previous_found = Optional[String](sealed.digest())
            previous = Optional[Staged](sealed^)
        except bad:
            raise sealed_error(bad)
    if staged.digest() != rec.artifact_digest or not _same_digest(previous_found, rec.previous_digest):
        raise NotRebuilt.changed(
            "the release of "
            + service.as_str()
            + " "
            + version.as_str()
            + " on the host is not the one its step record verified"
        )
    var expected = Expected(service.copy(), version.copy(), Platform.current())
    var manifest: Manifest
    try:
        manifest = manifest_of(dir, expected, ctx.own_version)
    except bad:
        raise NotRebuilt.unresumable(String(bad))
    var command = manifest.hook.command.copy()
    var binary = String()
    var args = List[String]()
    if len(command) > 0:
        binary = command[0].copy()
        for i in range(1, len(command)):
            args.append(command[i].copy())
    var replaced = Optional[PreviousHook]()
    if previous_dir and previous_version:
        try:
            var earlier = Version.parse(previous_version.value())
            replaced = previous_hook(previous_dir.value(), service, earlier, ctx.own_version)
        except:
            pass
    var order = UpdateOrder(
        service.as_str(),
        version.as_str(),
        previous_version^,
        rec.tarball_digest,
        staged^,
        previous^,
        binary,
        args,
        replaced^,
        bounds_of(manifest.hook),
        # Written to the params file when the update began; a resumed update does not write it.
        Params(),
        Optional[UInt32](),
        rec.order_try,
        # As the update made it: a version whose manifest names no command runs the built-in steps.
        builtin_steps(service, manifest.min_hostkeeper) or len(command) == 0,
    )
    return Rebuilt(order^, Package(HookedVerb.UPDATE, version^, digest.take()))


def ran[P: DaemonPorts](ctx: Ctx[P], service: ServiceName, end: WatchEnd) -> Outcome:
    """The outcome of a run of the step runner."""
    if end.is_ok():
        ref finished = end.finished.value()
        # The update reached the post-success watcher, which is left to its own thread.
        if finished.verdict.kind == VerdictKind.SUCCEEDED and finished.verdict.promotion_pending:
            return Outcome.watching()
        return Outcome.finished_with(finished.copy())
    ref error = end.error.value()
    if error.kind == RunError.RECORD:
        return journal(ctx, service, String(error.record))
    var detail = "service=" + service.as_str() + ": " + String(error)
    var refusal = Refusal.STORE_FAILED
    var asked = interrupted(error).refusal()
    if asked:
        refusal = asked.value()
    if refusal == Refusal.UNSTOPPED:
        ctx.alert(String(ALERT_UNSTOPPABLE), detail)
    return Outcome.interrupted(refusal, detail)
