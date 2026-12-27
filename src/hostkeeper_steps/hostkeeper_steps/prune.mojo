# =============================================================================
# prune.mojo -- pruning a package directory to the versions a host keeps
# (docs/design/hostkeeper-design.md, section 4.7, and Q14).
# =============================================================================
#
# The port of crates/hostkeeper-steps/src/prune.rs.
#
# A host keeps the version `current` names and the one `previous` names, so that a
# rollback to `previous` is a local switch with no fetch; the version its pin names; and
# the newest `Protected.newest` others, so that a switch to any of them needs no fetch
# either. After a confirmed switch every other version directory of the service is
# deleted, with its seal, except the versions the caller protects (`Protected`). Of the
# others, only a whole version (its directory and its seal) is kept for being new, and
# the newest is the one whose seal was written last: the seal is written once, when the
# version is staged, so its time is the time the version came to the host, whatever its
# name says. Two seals of the same time are ordered by the version's name, the greater
# first.
#
# The rule is a pure function, `prune_plan`, of what the directory holds (`PruneInputs`);
# `prune` reads the directory, plans, and deletes. It takes no lock: the caller holds the
# service's lock for the whole call.
#
# Deleting a version, each step durable before the next:
#
#  1. `<version>/` is opened to its owner (0700) and renamed to `.stage-prune-<16 hex>`
#     beside it, so the version is gone in one step: no reader ever sees a half-deleted
#     `<version>/`. (macOS refuses to rename a directory its caller cannot write, even to
#     a new name in the same parent; the mode of the top directory is not part of the
#     tree digest);
#  2. `<version>.seal` is removed, so no seal outlives its tree;
#  3. the renamed tree is removed bottom-up. Each directory is opened to its owner first,
#     so a read-only tree (0555) can be emptied, and no link is followed: a link inside
#     the tree is removed itself, never what it points at.
#
# A crash leaves only a `.stage-*` directory, a seal with no tree beside it, or (a crash
# between the opening and the rename) a surplus version still whole, its top directory
# 0700. The next prune deletes all three. Every step is idempotent.
#
# Deviations from the Rust:
#   * The Rust `impl Layout` block of prune.rs is free functions taking the `Layout`:
#     `prune_inputs(layout, protect)`, `prune(layout, protect)`, `prune_with(layout,
#     protect, hook)`, `delete_version(layout, version)`.
#   * A set of names (`BTreeSet<String>`) is a `List[String]` in byte order without
#     repeats; a map (`BTreeMap`) is a list of structs sorted by key (`Sealed` for the
#     seals with their time, `Failure` for what failed with its error text). A time is
#     the nanoseconds since the epoch of the entry's last modification (`mtime_ns`).
#   * The `at` callback of `prune_with` is a `PruneHook` (Mojo has no closure that can
#     change state the test reads): `at(mut self, step)` raises an `IoError` to stop the
#     deletion there. `NoPrune` is the hook that does nothing. `PruneStep` carries the
#     path of `Removing` as a text.
#   * `prune_name` is public, so that the name a version is renamed to can be pinned.
#   * komira's listing of a directory refuses an entry whose name is not UTF-8 (it raises
#     for the directory), where the Rust skips such an entry: `prune_inputs` of a package
#     directory holding one raises, and a tree holding one cannot be removed.
# =============================================================================

from crypto import hex_lower, sha256
from libc.path_calls import FileKind

from hostkeeper_steps._sys import (
    IoError,
    _rmdir,
    chmod,
    fsync_dir,
    join,
    list_entries,
    list_names,
    lstat,
    readlink,
    rename,
    unlink,
    unlink_if_there,
)
from hostkeeper_steps.layout import Layout

comptime PRUNE_PREFIX = ".stage-prune-"
"""The prefix of the name a version directory is renamed to before it is removed. It begins with `.stage-`, which no version
can (a version does not begin with `.`), so the unpack's orphan pass removes what a crashed prune leaves."""


def _less(a: String, b: String) -> Bool:
    """Whether `a` sorts before `b` by their bytes."""
    var x = a.as_bytes()
    var y = b.as_bytes()
    for i in range(min(len(x), len(y))):
        if x[i] != y[i]:
            return x[i] < y[i]
    return len(x) < len(y)


def _contains(names: List[String], name: String) -> Bool:
    """Whether the set `names` holds `name`."""
    for i in range(len(names)):
        if names[i] == name:
            return True
    return False


def _insert(mut names: List[String], name: String):
    """Puts `name` in the set `names` (in byte order, once)."""
    var at = len(names)
    for i in range(len(names)):
        if names[i] == name:
            return
        if _less(name, names[i]):
            at = i
            break
    names.insert(at, name.copy())


struct Sealed(Copyable, Equatable, Movable):
    """A version with a seal and the time its seal was last written: the time the version was staged."""

    var version: String
    var mtime_ns: Int
    """Nanoseconds since the Unix epoch."""

    def __init__(out self, version: String, mtime_ns: Int):
        self.version = version.copy()
        self.mtime_ns = mtime_ns

    def __eq__(self, other: Self) -> Bool:
        return self.version == other.version and self.mtime_ns == other.mtime_ns

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct Failure(Copyable, Equatable, Movable):
    """What could not be removed, a version or a leftover directory, with the error."""

    var name: String
    var error: String

    def __init__(out self, name: String, error: String):
        self.name = name.copy()
        self.error = error.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.name == other.name and self.error == other.error

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct Protected(Copyable, Equatable, Movable):
    """The versions a prune keeps besides the ones `current` and `previous` name. The caller builds it; the one `Protected()`
    makes keeps nothing more."""

    var previous_releases: List[String]
    """The release an unfinished step record replaces (`updater.previous_release`): an update that is not over may still
    return to it."""
    var switch_targets: List[String]
    """The target of a switch under way: the target of an unfinished step record or force record, or the version of a
    `placed.json` entry still `pending` for the service."""
    var staged: List[String]
    """A version staged and not yet switched to that the caller keeps."""
    var pinned: List[String]
    """The version the service's pin names: kept whatever its age."""
    var newest: Int
    """How many whole versions are kept besides all of the above, the newest first."""

    def __init__(out self):
        self.previous_releases = List[String]()
        self.switch_targets = List[String]()
        self.staged = List[String]()
        self.pinned = List[String]()
        self.newest = 0

    def contains(self, version: String) -> Bool:
        """Whether `version` is protected by name: one of the sets names it. The newest are not named; `prune_plan` chooses
        them."""
        return (
            _contains(self.previous_releases, version)
            or _contains(self.switch_targets, version)
            or _contains(self.staged, version)
            or _contains(self.pinned, version)
        )

    def __eq__(self, other: Self) -> Bool:
        return (
            self.previous_releases == other.previous_releases
            and self.switch_targets == other.switch_targets
            and self.staged == other.staged
            and self.pinned == other.pinned
            and self.newest == other.newest
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct PruneInputs(Copyable, Equatable, Movable):
    """What a package directory holds, as a prune reads it."""

    var versions: List[String]
    """The version directories: real directories (not links) named as a version."""
    var seals: List[Sealed]
    """The versions with a seal `<version>.seal`, with or without a directory, sorted by version, each with the time its seal
    was last written."""
    var leftovers: List[String]
    """The directories a crashed prune left (`.stage-prune-*`)."""
    var current: Optional[String]
    """What the link `current` holds when it is a link to one plain name; none when it is missing or holds anything else."""
    var previous: Optional[String]
    """What the link `previous` holds, the same way."""
    var protected: Protected

    def __init__(out self):
        self.versions = List[String]()
        self.seals = List[Sealed]()
        self.leftovers = List[String]()
        self.current = None
        self.previous = None
        self.protected = Protected()

    def __eq__(self, other: Self) -> Bool:
        return (
            self.versions == other.versions
            and self.seals == other.seals
            and self.leftovers == other.leftovers
            and self.current == other.current
            and self.previous == other.previous
            and self.protected == other.protected
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct PrunePlan(Copyable, Equatable, Movable):
    """What a prune deletes."""

    var keep: List[String]
    """The versions kept: every version with a directory or a seal that is not deleted."""
    var delete: List[String]
    """The versions deleted, each with its directory and its seal, whichever is there."""
    var leftovers: List[String]
    """The leftover directories of a crashed prune, removed."""
    var unresolved: Bool
    """`current` or `previous` is missing or does not name a version directory: nothing can be proved surplus, and nothing is
    deleted."""

    def __init__(out self):
        self.keep = List[String]()
        self.delete = List[String]()
        self.leftovers = List[String]()
        self.unresolved = False

    def __eq__(self, other: Self) -> Bool:
        return (
            self.keep == other.keep
            and self.delete == other.delete
            and self.leftovers == other.leftovers
            and self.unresolved == other.unresolved
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct PruneReport(Copyable, Equatable, Movable):
    """What a prune did."""

    var unresolved: Bool
    """As `PrunePlan.unresolved`: nothing was deleted."""
    var kept: List[String]
    """The versions kept."""
    var deleted: List[String]
    """The versions deleted, directory and seal."""
    var failed: List[Failure]
    """What could not be removed, with the error, sorted by name. The next prune tries it again."""

    def __init__(out self):
        self.unresolved = False
        self.kept = List[String]()
        self.deleted = List[String]()
        self.failed = List[Failure]()

    def __eq__(self, other: Self) -> Bool:
        return (
            self.unresolved == other.unresolved
            and self.kept == other.kept
            and self.deleted == other.deleted
            and self.failed == other.failed
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct PruneStep(Copyable, Equatable, Movable):
    """A point of a prune's deletion, for a test that stops it there (`prune_with`)."""

    comptime MOVED: Int = 0
    """`<version>/` was renamed out of the way."""
    comptime SEAL_REMOVED: Int = 1
    """`<version>.seal` was removed."""
    comptime REMOVING: Int = 2
    """The entry at `path` of a renamed tree is about to be removed."""
    var kind: Int
    var version: String
    """The version of `MOVED` and `SEAL_REMOVED`; empty for `REMOVING`."""
    var path: String
    """The path of `REMOVING`; empty for the others."""

    def __init__(out self, kind: Int, version: String, path: String):
        self.kind = kind
        self.version = version.copy()
        self.path = path.copy()

    @staticmethod
    def moved(version: String) -> Self:
        return Self(Self.MOVED, version, String())

    @staticmethod
    def seal_removed(version: String) -> Self:
        return Self(Self.SEAL_REMOVED, version, String())

    @staticmethod
    def removing(path: String) -> Self:
        return Self(Self.REMOVING, String(), path)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.version == other.version and self.path == other.path

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


trait PruneHook(Copyable, Movable):
    """The Rust `at` callback of `prune_with`: called at each point of the deletion; an error it raises stops the deletion of
    that version there, as a crash or a failed removal would, and is reported in `failed`."""

    def at(mut self, step: PruneStep) raises IoError:
        ...


struct NoPrune(PruneHook, Copyable, Movable):
    """The hook that does nothing: `prune` and `delete_version` use it."""

    def __init__(out self):
        pass

    def at(mut self, step: PruneStep) raises IoError:
        pass


def _resolved(link: Optional[String], versions: List[String]) -> Optional[String]:
    """The link when it names a version that has a directory (a seal alone does not count)."""
    if link and _contains(versions, link.value()):
        return link.copy()
    return None


def _seal_index(seals: List[Sealed], version: String) -> Int:
    """Where in `seals` the seal of `version` is; -1 when it has none."""
    for i in range(len(seals)):
        if seals[i].version == version:
            return i
    return -1


def _newer(a: Sealed, b: Sealed) -> Bool:
    """Whether `a` is to be kept before `b`: the later seal, then the greater name."""
    if a.mtime_ns != b.mtime_ns:
        return a.mtime_ns > b.mtime_ns
    return _less(b.version, a.version)


def prune_plan(inputs: PruneInputs) -> PrunePlan:
    """The rule of design section 4.7, in order: keep the versions `current` and `previous` name; keep every protected
    version; keep the `Protected.newest` newest of the other whole versions (a directory and a seal), newest by the time of
    the seal, then by the greater name; delete every other version, its directory and its seal, whichever of the two is
    there (a seal with no directory and a directory with no seal are deleted alike); remove the leftovers of a crashed
    prune. When `current` or `previous` is missing or names no version directory, nothing is deleted and the plan is
    `unresolved`."""
    var present = inputs.versions.copy()
    for i in range(len(inputs.seals)):
        _insert(present, inputs.seals[i].version)
    var current = _resolved(inputs.current, inputs.versions)
    var previous = _resolved(inputs.previous, inputs.versions)
    var plan = PrunePlan()
    if not current or not previous:
        plan.keep = present^
        plan.unresolved = True
        return plan^
    var keep = List[String]()
    var rest = List[String]()
    for i in range(len(present)):
        var version = present[i].copy()
        if version == current.value() or version == previous.value() or inputs.protected.contains(version):
            keep.append(version^)
        else:
            rest.append(version^)
    var whole = List[Sealed]()
    for i in range(len(rest)):
        if _contains(inputs.versions, rest[i]):
            var at = _seal_index(inputs.seals, rest[i])
            if at >= 0:
                whole.append(Sealed(rest[i], inputs.seals[at].mtime_ns))
    for i in range(1, len(whole)):
        var j = i
        while j > 0 and _newer(whole[j], whole[j - 1]):
            var moved = whole[j].copy()
            whole[j] = whole[j - 1].copy()
            whole[j - 1] = moved^
            j -= 1
    for i in range(min(inputs.protected.newest, len(whole))):
        _insert(keep, whole[i].version)
    for i in range(len(rest)):
        if not _contains(keep, rest[i]):
            plan.delete.append(rest[i].copy())
    plan.keep = keep^
    plan.leftovers = inputs.leftovers.copy()
    return plan^


def _link_name(path: String) -> Optional[String]:
    """What the link at `path` holds when it is a link to one plain name, none otherwise: missing, not a link, or a target
    with a directory part. As `Path::components`: empty parts and `.` after the first are not parts, so `1/` is `1`, while
    a target that starts with `/` or `.` or is `..` is none."""
    var target: String
    try:
        target = readlink(path)
    except:
        return None
    if target.startswith("/"):
        return None
    var name = Optional[String]()
    var first = True
    for piece in target.split("/"):
        var part = String(piece)
        if first and part == ".":
            return None
        first = False
        if part.byte_length() == 0 or part == ".":
            continue
        if name or part == "..":
            return None
        name = Optional[String](part^)
    return name^


def _name_ok(layout: Layout, version: String) -> Bool:
    """Whether `version` is a name of a version of the layout."""
    try:
        layout.check_name(version)
        return True
    except:
        return False


def prune_inputs(layout: Layout, protect: Protected) raises IoError -> PruneInputs:
    """What this package directory holds, with `protect`, as `prune_plan` reads it: an error when the directory cannot be
    listed (or the layout is not a package directory: `InvalidInput`). Entries of any other name (`current.tmp`, an unpack's
    `.stage-*` or `.<version>.seal.tmp`, a link or a file named as a version) are not read and never touched."""
    layout.expect_package()
    var inputs = PruneInputs()
    inputs.current = _link_name(layout.current_path())
    inputs.previous = _link_name(layout.previous_path())
    inputs.protected = protect.copy()
    var entries = list_entries(layout.dir())
    for i in range(len(entries)):
        var name = entries[i].path.copy()
        var is_dir = entries[i].stat.kind == FileKind.DIRECTORY
        if name.startswith(PRUNE_PREFIX):
            if is_dir:
                _insert(inputs.leftovers, name)
            continue
        if name.endswith(".seal"):
            var version = String(name[byte = 0 : name.byte_length() - 5])
            if not is_dir and _name_ok(layout, version):
                inputs.seals.append(Sealed(version, entries[i].stat.mtime_ns))
            continue
        if is_dir and _name_ok(layout, name):
            _insert(inputs.versions, name)
    return inputs^


def prune_name(version: String) -> String:
    """The name `version`'s directory is renamed to: `PRUNE_PREFIX` and 16 hex digits of the SHA-256 of the version, short
    enough for any version a name can hold."""
    var digest = sha256(version.as_bytes())
    return String(PRUNE_PREFIX) + hex_lower(Span(digest)[0:8])


def _remove_tree[H: PruneHook](path: String, mut hook: H) raises IoError:
    """Removes `path` and everything below it, never following a link; nothing there is fine. A directory is opened to its
    owner before it is listed, so a read-only tree can be emptied. `hook` is called before each entry goes."""
    var found = lstat(path)
    if not found:
        return
    if found.value().kind != FileKind.DIRECTORY:
        hook.at(PruneStep.removing(path))
        unlink(path)
        return
    chmod(path, 0o700)
    for name in list_names(path):
        _remove_tree(join(path, name), hook)
    hook.at(PruneStep.removing(path))
    _rmdir(path)


def _delete_version[H: PruneHook](layout: Layout, version: String, mut hook: H) raises IoError:
    """The three steps of deleting `version`: its directory renamed out of the way, its seal removed, the renamed tree
    removed; each durable before the next."""
    var dir = layout.version_path(version)
    var moved = join(layout.dir(), prune_name(version))
    var is_dir = False
    try:
        var found = lstat(dir)
        is_dir = Bool(found) and found.value().kind == FileKind.DIRECTORY
    except:
        pass
    if is_dir:
        _remove_tree(moved, hook)
        chmod(dir, 0o700)
        rename(dir, moved)
        fsync_dir(layout.dir())
        hook.at(PruneStep.moved(version))
    _ = unlink_if_there(layout.seal_path(version))
    fsync_dir(layout.dir())
    hook.at(PruneStep.seal_removed(version))
    _remove_tree(moved, hook)
    fsync_dir(layout.dir())


def _fail(mut report: PruneReport, name: String, error: String):
    """Notes that `name` failed with `error`, in the order of the names."""
    var at = len(report.failed)
    for i in range(len(report.failed)):
        if _less(name, report.failed[i].name):
            at = i
            break
    report.failed.insert(at, Failure(name, error))


def prune_with[H: PruneHook](layout: Layout, protect: Protected, mut hook: H) raises IoError -> PruneReport:
    """Deletes every version of this package directory but those `current` and `previous` name, those `protect` names and the
    newest it keeps (`prune_plan`). A version that cannot be removed is in the report's `failed`, and the others are still
    deleted; an error is only a directory that cannot be listed, with nothing deleted. For a package directory only
    (`InvalidInput` otherwise). The caller holds the service's lock. `hook` is called at each point of the deletion: an error
    it raises stops the deletion of that version there, as a crash or a failed removal would, and is reported in `failed`."""
    var plan = prune_plan(prune_inputs(layout, protect))
    var report = PruneReport()
    report.unresolved = plan.unresolved
    report.kept = plan.keep.copy()
    for i in range(len(plan.leftovers)):
        try:
            _remove_tree(join(layout.dir(), plan.leftovers[i]), hook)
        except e:
            _fail(report, plan.leftovers[i], String(e))
    for i in range(len(plan.delete)):
        try:
            _delete_version(layout, plan.delete[i], hook)
            report.deleted.append(plan.delete[i].copy())
        except e:
            _fail(report, plan.delete[i], String(e))
    return report^


def prune(layout: Layout, protect: Protected) raises IoError -> PruneReport:
    """`prune_with` and a hook that does nothing."""
    var hook = NoPrune()
    return prune_with(layout, protect, hook)


def delete_version(layout: Layout, version: String) raises IoError:
    """Deletes version `version` of this package directory, whoever names it: its directory renamed out of the way, its seal
    removed, the renamed tree removed, each durable before the next (`prune` does the same for every surplus version).
    Idempotent: a version already gone, or gone but its seal, is finished. The caller holds the service's lock and has made
    sure no link names `version`. For a package directory only (`InvalidInput` otherwise); a `version` that is not a name of
    one is refused before anything is touched."""
    layout.expect_package()
    layout.check_name(version)
    var hook = NoPrune()
    _delete_version(layout, version, hook)
