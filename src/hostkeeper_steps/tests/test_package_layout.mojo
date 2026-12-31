# =============================================================================
# test_package_layout.mojo -- a package directory: versions are sealed trees
# `<version>/` with `<version>.seal`, switched by `current` and `previous` as the
# updater's own binaries are.
# =============================================================================
#
# The port of crates/hostkeeper-steps/tests/package_layout.rs. Not ported here: the seal
# tests (`a_seal_reads_additively_and_writes_its_published_form`, the `read_seal` half of
# `a_seal_that_is_a_link_a_fifo_or_too_large_is_refused` and
# `staged_check_refuses_a_symlink_a_setuid_file_and_a_changed_tree`) are in test_seal.mojo;
# what of the seal test is the tree check's (`Layout.check_tree` refusing such a seal) is
# `test_a_seal_that_is_a_link_a_fifo_or_too_large_fails_the_tree_check` below.
#
# A mode of 000 does not keep root out: the two assertions that need it (`PermissionDenied`
# for a seal and a directory nobody may read) say so and stop where the test runs as root.
#
# New in the Mojo port: the accessors of a layout, `link_version` of a target that names no
# file, and the text of each refusal.
#
# No fixture file is read.
# =============================================================================

from libc.path_calls import FileKind, FileStat
from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_steps._sys import (
    IoError,
    chmod,
    geteuid,
    join,
    list_names,
    lstat,
    mkdir_p,
    mkfifo,
    read_file,
    read_text,
    readlink,
    remove_tree,
    symlink,
    unlink,
    write_atomic,
)
from hostkeeper_steps.artifact import HostOwner, Owner, OwnerOf, tree_digest
from hostkeeper_steps.fakes import scratch
from hostkeeper_steps.layout import Layout
from hostkeeper_steps.seal import MAX_SEAL_BYTES, Seal

comptime PACKAGE = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"


struct _FilesOfAnother(OwnerOf, Copyable, Movable):
    """An owner port that gives the files to the user 4242 and leaves the rest to the host."""

    def __init__(out self):
        pass

    def owner(self, stat: FileStat) -> Owner:
        if stat.kind == FileKind.REGULAR:
            return Owner(UInt32(4242), stat.gid)
        return Owner(stat.uid, stat.gid)


def _put(path: String, text: String) raises:
    """Writes the file `path` with `text`."""
    with open(path, "w") as f:
        f.write(text)


def _ones(n: Int) -> String:
    """`n` times `1`."""
    var out = String()
    for _ in range(n):
        out += "1"
    return out^


def _tree(layout: Layout, version: String, text: String) raises -> String:
    """A tree `<dir>/.stage-<version>` holding `bin/x` with `text`, modes as an unpack leaves them."""
    var tree = join(layout.dir(), ".stage-" + version)
    mkdir_p(join(tree, "bin"))
    chmod(tree, 0o755)
    chmod(join(tree, "bin"), 0o755)
    _put(join(tree, "bin/x"), text)
    _put(join(tree, "manifest.toml"), "schema = 1\n")
    chmod(join(tree, "bin/x"), 0o555)
    chmod(join(tree, "manifest.toml"), 0o644)
    return tree^


def _write_seal(layout: Layout, version: String, tree: String) raises:
    """Writes the seal of `tree` as version `version`."""
    var seal = Seal.new(tree_digest(tree), String(PACKAGE))
    _put(layout.seal_path(version), seal.to_json())


def _stage(layout: Layout, version: String, text: String) raises:
    """Writes the seal of a tree as version `version`, then moves the tree in: the order unpack keeps."""
    var tree = _tree(layout, version, text)
    _write_seal(layout, version, tree)
    layout.stage_tree(version, tree)


def _package(name: String) raises -> Layout:
    """A new package directory of the test."""
    var layout = Layout.package(join(scratch(test_tmpdir(), "pl_" + name), "tierstore"))
    mkdir_p(layout.dir())
    return layout^


def _base(layout: Layout) -> String:
    """The scratch directory the layout's directory is in."""
    var dir = layout.dir()
    return String(dir[byte = 0 : dir.rfind("/").or_else(-1)])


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


def _text(layout: Layout, version: String) raises -> String:
    """The text of `bin/x` of a version."""
    return read_text(join(layout.version_path(version), "bin/x"))


def _listing(layout: Layout) raises -> String:
    """The names in the package directory, as one text."""
    var out = String()
    for name in list_names(layout.dir()):
        out += name + "|"
    return out^


def _gone(path: String) raises -> Bool:
    """Whether nothing is at `path`."""
    return not Bool(lstat(path))


def _stage_tree_err(layout: Layout, version: String, tree: String) -> Optional[IoError]:
    """The error `stage_tree` fails with; none when it stages."""
    try:
        layout.stage_tree(version, tree)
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


def _switch_err(layout: Layout, version: String) -> Optional[IoError]:
    """The error `switch` fails with; none when it switches."""
    try:
        layout.switch(version)
    except e:
        return Optional[IoError](e.copy())
    return None


def _check_err(layout: Layout, version: String) -> Optional[IoError]:
    """The error `check_tree` fails with; none when the tree is whole."""
    try:
        layout.check_tree(version)
    except e:
        return Optional[IoError](e.copy())
    return None


def _expect(err: Optional[IoError], kind: Int, what: String) raises:
    """`err` is an error of `kind`."""
    assert_true(Bool(err), what)
    assert_equal(err.value().kind, kind, what)


def _trusted(a: UInt32, b: UInt32) -> List[UInt32]:
    var out = List[UInt32]()
    out.append(a)
    out.append(b)
    return out^


# Proves staging puts the tree at `<version>/` and changes neither `current` nor `previous`; a version outside the rule (a
# leading `-` or `.`, a `/`, a `~`, a non-ASCII letter, 256 bytes), or a source that is not a directory, is refused, one with `+`
# build metadata is staged, and a binary directory does not stage trees nor a package directory files. Catches a tree that is not
# moved whole, or that moves a link.
def test_staging_a_tree_adds_a_version_and_moves_no_link() raises:
    var layout = _package("stage")
    _stage(layout, "1.5.0", "new")
    assert_equal(_text(layout, "1.5.0"), "new")
    assert_equal(_links(layout), "-,-")
    assert_true(_gone(join(layout.dir(), ".stage-1.5.0")))
    layout.check_tree("1.5.0")
    var source = _tree(layout, "x", "x")
    var bad = List[String]()
    bad.append("")
    bad.append(".stage-x")
    bad.append("a/b")
    bad.append("../x")
    bad.append("é")
    bad.append("-1")
    bad.append("1.0~rc1")
    bad.append(_ones(256))
    for i in range(len(bad)):
        _expect(_stage_tree_err(layout, bad[i], source), IoError.INVALID_INPUT, bad[i])
    _stage(layout, "1.4.0+g1a2b3c", "build")
    layout.check_tree("1.4.0+g1a2b3c")
    var file = join(_base(layout), "file")
    _put(file, "f")
    _expect(_stage_tree_err(layout, "1.6.0", file), IoError.INVALID_INPUT, "a file")
    assert_true(Bool(_stage_tree_err(layout, "1.6.0", join(_base(layout), "absent"))))
    _expect(_stage_err(layout, "1.6.0", file), IoError.INVALID_INPUT, "stage in a package directory")
    var binaries = Layout.new(join(_base(layout), "bin"))
    _expect(_stage_tree_err(binaries, "1.6.0", source), IoError.INVALID_INPUT, "stage_tree in a binary directory")
    _expect(_check_err(binaries, "1.6.0"), IoError.INVALID_INPUT, "check_tree in a binary directory")
    assert_false(_gone(source))


# Proves a version too long for the names the layout puts beside it is refused with the text word for word, each layout counting
# its longest name (245 bytes staged and 246 or 255 refused in a package directory; 248 staged and 249 refused in the binary
# directory), and a refused version touches nothing. Catches a name derived from a version that passes 255 bytes.
def test_a_version_too_long_for_its_derived_names_is_refused() raises:
    var layout = _package("long")
    var source = _tree(layout, "x", "x")
    var sizes = List[Int]()
    sizes.append(246)
    sizes.append(255)
    for i in range(len(sizes)):
        var err = _stage_tree_err(layout, _ones(sizes[i]), source)
        _expect(err, IoError.INVALID_FILENAME, String(sizes[i]))
        assert_equal(
            String(err.value()),
            "a version of "
            + String(sizes[i])
            + " bytes is too long for the names the layout puts beside it: `.<version>.seal.tmp` would pass 255 bytes",
        )
    assert_false(_gone(source))
    var longest = _ones(245)
    var tree = join(layout.dir(), ".stage-long")
    mkdir_p(join(tree, "bin"))
    chmod(tree, 0o755)
    chmod(join(tree, "bin"), 0o755)
    _put(join(tree, "bin/x"), "long")
    _put(join(tree, "manifest.toml"), "schema = 1\n")
    chmod(join(tree, "bin/x"), 0o555)
    chmod(join(tree, "manifest.toml"), 0o644)
    _write_seal(layout, longest, tree)
    layout.stage_tree(longest, tree)
    layout.check_tree(longest)

    var binaries = Layout.new(join(_base(layout), "bin"))
    var file = join(_base(layout), "file")
    _put(file, "f")
    var over = _ones(249)
    var err = _stage_err(binaries, over, file)
    _expect(err, IoError.INVALID_FILENAME, "249")
    assert_equal(
        String(err.value()),
        "a version of 249 bytes is too long for the names the layout puts beside it: `.<version>.stage` would pass 255 bytes",
    )
    assert_true(_gone(join(join(_base(layout), "bin/versions"), over)))
    var fits = _ones(248)
    binaries.stage(fits, file)
    var bytes = read_file(join(join(_base(layout), "bin/versions"), fits))
    assert_equal(len(bytes), 1)
    assert_equal(Int(bytes[0]), ord("f"))


# Proves `previous` becomes what `current` was, a second switch to the current version changes nothing, the links are relative,
# a version never staged is `NotFound` and a version that is not a name is `InvalidInput`. Catches a switch that loses the way
# back.
def test_a_switch_remembers_the_previous_tree_and_is_idempotent() raises:
    var layout = _package("switch")
    _stage(layout, "v1", "a")
    _stage(layout, "v2", "b")
    layout.switch("v1")
    assert_equal(_links(layout), "v1,-")
    layout.switch("v2")
    layout.switch("v2")
    assert_equal(_links(layout), "v2,v1")
    assert_equal(read_text(join(layout.current_path(), "bin/x")), "b")
    assert_equal(read_text(join(layout.previous_path(), "bin/x")), "a")
    assert_equal(readlink(layout.current_path()), "v2")
    _expect(_switch_err(layout, "v3"), IoError.NOT_FOUND, "v3")
    _expect(_switch_err(layout, "../v1"), IoError.INVALID_INPUT, "../v1")


# Proves staging the version `current` or `previous` points at is refused with its tree and seal left as they were, and a
# version neither names may be staged again and is then replaced whole. Catches a version the host runs, or would fall back to,
# being staged over.
def test_the_versions_current_and_previous_point_at_are_not_staged_over() raises:
    var layout = _package("live")
    _stage(layout, "v1", "a")
    _stage(layout, "v2", "b")
    layout.switch("v1")
    layout.switch("v2")
    var seal1 = read_file(layout.seal_path("v1"))
    var seal2 = read_file(layout.seal_path("v2"))
    var lives = List[String]()
    lives.append("v1")
    lives.append("v2")
    for i in range(len(lives)):
        var other = _tree(layout, lives[i], "c")
        var err = _stage_tree_err(layout, lives[i], other)
        _expect(err, IoError.ALREADY_EXISTS, lives[i])
        assert_true("current" in String(err.value()))
    assert_equal(_text(layout, "v1"), "a")
    assert_equal(_text(layout, "v2"), "b")
    assert_true(read_file(layout.seal_path("v1")) == seal1)
    assert_true(read_file(layout.seal_path("v2")) == seal2)
    assert_equal(_links(layout), "v2,v1")
    _stage(layout, "v3", "c")
    _stage(layout, "v3", "d")
    assert_equal(_text(layout, "v3"), "d")
    layout.check_tree("v3")


# Proves staging a version again replaces only that version (a read-only tree included), leaves `v1` with the same inode and
# bytes, and a leftover file in the place of `v3` is replaced by the tree. Catches staging that writes beside its own version.
def test_staging_one_version_never_writes_over_another() raises:
    var layout = _package("stage_name")
    _stage(layout, "v1", "a")
    layout.switch("v1")
    _stage(layout, "v2", "b")
    var v2 = layout.version_path("v2")
    chmod(join(v2, "bin"), 0o555)
    chmod(v2, 0o555)
    var inode = lstat(layout.version_path("v1")).value().inode
    _stage(layout, "v2", "b2")
    assert_equal(_text(layout, "v2"), "b2")
    assert_equal(lstat(layout.version_path("v1")).value().inode, inode)
    assert_equal(_text(layout, "v1"), "a")
    assert_equal(_links(layout), "v1,-")
    _put(layout.version_path("v3"), "a leftover")
    _stage(layout, "v3", "c")
    assert_equal(_text(layout, "v3"), "c")


# Proves a switch to a tree that was changed after it was sealed is `InvalidData` and one that is gone is `NotFound`, `current`
# staying in both. Catches a switch to a tree that is gone or no longer what was sealed.
def test_switching_to_a_missing_or_changed_tree_is_refused() raises:
    var layout = _package("switch_changed")
    _stage(layout, "v1", "a")
    _stage(layout, "v2", "b")
    layout.switch("v1")
    layout.switch("v2")
    var x = join(layout.version_path("v1"), "bin/x")
    chmod(x, 0o755)
    _put(x, "A")
    chmod(x, 0o555)
    var err = _switch_err(layout, "v1")
    _expect(err, IoError.INVALID_DATA, "a changed tree")
    assert_true("changed after it was sealed" in String(err.value()))
    assert_equal(_links(layout), "v2,v1")
    remove_tree(layout.version_path("v1"))
    _expect(_switch_err(layout, "v1"), IoError.NOT_FOUND, "a tree that is gone")
    assert_equal(_links(layout), "v2,v1")


# Proves the tree check refuses a link in the place of the version (dangling or to a sealed tree), a version writable by others,
# a missing, unparseable or unreadable seal, a tree that cannot be read (an I/O error, not a changed tree), a changed file, a
# link inside the tree and a foreign owner of the version or of a file in it, and passes the sealed tree. Catches a tree check
# that passes what was not sealed or is not whole.
def test_a_tree_check_refuses_a_link_a_missing_seal_a_changed_file_and_a_foreign_owner() raises:
    var layout = _package("check")
    _stage(layout, "v1", "a")
    layout.check_tree("v1")
    var me = geteuid()

    # A link where a version should be.
    symlink("v1", layout.version_path("v-link"))
    _write_seal(layout, "v-link", layout.version_path("v1"))
    _expect(_check_err(layout, "v-link"), IoError.INVALID_DATA, "a link")
    symlink("nowhere", layout.version_path("v-dangling"))
    _expect(_check_err(layout, "v-dangling"), IoError.INVALID_DATA, "a dangling link")
    var absent = _check_err(layout, "v-absent")
    _expect(absent, IoError.NOT_FOUND, "an absent version")
    assert_equal(String(absent.value()), "No such file or directory (os error 2)")

    # Open to others.
    var v1 = layout.version_path("v1")
    chmod(v1, 0o757)
    var opened = _check_err(layout, "v1")
    _expect(opened, IoError.INVALID_DATA, "open to others")
    assert_equal(
        String(opened.value()),
        "v1 is not a directory owned by root or the updater and closed to group and others",
    )
    chmod(v1, 0o755)

    # The seal: missing, not a seal, unreadable.
    var seal = read_file(layout.seal_path("v1"))
    unlink(layout.seal_path("v1"))
    var missing = _check_err(layout, "v1")
    _expect(missing, IoError.INVALID_DATA, "no seal")
    assert_equal(String(missing.value()), "v1 has no seal")
    _put(layout.seal_path("v1"), '{"schema":1')
    var garbled = _check_err(layout, "v1")
    _expect(garbled, IoError.INVALID_DATA, "a seal that is not one")
    assert_true(String(garbled.value()).startswith("v1.seal: the seal cannot be read: "))
    unlink(layout.seal_path("v1"))
    write_atomic(layout.dir(), "v1.seal", Span(seal))
    var root = me == 0
    if root:
        print("skipped: a mode of 000 keeps nobody out as root, so no seal or directory here is unreadable")
    else:
        chmod(layout.seal_path("v1"), 0o000)
        _expect(_check_err(layout, "v1"), IoError.PERMISSION_DENIED, "an unreadable seal")
    chmod(layout.seal_path("v1"), 0o444)
    layout.check_tree("v1")

    # A tree that cannot be read is an I/O error, not a changed tree.
    if not root:
        chmod(join(v1, "bin"), 0o000)
        _expect(_check_err(layout, "v1"), IoError.PERMISSION_DENIED, "an unreadable directory")
        chmod(join(v1, "bin"), 0o755)

    # A changed file, then a link inside the tree.
    _put(join(v1, "manifest.toml"), "schema = 2\n")
    _expect(_check_err(layout, "v1"), IoError.INVALID_DATA, "a changed file")
    _put(join(v1, "manifest.toml"), "schema = 1\n")
    layout.check_tree("v1")
    symlink("/", join(v1, "bin/root"))
    _expect(_check_err(layout, "v1"), IoError.INVALID_DATA, "a link inside the tree")
    unlink(join(v1, "bin/root"))

    # A foreign owner of the version, and of a file in it.
    layout.check_tree_as("v1", _trusted(me, UInt32(0)), HostOwner())
    var foreign = String()
    try:
        layout.check_tree_as("v1", _trusted(UInt32(4242), UInt32(4242)), HostOwner())
    except e:
        assert_equal(e.kind, IoError.INVALID_DATA)
        foreign = String(e)
    assert_equal(foreign, "v1 is not a directory owned by root or the updater and closed to group and others")
    var files = String()
    try:
        layout.check_tree_as("v1", _trusted(me, UInt32(0)), _FilesOfAnother())
    except e:
        assert_equal(e.kind, IoError.INVALID_DATA)
        files = String(e)
    assert_true("not trusted" in files, files)
    assert_true(files.startswith("v1: "), files)


# Proves the package directory holds exactly `<v1>/`, `<v1>.seal`, `<v2>/`, `<v2>.seal`, `current -> <v2>` and `previous -> <v1>`
# after two trees are staged and switched to in turn, the targets relative. Catches a change of the on-disk names another release
# reads.
def test_the_on_disk_names_are_current_previous_and_version_seal() raises:
    var layout = _package("names")
    _stage(layout, "1.4.2", "a")
    _stage(layout, "1.5.0", "b")
    layout.switch("1.4.2")
    layout.switch("1.5.0")
    var listing = String()
    for name in list_names(layout.dir()):
        var found = lstat(join(layout.dir(), name)).value()
        if found.kind == FileKind.SYMLINK:
            listing += name + " -> " + readlink(join(layout.dir(), name)) + "|"
        elif found.kind == FileKind.DIRECTORY:
            listing += name + "/|"
        else:
            listing += name + "|"
    assert_equal(listing, "1.4.2/|1.4.2.seal|1.5.0/|1.5.0.seal|current -> 1.5.0|previous -> 1.4.2|")
    assert_equal(layout.seal_path("1.5.0"), join(layout.dir(), "1.5.0.seal"))
    assert_equal(layout.version_path("1.5.0"), join(layout.dir(), "1.5.0"))
    assert_equal(layout.next_path(), join(layout.dir(), "next"))
    assert_equal(layout.current_path(), join(layout.dir(), "current"))
    assert_equal(layout.previous_path(), join(layout.dir(), "previous"))
    assert_false(Bool(layout.next()))


# Proves staging or switching to `current`, `previous`, `<v>.seal` or `<v>.tmp` is refused before anything is touched, so the
# links, the seals and the trees stay as they were, and the binary directory, which holds none of those beside its versions,
# still takes such a name. Catches a version that is one of the package directory's own names.
def test_a_version_named_like_the_layouts_own_files_is_refused() raises:
    var layout = _package("own_names")
    _stage(layout, "v1", "a")
    layout.switch("v1")
    var source = _tree(layout, "x", "x")
    var before = _listing(layout)
    var names = List[String]()
    names.append("current")
    names.append("previous")
    names.append("v1.seal")
    names.append("current.tmp")
    for i in range(len(names)):
        var err = _stage_tree_err(layout, names[i], source)
        _expect(err, IoError.INVALID_INPUT, names[i])
        assert_equal(String(err.value()), "a version may not be a name the package directory holds for itself")
        _expect(_switch_err(layout, names[i]), IoError.INVALID_INPUT, names[i])
    assert_equal(_listing(layout), before)
    assert_equal(_links(layout), "v1,-")
    layout.check_tree("v1")
    var binaries = Layout.new(join(_base(layout), "bin"))
    var file = join(_base(layout), "file")
    _put(file, "f")
    binaries.stage("previous", file)


# Proves a staging source that is not a fresh staging directory of the package directory (a live version, the destination, a
# directory inside a version, a directory outside the package directory) is refused before anything is removed or moved, and
# every version, seal and link stays. Catches a source that the rename would move away from under `current`.
def test_only_a_staging_directory_of_the_package_directory_is_staged() raises:
    var layout = _package("sources")
    _stage(layout, "v1", "a")
    layout.switch("v1")
    _stage(layout, "v2", "b")
    var nested = join(layout.version_path("v2"), ".stage-n")
    var outside = join(_base(layout), ".stage-out")
    mkdir_p(outside)
    var before = _listing(layout)
    var versions = List[String]()
    versions.append("v3")
    versions.append("v2")
    versions.append("v3")
    versions.append("v3")
    var sources = List[String]()
    sources.append(layout.version_path("v1"))
    sources.append(layout.version_path("v2"))
    sources.append(nested)
    sources.append(outside)
    for i in range(len(sources)):
        var err = _stage_tree_err(layout, versions[i], sources[i])
        _expect(err, IoError.INVALID_INPUT, sources[i])
        assert_equal(
            String(err.value()),
            "a package version is staged from a .stage-* directory of the package directory",
        )
        assert_equal(_listing(layout), before, sources[i])
    assert_equal(_text(layout, "v1"), "a")
    assert_equal(_text(layout, "v2"), "b")
    layout.check_tree("v1")
    layout.check_tree("v2")
    assert_equal(_links(layout), "v1,-")


# Proves a link, a FIFO and a file over `MAX_SEAL_BYTES` in the place of the seal make the tree check refuse the version as
# invalid, at once, and a seal of exactly the largest size passes. Catches a seal read that follows a link, waits on a pipe or
# has no bound.
def test_a_seal_that_is_a_link_a_fifo_or_too_large_fails_the_tree_check() raises:
    var layout = _package("odd_seal")
    _stage(layout, "v1", "a")
    var seal = layout.seal_path("v1")
    var good = join(_base(layout), "good.seal")
    var bytes = read_file(seal)
    write_atomic(_base(layout), "good.seal", Span(bytes))
    unlink(seal)
    symlink(good, seal)
    var linked = _check_err(layout, "v1")
    _expect(linked, IoError.INVALID_DATA, "a link")
    unlink(seal)
    mkfifo(seal, 0o644)
    _expect(_check_err(layout, "v1"), IoError.INVALID_DATA, "a FIFO")
    unlink(seal)
    var padded = bytes.copy()
    while len(padded) < Int(MAX_SEAL_BYTES):
        padded.append(UInt8(ord(" ")))
    write_atomic(layout.dir(), "v1.seal", Span(padded))
    layout.check_tree("v1")
    padded.append(UInt8(ord(" ")))
    write_atomic(layout.dir(), "v1.seal", Span(padded))
    _expect(_check_err(layout, "v1"), IoError.INVALID_DATA, "a seal over the bound")


# Proves a link whose target names no file (`..`) names no version, and one that is not a link at all is an error. Catches
# `current()` answering a version for a target that has none.
def test_a_link_to_nothing_names_no_version() raises:
    var layout = _package("no_version")
    symlink("..", layout.current_path())
    assert_false(Bool(layout.current()))
    unlink(layout.current_path())
    _put(layout.current_path(), "not a link")
    var failed = False
    try:
        _ = layout.current()
    except e:
        failed = True
    assert_true(failed)


# Proves `expect_package` (what `prune` asks first) passes a package directory and refuses a binary directory as `InvalidInput`,
# with the text word for word. Catches a binary directory taken for a package directory.
def test_a_binary_directory_is_not_a_package_directory() raises:
    var layout = _package("expect")
    layout.expect_package()
    var binaries = Layout.new(join(_base(layout), "bin"))
    var failed = Optional[IoError]()
    try:
        binaries.expect_package()
    except e:
        failed = Optional[IoError](e.copy())
    _expect(failed, IoError.INVALID_INPUT, "a binary directory")
    assert_equal(
        String(failed.value()),
        "a binary directory stages files and a package directory stages trees",
    )


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
