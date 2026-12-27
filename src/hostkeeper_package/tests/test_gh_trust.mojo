# =============================================================================
# test_gh_trust.mojo -- `OwnedBy`, the file trust of `gh` and of the trusted root: a regular file, not a link, owned by the
# wanted account and writable by neither its group nor others, in a directory that is owned by it or by root and that neither
# its group nor others can write; and `judge`, the owner and mode judgment under it.
# =============================================================================
#
# The port of the `owned_by_*` tests and `the_judgment_accepts_the_wanted_owner_or_root_for_a_directory_and_nobody_else` of
# crates/hostkeeper-package/src/gh_tests.rs, with the same names. The Rust `TrustError` (of hostkeeper-config's trust.rs) is
# `hostkeeper_package.gh.TrustError`, one struct with a kind (`IO`, `NOT_REGULAR`, `NOT_DIRECTORY`, `OWNER`, `WRITABLE`) whose
# text is the Rust `Display`; `io::Error::kind()` of an `IO` error is `err.io.value().kind` (`IoError`, of the package's `_sys`); the Rust `TrustError::Io(e)`
# is `TrustError.from_io(e)` (a struct cannot have a field and a method of one name). A path is text;
# `fs::set_permissions` is `chmod`.
#
# New in the Mojo port: `TrustError`'s own texts (the Rust crate that has them is not ported here), that the owner is judged before
# the mode, and the mode a writable error carries (the permission bits only).
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_package.gh import OwnedBy, TrustError, judge
from hostkeeper_package._sys import IoError, chmod, join, lstat, mkdir, symlink, write_atomic
from hostkeeper_steps.fakes import scratch


def _protect(dir: String) raises:
    """Makes `dir` a directory only its owner can write, whatever the umask."""
    chmod(dir, 0o755)


def _trusted_file(dir: String, name: String, mode: Int) raises -> String:
    """A regular file of this account that only its owner can write, in a directory that only its owner can write."""
    var path = join(dir, name)
    _protect(dir)
    var content = String("content")
    write_atomic(dir, name, content.as_bytes())
    chmod(path, mode)
    return path^


def _uid_of(path: String) raises -> UInt32:
    return lstat(path).value().uid


def _refusal(trust: OwnedBy, path: String) raises -> TrustError:
    """What the check refuses `path` with; raises when it trusts it."""
    try:
        trust.check(path)
    except e:
        return e.copy()
    raise Error("taken: the path was trusted: " + path)


def _judged(found: UInt32, mode: UInt32, wanted: UInt32, also: List[UInt32]) raises -> TrustError:
    try:
        judge(found, mode, wanted, also)
    except e:
        return e.copy()
    raise Error("taken: the owner and mode were trusted")


def _uids(*ids: UInt32) -> List[UInt32]:
    var out = List[UInt32]()
    for id in ids:
        out.append(id)
    return out^


# Proves a regular file of the wanted owner that others cannot write passes, executable or not. Catches a good file refused.
def test_owned_by_accepts_a_regular_file_nobody_else_can_write() raises:
    var dir = scratch(test_tmpdir(), "gh_owned_ok")
    var modes = List[Int]()
    modes.append(0o644)
    modes.append(0o755)
    modes.append(0o600)
    for i in range(len(modes)):
        var path = _trusted_file(dir, "file-" + String(modes[i]), modes[i])
        OwnedBy(_uid_of(path)).check(path)


# Proves a file the group or others can write is refused with its mode, in the Rust words. Catches the group-write or other-write
# bit being ignored.
def test_owned_by_refuses_a_file_the_group_or_others_can_write() raises:
    var dir = scratch(test_tmpdir(), "gh_owned_writable")
    var modes = List[Int]()
    modes.append(0o664)
    modes.append(0o646)
    var texts = List[String]()
    texts.append("mode 664 lets the group or others write it")
    texts.append("mode 646 lets the group or others write it")
    for i in range(len(modes)):
        var path = _trusted_file(dir, "file-" + String(modes[i]), modes[i])
        var err = _refusal(OwnedBy(_uid_of(path)), path)
        assert_equal(String(err), texts[i])
        assert_true(err.kind == TrustError.WRITABLE)
        assert_equal(err.mode, UInt32(modes[i]))


# Proves a file of another owner is refused with both uids. Catches ownership not being compared.
def test_owned_by_refuses_a_file_of_another_owner() raises:
    var dir = scratch(test_tmpdir(), "gh_owned_owner")
    var path = _trusted_file(dir, "file", 0o644)
    var uid = _uid_of(path)
    var err = _refusal(OwnedBy(uid + 1), path)
    assert_equal(String(err), "owned by uid " + String(uid) + ", not the trusted uid " + String(uid + 1))
    assert_true(err.kind == TrustError.OWNER)
    assert_equal(err.found, uid)
    assert_equal(err.wanted, uid + 1)


# Proves a directory, a link to a good file and a missing path are refused: the directory as not a regular file, the link and the
# missing path as an I/O error, the missing one of kind not found. Catches a directory taken for a file, a link followed, and a
# missing file trusted.
def test_owned_by_refuses_a_directory_a_link_and_a_missing_path() raises:
    var dir = scratch(test_tmpdir(), "gh_owned_kinds")
    var good = _trusted_file(dir, "good", 0o644)
    var trust = OwnedBy(_uid_of(good))

    var as_dir = _refusal(trust, dir)
    assert_equal(String(as_dir), "not a regular file")
    assert_true(as_dir.kind == TrustError.NOT_REGULAR)

    var link = join(dir, "link")
    symlink(good, link)
    var linked = _refusal(trust, link)
    assert_true(linked.kind == TrustError.IO)
    assert_true(Bool(linked.io))

    var missing = _refusal(trust, join(dir, "missing"))
    assert_true(missing.kind == TrustError.IO)
    assert_equal(missing.io.value().kind, IoError.NOT_FOUND)
    assert_equal(String(missing), String(missing.io.value()))


# Proves a file in a directory the group or others can write is refused with the directory's mode, though the file itself is
# fine; the same file in a directory only its owner can write passes. Catches a trusted file whose directory entry anyone else
# can replace.
def test_owned_by_refuses_a_file_in_a_directory_the_group_or_others_can_write() raises:
    var dir = scratch(test_tmpdir(), "gh_owned_parent")
    var path = _trusted_file(dir, "file", 0o644)
    var trust = OwnedBy(_uid_of(path))
    var modes = List[Int]()
    modes.append(0o777)
    modes.append(0o775)
    modes.append(0o757)
    var octal = List[String]()
    octal.append("777")
    octal.append("775")
    octal.append("757")
    for i in range(len(modes)):
        chmod(dir, modes[i])
        var err = _refusal(trust, path)
        assert_equal(String(err), "mode " + octal[i] + " lets the group or others write it")
        assert_true(err.kind == TrustError.WRITABLE)
        assert_equal(err.mode, UInt32(modes[i]))
    var fine = List[Int]()
    fine.append(0o755)
    fine.append(0o700)
    fine.append(0o555)
    for i in range(len(fine)):
        chmod(dir, fine[i])
        trust.check(path)
    _protect(dir)


# Proves the owner and mode judgment: the wanted owner or an extra one passes, another owner is refused with both uids, and a
# group- or other-writable mode is refused with the permission bits only. Catches a directory owner other than the file's trusted
# uid or root accepted, and root refused.
def test_the_judgment_accepts_the_wanted_owner_or_root_for_a_directory_and_nobody_else() raises:
    judge(1000, 0o644, 1000, List[UInt32]())
    judge(1000, 0o755, 1000, _uids(0))
    judge(0, 0o755, 1000, _uids(0))
    var root = _judged(0, 0o755, 1000, List[UInt32]())
    assert_equal(String(root), "owned by uid 0, not the trusted uid 1000")
    var third = _judged(7, 0o755, 1000, _uids(0))
    assert_true(third.kind == TrustError.OWNER)
    assert_equal(third.found, UInt32(7))
    assert_equal(third.wanted, UInt32(1000))
    var group = _judged(0, 0o40775, 1000, _uids(0))
    assert_true(group.kind == TrustError.WRITABLE)
    assert_equal(group.mode, UInt32(0o775))
    var other = _judged(1000, 0o602, 1000, List[UInt32]())
    assert_true(other.kind == TrustError.WRITABLE)
    assert_equal(other.mode, UInt32(0o602))


# Proves the owner is judged before the mode: a file of another owner that is also writable is refused as owned by another.
# Catches the two checks in the other order, which would tell an operator the wrong thing to fix.
def test_the_owner_is_judged_before_the_mode() raises:
    var err = _judged(5, 0o666, 1000, List[UInt32]())
    assert_true(err.kind == TrustError.OWNER)


# Proves the texts of the other refusals: a directory that is not one and the I/O error text as written. Catches a text that
# drifted from the Rust crate whose errors operators already read in logs.
def test_the_trust_errors_read_as_the_rust_crate_wrote_them() raises:
    assert_equal(String(TrustError.not_regular()), "not a regular file")
    assert_equal(String(TrustError.not_directory()), "not a directory")
    assert_equal(String(TrustError.owner(3, 4)), "owned by uid 3, not the trusted uid 4")
    assert_equal(String(TrustError.writable(0o664)), "mode 664 lets the group or others write it")
    assert_equal(String(TrustError.from_io(IoError.own(IoError.OTHER, "disk"))), "disk")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
