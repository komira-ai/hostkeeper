# =============================================================================
# test_secret_text.mojo -- what a secret file holds and how its refusals read:
# the text of a token, the file rule on its own facts, the `std::io::ErrorKind`
# text of an errno, and the three refusals of a `SecretError`.
# =============================================================================
#
# The port of the tests of crates/hostkeeper-wire/src/secret_tests.rs that need
# no file (`the_file_rule_wants_a_regular_file_of_mine_with_mode_0600_or_0400`,
# `each_refusal_reads_as_the_flag_and_the_rule`), and of what the Rust tests
# get from `String::from_utf8` and `str::trim` (here `token_of`, which checks
# UTF-8 and trims Unicode white space itself). A second user needs root, so the
# owner rule is checked on `file_rule` with fake ids, as the Rust tests do.
# =============================================================================

from std.sys.info import CompilationTarget
from std.testing import assert_equal, assert_false, assert_true

from hostkeeper_wire.secret import (
    FILESYSTEM_LOOP,
    TOKEN_FLAG,
    UNCATEGORIZED,
    SecretError,
    SecretErrorKind,
    error_kind_text,
    file_rule,
    read_fd_limited,
    token_of,
)

comptime TOKEN: StaticString = "tok-0123456789abcdef0123456789abcdef"
comptime TOKEN_REFUSAL: StaticString = "--token-file: it must hold one token of 32 to 4096 visible ASCII characters"


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    for b in text.as_bytes():
        out.append(b)
    return out^


def _around(pad: List[UInt8], middle: String) -> List[UInt8]:
    """`pad`, `middle`, `pad`."""
    var out = List[UInt8]()
    out.extend(pad.copy())
    out.extend(_bytes(middle))
    out.extend(pad.copy())
    return out^


def _read(bytes: List[UInt8]) raises -> String:
    """The token of `bytes`, or the text of its refusal."""
    try:
        return token_of(bytes, String(TOKEN_FLAG))
    except e:
        return String(e)


def _repeat(text: String, count: Int) -> String:
    var out = String()
    for _ in range(count):
        out += text
    return out^


def _is_refused(bytes: List[UInt8]) raises -> Bool:
    return _read(bytes) == String(TOKEN_REFUSAL)


def test_a_token_is_trimmed_of_unicode_white_space() raises:
    # Proves: every character of Unicode's White_Space around a token is
    # dropped, as Rust's `str::trim` drops it: the ASCII ones, U+0085, U+00A0,
    # U+1680, U+2000 to U+200A, U+2028, U+2029, U+202F, U+205F and U+3000.
    # Catches a trim of the ASCII blanks alone, or of more than Rust drops.
    var pads: List[List[UInt8]] = [
        [0x20],
        [0x09],
        [0x0A],
        [0x0B],
        [0x0C],
        [0x0D],
        [0xC2, 0x85],
        [0xC2, 0xA0],
        [0xE1, 0x9A, 0x80],
        [0xE2, 0x80, 0x80],
        [0xE2, 0x80, 0x8A],
        [0xE2, 0x80, 0xA8],
        [0xE2, 0x80, 0xA9],
        [0xE2, 0x80, 0xAF],
        [0xE2, 0x81, 0x9F],
        [0xE3, 0x80, 0x80],
    ]
    for i in range(len(pads)):
        assert_equal(_read(_around(pads[i], String(TOKEN))), String(TOKEN), String(i))
    var mixed = List[UInt8]()
    mixed.extend(_bytes(" \n"))
    mixed.extend(pads[7].copy())
    mixed.extend(_bytes(String(TOKEN)))
    mixed.extend(pads[15].copy())
    mixed.extend(_bytes("\r\n"))
    assert_equal(_read(mixed), String(TOKEN))


def test_characters_next_to_white_space_are_not_trimmed() raises:
    # Proves: the characters just outside each range of White_Space are not
    # trimmed, so they are an invisible or non-ASCII byte in the token: U+001C
    # (white space to Python, not to Rust), U+0084, U+0086, U+167F, U+1FFF,
    # U+200B, U+202A, U+2060 and U+3001, and the control bytes NUL and DEL.
    # Catches a trim wider than Rust's.
    var pads: List[List[UInt8]] = [
        [0x1C],
        [0x00],
        [0x7F],
        [0xC2, 0x84],
        [0xC2, 0x86],
        [0xE1, 0x99, 0xBF],
        [0xE1, 0xBF, 0xBF],
        [0xE2, 0x80, 0x8B],
        [0xE2, 0x80, 0xAA],
        [0xE2, 0x81, 0xA0],
        [0xE3, 0x80, 0x81],
    ]
    for i in range(len(pads)):
        assert_true(_is_refused(_around(pads[i], String(TOKEN))), String(i))


def test_a_token_holds_visible_ascii_only() raises:
    # Proves: a space, a newline, a control byte, DEL or a non-ASCII character
    # inside the token is refused with the full text, and the visible ASCII
    # range 0x21 to 0x7E is taken. Catches a byte that could split a header
    # accepted.
    var inners: List[String] = [" ", "\n", "\r\n", "\t", chr(1), chr(0x7F), chr(0xE9), chr(0x3000), chr(0x1F600)]
    for i in range(len(inners)):
        var text = String("tok-0123456789ab") + inners[i] + String("cdef0123456789abcdef")
        assert_equal(_read(_bytes(text)), String(TOKEN_REFUSAL), String(i))
    var visible = String()
    for b in range(0x21, 0x7F):
        visible += chr(b)
    assert_equal(_read(_bytes(visible)), visible)


def test_a_token_is_32_to_4096_bytes() raises:
    # Proves: 31 bytes are refused and 32 taken; 4096 taken; 4097 refused,
    # and 4096 with a blank after it is refused too (the file is 4097 bytes,
    # and the limit is of the file). An empty file, one of blanks alone, are
    # refused. Catches the bounds moved by one, a limit applied to the trimmed
    # token only, and an empty token.
    assert_equal(_read(_bytes(_repeat("a", 31))), String(TOKEN_REFUSAL))
    assert_equal(_read(_bytes(_repeat("a", 32))), _repeat("a", 32))
    assert_equal(_read(_bytes(_repeat("a", 4096))), _repeat("a", 4096))
    assert_equal(_read(_bytes(_repeat("a", 4097))), String(TOKEN_REFUSAL))
    assert_equal(_read(_bytes(_repeat("a", 4096) + " ")), String(TOKEN_REFUSAL))
    assert_equal(_read(_bytes("")), String(TOKEN_REFUSAL))
    assert_equal(_read(_bytes(" \n\t ")), String(TOKEN_REFUSAL))
    assert_equal(_read(_bytes(chr(0x3000) + chr(0x3000))), String(TOKEN_REFUSAL))


def test_bytes_that_are_not_utf8_are_refused() raises:
    # Proves: each way a byte string fails to be UTF-8 is refused: a lead byte
    # that starts nothing (0x80, 0xC0, 0xC1, 0xF5, 0xFF), a second byte out of
    # range for its lead (E0 80, ED A0, F0 80, F4 90, C3 41), a third or fourth
    # that is no continuation, and a character cut off by the end; and the
    # valid characters at the edges of each lead's range are taken as text (and
    # then refused as not visible ASCII, so by the same text). Catches a
    # decoder that takes overlong forms, surrogates or code points above
    # U+10FFFF, or reads past the end.
    var bad: List[List[UInt8]] = [
        [0x80],
        [0xC0, 0x80],
        [0xC1, 0xBF],
        [0xF5, 0x80, 0x80, 0x80],
        [0xFF],
        [0xE0, 0x80, 0x80],
        [0xED, 0xA0, 0x80],
        [0xF0, 0x80, 0x80, 0x80],
        [0xF4, 0x90, 0x80, 0x80],
        [0xC3, 0x41],
        [0xE2, 0x82, 0x41],
        [0xF0, 0x90, 0x80, 0x41],
        [0xF0, 0x90, 0x41, 0x80],
        [0xE2, 0x82],
        [0xC3],
        [0xF0, 0x90, 0x80],
    ]
    for i in range(len(bad)):
        var bytes = _bytes(String(TOKEN))
        bytes.extend(bad[i].copy())
        assert_true(_is_refused(bytes), String(i))
    var good: List[List[UInt8]] = [
        [0xC2, 0xA2],
        [0xE0, 0xA0, 0x80],
        [0xE1, 0x80, 0x80],
        [0xED, 0x9F, 0xBF],
        [0xEE, 0x80, 0x80],
        [0xEF, 0xBF, 0xBF],
        [0xF0, 0x90, 0x80, 0x80],
        [0xF1, 0x80, 0x80, 0x80],
        [0xF4, 0x8F, 0xBF, 0xBF],
    ]
    for i in range(len(good)):
        var bytes = _bytes(String(TOKEN))
        bytes.extend(good[i].copy())
        assert_true(_is_refused(bytes), String(i))
        var leading = good[i].copy()
        leading.extend(_bytes(String(TOKEN)))
        assert_true(_is_refused(leading), String(i))


def test_the_file_rule_wants_a_regular_file_of_mine_with_mode_0600_or_0400() raises:
    # Proves: a regular file of mine of mode 0600 or 0400 (with the file type
    # bits above the permission bits) keeps the rule; a file that is not
    # regular, one of another user (root's too), and every mode but those two
    # (wider, with a special bit, or unreadable) is refused with the part of
    # the rule it breaks. Catches the file rule letting through a file of
    # another user, a device or a directory, or a mode wider than 0600/0400 or
    # with a special bit.
    assert_false(Bool(file_rule(True, 7, 0o100600, 7)))
    assert_false(Bool(file_rule(True, 7, 0o100400, 7)))
    assert_false(Bool(file_rule(True, 7, 0o600, 7)))
    assert_equal(file_rule(False, 7, 0o600, 7).value(), "it is not a regular file")
    assert_equal(file_rule(False, 8, 0o644, 7).value(), "it is not a regular file")
    assert_equal(file_rule(True, 8, 0o600, 7).value(), "it is not owned by the updater's user")
    assert_equal(file_rule(True, 0, 0o600, 7).value(), "it is not owned by the updater's user")
    var modes: List[Int] = [0o644, 0o660, 0o640, 0o700, 0o4600, 0o1600, 0o200, 0o000, 0o604, 0o2600, 0o500]
    for i in range(len(modes)):
        assert_equal(file_rule(True, 7, modes[i], 7).value(), "its mode must be 0600 or 0400", String(modes[i]))


def test_each_refusal_reads_as_the_flag_and_the_rule() raises:
    # Proves: each kind of refusal reads, in full, as the flag and the rule it
    # breaks, and two refusals are equal only when kind, flag and detail are.
    # Catches an error text that drops the flag or names more than the rule.
    var io = SecretError.io("--x", "entity not found")
    assert_equal(String(io), "--x: entity not found")
    var rule = SecretError.rule("--x", "its mode must be 0600 or 0400")
    assert_equal(String(rule), "--x: its mode must be 0600 or 0400")
    var token = SecretError.token(String(TOKEN_FLAG))
    assert_equal(String(token), String(TOKEN_REFUSAL))
    assert_true(io.kind == SecretErrorKind.IO)
    assert_true(rule.kind == SecretErrorKind.RULE)
    assert_true(token.kind == SecretErrorKind.TOKEN)
    assert_true(io == SecretError.io("--x", "entity not found"))
    assert_true(io != SecretError.io("--y", "entity not found"))
    assert_true(io != SecretError.io("--x", "permission denied"))
    assert_true(io != SecretError.rule("--x", "entity not found"))
    assert_true(token != SecretError.token("--other"))


def _pick(linux: Int, macos: Int) -> Int:
    comptime if CompilationTarget.is_macos():
        return macos
    else:
        return linux


def test_an_errno_is_said_as_the_text_of_the_error_kind_rust_decodes_it_to() raises:
    # Proves: for the errnos Rust 1.95's `decode_error_kind` names, the text of
    # the `ErrorKind` is Rust's `Display` text, with the errno numbers of the
    # platform this is built for (the table below lists Linux's and macOS's
    # side by side). Catches an errno of the other platform's table, a text
    # reworded, and a kind swapped with its neighbour.
    var linux: List[Int] = [
        7, 98, 99, 16, 103, 111, 104, 35, 122, 17, 27, 113, 4, 22, 21, 40, 2, 12, 28, 38,
        31, 36, 100, 101, 107, 20, 39, 32, 30, 29, 116, 110, 26, 18, 115, 13, 1, 11,
    ]
    var macos: List[Int] = [
        7, 48, 49, 16, 53, 61, 54, 11, 69, 17, 27, 65, 4, 22, 21, 62, 2, 12, 28, 78,
        31, 63, 50, 51, 57, 20, 66, 32, 30, 29, 70, 60, 26, 18, 36, 13, 1, 35,
    ]
    var texts: List[String] = [
        "argument list too long",
        "address in use",
        "address not available",
        "resource busy",
        "connection aborted",
        "connection refused",
        "connection reset",
        "deadlock",
        "quota exceeded",
        "entity already exists",
        "file too large",
        "host unreachable",
        "operation interrupted",
        "invalid input parameter",
        "is a directory",
        "filesystem loop or indirection limit (e.g. symlink loop)",
        "entity not found",
        "out of memory",
        "no storage space",
        "unsupported",
        "too many links",
        "invalid filename",
        "network down",
        "network unreachable",
        "not connected",
        "not a directory",
        "directory not empty",
        "broken pipe",
        "read-only filesystem or storage medium",
        "seek on unseekable file",
        "stale network file handle",
        "timed out",
        "executable file busy",
        "cross-device link or rename",
        "in progress",
        "permission denied",
        "permission denied",
        "operation would block",
    ]
    assert_equal(len(linux), len(texts))
    assert_equal(len(macos), len(texts))
    for i in range(len(texts)):
        assert_equal(error_kind_text(_pick(linux[i], macos[i])), texts[i], texts[i])
    assert_equal(String(FILESYSTEM_LOOP), "filesystem loop or indirection limit (e.g. symlink loop)")


def test_an_errno_rust_maps_to_no_kind_is_uncategorized() raises:
    # Proves: ENXIO, EIO, an errno no platform has and 0 are said as
    # `uncategorized error`, as Rust says an errno it maps to no kind. Catches
    # an unmapped errno said as another kind or refused.
    assert_equal(String(UNCATEGORIZED), "uncategorized error")
    assert_equal(error_kind_text(6), "uncategorized error")
    assert_equal(error_kind_text(5), "uncategorized error")
    assert_equal(error_kind_text(99999), "uncategorized error")
    assert_equal(error_kind_text(0), "uncategorized error")


def test_a_descriptor_that_is_not_open_is_refused_before_any_read() raises:
    # Proves: a descriptor that is not open (-1) is the `IO` refusal of the
    # flag, the kind of the fstat's errno (EBADF, which Rust maps to no kind:
    # `uncategorized error`), and nothing is read. Catches an fstat failure
    # swallowed as an empty file.
    var text = Optional[String]()
    try:
        _ = read_fd_limited(-1, "--x", 10)
    except e:
        text = Optional[String](String(e))
    assert_true(Bool(text), "a descriptor that is not open is not read")
    assert_equal(text.value(), "--x: uncategorized error")


def main() raises:
    test_a_token_is_trimmed_of_unicode_white_space()
    test_characters_next_to_white_space_are_not_trimmed()
    test_a_token_holds_visible_ascii_only()
    test_a_token_is_32_to_4096_bytes()
    test_bytes_that_are_not_utf8_are_refused()
    test_the_file_rule_wants_a_regular_file_of_mine_with_mode_0600_or_0400()
    test_each_refusal_reads_as_the_flag_and_the_rule()
    test_an_errno_is_said_as_the_text_of_the_error_kind_rust_decodes_it_to()
    test_an_errno_rust_maps_to_no_kind_is_uncategorized()
    test_a_descriptor_that_is_not_open_is_refused_before_any_read()
    print("test_secret_text: PASS")
