# =============================================================================
# test_prune.mojo -- pruning a package directory to `current` and `previous`
# (design section 4.7): the rule, a pure function of what the directory holds, and
# the deletion, which renames a version out of the way, removes its seal, then
# removes its tree, never following a link. These keep no newest others
# (`Protected.newest` is 0); the newest and the pin are test_prune_newest.mojo.
# =============================================================================
#
# The port of crates/hostkeeper-steps/tests/prune.rs. Not ported:
# `a_name_that_is_not_utf8_is_left_alone`: komira's directory listing refuses an entry
# whose name is not UTF-8 (the whole listing raises), where the Rust skips such an
# entry, so the behaviour it proves does not exist in the port (the deviation is in the
# header of prune.mojo).
#
# A test that checks a staged tree (`Layout.check_tree`) passes only where the scratch
# directory and every directory above it are closed to group and others and owned by
# this user or root (the check refuses any other place, as it should); where that is not
# so the check says why and is left out (`_place_is_open`); the deletions are asserted
# either way.
#
# New in the Mojo port: `prune_name` (the name of a renamed tree, pinned against the
# SHA-256 of the version), the `link_name` forms of a link's target (`1/`, `./2`, `..`),
# the equality of a step, and the texts of the report of a prune that failed.
#
# No fixture file is read.
# =============================================================================

from byte_buffer.file_identity import set_file_mtime_ns
from libc.path_calls import FileKind
from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_steps._sys import (
    IoError,
    _rmdir,
    chmod,
    geteuid,
    join,
    list_entries,
    list_names,
    lstat,
    mkdir,
    mkdir_p,
    read_text,
    readlink,
    symlink,
    unlink,
)
from hostkeeper_steps.artifact import tree_digest
from hostkeeper_steps.fakes import scratch
from hostkeeper_steps.layout import Layout
from hostkeeper_steps.prune import (
    PRUNE_PREFIX,
    Failure,
    Protected,
    PruneHook,
    PruneInputs,
    PrunePlan,
    PruneReport,
    PruneStep,
    Sealed,
    delete_version,
    prune,
    prune_inputs,
    prune_name,
    prune_plan,
    prune_with,
)
from hostkeeper_steps.seal import Seal

comptime PACKAGE = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"


def _set(*items: String) -> List[String]:
    """The names, as a set: in the order given, which is byte order."""
    var out = List[String]()
    for i in range(len(items)):
        out.append(items[i])
    return out^


def _joined(names: List[String]) -> String:
    """The names as one text."""
    var out = String()
    for i in range(len(names)):
        out += names[i] + "|"
    return out^


def _same(actual: List[String], expected: List[String], what: String) raises:
    """The two lists name the same, in the same order."""
    assert_equal(_joined(actual), _joined(expected), what)


def _put(path: String, text: String) raises:
    """Writes the file `path` with `text`."""
    with open(path, "w") as f:
        f.write(text)


def _package(base: String, service: String) raises -> Layout:
    """The package directory `<base>/<service>`, made."""
    var layout = Layout.package(join(base, service))
    mkdir_p(layout.dir())
    return layout^


def _version(layout: Layout, version: String) raises -> String:
    """Version `version` of `layout` as an unpack leaves it: `bin/x` and `manifest.toml`, a directory `bin/lib` of mode 0555,
    the tree 0555, sealed. Returns the tree's path."""
    var dir = layout.version_path(version)
    mkdir_p(join(dir, "bin/lib"))
    _put(join(dir, "bin/x"), "the binary of " + version)
    _put(join(dir, "bin/lib/y"), "a library")
    _put(join(dir, "manifest.toml"), "schema = 1\n")
    chmod(join(dir, "bin/x"), 0o555)
    chmod(join(dir, "bin/lib/y"), 0o444)
    chmod(join(dir, "manifest.toml"), 0o444)
    chmod(join(dir, "bin/lib"), 0o555)
    chmod(join(dir, "bin"), 0o555)
    chmod(dir, 0o555)
    var seal = Seal.new(tree_digest(dir), String(PACKAGE))
    _put(layout.seal_path(version), seal.to_json())
    return dir^


def _link(layout: Layout, name: String, target: String) raises:
    """Makes the link `name` of the package directory point at `target`."""
    var path = join(layout.dir(), name)
    try:
        unlink(path)
    except:
        pass
    symlink(target, path)


def _holding(layout: Layout, versions: List[String], current: String, previous: String) raises:
    """`layout` holds `versions`, each sealed, `current` names `current` and `previous` names `previous`."""
    for i in range(len(versions)):
        _ = _version(layout, versions[i])
    _link(layout, "current", current)
    _link(layout, "previous", previous)


def _names(layout: Layout) raises -> List[String]:
    """The names in the package directory, sorted."""
    return list_names(layout.dir())


def _kind_text(kind: FileKind) -> String:
    if kind == FileKind.DIRECTORY:
        return "dir"
    if kind == FileKind.SYMLINK:
        return "link"
    return "file"


def _snapshot(dir: String) raises -> String:
    """Every entry below `dir` with its kind and, for a file, its bytes, for a link its target: what a test compares to show
    that nothing changed."""
    var out = String()
    var entries = list_entries(dir)
    for i in range(len(entries)):
        var path = join(dir, entries[i].path)
        var kind = entries[i].stat.kind
        out += path + " " + _kind_text(kind)
        if kind == FileKind.REGULAR:
            out += " " + read_text(path)
        elif kind == FileKind.SYMLINK:
            out += " -> " + readlink(path)
        out += "\n"
        if kind == FileKind.DIRECTORY:
            out += _snapshot(path)
    return out^


def _place_is_open(dir: String) raises -> Bool:
    """Whether `dir`, or a directory above it, is not a directory closed to group and others and owned by this user or
    root: `check_tree` cannot pass there. Says why, as a skip does."""
    var me = geteuid()
    var parts = List[String]()
    for piece in dir.split("/"):
        var part = String(piece)
        if part.byte_length() > 0:
            parts.append(part^)
    var at = String("/")
    var i = 0
    while True:
        var found = lstat(at)
        var closed = False
        if found:
            var st = found.value()
            closed = st.kind == FileKind.DIRECTORY and (st.mode & 0o022) == 0 and (st.uid == me or st.uid == 0)
        if not closed:
            print("skipped the tree check: " + at + " is not a directory closed to group and others and owned by this user or root")
            return True
        if i == len(parts):
            return False
        at = join(at, parts[i])
        i += 1


def _whole(layout: Layout, version: String) raises:
    """`check_tree` passes for `version`, where the place lets it."""
    if _place_is_open(layout.dir()):
        return
    layout.check_tree(version)


def _seals(*names: String) -> List[Sealed]:
    """`names`, each sealed at the same time (the epoch), in the order given."""
    var out = List[Sealed]()
    for i in range(len(names)):
        out.append(Sealed(names[i], 0))
    return out^


def _plan(
    versions: List[String],
    seals: List[Sealed],
    current: Optional[String],
    previous: Optional[String],
    var protected: Protected,
) -> PrunePlan:
    """What the rule plans for `versions` with directories, `seals`, the links and `protected`, with one leftover."""
    var inputs = PruneInputs()
    inputs.versions = versions.copy()
    inputs.seals = seals.copy()
    inputs.leftovers = _set(".stage-prune-0011223344556677")
    inputs.current = current.copy()
    inputs.previous = previous.copy()
    inputs.protected = protected^
    return prune_plan(inputs)


def _prune_err(layout: Layout) -> Optional[IoError]:
    """The error `prune` fails with; none when it prunes."""
    try:
        _ = prune(layout, Protected())
    except e:
        return Optional[IoError](e.copy())
    return None


def _delete_err(layout: Layout, version: String) -> Optional[IoError]:
    """The error `delete_version` fails with; none when it deletes."""
    try:
        delete_version(layout, version)
    except e:
        return Optional[IoError](e.copy())
    return None


# Proves the rule keeps what `current` and `previous` name and the protected, and deletes the rest: with `current` naming C and
# `previous` B, the release of an unfinished record D, the target of a switch under way E and a staged version H are kept with
# them; A (directory and seal), F (a seal with no directory) and G (a directory with no seal) are deleted whole; the leftover
# of a crashed prune is removed; one link naming both keeps one version. Catches a rule that keeps by name rather than by
# link, forgets one of the three protections, or keeps half of a version.
def test_the_rule_keeps_current_previous_and_the_protected_and_deletes_the_rest() raises:
    var protected = Protected()
    protected.previous_releases = _set("D")
    protected.switch_targets = _set("E")
    protected.staged = _set("H")
    var planned = _plan(
        _set("A", "B", "C", "D", "E", "G", "H"),
        _seals("A", "B", "C", "D", "E", "F", "H"),
        Optional[String]("C"),
        Optional[String]("B"),
        protected^,
    )
    var expected = PrunePlan()
    expected.keep = _set("B", "C", "D", "E", "H")
    expected.delete = _set("A", "F", "G")
    expected.leftovers = _set(".stage-prune-0011223344556677")
    expected.unresolved = False
    assert_true(planned == expected)
    assert_false(planned != expected)

    var one_link = _plan(
        _set("A", "B"), _seals("A", "B"), Optional[String]("B"), Optional[String]("B"), Protected()
    )
    _same(one_link.keep, _set("B"), "one link keeps")
    _same(one_link.delete, _set("A"), "one link deletes")


def _unresolved_case(current: Optional[String], previous: Optional[String]) raises:
    var planned = _plan(
        _set("A", "B", "C"), _seals("A", "B", "C", "F"), current, previous, Protected()
    )
    var expected = PrunePlan()
    expected.keep = _set("A", "B", "C", "F")
    expected.unresolved = True
    assert_true(planned == expected)


# Proves a link the rule cannot resolve plans nothing deleted, not even a leftover, and says `unresolved`: `current` or
# `previous` missing, or naming a version with no directory (only a seal, or nothing). Catches a rule that takes a link it
# cannot resolve for "everything is surplus".
def test_the_rule_deletes_nothing_when_a_link_does_not_resolve() raises:
    _unresolved_case(None, Optional[String]("B"))
    _unresolved_case(Optional[String]("C"), None)
    _unresolved_case(Optional[String]("Z"), Optional[String]("B"))
    _unresolved_case(Optional[String]("C"), Optional[String]("F"))


# Proves each kind of protection holds by itself, the pin's included, and that a count of newest versions names none. Catches
# a protection that holds for one kind only.
def test_protected_holds_each_of_its_kinds() raises:
    var protected = Protected()
    protected.previous_releases = _set("1")
    protected.switch_targets = _set("2")
    protected.staged = _set("3")
    protected.pinned = _set("4")
    protected.newest = 9
    assert_true(protected.contains("1"))
    assert_true(protected.contains("2"))
    assert_true(protected.contains("3"))
    assert_true(protected.contains("4"))
    assert_false(protected.contains("5"))
    var other = protected.copy()
    assert_true(protected == other)
    other.newest = 8
    assert_true(protected != other)


# Proves a prune leaves no seal or tree of a doomed version, touches no name that is not a version, and does not fail on a
# read-only tree: of A, B and C with `current` C and `previous` B, A and its seal go, a seal with no directory X and a directory
# with no seal Y go, a leftover directory of a crashed prune goes, and an unpack's staging directory, a temporary seal, the
# links' temporary names, a file and a link named as versions, a directory named as a seal stay as they were. Catches a prune
# that leaves part of a version or reads a name as what it is not.
def test_a_prune_deletes_each_surplus_version_whole_and_nothing_else() raises:
    var base = scratch(test_tmpdir(), "pr_surplus")
    var layout = _package(base, "web")
    _holding(layout, _set("A", "B", "C"), "C", "B")
    _put(layout.seal_path("X"), "a seal with no tree")
    mkdir(layout.version_path("Y"))
    _put(join(layout.version_path("Y"), "f"), "a tree with no seal")
    var leftover = join(layout.dir(), ".stage-prune-0011223344556677")
    mkdir_p(join(leftover, "bin"))
    chmod(join(leftover, "bin"), 0o555)
    var dir = layout.dir()
    mkdir(join(dir, ".stage-0123"))
    _put(join(dir, ".Q.seal.tmp"), "an unpack's temporary seal")
    _put(join(dir, ".stage-prune-file"), "not a directory")
    symlink("C", join(dir, "current.tmp"))
    _put(join(dir, "W"), "a file named as a version")
    symlink("B", join(dir, "V"))
    mkdir(join(dir, "U.seal"))

    var report = prune(layout, Protected())

    var expected = PruneReport()
    expected.unresolved = False
    expected.kept = _set("B", "C")
    expected.deleted = _set("A", "X", "Y")
    assert_true(report == expected)
    var left = _set(
        ".Q.seal.tmp",
        ".stage-0123",
        ".stage-prune-file",
        "B",
        "B.seal",
        "C",
        "C.seal",
        "U.seal",
        "V",
        "W",
        "current",
        "current.tmp",
        "previous",
    )
    _same(_names(layout), left, "what is left")
    assert_equal(layout.current().value(), "C")
    assert_equal(layout.previous().value(), "B")
    _whole(layout, "B")
    _whole(layout, "C")


def _break_dangling(layout: Layout, which: Int) raises:
    if which == 0:
        unlink(layout.current_path())
    elif which == 1:
        _link(layout, "current", "Z")
    elif which == 2:
        _link(layout, "previous", "../other/B")
    else:
        unlink(layout.previous_path())
        _put(layout.previous_path(), "B")


# Proves a `current` or `previous` a prune cannot resolve deletes nothing: `current` missing, `current` naming a version with
# no tree, `previous` with a directory part, and `previous` not a link each leave every tree and seal as it was, with the report
# `unresolved`. Catches a prune that reads a link it cannot resolve as "everything is surplus".
def test_a_dangling_current_or_previous_deletes_nothing() raises:
    for which in range(4):
        var base = scratch(test_tmpdir(), "pr_dangling")
        var layout = _package(base, "web")
        _holding(layout, _set("A", "B", "C"), "C", "B")
        _break_dangling(layout, which)
        var before = _snapshot(layout.dir())
        var report = prune(layout, Protected())
        assert_true(report.unresolved, String(which))
        _same(report.kept, _set("A", "B", "C"), String(which))
        assert_equal(len(report.deleted), 0, String(which))
        assert_equal(_snapshot(layout.dir()), before, String(which))


# Proves a deletion never follows a link out of the version directory: a surplus tree holding a link to a sibling service's
# directory, a link to `..` and a link to a file of a kept version is removed, and the sibling's tree, the package directory
# and the kept version are intact. Catches a deletion that follows a link.
def test_prune_stays_inside_the_version_directory() raises:
    var base = scratch(test_tmpdir(), "pr_links")
    var layout = _package(base, "web")
    var sibling = _package(base, "db")
    _holding(sibling, _set("1"), "1", "1")
    _holding(layout, _set("B", "C"), "C", "B")
    var doomed = layout.version_path("A")
    mkdir_p(join(doomed, "bin"))
    symlink(sibling.dir(), join(doomed, "bin/sibling"))
    symlink("..", join(doomed, "bin/up"))
    symlink(join(layout.version_path("C"), "bin/x"), join(doomed, "x"))
    chmod(join(doomed, "bin"), 0o555)
    chmod(doomed, 0o555)
    var sibling_before = _snapshot(sibling.dir())

    var report = prune(layout, Protected())

    _same(report.deleted, _set("A"), "deleted")
    assert_equal(_snapshot(sibling.dir()), sibling_before)
    _same(_names(layout), _set("B", "B.seal", "C", "C.seal", "current", "previous"), "what is left")
    _whole(layout, "C")
    assert_equal(lstat(layout.version_path("C")).value().mode & 0o777, 0o555)


# Proves a prune is per service: two services with three versions each, and the prune of one leaves the other exactly as it
# was. Catches a prune that shares one scan between services.
def test_prune_is_per_service() raises:
    var base = scratch(test_tmpdir(), "pr_per_service")
    var web = _package(base, "web")
    var db = _package(base, "db")
    _holding(web, _set("1", "2", "3"), "3", "2")
    _holding(db, _set("1", "2", "3"), "3", "2")
    var db_before = _snapshot(db.dir())

    var report = prune(web, Protected())

    _same(report.deleted, _set("1"), "deleted")
    _same(_names(web), _set("2", "2.seal", "3", "3.seal", "current", "previous"), "web")
    assert_equal(_snapshot(db.dir()), db_before)


def _crash_rig(name: String) raises -> Layout:
    """The doomed version of the crash tests: `web` holding 1, 2 and 3, `current` 3, `previous` 2."""
    var layout = _package(scratch(test_tmpdir(), name), "web")
    _holding(layout, _set("1", "2", "3"), "3", "2")
    return layout^


struct _StopAt(PruneHook, Copyable, Movable):
    """Stops a deletion where a crash would: `MOVED` after the rename of version 1, `SEAL_REMOVED` after its seal, and
    `REMOVING` at the third entry of a tree removed."""

    var at_kind: Int
    var seen: Int

    def __init__(out self, at_kind: Int):
        self.at_kind = at_kind
        self.seen = 0

    def at(mut self, step: PruneStep) raises IoError:
        var stop = False
        if self.at_kind == PruneStep.REMOVING:
            if step.kind == PruneStep.REMOVING:
                self.seen += 1
            stop = self.seen == 3
        else:
            stop = step.kind == self.at_kind and step.version == "1"
        if stop:
            raise IoError.other("crash")


# Proves a crash leaves no half-deleted version and no state the next prune cannot finish: a prune stopped after the rename of
# the doomed version, after its seal is removed, and after half its tree is removed leaves `1/` absent (never partial), one
# leftover directory, trees 2 and 3 whole, and the next prune ends where a prune that did not crash ends. Catches a crash that
# leaves a half-deleted version or a seal naming a tree that is half gone.
def test_a_crash_mid_prune_is_finished_by_the_next_prune() raises:
    var uncrashed = _crash_rig("pr_uncrashed")
    var reference = prune(uncrashed, Protected())
    var finished = _names(uncrashed)
    _same(finished, _set("2", "2.seal", "3", "3.seal", "current", "previous"), "uncrashed")

    var stops = List[Int]()
    stops.append(PruneStep.MOVED)
    stops.append(PruneStep.SEAL_REMOVED)
    stops.append(PruneStep.REMOVING)
    for which in range(len(stops)):
        var layout = _crash_rig("pr_crash")
        var hook = _StopAt(stops[which])
        var crashed = prune_with(layout, Protected(), hook)
        assert_equal(len(crashed.failed), 1, String(which))
        assert_equal(crashed.failed[0].name, "1", String(which))
        assert_equal(crashed.failed[0].error, "crash", String(which))
        assert_false(Bool(lstat(layout.version_path("1"))), String(which))
        var leftovers = 0
        var names = _names(layout)
        for i in range(len(names)):
            if names[i].startswith(PRUNE_PREFIX):
                leftovers += 1
        assert_equal(leftovers, 1, String(which))
        _whole(layout, "2")
        _whole(layout, "3")

        var again = prune(layout, Protected())
        assert_equal(len(again.failed), 0, String(which))
        _same(_names(layout), finished, String(which))
        _same(again.kept, reference.kept, String(which))


struct _Refuse(PruneHook, Copyable, Movable):
    """Refuses to remove the leftover `.stage-prune-ffffffffffffffff`."""

    def __init__(out self):
        pass

    def at(mut self, step: PruneStep) raises IoError:
        if step.kind == PruneStep.REMOVING and step.path.endswith(".stage-prune-ffffffffffffffff"):
            raise IoError.other("refused")


# Proves a failed removal is reported and does not stop the others: a version whose seal is a directory cannot have it removed
# and is reported with the error, another surplus version is still deleted, a leftover that cannot be removed is reported by
# its name (first: the names are in order), and the next prune, once the cause is gone, deletes what is left. Catches a failed
# removal that stops the others, goes unreported, or is not tried again.
def test_a_removal_that_fails_is_reported_and_the_others_are_deleted() raises:
    var layout = _package(scratch(test_tmpdir(), "pr_fails"), "web")
    _holding(layout, _set("1", "2", "3", "4"), "4", "3")
    unlink(layout.seal_path("1"))
    mkdir(layout.seal_path("1"))
    mkdir(join(layout.dir(), ".stage-prune-ffffffffffffffff"))

    var hook = _Refuse()
    var report = prune_with(layout, Protected(), hook)

    _same(report.deleted, _set("2"), "deleted")
    assert_equal(len(report.failed), 2)
    assert_equal(report.failed[0].name, ".stage-prune-ffffffffffffffff")
    assert_equal(report.failed[0].error, "refused")
    assert_equal(report.failed[1].name, "1")
    assert_true(report.failed[1].error.byte_length() > 0)
    assert_false(Bool(lstat(layout.version_path("1"))))
    assert_true(report.failed[0] == Failure(".stage-prune-ffffffffffffffff", "refused"))
    assert_true(report.failed[0] != report.failed[1])

    # The cause is gone: the seal that was a directory is removed.
    _rmdir(layout.seal_path("1"))
    var again = prune(layout, Protected())
    assert_equal(len(again.failed), 0)
    _same(_names(layout), _set("3", "3.seal", "4", "4.seal", "current", "previous"), "what is left")


# Proves a long version name does not defeat a prune: a version of 245 bytes, the longest a package directory takes (its
# temporary seal `.<version>.seal.tmp` fits a name of 255 bytes), is renamed under a short name (the prefix and the version
# would not fit) and deleted. Catches a renamed name built from the version.
def test_a_version_with_the_longest_name_is_pruned() raises:
    var layout = _package(scratch(test_tmpdir(), "pr_long"), "web")
    var long = String()
    for _ in range(245):
        long += "a"
    _holding(layout, _set(long, "2", "3"), "3", "2")
    var report = prune(layout, Protected())
    _same(report.deleted, _set(long), "deleted")
    _same(_names(layout), _set("2", "2.seal", "3", "3.seal", "current", "previous"), "what is left")


# Proves a prune of the wrong kind of directory is refused, and one of a directory that is not there fails: the updater's
# binary directory is refused with `InvalidInput`, and a package directory that cannot be listed is `NotFound` with nothing
# done. Catches a prune of the binary directory and a missing directory that is read as empty.
def test_a_prune_is_refused_for_a_binary_directory_and_fails_on_a_missing_one() raises:
    var base = scratch(test_tmpdir(), "pr_kinds")
    var refused = _prune_err(Layout.new(join(base, "bin")))
    assert_true(Bool(refused))
    assert_equal(refused.value().kind, IoError.INVALID_INPUT)
    var failed = _prune_err(Layout.package(join(base, "missing")))
    assert_true(Bool(failed))
    assert_equal(failed.value().kind, IoError.NOT_FOUND)


# Proves a single-version deletion removes the tree and the seal of that version alone: every other version, link and seal is
# as it was, and repeating the call, or deleting a version the directory never held, changes nothing. Catches a deletion that
# leaves part of a version or touches another.
def test_delete_version_removes_the_tree_and_the_seal_of_that_version_alone() raises:
    var layout = _package(scratch(test_tmpdir(), "pr_delete"), "web")
    _holding(layout, _set("1", "2", "3"), "3", "2")
    delete_version(layout, "1")
    _same(_names(layout), _set("2", "2.seal", "3", "3.seal", "current", "previous"), "after one")
    var kept = _snapshot(layout.dir())
    delete_version(layout, "1")
    delete_version(layout, "9")
    assert_equal(_snapshot(layout.dir()), kept)


struct _CrashAfterMove(PruneHook, Copyable, Movable):
    """Stops a deletion after the rename of any version."""

    def __init__(out self):
        pass

    def at(mut self, step: PruneStep) raises IoError:
        if step.kind == PruneStep.MOVED:
            raise IoError.other("crash after the rename")


# Proves a deletion a crash cut short is finished by the next call: a version whose tree was already renamed away (a crash after
# the rename), one whose seal is gone but whose tree is whole, and a tree left under the temporary name are each deleted whole
# by a repeat. Catches a deletion that does not finish what a crash left.
def test_delete_version_finishes_what_a_crash_left() raises:
    var layout = _package(scratch(test_tmpdir(), "pr_delete_crash"), "web")
    _holding(layout, _set("1", "2", "3"), "3", "2")
    var hook = _CrashAfterMove()
    var report = prune_with(layout, Protected(), hook)
    assert_equal(len(report.failed), 1)
    var names = _names(layout)
    var left = False
    for i in range(len(names)):
        if names[i].startswith(PRUNE_PREFIX):
            left = True
    assert_true(left)
    delete_version(layout, "1")
    _same(_names(layout), _set("2", "2.seal", "3", "3.seal", "current", "previous"), "after 1")

    unlink(layout.seal_path("2"))
    delete_version(layout, "2")
    _same(_names(layout), _set("3", "3.seal", "current", "previous"), "after 2")


# Proves a deletion never follows a link out of the tree and refuses a name that is not a version: a link inside the tree is
# removed and its target is left, and a version with a path part is refused (`InvalidInput`) before anything is touched, as is
# a binary directory. Catches a deletion that follows a link, or accepts a bad name.
def test_delete_version_never_follows_a_link_and_refuses_a_bad_name_and_a_binary_directory() raises:
    var base = scratch(test_tmpdir(), "pr_delete_refused")
    var layout = _package(base, "web")
    _holding(layout, _set("1", "2"), "2", "1")
    var outside = join(base, "outside")
    mkdir(outside)
    _put(join(outside, "keep"), "kept")
    var dir = layout.version_path("1")
    chmod(dir, 0o755)
    symlink(outside, join(dir, "escape"))
    delete_version(layout, "1")
    assert_equal(read_text(join(outside, "keep")), "kept")

    var before = _snapshot(layout.dir())
    var bad = _set("../2", "", ".", "a/b")
    for i in range(len(bad)):
        var error = _delete_err(layout, bad[i])
        assert_true(Bool(error), bad[i])
        assert_equal(error.value().kind, IoError.INVALID_INPUT, bad[i])
    assert_equal(_snapshot(layout.dir()), before)

    var refused = _delete_err(Layout.new(join(base, "bin")), "1")
    assert_true(Bool(refused))
    assert_equal(refused.value().kind, IoError.INVALID_INPUT)


def _at(secs: Int) -> Int:
    """The second `secs` after the epoch, in nanoseconds."""
    return secs * 1000000000


# Proves the inputs of a prune are read from what the entries are, not from names: a version is a real directory, a seal is
# anything but a directory named `<version>.seal`, read with the time it was last written (to the nanosecond), and the links
# are read as their plain targets. Catches inputs read from names.
def test_the_inputs_are_read_from_what_the_entries_are() raises:
    var layout = _package(scratch(test_tmpdir(), "pr_inputs"), "web")
    _holding(layout, _set("1", "2"), "2", "1")
    _put(layout.seal_path("3"), "")
    symlink("1", join(layout.dir(), "4"))
    assert_true(set_file_mtime_ns(layout.seal_path("1"), _at(30)))
    assert_true(set_file_mtime_ns(layout.seal_path("2"), _at(10)))
    assert_true(set_file_mtime_ns(layout.seal_path("3"), _at(20)))
    var protected = Protected()
    protected.staged = _set("9")

    var inputs = prune_inputs(layout, protected)

    var expected = PruneInputs()
    expected.versions = _set("1", "2")
    expected.seals.append(Sealed("1", _at(30)))
    expected.seals.append(Sealed("2", _at(10)))
    expected.seals.append(Sealed("3", _at(20)))
    expected.current = Optional[String]("2")
    expected.previous = Optional[String]("1")
    expected.protected = protected.copy()
    assert_true(inputs == expected)
    assert_true(inputs != PruneInputs())
    assert_true(inputs.seals[0] != inputs.seals[1])


# Proves a link's target is a plain name when it is one name however it is written (`1/`) and none when it has a directory
# part, a leading `.`, `..` or is absolute. Catches a target with a directory part read as a version.
def test_a_links_target_is_one_plain_name_or_nothing() raises:
    var layout = _package(scratch(test_tmpdir(), "pr_link_names"), "web")
    _holding(layout, _set("1", "2"), "2", "1")
    var targets = _set("1/", "./2", "..", "/abs", "2/x", "1//", "a/./b")
    var names = _set("1", "", "", "", "", "1", "")
    for i in range(len(targets)):
        _link(layout, "current", targets[i])
        var inputs = prune_inputs(layout, Protected())
        if names[i].byte_length() == 0:
            assert_false(Bool(inputs.current), targets[i])
        else:
            assert_equal(inputs.current.value(), names[i], targets[i])


# Proves a renamed tree's name is the prefix and the first 8 bytes of the SHA-256 of the version in lower-case hex, and that a
# step compares by its kind and what it names. Catches a name built from the version itself, or from other digits.
def test_the_renamed_name_is_the_prefix_and_eight_bytes_of_the_digest() raises:
    assert_equal(prune_name("1"), ".stage-prune-6b86b273ff34fce1")
    assert_equal(prune_name(""), ".stage-prune-e3b0c44298fc1c14")
    assert_true(PruneStep.moved("1") == PruneStep.moved("1"))
    assert_true(PruneStep.moved("1") != PruneStep.moved("2"))
    assert_true(PruneStep.moved("1") != PruneStep.seal_removed("1"))
    assert_true(PruneStep.removing("/a") == PruneStep.removing("/a"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
