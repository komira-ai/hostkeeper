# =============================================================================
# target_manifest.mojo -- the manifest of a repository version, read from its sealed `target.json`.
# =============================================================================
#
# The port of the second half of crates/hostkeeper-daemon/src/target.rs (`manifest`, `entry_and_manifest`, `of_entry`,
# `previous_hook`, `hook_command`, `scalar`; the file and its JSON are `target.mojo`). The manifest of a repository
# version names no unit files and places no file (the package installs its own). Its hook is what the entry's manifest
# says: a command whose first word is the absolute path of a file the package installs, which the daemon maps to that
# file's copy in the sealed tree (`tree/usr/bin/web` for `/usr/bin/web`, links followed inside the tree), with the rest of
# the command as leading arguments; an empty command gives the service the built-in steps. A version staged by an older
# daemon has an empty command, no `manifest-hook`, and may carry its hook at `tree/usr/lib/<package>/hostkeeper-hook`; the
# reader still runs that file for such a version, and for no version this daemon staged.
#
# Deviations from the Rust:
#   * `scalar` returns an `Optional[TomlValue]` (komira's value; the API's `TomlScalar` is this). komira's `TomlValue`
#     has no float constructor, so a float is made by reading `v = <the float's text>` as TOML, which `Float64`'s text
#     (`1.5`, `1e+20`, `inf`, `-inf`, `nan`) always is.
#   * `params` is the table of the params in sorted key order, as the Rust's `toml::Table` (a `BTreeMap`) holds them.
#   * `manifest`, `entry_and_manifest`, `of_entry` and `previous_hook` are here, not in `target` (a module that
#     `target_manifest` imports cannot import it back); `target.mojo` has the file, its JSON and its constants.
#   * `param_value`, `put_param` and `float_value` are the parts of the params' table that a refusal can reach, apart so that a
#     test gives them what the table never does (a param the dictionary lacks, a value that is not a table, a text that is no float).
#   * `hook_command` takes the entry's `package` and `command` as Rust does, not the whole entry.
#   * `installed_release` and `seal_of` are the release/seal reading `boot_step` and `maintenance_launch` share (Rust has the two
#     sequences twice): `installed_release` is `current_version`, then the manifest of the version directory; `seal_of` is the
#     seal, its parse and the digest of the tree; each caller words a mismatch itself. Their errors are `raises String`.
# =============================================================================

from libc.path_calls import FileKind
from toml import TomlKind, TomlValue, parse_toml

from hostkeeper_config import (
    Expected,
    FileEntry,
    Hook,
    HostkeeperVersion,
    Manifest,
    ManifestRefusal,
    Platform,
    ServiceName,
    Timeouts,
    Version,
)
from hostkeeper_install.program import resolve
from hostkeeper_install.repository_stage import TREE
from hostkeeper_proto.release import Param, Target
from hostkeeper_steps._sys import lstat, join
from hostkeeper_steps.artifact import Staged
from hostkeeper_steps.layout import Layout
from hostkeeper_steps.order import PreviousHook
from hostkeeper_steps.seal import Seal, read_seal

from hostkeeper_daemon.boot_params import current_version
from hostkeeper_daemon.target import DEFAULT_CLEANUP_RETRIES, MANIFEST_HOOK_FILE, TARGET_FILE, TargetError, read


def _legacy_hook(package: String) -> String:
    """Where a version staged by an older daemon carries its hook when its sealed command is empty."""
    return String(TREE) + "/usr/lib/" + package + "/hostkeeper-hook"


def _is_regular_file(path: String) -> Bool:
    """Whether `path` is a regular file, a link not followed (`symlink_metadata(..).is_ok_and(is_file)`)."""
    try:
        var found = lstat(path)
        return Bool(found) and found.value().kind == FileKind.REGULAR
    except:
        return False


def _is_absent_or_unreadable(path: String) -> Bool:
    """Whether `symlink_metadata(path)` is an error: nothing there, or something that cannot be looked at."""
    try:
        return not lstat(path)
    except:
        return True


def _trim_slashes(text: String) -> String:
    """`text` without the `/` it starts with (`trim_start_matches('/')`)."""
    var b = text.as_bytes()
    var at = 0
    while at < len(b) and b[at] == UInt8(ord("/")):
        at += 1
    return String(text[byte=at:])


def hook_command(dir: String, package: Optional[String], command: List[String]) -> List[String]:
    """The command of the hook: the manifest's, with its program mapped into the sealed tree. An empty command is the older
    fixed-path hook of `package` when `dir` has no `manifest-hook` and that file is a regular file, and no hook otherwise."""
    var out = List[String]()
    if len(command) == 0:
        if package and _is_absent_or_unreadable(join(dir, MANIFEST_HOOK_FILE)):
            var legacy = _legacy_hook(package.value())
            if _is_regular_file(join(dir, legacy)):
                out.append(legacy^)
        return out^
    # A program the tree does not hold maps to its plain path in the tree, which the step runner's check of the hook finds
    # missing; never a path of the host.
    var inside: String
    try:
        inside = resolve(join(dir, TREE), command[0])
    except:
        inside = _trim_slashes(command[0])
    out.append(String(TREE) + "/" + inside)
    for i in range(1, len(command)):
        out.append(command[i].copy())
    return out^


def float_value(text: String) -> Optional[TomlValue]:
    """The TOML float `text` names, none when `text` is not one. There is no float constructor in komira's `TomlValue`: the
    float's own text is read as a one-key document."""
    var document = "v = " + text
    try:
        var table = parse_toml(document.as_bytes())
        return Optional[TomlValue](table.get("v").copy())
    except:
        return Optional[TomlValue]()


def scalar(param: Param) -> Optional[TomlValue]:
    """A param of the entry as the TOML scalar the hook's params file holds; none for one with no value."""
    var which = param._oneof0_case
    if which == 1 and param.text.__bool__():
        return Optional[TomlValue](TomlValue(string=param.text.value()))
    if which == 2 and param.integer.__bool__():
        return Optional[TomlValue](TomlValue(integer=param.integer.value()))
    if which == 3 and param.float.__bool__():
        return float_value(String(param.float.value()))
    if which == 4 and param.flag.__bool__():
        return Optional[TomlValue](TomlValue(boolean=param.flag.value()))
    return Optional[TomlValue]()


def _above_0(key: String, secs: UInt64) raises ManifestRefusal -> UInt64:
    """`secs`, which a bound must be above 0."""
    if secs == 0:
        raise ManifestRefusal.invalid("hook.timeout_secs." + key, "is 0")
    return secs

    """`keys` in byte order (an insertion sort: `MAX_PARAMS`, 64, bounds a checked manifest, as the `_sorted` of verbs_prepare says)."""
def _sorted(keys: List[String]) -> List[String]:
    """`keys` in byte order (insertion sort: a manifest holds at most 64 params)."""
    var out = List[String]()
    for i in range(len(keys)):
        var key = keys[i].copy()
        out.append(key^)
        var at = len(out) - 1
        while at > 0 and out[at] < out[at - 1]:
            var held = out[at].copy()
            out[at] = out[at - 1].copy()
            out[at - 1] = held^
            at -= 1
    return out^


def param_value(params: Dict[String, Param], key: String) raises ManifestRefusal -> TomlValue:
    """The TOML scalar of the param `key`; a param the table does not hold, or one with no value, is refused."""
    var value: Optional[TomlValue]
    try:
        value = scalar(params[key])
    except e:
        raise ManifestRefusal.invalid("params", String(e))
    if not value:
        raise ManifestRefusal.invalid("params", "holds a param with no value")
    return value.take()


def put_param(mut table: TomlValue, var key: String, var value: TomlValue) raises ManifestRefusal:
    """Sets `key` of the TOML table `table` to `value`; a value that is not a table is refused."""
    try:
        table.set(key^, value^)
    except e:
        raise ManifestRefusal.invalid("params", String(e))


def _params(params: Dict[String, Param]) raises ManifestRefusal -> TomlValue:
    """The params of the entry as a TOML table in key order; a param with no value is refused."""
    var keys = List[String]()
    for item in params.items():
        keys.append(String(item.key))
    keys = _sorted(keys)
    var table = TomlValue(TomlKind.TABLE)
    for i in range(len(keys)):
        var value = param_value(params, keys[i])
        put_param(table, keys[i].copy(), value^)
    return table^


def of_entry(dir: String, entry: Target, expected: Expected, own: HostkeeperVersion) raises ManifestRefusal -> Manifest:
    """The manifest of `entry`, staged in `dir`, for `expected` and a daemon of version `own`. The entry passed the receipt
    check of its installer when it was staged; what is checked here is what the manifest's own loader checks of every
    manifest: the bounds above 0, the params scalars, and `min_hostkeeper` against `own`, last."""
    if not entry.manifest:
        raise ManifestRefusal.invalid("manifest", "is missing from the entry")
    ref wanted = entry.manifest.value()
    # An entry with no hook is the default hook: no command, no bounds (so `cutover` is refused as 0).
    var command_in = List[String]()
    var boot = Optional[String]()
    var drain = Optional[String]()
    var resume = Optional[String]()
    var verify_deadline = UInt64(0)
    var ceiling_in = Optional[UInt64]()
    var retries_in = Optional[UInt32]()
    var defer_in = Optional[UInt64]()
    var prepare_in = UInt64(0)
    var cutover_in = UInt64(0)
    var verify_in = UInt64(0)
    var rollback_in = UInt64(0)
    var cleanup_in = UInt64(0)
    var uninstall_in = Optional[UInt64]()
    if wanted.hook:
        ref hook = wanted.hook.value()
        command_in = hook.command.copy()
        boot = hook.boot.copy()
        drain = hook.drain.copy()
        resume = hook.resume.copy()
        verify_deadline = hook.verify_deadline_secs
        ceiling_in = hook.promotion_ceiling_secs.copy()
        retries_in = hook.cleanup_retries.copy()
        defer_in = hook.rollback_defer_secs.copy()
        if hook.timeout_secs:
            ref bounds = hook.timeout_secs.value()
            prepare_in = bounds.prepare
            cutover_in = bounds.cutover
            verify_in = bounds.verify
            rollback_in = bounds.rollback
            cleanup_in = bounds.cleanup
            uninstall_in = bounds.uninstall.copy()
    var prepare = Optional[UInt64]()
    if prepare_in != 0:
        prepare = Optional[UInt64](prepare_in)
    var uninstall = Optional[UInt64]()
    if uninstall_in and uninstall_in.value() != 0:
        uninstall = uninstall_in.copy()
    var timeout_secs = Timeouts(
        prepare,
        _above_0("cutover", cutover_in),
        _above_0("verify", verify_in),
        _above_0("rollback", rollback_in),
        _above_0("cleanup", cleanup_in),
        uninstall,
    )
    var command = hook_command(dir, wanted.package.copy(), command_in)
    var params = _params(wanted.params)
    var min_hostkeeper: HostkeeperVersion
    try:
        min_hostkeeper = HostkeeperVersion.parse(wanted.min_hostkeeper)
    except e:
        raise ManifestRefusal.invalid("min_hostkeeper", String(e))
    if min_hostkeeper > own:
        raise ManifestRefusal.daemon_too_old(min_hostkeeper, own)
    var ceiling = Optional[UInt64]()
    if ceiling_in and ceiling_in.value() != 0:
        ceiling = ceiling_in.copy()
    var rollback_defer = Optional[UInt64]()
    if defer_in and defer_in.value() != 0:
        rollback_defer = defer_in.copy()
    var retries = UInt32(DEFAULT_CLEANUP_RETRIES)
    if retries_in:
        retries = retries_in.value()
    return Manifest(
        expected.name.copy(),
        expected.version.copy(),
        expected.platform,
        min_hostkeeper,
        Hook(
            command^,
            boot^,
            drain^,
            resume^,
            verify_deadline,
            ceiling,
            retries,
            timeout_secs,
            rollback_defer,
        ),
        List[String](),
        wanted.run.copy(),
        wanted.health_url.copy(),
        List[FileEntry](),
        params^,
    )


@fieldwise_init
struct EntryAndManifest(Copyable, Movable):
    """The entry a version directory was staged for and the manifest read from it: the Rust tuple."""

    var entry: Target
    """The entry of `target.json`."""
    var manifest: Manifest
    """Its manifest."""


def entry_and_manifest(
    dir: String, expected: Expected, own: HostkeeperVersion
) raises ManifestRefusal -> EntryAndManifest:
    """The manifest of the version directory `dir`, read for `expected` by a daemon of version `own`, with the entry it was
    read from. A directory with no `target.json` is `ManifestRefusal.UNREADABLE`, as is one whose file cannot be read."""
    var found: Optional[Target]
    try:
        found = read(dir)
    except e:
        raise ManifestRefusal.unreadable(String(e))
    if not found:
        raise ManifestRefusal.unreadable(String(TargetError.invalid(dir + " holds no " + TARGET_FILE)))
    var entry = found.take()
    var read_manifest = of_entry(dir, entry, expected, own)
    return EntryAndManifest(entry^, read_manifest^)


def manifest(dir: String, expected: Expected, own: HostkeeperVersion) raises ManifestRefusal -> Manifest:
    """The manifest of the version directory `dir`, read for `expected` by a daemon of version `own`, from its `target.json`
    (`of_entry`); a directory with none is `ManifestRefusal.UNREADABLE`."""
    var both = entry_and_manifest(dir, expected, own)
    return both.manifest.copy()


def previous_hook(
    dir: String, service: ServiceName, version: Version, own: HostkeeperVersion
) -> Optional[PreviousHook]:
    """The hook of the version directory `dir` of `service` at `version`, as its own sealed manifest names it, for the
    `rollback` fallback to that version: none for a version without `target.json` (its fallback runs the new version's hook
    path, as before), one whose manifest names no hook, or one that cannot be read (the fallback then finds no hook and
    fails, as a hook that cannot start)."""
    try:
        if not read(dir):
            return Optional[PreviousHook]()
    except:
        return Optional[PreviousHook]()
    var expected = Expected(service.copy(), version.copy(), Platform.current())
    var read_manifest: Manifest
    try:
        read_manifest = manifest(dir, expected, own)
    except:
        return Optional[PreviousHook]()
    ref command = read_manifest.hook.command
    if len(command) == 0:
        return Optional[PreviousHook]()
    var args = List[String]()
    for i in range(1, len(command)):
        args.append(command[i].copy())
    return Optional[PreviousHook](PreviousHook(command[0], args))


struct InstalledRelease(Copyable, Movable):
    """The release `current` names for a service: its version, the directories and its manifest."""

    var version: Version
    var layout: Layout
    var dir: String
    """The version directory."""
    var manifest: Manifest

    def __init__(out self, var version: Version, var layout: Layout, var dir: String, var manifest: Manifest):
        self.version = version^
        self.layout = layout^
        self.dir = dir^
        self.manifest = manifest^


def installed_release(
    package_dir: String, service: ServiceName, own: HostkeeperVersion
) raises String -> Optional[InstalledRelease]:
    """The release `current` names in `package_dir`, its manifest read for `service` by a daemon of version `own`; none when there
    is no `current`; raises the text of a `current` that is not a link to a version, or of a refused manifest."""
    var found = Optional[Version]()
    try:
        found = current_version(package_dir)
    except bad:
        raise String(bad)
    if not found:
        return Optional[InstalledRelease]()
    var version = found.take()
    var layout = Layout.package(package_dir)
    var dir = layout.version_path(version.as_str())
    var expected = Expected(service.copy(), version.copy(), Platform.current())
    var read: Manifest
    try:
        read = manifest(dir, expected, own)
    except refused:
        raise String(refused)
    return Optional[InstalledRelease](InstalledRelease(version^, layout^, dir^, read^))


struct SealedTree(Copyable, Movable):
    """A version directory's seal and its tree."""

    var seal: Seal
    var staged: Staged

    def __init__(out self, var seal: Seal, var staged: Staged):
        self.seal = seal^
        self.staged = staged^

    def matches(self) -> Bool:
        """Whether the tree has the digest its seal names."""
        return self.staged.digest() == self.seal.tree_digest()


def seal_of(release: InstalledRelease) raises String -> SealedTree:
    """The seal of `release` read and parsed, and its tree sealed; raises the text of whichever fails."""
    var bytes: List[UInt8]
    try:
        bytes = read_seal(release.layout.seal_path(release.version.as_str()))
    except io:
        raise String(io)
    var seal: Seal
    try:
        seal = Seal.parse(Span(bytes))
    except bad_seal:
        raise String(bad_seal)
    var staged: Staged
    try:
        staged = Staged.seal(release.dir)
    except bad_tree:
        raise String(bad_tree)
    return SealedTree(seal^, staged^)
