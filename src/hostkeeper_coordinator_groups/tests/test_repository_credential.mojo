# =============================================================================
# test_repository_credential.mojo -- the credential file of a private repository: the one line sent as `Authorization`.
# =============================================================================
#
# Tests of crates/hostkeeper-coordinator/src/repository_credential.rs (its Rust file has no tests of its own: the rules were tested
# through `Repositories.Put` in repository_private_tests.rs, ported in test_repositories_private.mojo). They are made here at the
# function: the line is read without its final newline, and every file that is not one line of printable ASCII, and every file that
# is not a regular file of the coordinator's user with mode 0600 or 0400, is refused with the text that names the rule and not the
# path. The FIFO case is not made (the package has no `mkfifo`; the rule is `read_secret`'s, tested in hostkeeper_wire).
# =============================================================================

from std.os import mkdir, rmdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from libc.at_calls import at_cwd, fchmodat, symlinkat

from hostkeeper_coordinator_groups.repository_credential import CredentialError, MAX_BYTES, read_credential
from hostkeeper_coordinator_groups.testing_prerequisites import Scratch


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    for b in text.as_bytes():
        out.append(b)
    return out^


def _file(mut scratch: Scratch, name: String, bytes: List[UInt8], mode: Int) raises -> String:
    var path = scratch.write_bytes(name, bytes)
    fchmodat(at_cwd(), path, mode)
    return path^


def _error(path: String) -> Optional[CredentialError]:
    try:
        _ = read_credential(path)
    except why:
        return Optional[CredentialError](why.copy())
    return Optional[CredentialError]()


# Proves: the line of a file of mode 0600 or 0400 is read without its final newline, up to 4096 bytes, with or without the newline,
# spaces inside it kept.
# Catches: a newline sent in a header, a line cut short, or a read-only file refused.
def test_the_line_is_read_without_its_final_newline() raises:
    var scratch = Scratch()
    var plain = _file(scratch, "plain", _bytes("Bearer s3cret-token-value"), 0o600)
    assert_equal(read_credential(plain), "Bearer s3cret-token-value")
    var newline = _file(scratch, "newline", _bytes("Basic YTpi\n"), 0o400)
    assert_equal(read_credential(newline), "Basic YTpi")
    var longest = _file(scratch, "longest", List[UInt8](length=Int(MAX_BYTES), fill=UInt8(97)), 0o600)
    assert_equal(len(read_credential(longest).as_bytes()), 4096)
    var spaced = _file(scratch, "spaced", _bytes("a  b "), 0o600)
    assert_equal(read_credential(spaced), "a  b ")
    scratch.finish()


# Proves: a file that is empty, a newline only, two lines, holding a control character, a DEL or a byte past ASCII, or one byte over
# 4096 is `LINE` with the text that names the rule; a file readable by group or other, a link, a directory and a path that is not
# there are `FILE`, whose text names the flag and never the path.
# Catches: a credential accepted that the origin read would then fail on, a link followed, or a path in an error.
def test_a_file_that_is_not_one_line_or_not_private_is_refused() raises:
    var scratch = Scratch()
    var lines = List[String]()
    lines.append(_file(scratch, "empty", List[UInt8](), 0o600))
    lines.append(_file(scratch, "newline-only", _bytes("\n"), 0o600))
    lines.append(_file(scratch, "two", _bytes("a\nb\n"), 0o600))
    lines.append(_file(scratch, "tab", _bytes("a\tb"), 0o600))
    lines.append(_file(scratch, "del", _bytes("a" + chr(127)), 0o600))
    lines.append(_file(scratch, "wide", _bytes("a" + chr(0xE9)), 0o600))
    lines.append(_file(scratch, "over", List[UInt8](length=Int(MAX_BYTES) + 1, fill=UInt8(97)), 0o600))
    for i in range(len(lines)):
        var why = _error(lines[i])
        assert_true(Bool(why))
        assert_true(why.value() == CredentialError.line())
        assert_equal(
            String(why.value()), "the credential file must hold one line of 1 to 4096 printable ASCII characters"
        )
    var good = _file(scratch, "good", _bytes("Bearer x"), 0o600)
    var link = scratch.path("link")
    symlinkat(good, at_cwd(), link)
    scratch.remember("link")
    var folder = scratch.path("folder")
    mkdir(folder)
    var files = List[String]()
    files.append(_file(scratch, "group", _bytes("Bearer x"), 0o640))
    files.append(_file(scratch, "other", _bytes("Bearer x"), 0o604))
    files.append(link.copy())
    files.append(folder.copy())
    files.append(scratch.path("absent"))
    for i in range(len(files)):
        var why = _error(files[i])
        assert_true(Bool(why))
        assert_true(why.value().kind == CredentialError.FILE)
        assert_false(files[i] in String(why.value()))
        assert_true("credential_file" in String(why.value()))
    rmdir(folder)
    scratch.finish()


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
