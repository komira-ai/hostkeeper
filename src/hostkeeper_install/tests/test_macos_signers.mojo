# =============================================================================
# test_macos_signers.mojo -- the signers file: the checks on the file, and on its text.
# =============================================================================
#
# The port of crates/hostkeeper-install/src/macos_pkg/signers_tests.rs (all its tests, under the same names). The file is
# opened without following a link (`open_nofollow`) and read through its descriptor, as the Rust does; an error is one struct
# with a kind and the Rust `Display` text.
#
# New in the Mojo port: an unknown key, a `signers` that is no list of texts, and the text of each refusal by exact equality.
#
# No fixture file is read.
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_steps._sys import chmod, mkdir_p, symlink, write_atomic
from hostkeeper_steps.fakes import scratch

from hostkeeper_install._sys import join, lstat
from hostkeeper_install.macos_signers import Fingerprint, MAX_SIGNERS_BYTES, Signers, SignersError, load, parse

comptime A = "3d2a0000000000000000000000000000000000000000000000000000000000aa"
comptime B = "00000000000000000000000000000000000000000000000000000000000000bb"


def _dir(name: String) raises -> String:
    return scratch(test_tmpdir(), "signers_" + name)


def _owner(dir: String) raises -> UInt32:
    return lstat(dir).value().uid


def _text_of(list: List[String]) -> String:
    var out = String("signers = [")
    for i in range(len(list)):
        if i > 0:
            out += ", "
        out += '"' + list[i] + '"'
    return out + "]\n"


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    out.extend(text.as_bytes())
    return out^


def _write_signers(dir: String, bytes: List[UInt8], mode: Int) raises -> UInt32:
    """Writes the signers file in `dir` with `mode`; the uid that owns it."""
    write_atomic(dir, "signers.toml", Span(bytes))
    chmod(join(dir, "signers.toml"), mode)
    return _owner(dir)


def _load_with(dir: String, bytes: List[UInt8], mode: Int) raises -> Optional[Signers]:
    var owner = _write_signers(dir, bytes, mode)
    return load(join(dir, "signers.toml"), owner)


def _refused_load(dir: String, bytes: List[UInt8], mode: Int) raises -> SignersError:
    var owner = _write_signers(dir, bytes, mode)
    try:
        _ = load(join(dir, "signers.toml"), owner)
    except e:
        return e.copy()
    raise Error("taken: the file was loaded")


def _refused_parse(text: String) raises -> SignersError:
    try:
        _ = parse(text.as_bytes())
    except e:
        return e.copy()
    raise Error("taken: the text was parsed")


def _list(*items: String) -> List[String]:
    var out = List[String]()
    for item in items:
        out.append(item)
    return out^


# Proves a missing file is no error and no signers. Catches a missing file refused, so a host with no signers file fails to
# start.
def test_a_missing_file_is_no_error_and_no_signers() raises:
    var dir = _dir("missing")
    assert_false(Bool(load(join(dir, "none.toml"), _owner(dir))))


# Proves a file of one signer loads. Catches a one-signer file refused.
def test_a_file_of_one_signer_loads() raises:
    var loaded = _load_with(_dir("one"), _bytes(_text_of(_list(A))), 0o644)
    var signers = loaded.take()
    assert_equal(len(signers.fingerprints()), 1)
    assert_equal(signers.fingerprints()[0].as_str(), A)


# Proves four signers load in the file's order. Catches a reordered list.
def test_four_signers_load_in_the_files_order() raises:
    var c = String("c") * 64
    var d = String("d") * 64
    var loaded = _load_with(_dir("four"), _bytes(_text_of(_list(A, B, c, d))), 0o644)
    var signers = loaded.take()
    var got = signers.fingerprints()
    assert_equal(len(got), 4)
    assert_equal(got[0].as_str(), A)
    assert_equal(got[1].as_str(), B)
    assert_equal(got[2].as_str(), c)
    assert_equal(got[3].as_str(), d)


# Proves five signers are refused. Catches a fifth signer admitted, widening who may sign for the host.
def test_five_signers_are_refused() raises:
    var refusal = _refused_load(_dir("five"), _bytes(_text_of(_list(A, B, A, B, A))), 0o644)
    assert_true(refusal == SignersError.too_many(5))
    assert_equal(String(refusal), "names 5 signers, more than 4")


# Proves a file with no signer is refused. Catches an empty list accepted, so no package can ever be signed by anyone.
def test_a_file_with_no_signer_is_refused() raises:
    var refusal = _refused_load(_dir("none"), _bytes("signers = []\n"), 0o644)
    assert_true(refusal == SignersError.no_signer())
    assert_equal(String(refusal), "names no signer")


# Proves an upper-case signer is accepted and lowered. Catches a case-sensitive compare that never matches.
def test_an_upper_case_signer_is_accepted_and_lowered() raises:
    var upper = String()
    for b in A.as_bytes():
        if b >= UInt8(ord("a")) and b <= UInt8(ord("f")):
            upper += chr(Int(b) - 32)
        else:
            upper += chr(Int(b))
    var loaded = _load_with(_dir("upper"), _bytes(_text_of(_list(upper))), 0o644)
    var signers = loaded.take()
    assert_equal(signers.fingerprints()[0].as_str(), A)
    assert_true(signers.names(Fingerprint.parse(A).value()))


# Proves `names` is false for a fingerprint that is not listed. Catches a signer match on anything.
def test_names_is_false_for_a_fingerprint_that_is_not_listed() raises:
    var signers = parse(_text_of(_list(A)).as_bytes())
    assert_false(signers.names(Fingerprint.parse(B).value()))


# Proves a signer of 63 hex digits is refused, naming it. Catches a signer of 63 digits padded or accepted by prefix.
def test_a_signer_of_63_hex_digits_is_refused() raises:
    var short = String(A[byte=:63])
    var refusal = _refused_parse(_text_of(_list(short)))
    assert_true(refusal == SignersError.bad_signer(short))
    assert_equal(String(refusal), 'names "' + short + '", which is not 64 hex digits')


# Proves a signer of 65 hex digits is refused. Catches a longer value accepted by prefix.
def test_a_signer_of_65_hex_digits_is_refused() raises:
    var long = A + "0"
    assert_true(_refused_parse(_text_of(_list(long))) == SignersError.bad_signer(long))


# Proves a signer with a letter past `f` is refused. Catches a letter past `f` accepted as a hex digit.
def test_a_signer_with_a_letter_past_f_is_refused() raises:
    var bad = "g" + String(A[byte=1:])
    assert_true(_refused_parse(_text_of(_list(bad))) == SignersError.bad_signer(bad))


# Proves a file another account owns is refused. Catches a file another account owns trusted, so that account chooses the
# signers.
def test_a_file_not_owned_by_the_owner_uid_is_refused() raises:
    var dir = _dir("owner")
    write_atomic(dir, "signers.toml", Span(_bytes(_text_of(_list(A)))))
    var mine = _owner(dir)
    var refused = False
    var refusal = SignersError.no_signer()
    try:
        _ = load(join(dir, "signers.toml"), mine + 1)
    except e:
        refusal = e.copy()
        refused = True
    assert_true(refused)
    assert_true(refusal == SignersError.wrong_owner(Int(mine), Int(mine) + 1))
    assert_equal(String(refusal), "is owned by uid " + String(mine) + ", not " + String(mine + 1))


# Proves a file writable by its group is refused. Catches a group-writable file trusted.
def test_a_file_writable_by_its_group_is_refused() raises:
    var refusal = _refused_load(_dir("group"), _bytes(_text_of(_list(A))), 0o664)
    assert_true(refusal == SignersError.writable_by_others(0o664))
    assert_equal(String(refusal), "has mode 664, which a group or others can write")


# Proves a file writable by others is refused. Catches a world-writable file trusted.
def test_a_file_writable_by_others_is_refused() raises:
    assert_true(
        _refused_load(_dir("others"), _bytes(_text_of(_list(A))), 0o646) == SignersError.writable_by_others(0o646)
    )


# Proves a link is refused. Catches a link followed to a file elsewhere.
def test_a_link_is_refused() raises:
    var dir = _dir("link")
    write_atomic(dir, "real.toml", Span(_bytes(_text_of(_list(A)))))
    symlink(join(dir, "real.toml"), join(dir, "signers.toml"))
    var refused = False
    var refusal = SignersError.no_signer()
    var owner = _owner(dir)
    try:
        _ = load(join(dir, "signers.toml"), owner)
    except e:
        refusal = e.copy()
        refused = True
    assert_true(refused)
    assert_true(refusal == SignersError.link())
    assert_equal(String(refusal), "is a link")


# Proves a directory is refused as no regular file. Catches a directory read as a file.
def test_a_directory_is_refused_as_no_regular_file() raises:
    var dir = _dir("dir")
    mkdir_p(join(dir, "signers.toml"))
    var refused = False
    var refusal = SignersError.no_signer()
    var owner = _owner(dir)
    try:
        _ = load(join(dir, "signers.toml"), owner)
    except e:
        refusal = e.copy()
        refused = True
    assert_true(refused)
    assert_true(refusal == SignersError.not_regular())
    assert_equal(String(refusal), "is not a regular file")


# Proves a file over the size cap is refused and one at the cap is read. Catches a file larger than the cap read whole.
def test_a_file_over_the_size_cap_is_refused_and_one_at_the_cap_is_read() raises:
    var dir = _dir("big")
    var big = _bytes(_text_of(_list(A)))
    while UInt64(len(big)) < MAX_SIGNERS_BYTES + 1:
        big.append(UInt8(ord(" ")))
    assert_true(_refused_load(dir, big.copy(), 0o644) == SignersError.too_large())
    _ = big.pop()
    assert_true(Bool(_load_with(dir, big^, 0o644)))


# Proves a file that is not UTF-8 is refused. Catches invalid bytes parsed as text.
def test_a_file_that_is_not_utf8_is_refused() raises:
    var bytes = _bytes('signers = ["')
    bytes.append(UInt8(0xFF))
    bytes.extend('"]'.as_bytes())
    var refusal = _refused_load(_dir("utf"), bytes^, 0o644)
    assert_true(refusal == SignersError.syntax("not UTF-8 text"))
    assert_equal(String(refusal), "is not TOML of the signers file: not UTF-8 text")


# Proves an unknown key is refused. Catches an unknown key ignored, so a misspelt `signers` starts a host with none.
def test_an_unknown_key_is_refused() raises:
    var refusal = _refused_parse(_text_of(_list(A)) + "extra = 1\n")
    assert_true(refusal == SignersError.syntax("unknown field `extra`, expected `signers`"))


# Proves text that is not TOML is refused. Catches a broken file read as a list.
def test_text_that_is_not_toml_is_refused() raises:
    var refusal = _refused_parse("signers = [")
    assert_equal(refusal.kind, SignersError.SYNTAX)


# Proves a file without the signers key is refused. Catches an empty file read as a file of no signer.
def test_a_file_without_the_signers_key_is_refused() raises:
    assert_true(_refused_parse("\n") == SignersError.syntax("missing field `signers`"))


# Proves a `signers` that is no list of texts is refused. Catches a number or a list of numbers accepted.
def test_a_signers_value_that_is_no_list_of_texts_is_refused() raises:
    assert_equal(_refused_parse("signers = 1\n").kind, SignersError.SYNTAX)
    assert_equal(_refused_parse("signers = [1]\n").kind, SignersError.SYNTAX)


# Proves a file that cannot be opened is unreadable. Catches an open failure read as a missing file.
def test_a_file_that_cannot_be_opened_is_unreadable() raises:
    var dir = _dir("unread")
    write_atomic(dir, "file.toml", Span(_bytes("x")))
    var refused = False
    var refusal = SignersError.no_signer()
    var owner = _owner(dir)
    try:
        _ = load(join(join(dir, "file.toml"), "below"), owner)
    except e:
        refusal = e.copy()
        refused = True
    assert_true(refused)
    assert_equal(refusal.kind, SignersError.UNREADABLE)


# Proves every refusal reads as a sentence about the file. Catches a changed report text.
def test_every_refusal_reads_as_a_sentence_about_the_file() raises:
    assert_equal(String(SignersError.unreadable("the disk went away")), "cannot be read: the disk went away")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
