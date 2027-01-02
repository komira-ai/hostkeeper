# =============================================================================
# test_runnable_layout.mojo -- a version of the binary directory that is a runnable directory
# (docs/design/mojo-hostkeeper.md, step H33): staged, checked and switched to and from beside the
# versions of one file.
# =============================================================================
#
# The port of the first five tests of crates/hostkeeper-steps/tests/selfupdate/runnable.rs (the
# follow-on, the hand-over and `holds` are test_runnable_follow.mojo), under the Rust test names.
# Nothing here stages a release, so no test needs the place to be closed to group and others.
#
# The entries of a directory are compared as one text per entry, `<relative name> <octal mode> <text>`
# (the text of a directory is empty), in name order, where the Rust compares tuples.
#
# No fixture file is read.
# =============================================================================

from libc.path_calls import FileKind
from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_steps._sys import (
    IoError,
    chmod,
    join,
    list_entries,
    lstat,
    mkdir,
    mkdir_p,
    read_text,
    real_path,
    remove_tree,
    rename,
    symlink,
    unlink,
)
from hostkeeper_steps.fakes import scratch
from hostkeeper_steps.layout import Layout
from hostkeeper_steps.runnable import LIBS, PROGRAM


def _dir(name: String) raises -> String:
    """A new empty directory of the test, at its real path and at 0755."""
    var dir = real_path(scratch(test_tmpdir(), "rl_" + name))
    chmod(dir, 0o755)
    return dir^


def _put(path: String, text: String) raises:
    """Writes the file `path` with `text`."""
    with open(path, "w") as f:
        f.write(text)


def _binary(dir: String, name: String, text: String) raises -> String:
    """A file `name` of `dir` holding `text`; its path."""
    var path = join(dir, name)
    _put(path, text)
    return path^


def _two_libs(dir: String) raises -> List[String]:
    """Two library files under `dir`, `liba.dylib` and `libb.dylib`."""
    var libs = List[String]()
    libs.append(_binary(dir, "liba.dylib", "lib a"))
    libs.append(_binary(dir, "libb.dylib", "lib b"))
    return libs^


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


def _mode(path: String) raises -> Int:
    """The permission bits of `path`, a link not followed."""
    return lstat(path).value().mode & 0o7777


def _walk(root: String, at: String, mut out: List[String]) raises:
    """Appends an entry text of everything below `at`, depth first, each directory in name order."""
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


def _gone(path: String) raises -> Bool:
    """Whether nothing is at `path`."""
    return not Bool(lstat(path))


def _is_dir(path: String) raises -> Bool:
    """Whether `path` is a directory, not a link to one."""
    var found = lstat(path)
    return Bool(found) and found.value().kind == FileKind.DIRECTORY


def _runnable_err(layout: Layout, version: String, program: String, libs: List[String]) -> Optional[IoError]:
    """The error `stage_runnable` fails with; none when it stages."""
    try:
        layout.stage_runnable(version, program, libs)
    except e:
        return Optional[IoError](e.copy())
    return None


def _stage_err(layout: Layout, version: String, binary: String) -> Optional[IoError]:
    """The error `stage` fails with; none when it stages."""
    try:
        layout.stage(version, binary)
    except e:
        return Optional[IoError](e.copy())
    return None


def _check_err(layout: Layout, version: String) -> Optional[IoError]:
    """The error `check_binary` fails with; none when the version starts."""
    try:
        layout.check_binary(version)
    except e:
        return Optional[IoError](e.copy())
    return None


def _switch_err(layout: Layout, version: String) -> Optional[IoError]:
    """The error `switch` fails with; none when it switches."""
    try:
        layout.switch(version)
    except e:
        return Optional[IoError](e.copy())
    return None


def _set_next_err(layout: Layout, version: String) -> Optional[IoError]:
    """The error `set_next` fails with; none when it links."""
    try:
        layout.set_next(version)
    except e:
        return Optional[IoError](e.copy())
    return None


def _program_err(layout: Layout, version: String) -> Optional[IoError]:
    """The error `program_path` fails with; none when it answers."""
    try:
        _ = layout.program_path(version)
    except e:
        return Optional[IoError](e.copy())
    return None


def _expect(err: Optional[IoError], kind: Int, what: String) raises:
    """`err` is an error of `kind`."""
    assert_true(Bool(err), what)
    assert_equal(err.value().kind, kind, what)


def _same(a: List[String], b: List[String], what: String) raises:
    """Two lists of texts are equal."""
    assert_equal(len(a), len(b), what)
    for i in range(len(a)):
        assert_equal(a[i], b[i], what + " " + String(i))


# Catches a runnable directory staged as a file, with a lost library, the wrong mode or a moved link: staging puts the program at
# `versions/<v>/hostkeeper` and each library at `versions/<v>/lib/<name>`, every file and directory 0755, changes neither
# `current` nor `previous`, leaves no staging name, and the version starts and runs by `versions/<v>/hostkeeper`; a file
# version's program is the file.
def test_a_runnable_directory_is_staged_as_a_directory_version_beside_the_files() raises:
    var s = _dir("stage")
    var layout = Layout.new(join(s, "bin"))
    layout.stage("1.0.0", _binary(s, "one", "one"))
    layout.switch("1.0.0")
    var libs = _two_libs(s)
    layout.stage_runnable("2.0.0", _binary(s, "two", "two"), libs)
    var at = join(layout.dir(), "versions/2.0.0")
    assert_equal(_mode(at), 0o755)
    var want = List[String]()
    want.append("hostkeeper 755 two")
    want.append("lib 755 ")
    want.append("lib/liba.dylib 755 lib a")
    want.append("lib/libb.dylib 755 lib b")
    _same(_entries(at), want, "entries")
    assert_equal(String(PROGRAM), "hostkeeper")
    assert_equal(String(LIBS), "lib")
    assert_equal(_links(layout), "1.0.0,-")
    assert_true(_gone(join(layout.dir(), "versions/.2.0.0.stage")))
    layout.check_binary("2.0.0")
    layout.check_binary("1.0.0")
    assert_equal(layout.program_path("2.0.0"), join(at, "hostkeeper"))
    assert_equal(layout.program_path("1.0.0"), join(layout.dir(), "versions/1.0.0"))
    _expect(_program_err(layout, "3.0.0"), IoError.NOT_FOUND, "no version")


# Catches a runnable directory staged from what is not one, or over what runs: no library, two libraries of one name and a
# library of a hidden name are refused before anything is written; the version `current` or `previous` names is refused and left
# byte for byte; a package directory stages no runnable directory; a library that cannot be read stages nothing.
def test_staging_a_runnable_directory_refuses_what_is_not_one() raises:
    var s = _dir("refuse")
    var layout = Layout.new(join(s, "bin"))
    var program = _binary(s, "prog", "prog")
    var a = _binary(s, "liba.dylib", "a")
    var dot = _binary(s, ".liba.dylib", "a")
    var other_dir = join(s, "other")
    mkdir(other_dir)
    var twice = _binary(other_dir, "liba.dylib", "again")
    var refused = List[List[String]]()
    refused.append(List[String]())
    refused.append([a, twice])
    refused.append([dot])
    for i in range(len(refused)):
        _expect(_runnable_err(layout, "2.0.0", program, refused[i]), IoError.INVALID_INPUT, String(i))
        assert_true(_gone(join(layout.dir(), "versions/2.0.0")), String(i))
    assert_true(Bool(_runnable_err(layout, "2.0.0", program, [join(s, "absent")])))
    assert_true(_gone(join(layout.dir(), "versions/2.0.0")))

    layout.stage_runnable("1.0.0", program, [a])
    layout.switch("1.0.0")
    var before = _entries(join(layout.dir(), "versions"))
    var other = _binary(s, "new", "new")
    _expect(_runnable_err(layout, "1.0.0", other, [a]), IoError.ALREADY_EXISTS, "in place")
    _expect(_stage_err(layout, "1.0.0", other), IoError.ALREADY_EXISTS, "file over it")
    _same(_entries(join(layout.dir(), "versions")), before, "versions")

    var packages = Layout.package(join(s, "packages"))
    _expect(_runnable_err(packages, "1.0.0", program, [a]), IoError.INVALID_INPUT, "package directory")


# Catches a staging that trips on, or keeps, what an earlier one left: a `.<v>.stage` left by a crash, a file or a directory, is
# replaced by either kind of staging; a version staged before and never switched to is replaced by the other kind, file by
# directory and directory by file.
def test_a_leftover_or_an_earlier_staging_of_either_kind_is_replaced() raises:
    var s = _dir("leftover")
    var layout = Layout.new(join(s, "bin"))
    var versions = join(layout.dir(), "versions")
    mkdir_p(join(versions, ".v1.stage/lib"))
    _put(join(versions, ".v1.stage/hostkeeper"), "half")
    layout.stage("v1", _binary(s, "one", "one"))
    assert_equal(read_text(join(versions, "v1")), "one")
    assert_true(_gone(join(versions, ".v1.stage")))

    _put(join(versions, ".v2.stage"), "half a binary")
    var libs = _two_libs(s)
    layout.stage_runnable("v2", _binary(s, "two", "two"), libs)
    assert_equal(read_text(join(versions, "v2/hostkeeper")), "two")
    assert_true(_gone(join(versions, ".v2.stage")))

    layout.stage("v3", _binary(s, "three", "three"))
    layout.stage_runnable("v3", _binary(s, "three-dir", "three dir"), libs)
    assert_equal(layout.program_path("v3"), join(versions, "v3/hostkeeper"))
    assert_equal(read_text(join(versions, "v3/hostkeeper")), "three dir")
    layout.stage("v3", _binary(s, "three-file", "three file"))
    assert_equal(read_text(join(versions, "v3")), "three file")
    layout.check_binary("v1")
    layout.check_binary("v2")
    layout.check_binary("v3")


def _clear(path: String) raises:
    """Removes the file, link or directory at `path`; nothing there is fine."""
    if _is_dir(path):
        remove_tree(path)
    elif Bool(lstat(path)):
        unlink(path)


# Catches a directory taken for a runnable directory that cannot run: a directory version with no program, a program that is not
# executable or is a link, a `lib` that is a link, missing or holds a directory, an entry beside the two, and a `versions/<v>`
# that is itself a link to a runnable directory, each does not start; `switch` and `set_next` refuse it and move no link.
def test_a_directory_version_that_is_not_a_runnable_directory_does_not_start() raises:
    var s = _dir("odd")
    var layout = Layout.new(join(s, "bin"))
    var libs = _two_libs(s)
    var good = join(s, "good")
    Layout.new(good).stage_runnable("g", _binary(s, "prog", "prog"), libs)
    layout.stage("v1", _binary(s, "one", "one"))
    layout.switch("v1")
    var v2 = join(layout.dir(), "versions/v2")
    var elsewhere = join(good, "versions/g")
    for what in range(8):
        _clear(v2)
        _clear(join(layout.dir(), "versions/libs-elsewhere"))
        layout.stage_runnable("v2", _binary(s, "two", "two"), libs)
        layout.check_binary("v2")
        if what == 0:
            unlink(join(v2, "hostkeeper"))
        elif what == 1:
            chmod(join(v2, "hostkeeper"), 0o644)
        elif what == 2:
            rename(join(v2, "hostkeeper"), join(v2, "lib/real"))
            symlink("lib/real", join(v2, "hostkeeper"))
        elif what == 3:
            rename(join(v2, "lib"), join(layout.dir(), "versions/libs-elsewhere"))
            symlink("../libs-elsewhere", join(v2, "lib"))
        elif what == 4:
            remove_tree(join(v2, "lib"))
        elif what == 5:
            mkdir(join(v2, "lib/sub"))
        elif what == 6:
            _put(join(v2, "README"), "x")
        else:
            remove_tree(v2)
            symlink(elsewhere, v2)
        var label = String(what)
        var err = _check_err(layout, "v2")
        assert_true(Bool(err), label)
        assert_equal(err.value().kind, IoError.INVALID_DATA, label + ": " + String(err.value()))
        assert_true(Bool(_switch_err(layout, "v2")), label)
        assert_true(Bool(_set_next_err(layout, "v2")), label)
        assert_equal(_links(layout), "v1,-", label)
        assert_false(Bool(layout.next()), label)


# Catches a switch that treats the two kinds differently: from a file version to a runnable directory and back, `previous` is
# what `current` was and each program runs by its own path, and a second switch back to the runnable directory finds it whole.
def test_a_switch_goes_from_a_file_version_to_a_runnable_directory_and_back() raises:
    var s = _dir("switch")
    var layout = Layout.new(join(s, "bin"))
    layout.stage("v1", _binary(s, "one", "one"))
    layout.stage_runnable("v2", _binary(s, "two", "two"), _two_libs(s))
    layout.switch("v1")
    layout.switch("v2")
    assert_equal(_links(layout), "v2,v1")
    var current = layout.current()
    assert_equal(read_text(layout.program_path(current.value())), "two")
    layout.switch("v1")
    assert_equal(_links(layout), "v1,v2")
    assert_equal(read_text(layout.current_path()), "one")
    layout.switch("v2")
    assert_equal(_links(layout), "v2,v1")
    assert_equal(read_text(join(layout.current_path(), "lib/libb.dylib")), "lib b")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
