# =============================================================================
# test_runnable_follow.mojo -- the updater's own update to and from a runnable directory version
# (docs/design/mojo-hostkeeper.md, step H33): the follow-on, the hand-over and what a version in place holds.
# =============================================================================
#
# The port of the last five tests of crates/hostkeeper-steps/tests/selfupdate/runnable.rs (the layout
# tests are test_runnable_layout.mojo), under the Rust test names: the follow-on of a release with `lib/`
# beside its binary stages a runnable directory and the old binary's start execs its program by its own path; a
# rollback crosses the two kinds both ways; a version in place of another shape or other bytes is refused (and `holds`
# says so); a `lib` that is not a directory of files is refused by name before anything is staged
# (`Staged.check_libs`); and a binary directory a release of one file wrote is updated to a runnable directory.
#
# A test that stages a release (`Staged.check`) passes only where the scratch directory and every directory above it are
# closed to group and others and owned by this user or root; where that is not so the test says why and stops
# (`_place_is_open`), as in test_selfupdate.mojo.
#
# New in the Mojo port: the text of `ArtifactError.NOT_LIBRARIES`.
#
# No fixture file is read.
# =============================================================================

from libc.path_calls import FileKind
from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_hook import Step, Verdict

from hostkeeper_steps._sys import (
    IoError,
    chmod,
    geteuid,
    join,
    list_entries,
    lstat,
    mkdir,
    mkdir_p,
    read_text,
    readlink,
    real_path,
    symlink,
)
from hostkeeper_steps.artifact import ArtifactError, Staged
from hostkeeper_steps.fakes import scratch
from hostkeeper_steps.handover import AtStart, at_start
from hostkeeper_steps.layout import Layout, SelfUpdateError, Settled
from hostkeeper_steps.record import SCHEMA, Finished, HookSel, Progress, Record, State
from hostkeeper_steps.record_store import RecordStore
from hostkeeper_steps.selfupdate import FollowOn, follow_on, settle

comptime UPDATER = "bin/updater"
"""The updater binary of a release, in its own staged tree."""


def _dir(name: String) raises -> String:
    """A new empty directory of the test, at its real path and at 0755."""
    var dir = real_path(scratch(test_tmpdir(), "rf_" + name))
    chmod(dir, 0o755)
    return dir^


def _put(path: String, text: String) raises:
    """Writes the file `path` with `text`, mode 0644."""
    with open(path, "w") as f:
        f.write(text)
    chmod(path, 0o644)


def _binary(dir: String, name: String, text: String) raises -> String:
    """A file `name` of `dir` holding `text`; its path."""
    var path = join(dir, name)
    _put(path, text)
    return path^


def _mk(path: String) raises:
    """Makes the directory `path`, whose parent is there, at 0755."""
    mkdir(path)
    chmod(path, 0o755)


def _release_with_libs(
    dir: String, name: String, program: String, lib_names: List[String], lib_texts: List[String]
) raises -> Staged:
    """A release tree under `dir` whose updater binary has `program`'s text and whose `bin/lib/` holds one library per name,
    with its text, sealed."""
    var tree = join(dir, "release-" + name)
    _mk(tree)
    _mk(join(tree, "bin"))
    _mk(join(tree, "bin/lib"))
    _put(join(tree, UPDATER), program)
    for i in range(len(lib_names)):
        _put(join(tree, "bin/lib/" + lib_names[i]), lib_texts[i])
    return Staged.seal(tree)


def _release(dir: String, name: String, text: String) raises -> Staged:
    """A release tree under `dir` whose updater binary holds `text`, sealed, with no `lib`."""
    var tree = join(dir, "release-" + name)
    _mk(tree)
    _mk(join(tree, "bin"))
    _put(join(tree, UPDATER), text)
    return Staged.seal(tree)


def _place_is_open(dir: String) raises -> Bool:
    """Whether `dir`, or a directory above it, is not a directory closed to group and others and owned by this user or
    root: the tests that pass `check` cannot pass there. Says why, as a skip does."""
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
            print("skipped: " + at + " is not a directory closed to group and others and owned by this user or root")
            return True
        if i == len(parts):
            return False
        at = join(at, parts[i])
        i += 1


def _rep(text: String, n: Int) -> String:
    """`text` `n` times."""
    var out = String()
    for _ in range(n):
        out += text
    return out^


def _steps_ran(version: String) -> Record:
    """The step record of the updater's own update to `version` whose steps ran, as the runner leaves it when it holds the
    success back: `done` at `cleanup`, unfinished."""
    var progress = Progress()
    progress.committed = True
    var rec = Record(
        SCHEMA,
        "hostkeeper",
        version,
        _rep("ab", 32),
        _rep("cd", 32),
        Optional[String](_rep("ef", 32)),
        1,
        "/state/hostkeeper/params.toml",
        Step.CLEANUP,
        1,
        State.done(Optional[Int32](Int32(0)), None),
        HookSel.NEW,
        progress^,
    )
    rec.order_try = Optional[UInt64](UInt64(1))
    return rec^


def _updating(dir: String, version: String) raises -> RecordStore:
    """The step record store of `<dir>/state`, holding the updater's own update to `version` whose steps ran."""
    var state = join(dir, "state")
    mkdir_p(state)
    var store = RecordStore(state)
    store.save(_steps_ran(version))
    return store^


def _links(layout: Layout) raises -> String:
    """`current` and `previous` as one text: `<current>,<previous>`, `-` for none."""
    var current = layout.current()
    var previous = layout.previous()
    var out = String("-")
    if current:
        out = current.value()
    out += ","
    if previous:
        out += previous.value()
    else:
        out += "-"
    return out^


def _next(layout: Layout) raises -> String:
    """`next`, `-` for none."""
    var next = layout.next()
    if next:
        return next.value()
    return "-"


def _ok() -> Finished:
    return Finished(Verdict.succeeded(False), None)


def _gone(path: String) raises -> Bool:
    """Whether nothing is at `path`."""
    return not Bool(lstat(path))


def _oct(n: Int) -> String:
    """`n` in octal."""
    if n == 0:
        return String("0")
    var out = String()
    var rest = n
    while rest > 0:
        var digit = String(rest % 8)
        var joined = digit + out
        out = joined^
        rest = rest // 8
    return out^


def _walk(root: String, at: String, mut out: List[String]) raises:
    """Appends an entry text of everything below `at`, depth first, each directory in name order: `<relative name> <octal
    mode> <text>`, the text empty for what is not a regular file."""
    for entry in list_entries(at):
        var path = join(at, entry.path)
        var rel = String(path[byte = root.byte_length() + 1 :])
        var text = String()
        if entry.stat.kind == FileKind.REGULAR:
            text = read_text(path)
        out.append(rel + " " + _oct(entry.stat.mode & 0o7777) + " " + text)
        if entry.stat.kind == FileKind.DIRECTORY:
            _walk(root, path, out)


def _entries(dir: String) raises -> List[String]:
    """What the directory `dir` holds, each entry's relative name, mode and text."""
    var out = List[String]()
    _walk(dir, dir, out)
    return out^


def _same(a: List[String], b: List[String], what: String) raises:
    """Two lists of texts are equal."""
    assert_equal(len(a), len(b), what)
    for i in range(len(a)):
        assert_equal(a[i], b[i], what + " " + String(i))


def _follow(
    store: RecordStore, layout: Layout, running: String, version: String, release: Staged, binary: String = UPDATER
) raises SelfUpdateError -> FollowOn:
    """`follow_on` of the binary of the release, with no order id."""
    return follow_on(_ok(), store, layout, running, version, release, binary, Optional[String]())


def _follow_err(
    store: RecordStore, layout: Layout, running: String, version: String, release: Staged, binary: String = UPDATER
) -> Optional[SelfUpdateError]:
    """The error `follow_on` fails with; none when it does not."""
    try:
        _ = _follow(store, layout, running, version, release, binary)
    except e:
        return Optional[SelfUpdateError](e.copy())
    return None


def _holds_err(layout: Layout, version: String, program: String, libs: List[String]) -> Optional[IoError]:
    """The error `holds` fails with; none when it answers."""
    try:
        _ = layout.holds(version, program, libs)
    except e:
        return Optional[IoError](e.copy())
    return None


def _libs_err(release: Staged, binary: String) -> Optional[ArtifactError]:
    """The error `check_libs` fails with; none when it answers."""
    try:
        _ = release.check_libs(binary)
    except e:
        return Optional[ArtifactError](e.copy())
    return None


def _hand_over(layout: Layout, store: RecordStore, from_version: String, version: String) raises:
    """The old binary's start execs the new one, which then confirms itself: the hand-over of the update to `version` that
    `follow_on` left waiting, from the binary `from_version`."""
    var at = at_start(layout, store, from_version)
    assert_true(at == AtStart.exec(layout.program_path(version), 1), String(from_version) + " does not exec " + version + ": " + String(at))
    assert_true(settle(layout, store, version) == Settled.CONFIRMED)


# Catches a release with libraries staged as its program alone (the program would not load from `versions/<v>`), or handed over
# through the link: the follow-on of a release whose tree has `lib/` beside the binary stages a runnable directory, links `next`,
# and the old binary's start execs `versions/<v>/hostkeeper` by its own path; the new one's start confirms it.
def test_the_follow_on_stages_a_release_with_lib_beside_its_binary_as_a_runnable_directory() raises:
    var s = _dir("follow")
    if _place_is_open(s):
        return
    var layout = Layout.new(join(s, "bin"))
    layout.stage("v1", _binary(s, "one", "one"))
    layout.switch("v1")
    var v2 = _release_with_libs(s, "v2", "two", ["libb.dylib", "liba.dylib"], ["b", "a"])
    var store = _updating(s, "v2")
    assert_true(_follow(store, layout, "v1", "v2", v2) == FollowOn.RESTART)
    var want = List[String]()
    want.append("hostkeeper 755 two")
    want.append("lib 755 ")
    want.append("lib/liba.dylib 755 a")
    want.append("lib/libb.dylib 755 b")
    _same(_entries(join(layout.dir(), "versions/v2")), want, "entries")
    assert_equal(_next(layout), "v2")
    assert_equal(_links(layout), "v1,-")
    var exec = AtStart.exec(join(layout.dir(), "versions/v2/hostkeeper"), 1)
    assert_true(at_start(layout, store, "v1") == exec)
    assert_true(settle(layout, store, "v2") == Settled.CONFIRMED)
    assert_equal(_links(layout), "v2,v1")
    assert_equal(_next(layout), "-")


# Catches a rollback that cannot cross the two kinds: from a file version to a runnable directory, back to the file (the version
# `previous` names, not staged again and handed over to because it holds the verified binary), and forward to the runnable
# directory again (in place, whole, handed over to by its program), each a hand-over confirmed by the binary it switched to.
def test_a_rollback_from_a_runnable_directory_to_a_file_and_back_hands_over_each_way() raises:
    var s = _dir("rollback")
    if _place_is_open(s):
        return
    var layout = Layout.new(join(s, "bin"))
    var one = _binary(s, "one", "one")
    layout.stage("v1", one)
    layout.switch("v1")
    var v1 = _release(s, "v1", "one")
    var v2 = _release_with_libs(s, "v2", "two", ["liba.dylib"], ["a"])
    var froms: List[String] = ["v1", "v2", "v1"]
    var tos: List[String] = ["v2", "v1", "v2"]
    var releases = List[Staged]()
    releases.append(v2.copy())
    releases.append(v1.copy())
    releases.append(v2.copy())
    for i in range(3):
        var store = _updating(s, tos[i])
        var label = froms[i] + " to " + tos[i]
        assert_true(_follow(store, layout, froms[i], tos[i], releases[i]) == FollowOn.RESTART, label)
        _hand_over(layout, store, froms[i], tos[i])
        assert_equal(_links(layout), tos[i] + "," + froms[i], label)
    assert_equal(read_text(join(layout.dir(), "versions/v1")), "one")
    layout.check_binary("v2")


# Catches a return to a version in place that holds something else than the verified release: with a runnable directory
# `previous`, a release of that version whose library differs, that has one library more, or that has none, is refused with
# nothing staged or linked; with a file `previous`, a release of it with libraries is refused the same way.
def test_a_version_in_place_of_another_shape_or_other_bytes_is_refused() raises:
    var s = _dir("in_place")
    if _place_is_open(s):
        return
    var layout = Layout.new(join(s, "bin"))
    var liba = _binary(s, "liba.dylib", "a")
    layout.stage_runnable("v2", _binary(s, "two", "two"), [liba])
    layout.stage("v1", _binary(s, "one", "one"))
    layout.switch("v2")
    layout.switch("v1")
    var other_lib = _release_with_libs(s, "v2-lib", "two", ["liba.dylib"], ["other"])
    var more = _release_with_libs(s, "v2-more", "two", ["liba.dylib", "libc.dylib"], ["a", "c"])
    var other_name = _release_with_libs(s, "v2-name", "two", ["libz.dylib"], ["a"])
    var alone = _release(s, "v2-alone", "two")
    var whats: List[String] = ["other bytes", "one more", "other name", "none"]
    var releases = List[Staged]()
    releases.append(other_lib.copy())
    releases.append(more.copy())
    releases.append(other_name.copy())
    releases.append(alone.copy())
    var before = _entries(layout.dir())
    for i in range(len(whats)):
        var each = _updating(s, "v2")
        var refused = _follow_err(each, layout, "v1", "v2", releases[i])
        assert_true(Bool(refused), whats[i])
        assert_equal(refused.value().kind, SelfUpdateError.IO, whats[i] + ": " + String(refused.value()))
        assert_equal(refused.value().io.kind, IoError.ALREADY_EXISTS, whats[i])
        _same(_entries(layout.dir()), before, whats[i])
    var with_libs = _release_with_libs(s, "v1-libs", "one", ["liba.dylib"], ["a"])
    layout.switch("v2")
    var store = _updating(s, "v1")
    var err = _follow_err(store, layout, "v2", "v1", with_libs)
    assert_true(Bool(err))
    assert_equal(err.value().kind, SelfUpdateError.IO)
    assert_equal(err.value().io.kind, IoError.ALREADY_EXISTS)
    assert_equal(_next(layout), "-")
    var two = join(s, "two")
    assert_true(layout.holds("v2", two, [liba]))
    assert_false(layout.holds("v2", two, List[String]()))
    assert_false(layout.holds("v2", two, [liba, liba]))
    assert_true(layout.holds("v1", join(s, "one"), List[String]()))
    assert_false(layout.holds("v1", two, List[String]()))
    assert_true(Bool(_holds_err(layout, "v9", two, List[String]())))


# Catches a release whose `lib/` is not what a runnable directory holds being staged, or read as a program of one file: a `lib`
# that is a file, a link, or a directory holding a directory or a link, is refused by name and stages nothing; a release with no
# `lib` has none; the libraries are given in name order.
def test_a_release_whose_lib_is_not_a_directory_of_files_is_refused_before_anything_is_staged() raises:
    var s = _dir("lib")
    if _place_is_open(s):
        return
    var libs = _release_with_libs(s, "ok", "p", ["libz", "liba"], ["z", "a"])
    var tree = join(s, "release-ok")
    var found = libs.check_libs(UPDATER)
    assert_equal(len(found), 2)
    assert_equal(found[0], join(tree, "bin/lib/liba"))
    assert_equal(found[1], join(tree, "bin/lib/libz"))
    var none = _release(s, "none", "p")
    assert_equal(len(none.check_libs(UPDATER)), 0)

    # A release of the daemon holds its program under `tree/`, where a link may be.
    var program = String("tree/bin/p")
    var names: List[String] = ["file", "link", "dir", "inner link"]
    var refused_at: List[String] = ["tree/bin/lib", "tree/bin/lib", "tree/bin/lib/sub", "tree/bin/lib/liba"]
    for i in range(4):
        var name = names[i]
        var root = join(s, "release-" + name)
        _mk(root)
        _mk(join(root, "tree"))
        _mk(join(root, "tree/bin"))
        _put(join(root, program), "p")
        var bin = join(root, "tree/bin")
        if i == 0:
            _put(join(bin, "lib"), "x")
        elif i == 1:
            _mk(join(bin, "real"))
            symlink("real", join(bin, "lib"))
        elif i == 2:
            _mk(join(bin, "lib"))
            _mk(join(bin, "lib/sub"))
        else:
            _mk(join(bin, "lib"))
            _put(join(bin, "target"), "x")
            symlink("../target", join(bin, "lib/liba"))
        var rel = Staged.seal(root)
        var refused = _libs_err(rel, program)
        assert_true(Bool(refused), name)
        assert_equal(refused.value().kind, ArtifactError.NOT_LIBRARIES, name)
        assert_equal(refused.value().path, join(root, refused_at[i]), name)

        var layout = Layout.new(join(s, "bin-" + name))
        var store = _updating(s, "v2")
        var failed = _follow_err(store, layout, "v1", "v2", rel, program)
        assert_true(Bool(failed), name)
        assert_equal(failed.value().kind, SelfUpdateError.ARTIFACT, name)
        assert_equal(failed.value().artifact.kind, ArtifactError.NOT_LIBRARIES, name)
        assert_true(_gone(join(layout.dir(), "versions/v2")), name)
        assert_equal(_next(layout), "-", name)
    var changed = _release_with_libs(s, "changed", "p", ["liba"], ["a"])
    _put(join(s, "release-changed/bin/lib/liba"), "b")
    var err = _libs_err(changed, UPDATER)
    assert_true(Bool(err))
    assert_equal(err.value().kind, ArtifactError.CHANGED)


# Catches a layout this build cannot read or update when a release of one file wrote it: a binary directory laid down as every
# release before this one leaves it (`versions/<v>` one executable file, `current` a relative link to it, no `previous`), is
# read, updated to a release whose program is a runnable directory by the hand-over, and left with the old file whole as
# `previous`.
def test_a_binary_directory_a_release_of_one_file_wrote_is_updated_to_a_runnable_directory() raises:
    var s = _dir("old")
    if _place_is_open(s):
        return
    var dir = join(s, "bin")
    mkdir_p(join(dir, "versions"))
    _put(join(dir, "versions/0.1.218"), "#!released\n")
    chmod(join(dir, "versions/0.1.218"), 0o755)
    symlink("versions/0.1.218", join(dir, "current"))
    var layout = Layout.new(dir)
    assert_equal(_links(layout), "0.1.218,-")
    layout.check_binary("0.1.218")

    var next = _release_with_libs(s, "0.1.700", "#!this\n", ["libKGEN.dylib"], ["k"])
    var store = _updating(s, "0.1.700")
    assert_true(_follow(store, layout, "0.1.218", "0.1.700", next) == FollowOn.RESTART)
    _hand_over(layout, store, "0.1.218", "0.1.700")
    assert_equal(_links(layout), "0.1.700,0.1.218")
    assert_equal(read_text(join(dir, "versions/0.1.218")), "#!released\n")
    assert_equal(readlink(join(dir, "previous")), "versions/0.1.218")
    assert_equal(readlink(join(dir, "current")), "versions/0.1.700")


# Proves the text of a refused `lib`: the path in quotes, and what a runnable directory holds. New in the Mojo port (Rust has the
# `#[error]` text and no test of it).
def test_the_text_of_a_lib_that_is_not_a_directory_of_files() raises:
    assert_equal(
        String(ArtifactError.not_libraries("/rel/tree/bin/lib")),
        '"/rel/tree/bin/lib" of the staged release is not a library of a runnable directory: lib/ beside a program is a'
        " directory of regular files only",
    )


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
