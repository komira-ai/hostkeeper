# =============================================================================
# test_secret.mojo -- the secret file rule on real files: a regular file of this
# user with mode 0600 or 0400, never followed through a symlink, and an error
# that names the flag and the rule, never the path or the content.
# =============================================================================
#
# The port of the tests of crates/hostkeeper-wire/src/secret_tests.rs that make
# files (the others are in test_secret_text.mojo). Each test makes its files in
# a fresh `mkdtemp` directory and removes them at its end. A file of another
# user cannot be made without root: that rule is checked in test_secret_text.mojo
# on `file_rule` directly, as the Rust tests do.
# =============================================================================

from std.os import mkdir, remove, rmdir
from std.tempfile import mkdtemp
from std.testing import assert_equal, assert_true

from libc.at_calls import OpenFlags, at_cwd, fchmodat, openat, symlinkat
from libc.path_calls import lstat
from libc.sys_error import SysError
from libc.trusted_open import TrustError, TrustRefusal

from hostkeeper_wire.secret import (
    TOKEN_FLAG,
    SecretError,
    SecretErrorKind,
    euid,
    open_token,
    read_fd_limited,
    read_secret,
    read_token,
    refusal_of,
)

comptime TOKEN: StaticString = "tok-0123456789abcdef0123456789abcdef"
comptime TOKEN_REFUSAL: StaticString = "--token-file: it must hold one token of 32 to 4096 visible ASCII characters"


def _repeat(text: String, count: Int) -> String:
    var out = String()
    for _ in range(count):
        out += text
    return out^


def _file(dir: String, name: String, text: String, mode: Int) raises -> String:
    """The file `name` of `dir` holding `text`, of mode `mode`."""
    var path = dir + "/" + name
    with open(path, "w") as f:
        f.write(text)
    fchmodat(at_cwd(), path, mode)
    return path


def _remove_all(dir: String, names: List[String]) raises:
    """Remove the files `names` of `dir` (links too) and the directory."""
    for i in range(len(names)):
        remove(dir + "/" + names[i])
    rmdir(dir)


def _refused(path: String) raises -> String:
    """The text `read_token` refuses the file at `path` with; raises when it reads."""
    var text = Optional[String]()
    try:
        _ = read_token(path)
    except e:
        text = Optional[String](String(e))
    if not text:
        raise Error("read as a token: " + path)
    return text.take()


def _refused_open(path: String) raises -> SecretError:
    """The refusal `open_token` answers for the file at `path`; raises when it opens."""
    var error = Optional[SecretError]()
    try:
        var opened = open_token(path)
        _ = opened^
    except e:
        error = Optional[SecretError](e.copy())
    if not error:
        raise Error("opened as a token file: " + path)
    return error.take()


def _text(bytes: List[UInt8]) -> String:
    """The text of ASCII `bytes`."""
    var out = String()
    for i in range(len(bytes)):
        out += chr(Int(bytes[i]))
    return out^


def _no_path_or_content(text: String, path: String) raises:
    assert_equal(text.find(path).or_else(-1), -1, "path in " + text)
    assert_equal(text.find("X-Evil").or_else(-1), -1, "content in " + text)
    assert_equal(text.find(String(TOKEN)).or_else(-1), -1, "token in " + text)


def test_the_token_file_is_held_to_the_file_rule() raises:
    # Proves: a 0400 file with surrounding whitespace reads as the token, and
    # every other file is refused with the flag and its rule, in full: a mode
    # wider than 0600/0400 (0644, 0700, 0640), a directory, a symlink, a missing
    # file, a token too short, one that holds two words or a byte that could
    # split a header, an empty one, too long, not UTF-8; none names the path or
    # the content. Catches a token file accepted that the rule refuses, and an
    # error text that holds the secret or the file's path.
    var dir = mkdtemp()
    var good = _file(dir, "good", "  " + String(TOKEN) + "\n\n", 0o400)
    assert_equal(read_token(good), String(TOKEN))
    var mode_text = "--token-file: its mode must be 0600 or 0400"
    var names = List[String]()
    names.append("good")
    var wide_names: List[String] = ["r", "wide", "group"]
    var wide_modes: List[Int] = [0o644, 0o700, 0o640]
    for i in range(3):
        var path = _file(dir, wide_names[i], String(TOKEN), wide_modes[i])
        names.append(wide_names[i])
        var text = _refused(path)
        assert_equal(text, mode_text)
        _no_path_or_content(text, path)
    var short = _file(dir, "short", "tok-short", 0o600)
    var split = _file(dir, "split", String(TOKEN) + "\r\nX-Evil: 1", 0o600)
    var inner = _file(dir, "inner", String(TOKEN) + " " + String(TOKEN), 0o600)
    var empty = _file(dir, "empty", "  \n", 0o600)
    var long = _file(dir, "long", _repeat("t", 4097), 0o600)
    var exact = _file(dir, "exact", _repeat("t", 4096), 0o600)
    names.append("short")
    names.append("split")
    names.append("inner")
    names.append("empty")
    names.append("long")
    names.append("exact")
    var binary = dir + "/binary"
    with open(binary, "w") as f:
        var bytes = List[UInt8]()
        for _ in range(40):
            bytes.append(0xFF)
        f.write_bytes(Span(bytes))
    fchmodat(at_cwd(), binary, 0o600)
    names.append("binary")
    var link = dir + "/link"
    symlinkat(good, at_cwd(), link)
    names.append("link")
    var no_token = List[String]()
    no_token.append(short.copy())
    no_token.append(split.copy())
    no_token.append(inner.copy())
    no_token.append(empty.copy())
    no_token.append(long.copy())
    no_token.append(binary.copy())
    for i in range(len(no_token)):
        var text = _refused(no_token[i])
        assert_equal(text, String(TOKEN_REFUSAL), no_token[i])
        _no_path_or_content(text, no_token[i])
    var missing = dir + "/missing"
    assert_equal(_refused(missing), "--token-file: entity not found")
    var through_link = _refused(link)
    assert_equal(through_link, "--token-file: filesystem loop or indirection limit (e.g. symlink loop)")
    _no_path_or_content(through_link, link)
    assert_equal(_refused(dir), "--token-file: it is not a regular file")
    assert_equal(read_token(exact).byte_length(), 4096)
    assert_equal(String(TOKEN_FLAG), "--token-file")
    _remove_all(dir, names)


def test_a_mode_0600_file_is_read() raises:
    # Proves: the usual mode 0600 token file reads, as the mode 0400 one of the
    # test above does. Catches a rule that wants 0400 alone.
    var dir = mkdtemp()
    var path = _file(dir, "token", String(TOKEN), 0o600)
    assert_equal(read_token(path), String(TOKEN))
    var names = List[String]()
    names.append("token")
    _remove_all(dir, names)


def test_a_directory_is_refused_as_not_a_regular_file() raises:
    # Proves: a directory named as the token file is refused as not a regular
    # file, with the flag and no path (the open succeeds on a directory, so the
    # kind is judged on the open descriptor). A FIFO takes the same branch of
    # the trusted open, whose test of the open that never waits for a writer is
    # komira's: this package makes no FFI call to make one. Catches a file of
    # another kind read as a secret, and a refusal that names the path.
    var dir = mkdtemp()
    var below = dir + "/token"
    mkdir(below)
    var text = _refused(below)
    assert_equal(text, "--token-file: it is not a regular file")
    assert_equal(text.find(below).or_else(-1), -1, "path in " + text)
    rmdir(below)
    rmdir(dir)


def test_a_path_the_system_refuses_is_said_as_its_error_kind() raises:
    # Proves: a path through a file (ENOTDIR), a name too long (ENAMETOOLONG)
    # and a path holding a NUL byte (EINVAL) are refused with the text of the
    # `ErrorKind` Rust decodes each to. Catches an errno said as another kind,
    # or as a number.
    var dir = mkdtemp()
    var path = _file(dir, "file", String(TOKEN), 0o600)
    assert_equal(_refused(path + "/below"), "--token-file: not a directory")
    assert_equal(_refused(dir + "/" + _repeat("n", 300)), "--token-file: invalid filename")
    assert_equal(_refused(dir + "/a" + chr(0) + "b"), "--token-file: invalid input parameter")
    var names = List[String]()
    names.append("file")
    _remove_all(dir, names)


def test_the_token_is_read_on_every_call() raises:
    # Proves: the file is read on every call, so a rotated token needs no
    # restart. Catches a token cached for ever.
    var dir = mkdtemp()
    var path = _file(dir, "token", String(TOKEN), 0o600)
    assert_equal(read_token(path), String(TOKEN))
    var rotated = "rotated-0123456789abcdef0123456789abcdef"
    with open(path, "w") as f:
        f.write(rotated)
    assert_equal(read_token(path), rotated)
    var names = List[String]()
    names.append("token")
    _remove_all(dir, names)


def test_an_open_token_is_checked_at_the_open_and_read_from_its_descriptor() raises:
    # Proves: `open_token` checks the file when it opens it and reads it later
    # from the descriptor it keeps: the token is read after the file is made
    # unreadable and removed; a file the rule refuses is refused at the open,
    # a file that holds no token at the read; and an open token writes as
    # `OpenToken`, nothing of the file. Catches `pxe serve` reading the token
    # by its path after it dropped to a user that cannot open it, or a check of
    # the file deferred past the open.
    var dir = mkdtemp()
    var path = _file(dir, "token", String(TOKEN) + "\n", 0o600)
    var opened = open_token(path)
    assert_equal(String(opened), "OpenToken")
    fchmodat(at_cwd(), path, 0o000)
    remove(path)
    assert_equal(opened^.read(), String(TOKEN))
    var readable = _file(dir, "readable", String(TOKEN), 0o644)
    assert_true(
        _refused_open(readable) == SecretError.rule(String(TOKEN_FLAG), "its mode must be 0600 or 0400"),
        "a file the rule refuses is refused at the open",
    )
    var short = _file(dir, "short", "tok-short", 0o600)
    var late = open_token(short)
    var error = Optional[SecretError]()
    try:
        _ = late^.read()
    except e:
        error = Optional[SecretError](e.copy())
    assert_true(Bool(error), "the file passes the rule and holds no token")
    assert_true(error.value() == SecretError.token(String(TOKEN_FLAG)))
    var names = List[String]()
    names.append("readable")
    names.append("short")
    _remove_all(dir, names)


def test_a_missing_file_is_refused_at_the_open() raises:
    # Proves: `open_token` of a missing file is the `IO` refusal with the
    # NotFound text. Catches a missing file reported as a rule or a token fault.
    var dir = mkdtemp()
    var error = _refused_open(dir + "/missing")
    assert_true(error.kind == SecretErrorKind.IO)
    assert_equal(String(error), "--token-file: entity not found")
    _remove_all(dir, List[String]())


def test_a_secret_is_read_up_to_one_byte_past_the_limit() raises:
    # Proves: `read_secret` returns the file's bytes and one more than `limit`
    # at most, so that a caller sees a file that is too long: a file of exactly
    # `limit` bytes comes whole, of `limit + 1` bytes comes whole (one past),
    # and of more is cut one past the limit; and an error names the flag it is
    # given. Catches a secret read past its limit, or cut at it.
    var dir = mkdtemp()
    var path = _file(dir, "s", "0123456789", 0o600)
    assert_equal(_text(read_secret(path, "--x", 100)), "0123456789")
    assert_equal(_text(read_secret(path, "--x", 10)), "0123456789")
    assert_equal(_text(read_secret(path, "--x", 9)), "0123456789")
    assert_equal(_text(read_secret(path, "--x", 4)), "01234")
    var open_file = _file(dir, "open", "x", 0o666)
    var text = Optional[String]()
    try:
        _ = read_secret(open_file, "--services-file", 10)
    except e:
        text = Optional[String](String(e))
    assert_true(Bool(text), "mode 0666 is refused")
    assert_equal(text.value(), "--services-file: its mode must be 0600 or 0400")
    var big = _file(dir, "big", _repeat("a", 9000), 0o600)
    assert_equal(len(read_secret(big, "--x", 5000)), 5001)
    assert_equal(len(read_secret(big, "--x", 4096)), 4097)
    assert_equal(len(read_secret(big, "--x", 100000)), 9000)
    var names = List[String]()
    names.append("s")
    names.append("open")
    names.append("big")
    _remove_all(dir, names)


def test_a_secret_limit_of_zero_or_u64_max_does_not_overflow() raises:
    # Proves: a limit of 0 still reads one byte, so a non-empty file is seen to
    # be too long, and the largest limit reads the whole file instead of
    # overflowing; an empty file reads as no bytes. Catches an overflow at the
    # extremes of the limit.
    var dir = mkdtemp()
    var path = _file(dir, "s", "0123456789", 0o600)
    assert_equal(_text(read_secret(path, "--x", 0)), "0")
    assert_equal(_text(read_secret(path, "--x", UInt64(0xFFFFFFFFFFFFFFFF))), "0123456789")
    var empty = _file(dir, "empty", "", 0o600)
    assert_equal(len(read_secret(empty, "--x", 10)), 0)
    var names = List[String]()
    names.append("s")
    names.append("empty")
    _remove_all(dir, names)


def test_a_read_that_fails_is_said_as_an_uncategorized_error() raises:
    # Proves: a descriptor that cannot be read (a directory's) is the `IO`
    # refusal of the flag with the text `uncategorized error`: Mojo's read
    # names no errno, which is the kind Rust gives an errno it maps to none.
    # Catches a read failure that is swallowed as the end of the file, or one
    # that raises something other than a `SecretError`.
    var dir = mkdtemp()
    var fd = openat(at_cwd(), dir, OpenFlags.READ_ONLY)
    var text = Optional[String]()
    try:
        _ = read_fd_limited(Int(fd.raw()), "--x", 10)
    except e:
        text = Optional[String](String(e))
    assert_true(Bool(text), "a directory is not read")
    assert_equal(text.value(), "--x: uncategorized error")
    _ = fd^
    _remove_all(dir, List[String]())


def test_the_refusals_of_the_trusted_open_are_said_as_rust_says_them() raises:
    # Proves: each refusal of `open_trusted` is the `SecretError` Rust makes of
    # it: a link (ELOOP) the filesystem-loop kind, a file that is no regular
    # one, of another owner or of a wrong mode the rule's text, a failed call
    # the kind of its errno (EACCES permission denied; ENXIO, which Rust maps
    # to no kind, uncategorized), and a refusal that carries no call the
    # uncategorized kind. Catches a refusal said as another, which a file of
    # another user (not made here without root) would otherwise reach.
    var flag = String("--x")
    var link = TrustError(TrustRefusal.LINK, "p", "w")
    assert_equal(
        String(refusal_of(flag, link)), "--x: filesystem loop or indirection limit (e.g. symlink loop)"
    )
    var kind = TrustError(TrustRefusal.NOT_REGULAR, "p", "w")
    assert_equal(String(refusal_of(flag, kind)), "--x: it is not a regular file")
    var owner = TrustError(TrustRefusal.OWNER, "p", "w")
    assert_equal(String(refusal_of(flag, owner)), "--x: it is not owned by the updater's user")
    var mode = TrustError(TrustRefusal.MODE, "p", "w")
    assert_equal(String(refusal_of(flag, mode)), "--x: its mode must be 0600 or 0400")
    var denied = TrustError(TrustRefusal.SYSTEM, "p", "w", Optional[SysError](SysError("openat", Int32(13))))
    assert_equal(String(refusal_of(flag, denied)), "--x: permission denied")
    var odd = TrustError(TrustRefusal.SYSTEM, "p", "w", Optional[SysError](SysError("openat", Int32(6))))
    assert_equal(String(refusal_of(flag, odd)), "--x: uncategorized error")
    var bare = TrustError(TrustRefusal.SYSTEM, "p", "w")
    assert_equal(String(refusal_of(flag, bare)), "--x: uncategorized error")


def test_the_effective_user_owns_the_files_it_makes() raises:
    # Proves: the file this process makes is owned by `euid()`, so the owner
    # rule the open applies is the process's own. Catches `euid` reading
    # another user than the one that owns the files this process makes.
    var dir = mkdtemp()
    var path = _file(dir, "mine", "x", 0o600)
    var error = Optional[SecretError]()
    try:
        _ = read_token(path)
    except e:
        error = Optional[SecretError](e.copy())
    assert_true(Bool(error))
    assert_true(error.value().kind == SecretErrorKind.TOKEN, "it passes the owner rule and fails the token rule")
    assert_equal(lstat(path).value().uid, euid())
    var names = List[String]()
    names.append("mine")
    _remove_all(dir, names)


def main() raises:
    test_the_token_file_is_held_to_the_file_rule()
    test_a_mode_0600_file_is_read()
    test_a_directory_is_refused_as_not_a_regular_file()
    test_a_path_the_system_refuses_is_said_as_its_error_kind()
    test_the_token_is_read_on_every_call()
    test_an_open_token_is_checked_at_the_open_and_read_from_its_descriptor()
    test_a_missing_file_is_refused_at_the_open()
    test_a_secret_is_read_up_to_one_byte_past_the_limit()
    test_a_secret_limit_of_zero_or_u64_max_does_not_overflow()
    test_a_read_that_fails_is_said_as_an_uncategorized_error()
    test_the_refusals_of_the_trusted_open_are_said_as_rust_says_them()
    test_the_effective_user_owns_the_files_it_makes()
    print("test_secret: PASS")
