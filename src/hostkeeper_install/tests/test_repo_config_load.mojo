# =============================================================================
# test_repo_config_load.mojo -- the host's repository configuration: `load` reads
# `<name>.sources` files and the keyrings they name from a scratch directory and refuses
# the start on each defect, naming the path.
# =============================================================================
#
# The port of the first half of crates/hostkeeper-install/tests/repositories.rs (the tests of
# the directory, the names, the files' owner, kind, mode, size and encoding, and the stray
# files), under the names they have there. The tests of the stanza's rules are in
# test_repo_config_stanza.mojo.
#
# Rust values become Mojo ones: `RepositoriesError`, `FileFault` and `Rule` are structs with a
# `kind` and static constructors, equal by value, whose `String(...)` is the Rust `Display`.
# A path is a `String`; the scratch directory is `hostkeeper_steps.fakes.scratch`. The operating
# system's words (`Permission denied (os error 13)`) are `String(IoError.os(13))` here, which is
# what the Rust `io::Error` writes. A test that needs a file no one can read stops, with its
# reason printed, when the tests run as root.
#
# No fixture file is read.
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_steps._sys import IoError, chmod, geteuid, join, mkdir, symlink, unlink, write_private
from hostkeeper_steps.fakes import scratch

from hostkeeper_install.repository_config import (
    MAX_SOURCES_BYTES,
    FileFault,
    Repositories,
    RepositoriesError,
    Repository,
    Rule,
    load,
)


def _keyring() -> List[UInt8]:
    """A keyring's bytes as the loader takes them: binary, its first byte an OpenPGP packet header (bit 7 set)."""
    var out = List[UInt8]()
    out.append(0x99)
    out.append(0x01)
    out.append(0x0D)
    out.append(0x04)
    out.append(0x00)
    out.append(0xFF)
    out.append(0x0A)
    return out^


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    out.extend(text.as_bytes())
    return out^


def _me() -> UInt32:
    return geteuid()


def _put(dir: String, name: String, bytes: List[UInt8], mode: Int) raises -> String:
    """Writes `bytes` at `dir/name` with `mode`; answers the path."""
    var path = join(dir, name)
    write_private(path, Span(bytes))
    chmod(path, mode)
    return path^


def _put_text(dir: String, name: String, text: String, mode: Int) raises -> String:
    return _put(dir, name, _bytes(text), mode)


def _scratch(name: String) raises -> String:
    return scratch(test_tmpdir(), "cfg_load_" + name)


def _repo_dir(name: String) raises -> String:
    """A repository directory (mode 0755) in a new scratch directory, holding the keyring `k.gpg`."""
    var dir = join(_scratch(name), "repositories")
    mkdir(dir)
    chmod(dir, 0o755)
    _ = _put(dir, "k.gpg", _keyring(), 0o644)
    return dir^


def _good(dir: String) -> String:
    """A valid stanza whose keyring is `dir/k.gpg`."""
    return (
        "Types: deb\nURIs: https://repo.example.com/debian\nSuites: stable\nComponents: main\nSigned-By: "
        + dir
        + "/k.gpg\n"
    )


def _q(text: String) -> String:
    """The text as Rust's `{:?}` writes a plain one."""
    return '"' + text + '"'


def _refused(dir: String, uid: UInt32) raises -> RepositoriesError:
    """The refusal `load` gives; raises when `load` accepts the directory."""
    try:
        _ = load(dir, uid)
    except e:
        return e.copy()
    raise Error("the start was not refused: " + dir)


def _root_skip(why: String) -> Bool:
    if geteuid() == 0:
        print("skipped: " + why + ", and root reads any file")
        return True
    return False


# Proves a stanza with comments and an https URI loads as an entry with its name, URI, suite,
# components, keyring and text, and that the repositories answer get, names and is_empty.
# Catches an entry that loses a field, a comment that is read as a key, or a text that is
# not the file's.
def test_a_valid_https_entry_loads_with_its_fields() raises:
    var dir = _repo_dir("https")
    var text = (
        "# the vendor's repository\nTypes: deb\nURIs: https://repo.example.com/debian\n"
        + "# a comment between fields\nSuites: stable\nComponents: main contrib\n"
        + "Signed-By: "
        + dir
        + "/k.gpg\n\n# trailing comment\n"
    )
    _ = _put_text(dir, "vendor-1.sources", text, 0o644)
    var repositories = load(dir, _me())
    var names = repositories.names()
    assert_equal(len(names), 1)
    assert_equal(names[0], "vendor-1")
    assert_false(repositories.is_empty())
    var components = List[String]()
    components.append("main")
    components.append("contrib")
    var want = Repository(
        "vendor-1", "https://repo.example.com/debian", "stable", components^, join(dir, "k.gpg"), text
    )
    var found = repositories.get("vendor-1")
    assert_true(Bool(found))
    assert_true(found.value() == want)
    assert_false(Bool(repositories.get("other")))


# Proves a `file:/` URI loads, and that continuation lines (tab and spaces) extend the
# Components field. Catches a continuation that is dropped or glued to the word before it.
def test_a_valid_file_uri_entry_with_a_continued_field_loads() raises:
    var dir = _repo_dir("file_uri")
    var text = (
        "Types: deb\nURIs: file:/srv/repo\nSuites: testing\nComponents: main\n\tcontrib\n  extra\n"
        + "Signed-By: "
        + dir
        + "/k.gpg\nCheck-Valid-Until: yes\n"
    )
    _ = _put_text(dir, "local.sources", text, 0o644)
    var repositories = load(dir, _me())
    var found = repositories.get("local").value().copy()
    assert_equal(found.uri, "file:/srv/repo")
    assert_equal(found.suite, "testing")
    assert_equal(len(found.components), 3)
    assert_equal(found.components[0], "main")
    assert_equal(found.components[1], "contrib")
    assert_equal(found.components[2], "extra")


# Proves keys are read without regard to case and a 32-byte name is inside the grammar.
# Catches a key compared case-sensitively, or a name bound that is off by one.
def test_a_key_is_read_in_any_case_and_a_name_of_32_bytes_is_accepted() raises:
    var dir = _repo_dir("key_case")
    var text = (
        "TYPES: deb\nuris: https://r.example/x\nSuItEs: s\ncomponents: main\nSIGNED-BY: " + dir + "/k.gpg\n"
    )
    var name = String("a") * 32
    _ = _put_text(dir, name + ".sources", text, 0o644)
    var names = load(dir, _me()).names()
    assert_equal(len(names), 1)
    assert_equal(names[0], name)


# Proves two entries load in name order whatever the file modes (0644 or 0600), sharing one
# keyring, and that `Repositories` built from the entries in another order is the same set.
# Catches an order that follows the directory's, or a mode other than a group's or others'
# write bit that is refused.
def test_several_entries_load_by_name_and_may_share_a_keyring() raises:
    var dir = _repo_dir("several")
    _ = _put_text(dir, "b.sources", _good(dir), 0o644)
    _ = _put_text(dir, "a.sources", _good(dir), 0o600)
    var repositories = load(dir, _me())
    var names = repositories.names()
    assert_equal(len(names), 2)
    assert_equal(names[0], "a")
    assert_equal(names[1], "b")
    var swapped = List[Repository]()
    swapped.append(repositories.get("b").value().copy())
    swapped.append(repositories.get("a").value().copy())
    assert_true(Repositories(swapped^) == repositories)


# Proves an empty directory and a missing one are no repository, not a refusal.
# Catches a host with no repository that cannot start.
def test_an_empty_directory_and_a_missing_one_are_no_repository() raises:
    var base = _scratch("none")
    var empty = join(base, "empty")
    mkdir(empty)
    chmod(empty, 0o755)
    var dirs = List[String]()
    dirs.append(empty)
    dirs.append(join(base, "missing"))
    for dir in dirs:
        var repositories = load(dir, _me())
        assert_true(repositories.is_empty())
        assert_equal(len(repositories.names()), 0)
        assert_true(repositories == Repositories())


# Proves an upper-case name, an empty stem, an underscore and a 33-byte name are refused with
# the file's path and the name in the text.
# Catches a start that accepts a name no order can name.
def test_a_name_outside_the_grammar_is_refused_naming_the_file() raises:
    var files = List[String]()
    var stems = List[String]()
    files.append("A.sources")
    stems.append("A")
    files.append(".sources")
    stems.append("")
    files.append("a_b.sources")
    stems.append("a_b")
    var long = String("a") * 33
    files.append(long + ".sources")
    stems.append(long)
    for i in range(len(files)):
        var dir = _repo_dir("name_" + String(i))
        var path = _put_text(dir, files[i], _good(dir), 0o644)
        var error = _refused(dir, _me())
        assert_true(error == RepositoriesError.name(path, stems[i]), files[i])
        assert_equal(
            String(error),
            path + ": the name " + _q(stems[i]) + " is not 1 to 32 bytes of [a-z0-9-]",
        )


# Proves a directory owned by a user other than the expected one is refused with both uids in
# the text. Catches an owner that is not checked.
def test_a_directory_not_owned_by_the_expected_user_is_refused() raises:
    var dir = _repo_dir("owner")
    _ = _put_text(dir, "a.sources", _good(dir), 0o644)
    var loaded = load(dir, _me())
    assert_equal(len(loaded.names()), 1)
    var other = _me() + 1
    var error = _refused(dir, other)
    assert_true(error == RepositoriesError.file(dir, FileFault.wrong_owner(Int(_me()), Int(other))))
    assert_equal(String(error), dir + ": is owned by uid " + String(_me()) + ", not " + String(other))


# Proves a directory group-writable (0775) is refused with its mode.
# Catches a directory another account can add a file to.
def test_a_directory_writable_by_group_is_refused() raises:
    var dir = _repo_dir("dir_writable")
    chmod(dir, 0o775)
    var error = _refused(dir, _me())
    assert_true(error == RepositoriesError.file(dir, FileFault.writable(0o775)))
    assert_equal(String(error), dir + ": has mode 0775: group or others can write it")


# Proves the directory given as a link, or as a regular file, is refused.
# Catches a link that is followed out of the configuration directory.
def test_a_directory_that_is_a_link_or_a_file_is_refused() raises:
    var dir = _repo_dir("dir_link")
    var base = _scratch("dir_link_base")
    var link = join(base, "link")
    symlink(dir, link)
    var error = _refused(link, _me())
    assert_true(error == RepositoriesError.file(link, FileFault.link()))
    assert_equal(String(error), link + ": is a symbolic link")
    var file = _put_text(base, "plain", "x", 0o644)
    var plain = _refused(file, _me())
    assert_true(plain == RepositoriesError.file(file, FileFault.not_directory()))
    assert_equal(String(plain), file + ": is not a directory")


# Proves a directory that cannot be listed, and one whose parent cannot be searched, are
# refused with the operating system's error.
# Catches an unreadable directory that is taken for an empty one.
def test_a_directory_that_cannot_be_read_or_reached_is_refused_with_the_os_error() raises:
    if _root_skip("no directory is unreadable to root"):
        return
    var dir = _repo_dir("dir_unreadable")
    chmod(dir, 0o000)
    var unreadable = _refused(dir, _me())
    chmod(dir, 0o755)
    var base = _scratch("dir_unreachable")
    var closed = join(base, "closed")
    mkdir(closed)
    var inner = join(closed, "repositories")
    mkdir(inner)
    chmod(closed, 0o000)
    var unreached = _refused(inner, _me())
    chmod(closed, 0o755)
    assert_equal(String(unreadable), dir + ": cannot be read: " + String(IoError.os(13)))
    assert_equal(String(unreached), inner + ": cannot be read: " + String(IoError.os(13)))


# Proves a `.sources` file writable by group, by others or by both is refused with its mode.
# Catches a trust root that another account can change.
def test_a_sources_file_writable_by_group_or_others_is_refused() raises:
    var modes = List[Int]()
    modes.append(0o664)
    modes.append(0o646)
    modes.append(0o666)
    var shown = List[String]()
    shown.append("0664")
    shown.append("0646")
    shown.append("0666")
    for i in range(len(modes)):
        var dir = _repo_dir("sources_mode_" + String(i))
        var path = _put_text(dir, "a.sources", _good(dir), modes[i])
        var error = _refused(dir, _me())
        assert_true(error == RepositoriesError.file(path, FileFault.writable(modes[i])))
        assert_equal(String(error), path + ": has mode " + shown[i] + ": group or others can write it")


# Proves a keyring writable by group or by others is refused, naming the entry that names it.
# Catches a keyring another account can replace.
def test_a_keyring_writable_by_group_or_others_is_refused_naming_the_entry() raises:
    var modes = List[Int]()
    modes.append(0o664)
    modes.append(0o646)
    var shown = List[String]()
    shown.append("0664")
    shown.append("0646")
    for i in range(len(modes)):
        var dir = _repo_dir("keyring_mode_" + String(i))
        var path = _put_text(dir, "a.sources", _good(dir), 0o644)
        _ = _put(dir, "k.gpg", _keyring(), modes[i])
        var error = _refused(dir, _me())
        assert_true(error == RepositoriesError.keyring(path, FileFault.writable(modes[i])))
        assert_equal(
            String(error),
            path + ": the keyring it names has mode " + shown[i] + ": group or others can write it",
        )


# Proves a keyring that is a link, is missing, or is a directory is refused, naming the entry.
# Catches a keyring link that is followed to a file outside the directory.
def test_a_keyring_that_is_a_link_or_missing_or_not_a_file_is_refused() raises:
    var dir = _repo_dir("keyring_link")
    var path = _put_text(dir, "a.sources", _good(dir), 0o644)
    unlink(join(dir, "k.gpg"))
    var outside = _put(_scratch("keyring_link_outside"), "outside", _keyring(), 0o644)
    symlink(outside, join(dir, "k.gpg"))
    var error = _refused(dir, _me())
    assert_true(error == RepositoriesError.keyring(path, FileFault.link()))
    assert_equal(String(error), path + ": the keyring it names is a symbolic link")
    unlink(join(dir, "k.gpg"))
    var missing = _refused(dir, _me())
    assert_equal(String(missing), path + ": the keyring it names cannot be read: " + String(IoError.os(2)))
    mkdir(join(dir, "k.gpg"))
    chmod(join(dir, "k.gpg"), 0o755)
    var not_file = _refused(dir, _me())
    assert_true(not_file == RepositoriesError.keyring(path, FileFault.not_regular()))
    assert_equal(String(not_file), path + ": the keyring it names is not a regular file")


# Proves a `.sources` entry that is a link (never followed), a directory, or unreadable is
# refused. Catches an entry file that is followed out of the directory.
def test_a_sources_file_that_is_a_link_a_directory_or_unreadable_is_refused() raises:
    var dir = _repo_dir("sources_kinds")
    var target = _put_text(dir, "k2.gpg", "x", 0o644)
    var path = join(dir, "a.sources")
    symlink(target, path)
    var error = _refused(dir, _me())
    assert_true(error == RepositoriesError.file(path, FileFault.link()))
    assert_equal(String(error), path + ": is a symbolic link")
    unlink(path)
    mkdir(path)
    chmod(path, 0o755)
    var as_dir = _refused(dir, _me())
    assert_equal(String(as_dir), path + ": is not a regular file")
    if _root_skip("no file is unreadable to root"):
        return
    var dir2 = _repo_dir("sources_unreadable")
    var path2 = _put_text(dir2, "a.sources", _good(dir2), 0o000)
    var unreadable = _refused(dir2, _me())
    assert_equal(String(unreadable), path2 + ": cannot be read: " + String(IoError.os(13)))


# Proves a file no stanza's Signed-By names, and a keyring no entry names, are refused as
# stray. Catches a configuration directory that holds files nothing accounts for.
def test_a_file_no_signed_by_names_is_refused_as_stray() raises:
    var dir = _repo_dir("stray")
    _ = _put_text(dir, "a.sources", _good(dir), 0o644)
    var stray = _put_text(dir, "notes.txt", "x", 0o644)
    var error = _refused(dir, _me())
    assert_true(error == RepositoriesError.stray(stray))
    assert_equal(String(error), stray + ": neither a .sources file nor a keyring one names")
    # A keyring and no entry that names it is stray too.
    unlink(join(dir, "a.sources"))
    unlink(stray)
    assert_true(_refused(dir, _me()) == RepositoriesError.stray(join(dir, "k.gpg")))


# Proves a subdirectory of the configuration directory is refused.
# Catches a directory taken for a file nothing needs.
def test_a_subdirectory_is_refused_as_stray() raises:
    var dir = _repo_dir("subdir")
    _ = _put_text(dir, "a.sources", _good(dir), 0o644)
    var sub = join(dir, "sub")
    mkdir(sub)
    chmod(sub, 0o755)
    assert_true(_refused(dir, _me()) == RepositoriesError.stray(sub))


# Proves a file of exactly MAX_SOURCES_BYTES loads and one byte more is refused.
# Catches a bound that is off by one in either direction.
def test_a_file_over_the_size_bound_is_refused_and_one_at_it_is_accepted() raises:
    var dir = _repo_dir("size")
    var base = _good(dir)
    var want = MAX_SOURCES_BYTES
    var pad = want - base.byte_length()
    var at = base + "#" + String("x") * (pad - 2) + "\n"
    assert_equal(at.byte_length(), want)
    _ = _put_text(dir, "a.sources", at, 0o644)
    assert_equal(len(load(dir, _me()).names()), 1)
    var over = base + "#" + String("x") * (pad - 1) + "\n"
    assert_equal(over.byte_length(), want + 1)
    var path = _put_text(dir, "a.sources", over, 0o644)
    var error = _refused(dir, _me())
    assert_true(error == RepositoriesError.file(path, FileFault.too_large()))
    assert_equal(String(error), path + ": is over 16384 bytes")


# Proves a file with bytes that are not UTF-8 is refused.
# Catches an entry read lossily, whose text a run would then copy to its work directory.
def test_a_file_that_is_not_utf8_is_refused() raises:
    var dir = _repo_dir("utf8")
    var bytes = _bytes(_good(dir))
    bytes.extend(_bytes("# "))
    bytes.append(0xFF)
    bytes.append(0xFE)
    bytes.append(0x0A)
    var path = _put(dir, "a.sources", bytes, 0o644)
    var error = _refused(dir, _me())
    assert_true(error == RepositoriesError.file(path, FileFault.not_utf8()))
    assert_equal(String(error), path + ": is not UTF-8")


# New in the Mojo port. Proves the constants of the format and that errors of different kinds,
# or of one kind with different data, are not equal. Catches an equality that compares only
# the kind.
def test_errors_compare_by_kind_and_data() raises:
    assert_equal(MAX_SOURCES_BYTES, 16 * 1024)
    assert_true(FileFault.writable(0o664) != FileFault.writable(0o646))
    assert_true(FileFault.link() != FileFault.not_regular())
    assert_true(FileFault.over(6) == FileFault.over(6))
    assert_true(FileFault.wrong_owner(1, 2) != FileFault.wrong_owner(1, 3))
    assert_true(FileFault.unreadable("a") != FileFault.unreadable("b"))
    assert_true(RepositoriesError.stray("a") != RepositoriesError.stray("b"))
    assert_true(RepositoriesError.stray("a") != RepositoriesError.file("a", FileFault.link()))
    assert_true(RepositoriesError.name("a", "x") != RepositoriesError.name("a", "y"))
    assert_true(
        RepositoriesError.stanza("a", Rule.no_stanza()) != RepositoriesError.keyring("a", FileFault.link())
    )


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
