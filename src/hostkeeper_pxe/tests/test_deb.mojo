# =============================================================================
# test_deb.mojo -- a deb read for one file of its `data.tar`.
#
# The port of crates/hostkeeper-pxe/src/deb_tests.rs, with the same names: the_file_is_taken_out_of_each_compression,
# only_a_regular_entry_of_the_whole_path_is_taken, a_file_over_its_cap_is_refused, a_deb_of_another_form_is_refused,
# read_and_write_failures_while_copying_are_told_apart and an_xz_data_tar_is_decoded_within_its_bound. Every case and
# assertion of the Rust tests is here. The Rust `matches!` of a variant is the `kind` of the error; the full-disk write error
# is ENOSPC (os error 28), as in test_copy.mojo.
#
# The xz cases need liblzma.so.5 at run time, as the xz codec of komira's `compression` does.
#
# New in the Mojo port: a deb whose xz tar grows the reader's buffer, a body that is larger than the reader holds, a member
# header whose size is no number, a gzip body that stops short, `Bounded` at its edge, and first bytes that are not UTF-8
# refused as any other file without the `ar` magic.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_steps._sys import IoError

from hostkeeper_pxe.copy import BytesSource, CopyError, Measured
from hostkeeper_pxe.deb import Bounded, DebError, extract
from hostkeeper_pxe.testing import BrokenReader, Failing, bytes_of, sha256_hex
from hostkeeper_pxe.testing_deb import FILE, SYMLINK, Entry, deb, entry, magic, member, text_member

comptime SHIM = "usr/lib/shim/shimx64.efi.signed.latest"


struct Taken(Movable):
    var measured: Measured
    var out: List[UInt8]

    def __init__(out self, var measured: Measured, var out: List[UInt8]):
        self.measured = measured^
        self.out = out^


def _take(deb: List[UInt8], path: String, cap: UInt64) raises DebError -> Taken:
    """The file `path` of `deb`, at most `cap` bytes."""
    var source = BytesSource(deb.copy())
    var sink = Bounded(1 << 30)
    var measured = extract(source, path, sink, cap)
    return Taken(measured^, sink.bytes.copy())


def _refusal(deb: List[UInt8], path: String, cap: UInt64) raises -> DebError:
    try:
        _ = _take(deb, path, cap)
    except e:
        return e^
    raise Error("not refused")


def _malformed(deb: List[UInt8]) raises -> String:
    """The text of the malformed-deb refusal of reading the shim out of `deb`."""
    var refused = _refusal(deb, SHIM, 9)
    assert_equal(refused.kind, DebError.MALFORMED)
    return refused.text


def _join(*parts: List[UInt8]) -> List[UInt8]:
    var out = List[UInt8]()
    for part in parts:
        out.extend(Span(part))
    return out^


def test_the_file_is_taken_out_of_each_compression() raises:
    """Proves the file is taken out of a `data.tar` of each compression a deb may carry (zstd, as `grub2-signed`'s; xz, as
    `shim-signed`'s; gzip; none), past other entries, byte for byte, its size and SHA-256 measured. Catches a reader that
    knows only one compression, so Ubuntu's shim or GRUB could not be taken out, and one that copies the wrong entry."""
    var shim = bytes_of("the shim, signed")
    var names = List[String]()
    names.append("data.tar.zst")
    names.append("data.tar.xz")
    names.append("data.tar.gz")
    names.append("data.tar")
    for compression in names:
        var entries = List[Entry]()
        entries.append(entry("usr/lib/shim/shimx64.efi", "unsigned"))
        entries.append(entry(SHIM, "the shim, signed"))
        entries.append(entry("usr/lib/shim/zzz", "after"))
        var taken = _take(deb(compression, entries), SHIM, 1000)
        assert_true(taken.out == shim)
        assert_equal(taken.measured.sha256, sha256_hex(shim))
        assert_equal(taken.measured.bytes, UInt64(len(shim)))


def test_only_a_regular_entry_of_the_whole_path_is_taken() raises:
    """Proves a path is matched only as a whole: an entry that is a prefix of it, or has it as a prefix, is not it, and a
    path in no entry is not found; an entry that is a link is not a regular file. Catches `shimx64.efi` served for
    `shimx64.efi.signed.latest`, and a link's target served as the file."""
    var entries = List[Entry]()
    entries.append(entry("usr/lib/shim/shimx64.efi", "short"))
    entries.append(entry("usr/lib/shim/shimx64.efi.signed.latest.bak", "long"))
    entries.append(entry("usr/lib/shim/link", "", SYMLINK))
    var archive = deb("data.tar.xz", entries)
    assert_equal(_refusal(archive, SHIM, 100).kind, DebError.NOT_FOUND)
    assert_equal(_refusal(archive, "usr/lib/shim/link", 100).kind, DebError.NOT_A_FILE)
    assert_equal(String(DebError.not_found()), "not found")
    assert_equal(String(DebError.not_a_file()), "not a regular file")


def test_a_file_over_its_cap_is_refused() raises:
    """Proves a file over its cap is refused once one byte more was read. Catches an unbounded copy out of a deb."""
    var entries = List[Entry]()
    entries.append(Entry(SHIM, List[UInt8](length=100, fill=UInt8(1)), FILE))
    var refused = _refusal(deb("data.tar.zst", entries), SHIM, 99)
    assert_equal(refused.kind, DebError.COPY)
    assert_equal(refused.inner.kind, CopyError.TOO_LARGE)
    assert_equal(refused.inner.cap, UInt64(99))
    assert_equal(String(refused), "more than 99 bytes")


def test_a_file_whose_first_bytes_are_not_utf8_is_refused_as_no_ar_archive() raises:
    """Proves that a file whose first eight bytes are not UTF-8 is refused with the bad-magic message, as any other file
    without the `ar` magic: the magic with its newline replaced by a byte no UTF-8 text holds, a lone continuation byte, and
    eight 0xFF bytes. Catches a magic check that reads raw bytes as text before comparing them."""
    var near: List[UInt8] = [
        UInt8(0x21), UInt8(0x3C), UInt8(0x61), UInt8(0x72), UInt8(0x63), UInt8(0x68), UInt8(0x3E), UInt8(0xFF)
    ]
    assert_equal(_malformed(near), "not an ar archive")
    var continuation: List[UInt8] = [
        UInt8(0x80), UInt8(0x21), UInt8(0x3C), UInt8(0x61), UInt8(0x72), UInt8(0x63), UInt8(0x68), UInt8(0x3E)
    ]
    assert_equal(_malformed(continuation), "not an ar archive")
    assert_equal(_malformed(List[UInt8](length=8, fill=UInt8(0xFF))), "not an ar archive")


def test_a_deb_of_another_form_is_refused() raises:
    """Proves what is not a deb of this form is refused naming what is wrong: no `ar` magic, a short file, a member header
    that is not one, a member cut short, no `data.tar` member, a `data.tar` of a compression the reader does not decode, and
    a `data.tar` whose bytes are not of its compression. Catches a reader that guesses, panics or reads garbage as a boot
    file."""
    assert_equal(_malformed(bytes_of("!<arch>")), "not an ar archive")
    assert_equal(_malformed(bytes_of("!<arch>X")), "not an ar archive")
    assert_equal(_malformed(bytes_of("!<arch>\n")), "no data.tar member")
    var header = text_member("debian-binary", "2.0\n")
    header[58] = UInt8(ord("X"))
    assert_equal(
        _malformed(_join(magic(), header)),
        'the header of the member "debian-binary" is not an ar header',
    )
    var ten = text_member("control.tar.xz", "0123456789")
    assert_equal(
        _malformed(_join(magic(), List[UInt8](Span(ten)[0:65]))),
        "the member control.tar.xz is cut short",
    )
    var odd = text_member("control.tar.xz", "odd")
    assert_equal(
        _malformed(_join(magic(), List[UInt8](Span(odd)[0 : len(odd) - 1]))),
        "the member control.tar.xz is cut short",
    )
    assert_equal(
        _malformed(_join(magic(), text_member("debian-binary", "2.0\n"))),
        "no data.tar member",
    )
    var shim = List[Entry]()
    shim.append(entry(SHIM, "x"))
    assert_equal(
        _malformed(deb("data.tar.bz2", shim)),
        "data.tar.bz2 is not a data.tar this reader decodes (zst, xz, gz or none)",
    )
    var names = List[String]()
    names.append("data.tar.xz")
    names.append("data.tar.zst")
    for name in names:
        var why = _malformed(_join(magic(), text_member(name, "these bytes are of no compression")))
        assert_true(why.startswith(name + ": "), why)


def test_read_and_write_failures_while_copying_are_told_apart() raises:
    """Proves a tar that cannot be read past its start, a gzip body that is not gzip, and a read of the deb that fails are
    read errors; a write that fails is a write error. Catches a broken deb or a full disk reported as a missing file."""
    var not_gzip = _refusal(_join(magic(), text_member("data.tar.gz", "not gzip at all")), SHIM, 9)
    assert_equal(not_gzip.kind, DebError.COPY)
    assert_equal(not_gzip.inner.kind, CopyError.READ)

    var bad_tar = _refusal(
        _join(magic(), member("data.tar", List[UInt8](length=512, fill=UInt8(ord("x"))))), SHIM, 9
    )
    assert_equal(bad_tar.kind, DebError.COPY)
    assert_equal(bad_tar.inner.kind, CopyError.READ)

    var one = List[Entry]()
    one.append(entry(SHIM, "x"))
    var whole = deb("data.tar", one)
    var broken = BrokenReader(List[UInt8](Span(whole)[0:70]), "the image could not be read")
    var sink = Bounded(1 << 30)
    var failed = Optional[DebError]()
    try:
        _ = extract(broken, SHIM, sink, 9)
    except e:
        failed = Optional[DebError](e^)
    assert_true(Bool(failed))
    assert_equal(failed.value().kind, DebError.COPY)
    assert_equal(failed.value().inner.kind, CopyError.READ)
    assert_equal(String(failed.value()), "the image could not be read")

    var shim = List[Entry]()
    shim.append(entry(SHIM, "the shim"))
    var full = BytesSource(deb("data.tar.zst", shim))
    var disk = Failing.writes(IoError.os(28))
    var refused = Optional[DebError]()
    try:
        _ = extract(full, SHIM, disk, 100)
    except e:
        refused = Optional[DebError](e^)
    assert_true(Bool(refused))
    assert_equal(refused.value().kind, DebError.COPY)
    assert_equal(refused.value().inner.kind, CopyError.WRITE)


def test_an_xz_data_tar_is_decoded_within_its_bound() raises:
    """Proves a writer into memory holds at most its bound, refusing the write that would pass it, and keeps what it holds.
    Catches a deb whose `data.tar.xz` fills memory."""
    var bounded = Bounded(4)
    bounded.write_all(bytes_of("abcd"))
    var refused = String()
    try:
        bounded.write_all(bytes_of("e"))
    except e:
        refused = String(e)
    assert_equal(refused, "decodes to more than 4 bytes")
    bounded.flush()
    assert_true(bounded.bytes == bytes_of("abcd"))


def test_an_xz_tar_larger_than_the_first_buffer_is_decoded() raises:
    """Proves a tar of xz that decodes to far more than the reader's first buffer is read whole, and a zstd and a gzip one
    too. Catches a decoder that stops at its first buffer."""
    var big = List[UInt8]()
    for i in range(300_000):
        big.append(UInt8((i * 7 + i // 251) % 256))
    var names = List[String]()
    names.append("data.tar.xz")
    names.append("data.tar.zst")
    names.append("data.tar.gz")
    for name in names:
        var entries = List[Entry]()
        entries.append(Entry(SHIM, big.copy(), FILE))
        var taken = _take(deb(name, entries), SHIM, 1 << 20)
        assert_true(taken.out == big)
        assert_equal(taken.measured.bytes, UInt64(len(big)))


def test_a_header_of_another_form_and_a_truncated_body_are_refused() raises:
    """Proves a member size that is no number, a gzip body cut short and a zstd frame cut short are refused, each as the
    form it is. Catches a reader that takes a size of zero for no size, or serves the part of a cut stream it decoded."""
    var header = text_member("debian-binary", "2.0\n")
    for i in range(48, 58):
        header[i] = UInt8(ord("z"))
    assert_equal(
        _malformed(_join(magic(), header)),
        'the header of the member "debian-binary" is not an ar header',
    )
    var shim = List[Entry]()
    var big = List[UInt8](length=100_000, fill=UInt8(3))
    shim.append(Entry(SHIM, big^, FILE))
    var whole = deb("data.tar.gz", shim)
    var cut = List[UInt8](Span(whole)[0 : len(whole) - 40])
    var gz = _refusal(cut, SHIM, 1 << 20)
    assert_equal(gz.kind, DebError.COPY)
    assert_equal(gz.inner.kind, CopyError.READ)
    var zst = deb("data.tar.zst", shim)
    var zst_cut = List[UInt8](Span(zst)[0 : len(zst) - 20])
    var zst_text = _malformed(zst_cut)
    assert_true(zst_text.startswith("data.tar.zst: "), zst_text)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
