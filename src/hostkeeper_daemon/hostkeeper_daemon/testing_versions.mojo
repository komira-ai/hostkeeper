# =============================================================================
# testing_versions.mojo -- version directories as the repository installer leaves them, for the tests that need a service
# installed without ordering it.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/support/versions.rs: `<packages-dir>/<service>/<version>/` with its
# `target.json` (the entry it was staged for), a `tree/` and, for a package with a hook program, the hook at its fixed path
# `tree/usr/lib/<package>/hostkeeper-hook`; sealed with `Versions.seal`.
#
# The entry is built from the manifest text the daemon's test doubles carry (`testing_manifest.manifest_text`): its
# `min_hostkeeper`, hook bounds, `[units] run`, `[health] url` and `[params]`, so a test that wrote a manifest keeps writing it.
# A hook program exists when the manifest has a `[hook] command`. The version is an `apt` one: its installer is `INSTALLER`.
#
# Deviations from the Rust:
#   * `Versions` is a plain value over the packages directory (the Rust `Arc<Versions>` only shared a path), and `entry_of`
#     takes the service and the version as the Rust does (the API's one-argument form could not name the package or the
#     package version) and gives an `EntryOf` for the Rust tuple.
#   * The entry's digest is `ab` 32 times (`testing_orders.d()`): kept here as a private copy, so that this module imports no
#     other `testing_*` module.
#   * Every function raises plain `Error` (the Rust `expect`s): a test that cannot make its fixture fails with the reason.
#   * The seal file is made by `write_private` (a temporary file renamed over it) and then set to mode 0644, the mode
#     `fs::write` leaves under the tests' umask of 022.
# =============================================================================

from toml import TomlKind, TomlValue, parse_toml

from hostkeeper_proto.release import Container, Hook, InstallerBounds, Location, Manifest, Param, Place, StepBounds, Target
from hostkeeper_steps._sys import chmod, join, lstat, mkdir, symlink, unlink_if_there, write_private
from hostkeeper_steps.artifact import tree_digest
from hostkeeper_steps.seal import Seal

from hostkeeper_daemon.repository_ports import parent_path
from hostkeeper_daemon.target import write as write_target

comptime INSTALLER = "apt"
"""The installer the versions are staged for."""

comptime _TEST_DIGEST = "abababababababababababababababababababababababababababababababab"
"""The digest every entry of this module carries: `ab` 32 times (`testing_orders.d()`)."""

comptime _DIR_MODE: Int = 0o755
"""The mode of every directory made here: the step runner trusts no directory writable by group or others."""


def hook_path(package: String) -> String:
    """Where a package with a hook program installs it, relative to the tree: the program the entry's `hook.command` names by
    the absolute path `/` followed by this."""
    return "usr/lib/" + package + "/hostkeeper-hook"


def _dir_0755(dir: String) raises:
    """`dir` and every directory above it that is not there yet, each mode 0755."""
    var parent = parent_path(dir)
    if parent != dir and parent != "" and not lstat(parent):
        _dir_0755(parent)
    if not lstat(dir):
        mkdir(dir)
    chmod(dir, _DIR_MODE)


def _secs(table: TomlValue, key: String) raises -> UInt64:
    """The bound `key` of `table`: 0 when it is not there or not an integer."""
    if not table.has(key):
        return 0
    ref value = table.get(key)
    if value.kind() != TomlKind.INTEGER:
        return 0
    var n = value.as_int()
    if n < 0:
        raise Error("a bound that is negative: " + String(n))
    return UInt64(n)


def _integer_of(table: TomlValue, key: String) raises -> Optional[Int64]:
    """The integer `key` of `table`; none when it is not there or not an integer."""
    if not table.has(key):
        return None
    ref value = table.get(key)
    if value.kind() != TomlKind.INTEGER:
        return None
    return Optional[Int64](value.as_int())


def _text_of(table: TomlValue, key: String) raises -> Optional[String]:
    """The string `key` of `table`; none when it is not there or not a string."""
    if not table.has(key):
        return None
    ref value = table.get(key)
    if value.kind() != TomlKind.STRING:
        return None
    return Optional[String](value.as_string())


def _table_of(table: TomlValue, key: String) raises -> Optional[TomlValue]:
    """The table `key` of `table`; none when it is not there or not a table."""
    if not table.has(key):
        return None
    ref value = table.get(key)
    if value.kind() != TomlKind.TABLE:
        return None
    return Optional[TomlValue](value.copy())


def _param(value: TomlValue) raises -> Param:
    """The param a TOML scalar of a manifest is; anything else is an error (the Rust panic)."""
    var kind = value.kind()
    if kind == TomlKind.STRING:
        return Param(1, Optional[String](value.as_string()), Optional[Int64](), Optional[Float64](), Optional[Bool]())
    if kind == TomlKind.INTEGER:
        return Param(2, Optional[String](), Optional[Int64](value.as_int()), Optional[Float64](), Optional[Bool]())
    if kind == TomlKind.FLOAT:
        return Param(3, Optional[String](), Optional[Int64](), Optional[Float64](value.as_float()), Optional[Bool]())
    if kind == TomlKind.BOOLEAN:
        return Param(4, Optional[String](), Optional[Int64](), Optional[Float64](), Optional[Bool](value.as_bool()))
    raise Error("a param that is no scalar")


@fieldwise_init
struct EntryOf(Copyable, Movable):
    """What `entry_of` makes: the Rust tuple `(Target, bool)`."""

    var entry: Target
    """The entry of the service at the version."""
    var hook: Bool
    """Whether the package has a hook program."""


def entry_of(service: String, version: String, manifest: String) raises -> EntryOf:
    """The entry of `service` at the package version `version`, built from `manifest`, the TOML text of a manifest. `hook` of
    the result is whether the package has a hook program."""
    var table = parse_toml(manifest.as_bytes())
    var hook_table = _table_of(table, "hook")
    var has_hook = False
    var step_bounds = Optional[StepBounds]()
    if hook_table:
        ref hook = hook_table.value()
        if hook.has("command"):
            ref listed_command = hook.get("command")
            has_hook = listed_command.kind() == TomlKind.ARRAY and len(listed_command) > 0
        var bounds = _table_of(hook, "timeout_secs")
        if bounds:
            ref b = bounds.value()
            var uninstall = Optional[UInt64]()
            if b.has("uninstall"):
                uninstall = Optional[UInt64](_secs(b, "uninstall"))
            step_bounds = Optional[StepBounds](
                StepBounds(
                    _secs(b, "prepare"),
                    _secs(b, "cutover"),
                    _secs(b, "verify"),
                    _secs(b, "rollback"),
                    _secs(b, "cleanup"),
                    uninstall^,
                )
            )
    var run = List[String]()
    var units = _table_of(table, "units")
    if units and units.value().has("run"):
        ref listed = units.value().get("run")
        if listed.kind() == TomlKind.ARRAY:
            for i in range(len(listed)):
                run.append(listed.at(i).as_string())
    var params = Dict[String, Param]()
    var declared = _table_of(table, "params")
    if declared:
        ref scalars = declared.value()
        for key in scalars.keys():
            params[key.copy()] = _param(scalars.get(key))
    var hook_command = List[String]()
    if has_hook:
        hook_command.append("/" + hook_path(service))
    var ceiling = Optional[UInt64]()
    var retries = Optional[UInt32]()
    var defer = Optional[UInt64]()
    var verify_deadline = UInt64(0)
    var boot = Optional[String]()
    var drain = Optional[String]()
    var resume = Optional[String]()
    if hook_table:
        ref hook = hook_table.value()
        boot = _text_of(hook, "boot")
        drain = _text_of(hook, "drain")
        resume = _text_of(hook, "resume")
        verify_deadline = _secs(hook, "verify_deadline_secs")
        var found = _integer_of(hook, "promotion_ceiling_secs")
        if found:
            ceiling = Optional[UInt64](_secs(hook, "promotion_ceiling_secs"))
        found = _integer_of(hook, "cleanup_retries")
        if found:
            retries = Optional[UInt32](UInt32(_secs(hook, "cleanup_retries")))
        found = _integer_of(hook, "rollback_defer_secs")
        if found:
            defer = Optional[UInt64](_secs(hook, "rollback_defer_secs"))
    var health_url = Optional[String]()
    var health = _table_of(table, "health")
    if health:
        health_url = _text_of(health.value(), "url")
    var min_hostkeeper = String("0.1.0")
    var wanted = _text_of(table, "min_hostkeeper")
    if wanted:
        min_hostkeeper = wanted.value()
    var made = Manifest(
        Optional[String](service),
        Optional[Hook](Hook(hook_command^, boot^, step_bounds^, verify_deadline, ceiling^, retries^, drain^, resume^, defer^)),
        run^,
        health_url^,
        List[Place](),
        params^,
        min_hostkeeper^,
        List[Container](),
        Optional[InstallerBounds](InstallerBounds(UInt64(60), UInt64(60), UInt64(60))),
        None,
    )
    var entry = Target(
        String(INSTALLER),
        List[Location](),
        String(_TEST_DIGEST),
        UInt64(0),
        None,
        Optional[Manifest](made^),
        Optional[String]("komira-stable"),
        Optional[String](version + "-1"),
    )
    return EntryOf(entry^, has_hook)


struct Versions(Copyable, Movable):
    """Native version directories under a packages directory."""

    var root: String
    """The packages directory."""

    def __init__(out self, packages_dir: String):
        """Version directories under `packages_dir`."""
        self.root = packages_dir.copy()

    def add_entry(self, service: String, version: String, entry: Target, hook: Bool) raises -> String:
        """The version directory of `service` at `version` for `entry`, with a hook program in its tree when `hook` is set;
        the directory's path."""
        var service_dir = join(self.root, service)
        var dir = join(service_dir, version)
        var tree = join(dir, "tree")
        _dir_0755(self.root)
        _dir_0755(service_dir)
        _dir_0755(dir)
        _dir_0755(tree)
        if hook:
            var package = service.copy()
            if entry.manifest and entry.manifest.value().package:
                package = entry.manifest.value().package.value()
            var program = join(tree, hook_path(package))
            _dir_0755(parent_path(program))
            write_private(program, String("#!hook\n").as_bytes())
            chmod(program, 0o755)
        write_target(dir, entry)
        return dir^

    def add(self, service: String, version: String, manifest: String) raises -> String:
        """The version directory of `service` at `version` whose entry is built from `manifest`, the TOML text of a manifest
        (`entry_of`)."""
        var made = entry_of(service, version, manifest)
        return self.add_entry(service, version, made.entry, made.hook)

    def seal(self, service: String, version: String, package_digest: String) raises:
        """Writes the seal of `service` at `version` (`<version>.seal` beside it): the tree digest of its directory as it is now,
        and `package_digest`."""
        var dir = join(self.root, service)
        var tree = tree_digest(join(dir, version))
        var made = Seal.new(tree, package_digest)
        var path = join(dir, version + ".seal")
        write_private(path, made.to_json().as_bytes())
        chmod(path, 0o644)

    def link(self, service: String, link: String, version: String) raises:
        """Points the link `link` (`current`, `previous`) of `service` at `version`."""
        var path = join(join(self.root, service), link)
        _ = unlink_if_there(path)
        symlink(version, path)
