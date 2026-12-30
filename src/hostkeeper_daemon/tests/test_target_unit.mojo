# =============================================================================
# test_target_unit.mojo -- `target.json` and the manifest read from it: the entry written beside a repository version, read back as it
# was, and turned into the manifest the daemon reads, or refused with the key that is wrong.
# =============================================================================
#
# The port of the tests of crates/hostkeeper-daemon/src/target_tests.rs, all twenty-three:
# an_entry_written_reads_back_equal_and_the_file_is_read_only, a_second_write_is_refused_and_keeps_the_first_copy,
# a_write_into_a_missing_directory_is_an_io_error, a_directory_without_target_json_has_no_entry,
# a_target_json_that_is_not_an_entry_is_invalid, a_target_json_over_the_size_limit_is_refused_by_size,
# a_target_json_that_cannot_be_read_is_an_io_error, the_manifest_of_a_version_with_target_json_is_the_entrys,
# a_version_without_target_json_has_no_manifest, an_unreadable_target_json_is_an_unreadable_manifest,
# an_entry_without_a_manifest_is_refused, a_zero_bound_is_refused_except_for_prepare_and_uninstall,
# an_entry_without_a_hook_has_no_bounds_and_is_refused, the_hook_command_is_carried_with_its_program_mapped_into_the_tree,
# a_hook_program_the_tree_lacks_maps_to_a_path_in_the_tree,
# an_empty_command_reads_the_old_fixed_path_hook_only_when_it_is_a_regular_file,
# a_version_this_daemon_staged_never_reads_the_old_fixed_path_hook, the_previous_hook_is_the_previous_versions_own,
# params_become_toml_scalars_and_one_without_a_value_is_refused, min_hostkeeper_is_judged_against_the_daemons_version,
# the_hooks_boot_deadline_ceiling_and_retries_carry_over, the_hooks_rollback_window_carries_over and
# a_target_json_under_a_file_is_an_io_error_not_no_entry.
#
# Not ported: none.
#
# Deviations from the Rust:
#   * A `Target` has no equality: two entries are equal when their canonical JSON (`to_json`) is, which is what the file holds.
#   * The Rust closures that change one part of the entry (`with_manifest`, `with_bounds`) are built by hand: a test takes the
#     manifest, hook or bounds as a value, changes it and puts it back (`_entry_with`).
#   * The text of a refusal of `from_json` is komira's `proto_codec`'s, not `prost-reflect`'s, so the test asserts the part of the text
#     that is the daemon's own (`target.json is not an entry: `), as the Rust does.
# =============================================================================

from hostkeeper_config import (
    Expected,
    HostkeeperVersion,
    Manifest as ResolvedManifest,
    ManifestRefusal,
    Platform,
    ServiceName,
    Version,
)
from hostkeeper_proto.release import Container, Hook, Location, Manifest, Param, Place, StepBounds, Target
from hostkeeper_steps._sys import IoError, lstat, mkdir, mkdir_p, read_text, symlink, unlink
from hostkeeper_steps.order import PreviousHook
from std.testing import TestSuite, assert_equal, assert_false, assert_true
from toml import TomlKind

from hostkeeper_daemon.target import (
    DEFAULT_CLEANUP_RETRIES,
    MANIFEST_HOOK_FILE,
    MAX_TARGET_BYTES,
    TARGET_FILE,
    TargetError,
    from_json,
    read,
    to_json,
    write,
)
from hostkeeper_daemon.target_manifest import manifest, of_entry, previous_hook
from hostkeeper_daemon.testing_manifest import manifest_text
from hostkeeper_daemon_health.testing_scratch import Scratch


def _own() -> HostkeeperVersion:
    return HostkeeperVersion(UInt64(0), UInt64(1), UInt64(70))


def _expected() raises -> Expected:
    return Expected(ServiceName.parse("web"), Version.parse("1.0.0"), Platform.current())


def _bounds() -> StepBounds:
    return StepBounds(UInt64(60), UInt64(61), UInt64(62), UInt64(63), UInt64(64), Optional[UInt64](UInt64(65)))


# The hook of an entry whose manifest every rule accepts: its bounds, a verify deadline of 300, no program.
def _hook() -> Hook:
    return Hook(
        List[String](),
        Optional[String](),
        Optional[StepBounds](_bounds()),
        UInt64(300),
        Optional[UInt64](),
        Optional[UInt32](),
        Optional[String](),
        Optional[String](),
        Optional[UInt64](),
    )


# The manifest of an apt entry that every rule accepts.
def _manifest() -> Manifest:
    var run: List[String] = ["web.service"]
    return Manifest(
        Optional[String]("web"),
        Optional[Hook](_hook()),
        run^,
        Optional[String]("http://127.0.0.1:8080/healthz"),
        List[Place](),
        Dict[String, Param](),
        "0.1.0",
        List[Container](),
        None,
        None,
    )


# An apt entry around `m`.
def _entry_with(var m: Manifest) -> Target:
    return Target(
        "apt",
        List[Location](),
        _repeat("ab", 32),
        UInt64(0),
        None,
        Optional[Manifest](m^),
        Optional[String]("main"),
        Optional[String]("1.0.0-1"),
    )


# An apt entry whose manifest every rule accepts.
def _entry() -> Target:
    return _entry_with(_manifest())


# The entry whose manifest has the hook `h`.
def _with_hook(var h: Hook) -> Target:
    var m = _manifest()
    m.hook = Optional[Hook](h^)
    return _entry_with(m^)


# The entry whose hook has the bounds `b`.
def _with_bounds(var b: StepBounds) -> Target:
    var h = _hook()
    h.timeout_secs = Optional[StepBounds](b^)
    return _with_hook(h^)


# The entry whose manifest names `command` as its hook.
def _with_command(command: List[String]) -> Target:
    var h = _hook()
    h.command = command.copy()
    return _with_hook(h^)


# The entry whose manifest requires hostkeeper `text`.
def _with_min(text: String) -> Target:
    var m = _manifest()
    m.min_hostkeeper = text
    return _entry_with(m^)


# The entry whose manifest names the package `package`, or none.
def _with_package(package: Optional[String]) -> Target:
    var m = _manifest()
    m.package = package.copy()
    return _entry_with(m^)


# The bounds of `_bounds()` with the bound `step` set to `value`.
def _bound(step: String, value: UInt64) -> StepBounds:
    var b = _bounds()
    if step == "prepare":
        b.prepare = value
    elif step == "cutover":
        b.cutover = value
    elif step == "verify":
        b.verify = value
    elif step == "rollback":
        b.rollback = value
    elif step == "cleanup":
        b.cleanup = value
    else:
        b.uninstall = Optional[UInt64](value)
    return b^


# `piece` written `count` times.
def _repeat(piece: String, count: Int) -> String:
    var out = String()
    for _ in range(count):
        out += piece
    return out^


def _invalid(key: String, why: String) -> ManifestRefusal:
    return ManifestRefusal.invalid(key, why)


# The manifest `of_entry` reads from `entry` staged in `dir`; raises when it is refused.
def _of(dir: String, entry: Target) raises -> ResolvedManifest:
    try:
        return of_entry(dir, entry, _expected(), _own())
    except e:
        raise Error("the entry was refused: " + String(e))


# The refusal of `entry` staged in `dir`; raises when it is taken.
def _refusal(dir: String, entry: Target) raises -> ManifestRefusal:
    var caught = Optional[ManifestRefusal]()
    var expected = _expected()
    try:
        _ = of_entry(dir, entry, expected, _own())
    except e:
        caught = Optional[ManifestRefusal](e)
    if not caught:
        raise Error("the entry was taken")
    return caught.take()


# The error `write` raises for `entry` into `dir`; raises when it writes.
def _write_error(dir: String, entry: Target) raises -> TargetError:
    var caught = Optional[TargetError]()
    try:
        write(dir, entry)
    except e:
        caught = Optional[TargetError](e.copy())
    if not caught:
        raise Error("the entry was written")
    return caught.take()


# The error `read` raises for `dir`; raises when it reads.
def _read_error(dir: String) raises -> TargetError:
    var caught = Optional[TargetError]()
    try:
        _ = read(dir)
    except e:
        caught = Optional[TargetError](e.copy())
    if not caught:
        raise Error("the directory was read")
    return caught.take()


# The error `from_json` raises for `bytes`, as the kind of the error.
def _json_error_kind(text: String) raises -> Int:
    try:
        _ = from_json(text)
    except e:
        return e.kind
    raise Error("the text was an entry")


# The entry `read` finds in `dir`, which must hold one, as its JSON.
def _read_json(dir: String) raises -> String:
    var found = read(dir)
    assert_true(Bool(found), "an entry")
    return to_json(found.value())


# Writes the file `path` with `text`.
def _put(path: String, text: String) raises:
    with open(path, "w") as f:
        f.write(text)


# Writes the file `path` with `count` spaces.
def _spaces(path: String, count: Int) raises:
    var bytes = List[UInt8](length=count, fill=UInt8(32))
    _put(path, String(unsafe_from_utf8=Span(bytes)))


# The permission bits of `path`, a link not followed.
def _mode(path: String) raises -> Int:
    var found = lstat(path)
    assert_true(Bool(found), path)
    return Int(found.value().mode) & 0o777


# The hook command `dir`'s manifest of `entry` carries.
def _command(dir: String, entry: Target) raises -> List[String]:
    return _of(dir, entry).hook.command.copy()


def _assert_command(found: List[String], wanted: List[String], label: String = "") raises:
    assert_equal(len(found), len(wanted), label)
    for i in range(len(wanted)):
        assert_equal(found[i], wanted[i], label)


# The param of kind `kind`, with the one value that kind holds.
def _param(kind: Int, text: String, integer: Int64, float: Float64, flag: Bool) -> Param:
    return Param(
        kind,
        Optional[String](text) if kind == 1 else Optional[String](),
        Optional[Int64](integer) if kind == 2 else Optional[Int64](),
        Optional[Float64](float) if kind == 3 else Optional[Float64](),
        Optional[Bool](flag) if kind == 4 else Optional[Bool](),
    )


# Proves an entry written as `target.json` reads back equal, field for field, and that the file is the read-only canonical JSON, with
# the empty read-only `manifest-hook` beside it. Catches an encoding that drops or renames an entry field.
def test_an_entry_written_reads_back_equal_and_the_file_is_read_only() raises:
    var scratch = Scratch.new("target_roundtrip")
    var written = _entry()
    written.bytes = 12
    var m = written.manifest.take()
    m.params["level"] = _param(2, "", 3, 0.0, False)
    written.manifest = Optional[Manifest](m^)
    write(scratch.path, written)
    var file = scratch.join(TARGET_FILE)
    assert_equal(_mode(file), 0o400)
    assert_equal(read_text(file), to_json(written))
    assert_equal(_read_json(scratch.path), to_json(written))
    var marker = lstat(scratch.join(MANIFEST_HOOK_FILE))
    assert_true(Bool(marker), "the marker")
    assert_equal(Int(marker.value().size), 0)
    assert_equal(Int(marker.value().mode) & 0o777, 0o400)
    _ = scratch^


# Proves a second write into the same staging directory fails with an I/O error and leaves the first copy as it was. Catches a write
# that replaces a sealed entry.
def test_a_second_write_is_refused_and_keeps_the_first_copy() raises:
    var scratch = Scratch.new("target_twice")
    write(scratch.path, _entry())
    var other = _entry()
    other.digest = _repeat("cd", 32)
    var error = _write_error(scratch.path, other)
    assert_equal(error.kind, TargetError.IO, String(error))
    assert_equal(_read_json(scratch.path), to_json(_entry()))
    _ = scratch^


# Proves writing into a directory that does not exist is an I/O error naming the file.
def test_a_write_into_a_missing_directory_is_an_io_error() raises:
    var scratch = Scratch.new("target_missing_dir")
    var error = _write_error(scratch.join("none"), _entry())
    assert_equal(error.kind, TargetError.IO)
    assert_true(String(error).startswith("target.json: "), String(error))
    _ = scratch^


# Proves a version directory without `target.json` has no entry. Catches an archive version read as an error.
def test_a_directory_without_target_json_has_no_entry() raises:
    var scratch = Scratch.new("target_none")
    assert_false(Bool(read(scratch.path)))
    _ = scratch^


# Proves a `target.json` that is not JSON of an entry is `INVALID`, with the decoder's words, and so are text of another shape and
# empty text.
def test_a_target_json_that_is_not_an_entry_is_invalid() raises:
    var scratch = Scratch.new("target_garbage")
    _put(scratch.join(TARGET_FILE), "not json")
    var error = _read_error(scratch.path)
    assert_equal(error.kind, TargetError.INVALID, String(error))
    assert_true(String(error).startswith("target.json is not an entry: "))
    assert_equal(_json_error_kind('{"nope": 1}'), TargetError.INVALID)
    assert_equal(_json_error_kind(""), TargetError.INVALID)
    _ = scratch^


# Proves a `target.json` of more than `MAX_TARGET_BYTES` is refused by size, and one of exactly that size is read (and then refused as no
# entry, not as too large).
def test_a_target_json_over_the_size_limit_is_refused_by_size() raises:
    var scratch = Scratch.new("target_big")
    var file = scratch.join(TARGET_FILE)
    _spaces(file, MAX_TARGET_BYTES + 1)
    var too_big = _read_error(scratch.path)
    assert_equal(
        String(too_big), "target.json is not an entry: it is larger than " + String(MAX_TARGET_BYTES) + " bytes"
    )
    _spaces(file, MAX_TARGET_BYTES)
    var blank = _read_error(scratch.path)
    assert_false("larger than" in String(blank), String(blank))
    _ = scratch^


# Proves a `target.json` that cannot be read (here a directory) is an I/O error.
def test_a_target_json_that_cannot_be_read_is_an_io_error() raises:
    var scratch = Scratch.new("target_dir")
    mkdir(scratch.join(TARGET_FILE))
    assert_equal(_read_error(scratch.path).kind, TargetError.IO)
    _ = scratch^


# Proves the manifest of a directory with `target.json` is the entry's, carrying the expected name, version and platform, with the
# entry's bounds, run units and health URL, and no unit file or placed file.
def test_the_manifest_of_a_version_with_target_json_is_the_entrys() raises:
    var scratch = Scratch.new("target_manifest")
    write(scratch.path, _entry())
    var read_manifest = manifest(scratch.path, _expected(), _own())
    assert_equal(read_manifest.name.as_str(), "web")
    assert_equal(read_manifest.version.as_str(), "1.0.0")
    assert_equal(read_manifest.platform.as_str(), Platform.current().as_str())
    assert_equal(len(read_manifest.run), 1)
    assert_equal(read_manifest.run[0], "web.service")
    assert_true(Bool(read_manifest.health_url))
    assert_equal(read_manifest.health_url.value(), "http://127.0.0.1:8080/healthz")
    assert_equal(len(read_manifest.unit_files), 0)
    assert_equal(len(read_manifest.files), 0)
    assert_equal(read_manifest.hook.verify_deadline_secs, UInt64(300))
    assert_equal(read_manifest.hook.timeout_secs.cutover, UInt64(61))
    _ = scratch^


# Proves a directory with no `target.json` has no manifest this daemon reads, even with a `manifest.toml` beside it: it is `UNREADABLE`,
# naming the directory.
def test_a_version_without_target_json_has_no_manifest() raises:
    var scratch = Scratch.new("target_none_manifest")
    _put(scratch.join("manifest.toml"), manifest_text("web", "1.0.0"))
    var caught = Optional[ManifestRefusal]()
    var expected = _expected()
    try:
        _ = manifest(scratch.path, expected, _own())
    except e:
        caught = Optional[ManifestRefusal](e)
    assert_true(Bool(caught), "no manifest")
    var refusal = caught.take()
    assert_equal(refusal.kind, ManifestRefusal.UNREADABLE)
    assert_equal(refusal.why, "target.json is not an entry: " + scratch.path + " holds no target.json")
    _ = scratch^


# Proves a `target.json` that does not read is `UNREADABLE` with its text.
def test_an_unreadable_target_json_is_an_unreadable_manifest() raises:
    var scratch = Scratch.new("target_unreadable")
    _put(scratch.join(TARGET_FILE), "{")
    var caught = Optional[ManifestRefusal]()
    var expected = _expected()
    try:
        _ = manifest(scratch.path, expected, _own())
    except e:
        caught = Optional[ManifestRefusal](e)
    assert_true(Bool(caught), "unreadable")
    var refusal = caught.take()
    assert_equal(refusal.kind, ManifestRefusal.UNREADABLE)
    assert_true(refusal.why.startswith("target.json is not an entry: "), refusal.why)
    _ = scratch^


# Proves an entry with no manifest is refused naming `manifest`.
def test_an_entry_without_a_manifest_is_refused() raises:
    var entry = _entry()
    entry.manifest = Optional[Manifest]()
    assert_true(_refusal("/nonexistent", entry) == _invalid("manifest", "is missing from the entry"))


# Proves a bound of 0 is refused for each step but `prepare` (unbounded) and `uninstall` (no step), naming the dotted key, and the
# bounds the entry gives are kept.
def test_a_zero_bound_is_refused_except_for_prepare_and_uninstall() raises:
    var dir = "/nonexistent"
    var steps: List[String] = ["cutover", "verify", "rollback", "cleanup"]
    for key in steps:
        assert_true(
            _refusal(dir, _with_bounds(_bound(key, UInt64(0)))) == _invalid("hook.timeout_secs." + key, "is 0"), key
        )
    var open_bounds = _bound("prepare", UInt64(0))
    open_bounds.uninstall = Optional[UInt64](UInt64(0))
    var timeouts = _of(dir, _with_bounds(open_bounds^)).hook.timeout_secs
    assert_false(Bool(timeouts.prepare))
    assert_false(Bool(timeouts.uninstall))
    var none = _bounds()
    none.uninstall = Optional[UInt64]()
    assert_false(Bool(_of(dir, _with_bounds(none^)).hook.timeout_secs.uninstall))
    var kept = _of(dir, _entry()).hook.timeout_secs
    assert_equal(kept.prepare.value(), UInt64(60))
    assert_equal(kept.uninstall.value(), UInt64(65))


# Proves an entry whose manifest has no hook at all has zero bounds, so its cutover bound is refused, and so is a hook with no bounds.
def test_an_entry_without_a_hook_has_no_bounds_and_is_refused() raises:
    var m = _manifest()
    m.hook = Optional[Hook]()
    assert_true(
        _refusal("/nonexistent", _entry_with(m^)) == _invalid("hook.timeout_secs.cutover", "is 0")
    )
    var h = _hook()
    h.timeout_secs = Optional[StepBounds]()
    assert_true(
        _refusal("/nonexistent", _with_hook(h^)) == _invalid("hook.timeout_secs.cutover", "is 0")
    )


# Proves the hook command of the manifest is carried with its arguments and its program mapped to its copy in the sealed tree: the file
# itself, a file reached through an absolute link and one reached through a relative link all map to the real path inside `tree/`.
def test_the_hook_command_is_carried_with_its_program_mapped_into_the_tree() raises:
    var scratch = Scratch.new("target_hook_command")
    var tree = scratch.join("tree")
    mkdir_p(tree + "/usr/lib/web")
    mkdir_p(tree + "/usr/bin")
    _put(tree + "/usr/lib/web/web", "#!/bin/sh\n")
    symlink("/usr/lib/web/web", tree + "/usr/bin/web")
    symlink("../lib/web/web", tree + "/usr/bin/rel")
    var want: List[String] = ["tree/usr/lib/web/web", "update-hook"]
    _assert_command(_command(scratch.path, _with_command(["/usr/lib/web/web", "update-hook"])), want, "the file")
    _assert_command(_command(scratch.path, _with_command(["/usr/bin/web", "update-hook"])), want, "absolute link")
    _assert_command(_command(scratch.path, _with_command(["/usr/bin/rel", "update-hook"])), want, "relative link")
    var fast: List[String] = ["tree/usr/lib/web/web", "--fast", "x"]
    _assert_command(_command(scratch.path, _with_command(["/usr/lib/web/web", "--fast", "x"])), fast)
    _ = scratch^


# Proves a hook program the tree does not hold maps to `tree/<its path>`, never to a path of the host, so the step runner's check of the
# hook finds nothing to run.
def test_a_hook_program_the_tree_lacks_maps_to_a_path_in_the_tree() raises:
    var scratch = Scratch.new("target_hook_missing")
    mkdir(scratch.join("tree"))
    var want: List[String] = ["tree/usr/bin/true", "update-hook"]
    _assert_command(_command(scratch.path, _with_command(["/usr/bin/true", "update-hook"])), want)
    _ = scratch^


# Proves an empty command reads the old fixed-path hook of a version an older daemon staged: `tree/usr/lib/<package>/hostkeeper-hook`
# when it is a regular file; no command (the built-in steps) when it is absent, a link or a directory, or when the entry names no
# package or another one.
def test_an_empty_command_reads_the_old_fixed_path_hook_only_when_it_is_a_regular_file() raises:
    var scratch = Scratch.new("target_hook_legacy")
    var hook = scratch.join("tree/usr/lib/web")
    mkdir_p(hook)
    assert_equal(len(_command(scratch.path, _entry())), 0, "no program yet")
    _put(hook + "/hostkeeper-hook", "#!/bin/sh\n")
    var legacy: List[String] = ["tree/usr/lib/web/hostkeeper-hook"]
    _assert_command(_command(scratch.path, _entry()), legacy)
    assert_equal(len(_command(scratch.path, _with_package(Optional[String]()))), 0, "no package")
    assert_equal(len(_command(scratch.path, _with_package(Optional[String]("other")))), 0, "another package")
    unlink(hook + "/hostkeeper-hook")
    symlink("/bin/true", hook + "/hostkeeper-hook")
    assert_equal(len(_command(scratch.path, _entry())), 0, "a link is no program")
    unlink(hook + "/hostkeeper-hook")
    mkdir(hook + "/hostkeeper-hook")
    assert_equal(len(_command(scratch.path, _entry())), 0, "a directory is no program")
    _ = scratch^


# Proves a version this daemon staged (its directory holds `MANIFEST_HOOK_FILE`) never runs the old fixed-path file: with an empty
# command it gets the built-in steps even when its package ships `usr/lib/<package>/hostkeeper-hook`. Catches the package's content
# choosing a hook the manifest did not name.
def test_a_version_this_daemon_staged_never_reads_the_old_fixed_path_hook() raises:
    var scratch = Scratch.new("target_hook_marked")
    var hook = scratch.join("tree/usr/lib/web")
    mkdir_p(hook)
    _put(hook + "/hostkeeper-hook", "#!/bin/sh\n")
    write(scratch.path, _entry())
    assert_equal(len(_command(scratch.path, _entry())), 0)
    _ = scratch^


# Proves the previous version's own hook is read from its sealed `target.json`: the program mapped into its tree and its own leading
# arguments; none for a version with no `target.json`, with no command, or whose entry cannot be read.
def test_the_previous_hook_is_the_previous_versions_own() raises:
    var scratch = Scratch.new("target_previous_hook")
    var service = ServiceName.parse("web")
    var version = Version.parse("1.0.0")
    assert_false(Bool(previous_hook(scratch.path, service, version, _own())), "no target.json")
    mkdir_p(scratch.join("tree/opt/web/bin"))
    _put(scratch.join("tree/opt/web/bin/web"), "#!/bin/sh\n")
    write(scratch.path, _with_command(["/opt/web/bin/web", "hook"]))
    var found = previous_hook(scratch.path, service, version, _own())
    assert_true(Bool(found), "the previous hook")
    assert_equal(found.value().binary, "tree/opt/web/bin/web")
    _assert_command(found.value().args, ["hook"])
    var builtin = Scratch.new("target_previous_builtin")
    write(builtin.path, _entry())
    assert_false(Bool(previous_hook(builtin.path, service, version, _own())), "no command")
    var broken = Scratch.new("target_previous_broken")
    _put(broken.join(TARGET_FILE), "not json")
    assert_false(Bool(previous_hook(broken.path, service, version, _own())), "unreadable")
    _ = scratch^
    _ = builtin^
    _ = broken^


# Proves each kind of param becomes the TOML scalar of the same type, and a param with no value refuses the entry naming `params`.
def test_params_become_toml_scalars_and_one_without_a_value_is_refused() raises:
    var m = _manifest()
    m.params["text"] = _param(1, "hi", 0, 0.0, False)
    m.params["integer"] = _param(2, "", -7, 0.0, False)
    m.params["float"] = _param(3, "", 0, 1.5, False)
    m.params["flag"] = _param(4, "", 0, 0.0, True)
    var params = _of("/nonexistent", _entry_with(m^)).params.copy()
    assert_true(params.get("text").kind() == TomlKind.STRING)
    assert_equal(params.get("text").as_string(), "hi")
    assert_true(params.get("integer").kind() == TomlKind.INTEGER)
    assert_equal(params.get("integer").as_int(), Int64(-7))
    assert_true(params.get("float").kind() == TomlKind.FLOAT)
    assert_equal(params.get("float").as_float(), Float64(1.5))
    assert_true(params.get("flag").kind() == TomlKind.BOOLEAN)
    assert_true(params.get("flag").as_bool())
    assert_equal(len(params), 4)
    var empty = _manifest()
    empty.params["none"] = _param(0, "", 0, 0.0, False)
    assert_true(
        _refusal("/nonexistent", _entry_with(empty^)) == _invalid("params", "holds a param with no value")
    )


# Proves `min_hostkeeper` that does not parse is refused naming the key, one above the daemon's version is `DAEMON_TOO_OLD`, and one
# equal to it is accepted (the boundary).
def test_min_hostkeeper_is_judged_against_the_daemons_version() raises:
    var dir = "/nonexistent"
    var refusal = _refusal(dir, _with_min("1.x"))
    assert_equal(refusal.kind, ManifestRefusal.INVALID)
    assert_equal(refusal.key, "min_hostkeeper")
    var needs = HostkeeperVersion(UInt64(0), UInt64(1), UInt64(71))
    assert_true(_refusal(dir, _with_min("0.1.71")) == ManifestRefusal.daemon_too_old(needs, _own()))
    assert_true(_of(dir, _with_min("0.1.70")).min_hostkeeper == _own())


# Proves the hook's own settings carry over: the boot, drain and resume steps, the verify deadline, the promotion ceiling (0 is none),
# and the cleanup retries (3 when the entry does not say).
def test_the_hooks_boot_deadline_ceiling_and_retries_carry_over() raises:
    var dir = "/nonexistent"
    var plain = _of(dir, _entry()).hook.copy()
    assert_false(Bool(plain.boot))
    assert_false(Bool(plain.drain))
    assert_false(Bool(plain.resume))
    assert_false(Bool(plain.promotion_ceiling_secs))
    assert_equal(plain.cleanup_retries, UInt32(DEFAULT_CLEANUP_RETRIES))
    var h = _hook()
    h.boot = Optional[String]("boot")
    h.drain = Optional[String]("drain")
    h.resume = Optional[String]("resume")
    h.promotion_ceiling_secs = Optional[UInt64](UInt64(900))
    h.cleanup_retries = Optional[UInt32](UInt32(0))
    var hook = _of(dir, _with_hook(h^)).hook.copy()
    assert_equal(hook.boot.value(), "boot")
    assert_equal(hook.drain.value(), "drain")
    assert_equal(hook.resume.value(), "resume")
    assert_equal(hook.promotion_ceiling_secs.value(), UInt64(900))
    assert_equal(hook.cleanup_retries, UInt32(0))
    var zero = _hook()
    zero.promotion_ceiling_secs = Optional[UInt64](UInt64(0))
    assert_false(Bool(_of(dir, _with_hook(zero^)).hook.promotion_ceiling_secs))


# Proves the rollback window carries over: absent, it is none and the window is the bound of `rollback`; declared, it is that window; 0
# is none.
def test_the_hooks_rollback_window_carries_over() raises:
    var dir = "/nonexistent"
    var plain = _of(dir, _entry()).hook.copy()
    assert_false(Bool(plain.rollback_defer))
    assert_equal(plain.rollback_defer_secs(), plain.timeout_secs.rollback)
    var declared = _hook()
    declared.rollback_defer_secs = Optional[UInt64](UInt64(960))
    var hook = _of(dir, _with_hook(declared^)).hook.copy()
    assert_equal(hook.rollback_defer.value(), UInt64(960))
    assert_equal(hook.rollback_defer_secs(), UInt64(960))
    var none = _hook()
    none.rollback_defer_secs = Optional[UInt64](UInt64(0))
    assert_false(Bool(_of(dir, _with_hook(none^)).hook.rollback_defer))


# Proves a `target.json` that cannot be opened for a reason other than being absent (here its directory is a file) is an I/O error, not
# "no entry".
def test_a_target_json_under_a_file_is_an_io_error_not_no_entry() raises:
    var scratch = Scratch.new("target_under_file")
    var file = scratch.join("plain")
    _put(file, "x")
    assert_equal(_read_error(file).kind, TargetError.IO)
    _ = scratch^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
