# =============================================================================
# verbs_prepare.mojo -- the checks of a hooked order that follow the try rules, and the runner's order built from its package.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/verbs/update.rs lines 249-540: `Prepared`, `prepare`, `same_installer`,
# `declared_params`, `previous`, `sealed` and `update_order`. In order: where the service is in its life, an `update` below the
# running version, the order's entry (which it must carry), the version staged by the entry's installer, its manifest read from
# its `target.json`, the package the order adopts (an `install` of a package the host's package manager already has), the
# release it replaces, and the params. Writes nothing the order does not stage.
#
# Deviations from the Rust:
#   * `Result<X, Reply>` is `raises Reply -> X`.
#   * `update_order` is `build_update_order` (`testing_orders.update_order` is another function).
#   * `previous` is a `PreviousRelease` (the Rust tuple `(Version, Staged)`), and the adopted package of `Prepared` a
#     `PlannedAdoption`: the `Native` the entry names (Rust holds its `&'static dyn Backend`) and the `Adoption`.
#   * `declared_params` takes the manifest's `[params]` as komira's `TomlValue` table and builds the `Params` by walking it
#     (komira's `Params` has no `parse_declared`). It makes the same refusals in the same order as `Params::parse_declared`: a
#     value that is not a scalar, a reserved key that is not what it must be, what `Params.validate` refuses, then any key of the
#     `updater.` namespace; each text is the Rust `ParamsError` Display.
#   * `selfupdate::builtin_steps` is `selfupdate_consts.builtin_steps` (a leaf: `selfupdate` imports this module).
# =============================================================================

from toml import TomlKind, TomlValue

from hostkeeper_config import (
    Expected,
    HostkeeperVersion,
    Manifest,
    Platform,
    ServiceName,
    Version,
    debug_str,
)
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
    Class,
    Params,
    Phase,
    Scalar,
    ScalarKind,
    Verdict,
)
from hostkeeper_proto.release import Target
from hostkeeper_steps._sys import join
from hostkeeper_steps.artifact import Staged
from hostkeeper_steps.order import Bounds, PreviousHook, UpdateOrder
from hostkeeper_steps.record import Record

from hostkeeper_daemon.checks import OrderKey, finished_of, installed_rule, not_below_running, same_package
from hostkeeper_daemon.ctx import Ctx
from hostkeeper_daemon.entry import check as check_entry
from hostkeeper_daemon.installed import CURRENT, PREVIOUS, linked_version, tombstoned
from hostkeeper_daemon.order_types import SELF_SERVICE, Hooked, HookedVerb
from hostkeeper_daemon.ports import DaemonPorts
from hostkeeper_daemon.refusal import Refusal
from hostkeeper_daemon.reply import Reply
from hostkeeper_daemon.repository_adopt import Adoption
from hostkeeper_daemon.repository_verdict import Native, native_of_entry
from hostkeeper_daemon.selfupdate_consts import builtin_steps
from hostkeeper_daemon.target import TARGET_FILE, read as read_target
from hostkeeper_daemon.target_manifest import manifest as read_manifest, previous_hook as read_previous_hook

comptime REASON_INSTALLER_CHANGED = "installer_changed"
"""The reason of an order whose installer is not the one the service runs."""

comptime _RESERVED_PREFIX = "updater."
"""The namespace of the keys only the updater writes."""


struct PlannedAdoption(Copyable, Movable):
    """The installed package an `install` order adopts: the installer that holds it and the adoption (the Rust tuple
    `(&dyn Backend, Adoption)`)."""

    var native: Native
    var adoption: Adoption

    def __init__(out self, var native: Native, var adoption: Adoption):
        self.native = native^
        self.adoption = adoption^


struct PreviousRelease(Copyable, Movable):
    """The release an order replaces: its version and its sealed version directory (the Rust tuple `(Version, Staged)`)."""

    var version: Version
    var staged: Staged

    def __init__(out self, var version: Version, var staged: Staged):
        self.version = version^
        self.staged = staged^


struct Prepared(Copyable, Movable):
    """An order checked and ready for the step runner: its package's version directory and the runner's order."""

    var dir: Staged
    """The version directory of the package, staged and sealed."""
    var entry: Target
    """The entry the version directory was staged for, as its `target.json` holds it."""
    var update: UpdateOrder
    """The runner's order."""
    var adoption: Optional[PlannedAdoption]
    """The installed package the order adopts: an `install` of a package the host's package manager already has, handled as an
    update from it."""

    def __init__(
        out self, var dir: Staged, var entry: Target, var update: UpdateOrder, var adoption: Optional[PlannedAdoption]
    ):
        self.dir = dir^
        self.entry = entry^
        self.update = update^
        self.adoption = adoption^


def prepare[
    P: DaemonPorts
](ctx: Ctx[P], verb: HookedVerb, order: Hooked, last: Optional[Record]) raises Reply -> Prepared:
    """The checks of `order` that follow the try rules, in order, and the runner's order built from its package: where the
    service is in its life, an `update` below the running version, the package, its manifest, the release it replaces, the
    params. Stages the package, and writes nothing else."""
    var service = order.service.copy()
    var key = OrderKey(verb, order.version.copy(), order.digest.copy(), order.order_try)
    var running = linked_version(ctx.dirs.packages, service, CURRENT)
    # An order the record holds unfinished for this package is resumed, whatever `current` says.
    var resuming = False
    if last:
        resuming = not finished_of(last.value()) and same_package(last.value(), key)
    var gone: Bool
    try:
        gone = tombstoned(ctx.placer(), service)
    except e:
        raise Reply.refused(Refusal.of_placed(e), String(e))
    try:
        installed_rule(verb, Bool(running), resuming, gone)
    except refusal:
        var had = String("none")
        if running:
            had = running.value().as_str()
        var detail = verb.name() + " of " + service.as_str() + ": its installed release is " + had
        if gone:
            detail += ", and it is being uninstalled"
        raise Reply.refused(refusal, detail)
    try:
        not_below_running(verb, order.version, running)
    except refusal:
        raise Reply.refused(refusal, order.version.as_str() + " is below " + running.value().as_str())
    if not order.entry:
        raise Reply.refused(
            Refusal.ORDER_INVALID,
            verb.name() + " of " + service.as_str() + " carries no entry to stage the version from",
        )
    ref entry = order.entry.value()
    check_entry(ctx.own_version, ctx.installers(), service, order.digest, entry)
    var native = native_or_refuse(native_of_entry(entry), entry)
    same_installer(ctx, service, running, entry)
    var dir = ctx.repository().stage(native, service, order.version, entry)
    var expected = Expected(service.copy(), order.version.copy(), Platform.current())
    var manifest: Manifest
    try:
        manifest = read_manifest(dir.dir(), expected, ctx.own_version)
    except e:
        raise Reply.refused(Refusal.of_manifest(e), String(e))
    var adoption = Optional[PlannedAdoption]()
    if verb == HookedVerb.INSTALL and not running and not resuming and service.as_str() != SELF_SERVICE:
        if native.kind == Native.REPOSITORY:
            var adoptable = ctx.repository().adoptable(native.backend, service, order.version, entry, dir)
            if adoptable:
                adoption = Optional[PlannedAdoption](PlannedAdoption(native.copy(), adoptable.take()))
    var replaced = Optional[PreviousRelease]()
    if verb == HookedVerb.INSTALL:
        # An adopted package is what the order replaces; an install resumed after it was adopted replaces it still (its step
        # record names the release it replaces).
        if adoption:
            ref adopted = adoption.value().adoption
            replaced = Optional[PreviousRelease](PreviousRelease(adopted.version.copy(), adopted.staged.copy()))
        elif resuming and last and last.value().previous_digest:
            replaced = previous(ctx, service, order.version, running)
    else:
        replaced = previous(ctx, service, order.version, running)
    var declared = declared_params(manifest.params)
    var update = build_update_order(order, dir, manifest, replaced^, declared^, ctx.own_version)
    return Prepared(dir^, entry.copy(), update^, adoption^)


def native_or_refuse(var found: Optional[Native], entry: Target) raises Reply -> Native:
    """The native installer `found` for `entry`; none is `order_invalid`, the entry's installer having no steps in this daemon."""
    if not found:
        raise Reply.refused(
            Refusal.ORDER_INVALID,
            "the installer " + debug_str(entry.installer) + " of the entry has no steps in this daemon",
        )
    return found.take()


def same_installer[
    P: DaemonPorts
](ctx: Ctx[P], service: ServiceName, running: Optional[Version], entry: Target) raises Reply:
    """The installer of the release `running` of `service`, as its sealed `target.json` names it, against the order's (`entry`'s):
    a service keeps the installer it was installed with until it is uninstalled (packages.md section 5.1), so another is
    `Failed`, `release`, `installer_changed`, with nothing fetched. A version whose `target.json` does not read, or that holds
    none (a version this daemon did not stage), is `release_unreadable`. A service with no release running has no installer to
    keep."""
    if not running:
        return
    var dir = join(join(ctx.dirs.packages, service.as_str()), running.value().as_str())
    var installed: Optional[Target]
    try:
        installed = read_target(dir)
    except e:
        raise Reply.refused(Refusal.RELEASE_UNREADABLE, String(e))
    if not installed:
        raise Reply.refused(
            Refusal.RELEASE_UNREADABLE,
            dir
            + " holds no "
            + String(TARGET_FILE)
            + ": it was not staged by an installer of this daemon",
        )
    if installed.value().installer == entry.installer:
        return
    raise Reply.finished(
        Verdict.failed(Phase.BEFORE_COMMIT, Class.RELEASE),
        Optional[String](String(REASON_INSTALLER_CHANGED)),
        False,
    )


def _mismatch(text: String) -> Reply:
    """The refusal of a manifest `[params]` table the hook's params refuse."""
    return Reply.refused(Refusal.MANIFEST_MISMATCH, text)


def _scalar(key: String, value: TomlValue) raises Reply -> Scalar:
    """The scalar `value` of `key`; a value that is not one (an array, a table, a date or time) is refused."""
    return scalar_as(key, value.kind(), value)


def scalar_as(key: String, kind: TomlKind, value: TomlValue) raises Reply -> Scalar:
    """The scalar `value` of `key`, read as of `kind` (`value.kind()` for every caller but a test); a value that is not of that
    kind, or not a scalar, is refused."""
    try:
        if kind == TomlKind.BOOLEAN:
            return Scalar.boolean(value.as_bool())
        if kind == TomlKind.INTEGER:
            return Scalar.integer(value.as_int())
        if kind == TomlKind.FLOAT:
            return Scalar.float(value.as_float())
        if kind == TomlKind.STRING:
            return Scalar.text(value.as_string())
    except e:
        raise _mismatch(String(e))
    raise _mismatch("params key " + debug_str(key) + " is not a scalar (a dotted key must be quoted)")


def _sorted(keys: List[String]) -> List[String]:
    """`keys` in byte order, the order a Rust `BTreeMap` walks them in. An insertion sort: the receipt check of the entry (`check_entry`
    before `declared_params`) applies `check_manifest`, whose `_counts` (hostkeeper_release/manifest.mojo) refuses a manifest of more
    than `MAX_PARAMS` (64) params, as the Rust `MAX_PARAMS` of crates/hostkeeper-release/src/lib.rs does."""
    var out = List[String]()
    for i in range(len(keys)):
        out.append(keys[i].copy())
        var at = len(out) - 1
        while at > 0 and out[at] < out[at - 1]:
            var held = out[at].copy()
            out[at] = out[at - 1].copy()
            out[at - 1] = held^
            at -= 1
    return out^


def _whole_seconds(value: Optional[Scalar]) -> Bool:
    """Whether `value` is an integer that is not negative (the Rust `get_u64` is some)."""
    if not value:
        return False
    var number = value.value().as_integer()
    return Bool(number) and number.value() >= 0


def declared_params(table: TomlValue) raises Reply -> Params:
    """A manifest's `[params]` as the hook's declared params. The manifest's loader already refuses what `Params::parse_declared`
    refuses (a non-scalar, an `updater.*` key); a table it let through that this refuses is `manifest_mismatch` all the same."""
    var keys: List[String]
    try:
        keys = _sorted(table.keys())
    except e:
        raise _mismatch("the params file is not a TOML table: " + String(e))
    return params_of(table, keys)


def params_of(table: TomlValue, keys: List[String]) raises Reply -> Params:
    """The params of `table`, read key by key in the order of `keys` (the table's own keys, sorted, for `declared_params`)."""
    var params = Params()
    for i in range(len(keys)):
        var item: TomlValue
        try:
            item = table.get(keys[i]).copy()
        except missing:
            raise _mismatch("the params file is not a TOML table: " + String(missing))
        params.insert(keys[i], _scalar(keys[i], item))
    if params.get(PROMOTION_CEILING_KEY) and not _whole_seconds(params.get(PROMOTION_CEILING_KEY)):
        raise _mismatch(String(PROMOTION_CEILING_KEY) + " must be a whole number of seconds, not negative")
    if params.get(DRAIN_DEADLINE_KEY) and not _whole_seconds(params.get(DRAIN_DEADLINE_KEY)):
        raise _mismatch(
            String(DRAIN_DEADLINE_KEY) + " must be a whole number of seconds since the Unix epoch, not negative"
        )
    var after_force = params.get(AFTER_FORCE_KEY)
    if after_force and not (after_force.value().kind == ScalarKind.BOOL):
        raise _mismatch(String(AFTER_FORCE_KEY) + " must be a boolean")
    var text_keys = List[String]()
    text_keys.append(String(ARTIFACT_DIGEST_KEY))
    text_keys.append(String(STAGED_RELEASE_KEY))
    text_keys.append(String(PREVIOUS_RELEASE_KEY))
    text_keys.append(String(TARGET_VERSION_KEY))
    text_keys.append(String(PREVIOUS_VERSION_KEY))
    text_keys.append(String(SERVICE_KEY))
    text_keys.append(String(RUN_ID_KEY))
    for i in range(len(text_keys)):
        var reserved = params.get(text_keys[i])
        if reserved and not (reserved.value().kind == ScalarKind.TEXT):
            raise _mismatch("reserved key " + debug_str(text_keys[i]) + " must be text")
    try:
        params.validate()
    except invalid:
        raise _mismatch(String(invalid))
    for i in range(len(keys)):
        if keys[i].startswith(_RESERVED_PREFIX):
            raise _mismatch(
                "params key " + debug_str(keys[i]) + " is in the namespace `updater.`, which only the updater writes"
            )
    return params^


def previous[
    P: DaemonPorts
](ctx: Ctx[P], service: ServiceName, target: Version, running: Optional[Version]) raises Reply -> Optional[PreviousRelease]:
    """The release the order replaces, sealed: the one `current` names, or, when `current` already names the target (a switch the
    daemon made before it stopped), the one `previous` names. `None` for a service that runs no version."""
    var replaced = running.copy()
    if running and running.value() == target:
        replaced = linked_version(ctx.dirs.packages, service, PREVIOUS)
    if not replaced:
        return Optional[PreviousRelease]()
    var version = replaced.take()
    var staged = sealed(ctx, service, version)
    return Optional[PreviousRelease](PreviousRelease(version^, staged^))


def sealed[P: DaemonPorts](ctx: Ctx[P], service: ServiceName, version: Version) raises Reply -> Staged:
    """The version directory of `service` at `version` the host keeps, sealed; one that does not seal is `release_unreadable`."""
    var dir = join(join(ctx.dirs.packages, service.as_str()), version.as_str())
    try:
        return Staged.seal(dir)
    except e:
        raise Reply.refused(Refusal.RELEASE_UNREADABLE, String(e))


def build_update_order(
    order: Hooked,
    dir: Staged,
    manifest: Manifest,
    var previous: Optional[PreviousRelease],
    var declared: Params,
    own: HostkeeperVersion,
) -> UpdateOrder:
    """The order for the step runner: the package's version directory and hook, the bounds and params of its manifest, the release
    it replaces and the order's digest and try."""
    ref hook = manifest.hook
    ref timeouts = hook.timeout_secs
    var previous_hook = Optional[PreviousHook]()
    var previous_version = Optional[String]()
    var previous_staged = Optional[Staged]()
    if previous:
        var replaced = previous.take()
        previous_hook = read_previous_hook(replaced.staged.dir(), order.service, replaced.version, own)
        previous_version = Optional[String](replaced.version.as_str())
        var kept = replaced.staged.copy()
        previous_staged = Optional[Staged](kept^)
    var binary = String()
    var args = List[String]()
    for i in range(len(hook.command)):
        if i == 0:
            binary = hook.command[0].copy()
        else:
            args.append(hook.command[i].copy())
    # `prepare = 0`: the runner bounds it by its ceiling (`PREPARE_CEILING_SECS`).
    var prepare_secs = UInt64(0)
    if timeouts.prepare:
        prepare_secs = timeouts.prepare.value()
    # No ceiling: the watcher runs until `verify` passes without the flag, or fails.
    var ceiling = UInt64.MAX
    if hook.promotion_ceiling_secs:
        ceiling = hook.promotion_ceiling_secs.value()
    var bounds = Bounds(
        prepare_secs,
        timeouts.cutover,
        timeouts.verify,
        timeouts.rollback,
        timeouts.cleanup,
        hook.verify_deadline_secs,
        ceiling,
        hook.cleanup_retries,
        hook.rollback_defer_secs(),
    )
    # A version whose manifest names no command (a repository package without one) runs the built-in steps (`builtin`).
    var builtin = builtin_steps(order.service, manifest.min_hostkeeper) or len(hook.command) == 0
    return UpdateOrder(
        order.service.as_str(),
        order.version.as_str(),
        previous_version^,
        order.digest.as_str(),
        dir.copy(),
        previous_staged^,
        binary^,
        args^,
        previous_hook^,
        bounds^,
        declared^,
        Optional[UInt32](),
        Optional[UInt64](order.order_try),
        builtin,
    )
