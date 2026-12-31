# =============================================================================
# test_iso.mojo -- an ISO 9660 image read for the extent of one file, found by its Rock Ridge path.
#
# The port of crates/hostkeeper-pxe/src/iso_tests.rs, with the same names: files_are_found_by_their_rock_ridge_paths,
# split_continued_and_multi_sector_names_are_read, a_missing_path_and_a_directory_are_told_apart,
# an_image_of_another_form_is_refused, lengths_and_offsets_outside_the_image_are_refused and a_failed_read_is_an_io_error.
# Every case and every assertion of the Rust tests is here. The Rust `matches!` of a variant is the `kind` of the error, and
# the private functions the Rust tests call (`records`, `within`, `name`, `read_at`) are the module's public ones.
#
# New in the Mojo port: an extent read in small pieces, and the texts of `IsoError`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_steps._sys import join, mkdir, open_nofollow

from hostkeeper_pxe._sys import write_bytes
from hostkeeper_pxe.copy import Source
from hostkeeper_pxe.iso import (
    MAX_DIRECTORY_BYTES,
    Extent,
    Iso,
    IsoError,
    Record,
    read_at,
)
from hostkeeper_pxe.testing import bytes_of, scratch
from hostkeeper_pxe.testing_iso import PVD, Image, continuation, entry, record


def _open(name: String, image: List[UInt8]) raises -> Iso:
    """`image` written to a scratch file and opened."""
    var dir = scratch(name)
    var path = join(dir, "image.iso")
    write_bytes(path, image)
    return Iso.open(open_nofollow(path, False))


def _open_text(name: String, image: List[UInt8]) raises -> String:
    """The text of the malformed-image refusal of opening `image`."""
    var dir = scratch(name)
    var path = join(dir, "image.iso")
    write_bytes(path, image)
    var file = open_nofollow(path, False)
    try:
        _ = Iso.open(file^)
    except e:
        assert_equal(e.kind, IsoError.MALFORMED)
        return e.text
    raise Error("not refused")


def _read(iso: Iso, path: String) raises -> List[UInt8]:
    """The bytes of the file at `path` of `iso`."""
    var extent = iso.find(path)
    var reader = iso.reader(extent)
    var out = List[UInt8]()
    while True:
        var piece = reader.read(4096)
        if len(piece) == 0:
            break
        out.extend(Span(piece))
    return out^


def _find_error(iso: Iso, path: String) raises -> IsoError:
    try:
        _ = iso.find(path)
    except e:
        return e^
    raise Error("not refused")


def _within_text(iso: Iso, extent: Extent) raises -> String:
    try:
        _ = iso.within(extent)
    except e:
        assert_equal(e.kind, IsoError.MALFORMED)
        return e.text
    raise Error("not refused")


def _records_text(iso: Iso, dir: Record) raises -> String:
    try:
        _ = iso.records(dir)
    except e:
        assert_equal(e.kind, IsoError.MALFORMED)
        return e.text
    raise Error("not refused")


def _name_text(iso: Iso, record: Record) raises -> String:
    try:
        _ = iso.name(record)
    except e:
        assert_equal(e.kind, IsoError.MALFORMED)
        return e.text
    raise Error("not refused")


def _with(file: Record, var system_use: List[UInt8]) -> Record:
    """`file` with another system use area."""
    return Record(file.extent.copy(), file.flags, file.iso_name.copy(), system_use^)


def test_files_are_found_by_their_rock_ridge_paths() raises:
    """Proves the files of an image, at any depth and with Rock Ridge names longer than ISO 9660 allows (`+`, `~`, lowercase,
    several dots), read back byte for byte by their paths; a file of zero bytes and one of several sectors too. Catches a
    reader that matches the ISO 9660 name instead of the Rock Ridge one, reads the wrong extent, or reads past a file's
    size."""
    var big = List[UInt8]()
    for i in range(10_000):
        big.append(UInt8(i % 251))
    var image = Image()
    image.add("casper/vmlinuz", bytes_of("the kernel"))
    image.add("casper/initrd", big.copy())
    image.add("pool/main/s/shim-signed/shim-signed_1.59+15.8-0ubuntu2_amd64.deb", bytes_of("a deb"))
    image.add("pool/main/g/grub2-signed/grub~1.deb", bytes_of("another"))
    image.add("empty", List[UInt8]())
    var iso = _open("rock-ridge", image.build())
    assert_true(_read(iso, "casper/vmlinuz") == bytes_of("the kernel"))
    assert_true(_read(iso, "casper/initrd") == big)
    assert_true(
        _read(iso, "pool/main/s/shim-signed/shim-signed_1.59+15.8-0ubuntu2_amd64.deb") == bytes_of("a deb")
    )
    assert_true(_read(iso, "pool/main/g/grub2-signed/grub~1.deb") == bytes_of("another"))
    assert_equal(len(_read(iso, "empty")), 0)


def test_split_continued_and_multi_sector_names_are_read() raises:
    """Proves a name split over two `NM` entries, a name in a continuation area (after a `PX` entry, with an `ST` entry after
    the `CE`), a boot record before the primary descriptor, and a directory of more records than fit one sector are all
    read. Catches a reader that takes only the first `NM` entry, ignores `CE` (the root of Ubuntu's ISO carries one), stops at
    the first descriptor, or stops at the end of a directory's first sector."""
    var splits = List[Bool]()
    var continueds = List[Bool]()
    splits.append(True)
    continueds.append(False)
    splits.append(False)
    continueds.append(True)
    splits.append(True)
    continueds.append(True)
    for scenario in range(3):
        var image = Image()
        image.add("casper/vmlinuz", bytes_of("kernel"))
        image.split_names = splits[scenario]
        image.continued_names = continueds[scenario]
        image.boot_record_first = True
        if not continueds[scenario]:
            for i in range(60):
                var number = String(i)
                while number.byte_length() < 3:
                    var padded = "0" + number
                    number = padded^
                image.add(
                    "pool/a-rather-long-file-name-number-" + number + ".deb",
                    List[UInt8](length=3, fill=UInt8(i)),
                )
        var iso = _open("split-names", image.build())
        assert_true(_read(iso, "casper/vmlinuz") == bytes_of("kernel"))
        if not continueds[scenario]:
            assert_true(
                _read(iso, "pool/a-rather-long-file-name-number-059.deb") == List[UInt8](length=3, fill=UInt8(59))
            )


def test_a_missing_path_and_a_directory_are_told_apart() raises:
    """Proves a path that is not there, one that goes on below a file, and one that names a directory are told apart, and a
    name is matched whole, not as a prefix. Catches a lookup that takes `casper/vmlinuz.efi` for `casper/vmlinuz`, or a
    directory's records for a file's bytes."""
    var image = Image()
    image.add("casper/vmlinuz.efi", bytes_of("k"))
    image.add("casper/initrd", bytes_of("i"))
    var iso = _open("missing", image.build())
    assert_equal(_find_error(iso, "casper/vmlinuz").kind, IsoError.NOT_FOUND)
    assert_equal(_find_error(iso, "nothing/here").kind, IsoError.NOT_FOUND)
    assert_equal(_find_error(iso, "casper/initrd/below").kind, IsoError.NOT_FOUND)
    assert_equal(_find_error(iso, "casper").kind, IsoError.NOT_A_FILE)
    assert_equal(String(IsoError.not_found()), "not found")
    assert_equal(String(IsoError.not_a_file()), "a directory, not a file")


def test_an_image_of_another_form_is_refused() raises:
    """Proves an image without Rock Ridge names, a file recorded in more than one extent, and a sector 16 that is not a volume
    descriptor, a terminator before any primary descriptor, a block size other than 2048 and a root record of the wrong length
    are refused, each naming what is wrong. Catches a reader that guesses names from ISO 9660's 8.3 ones, or serves the first
    extent of a split file as the whole."""
    var image = Image()
    image.add("casper/vmlinuz", bytes_of("k"))
    image.no_rock_ridge = True
    assert_equal(_open_text("no-rr", image.build()), "the image has no Rock Ridge names")

    var multi = Image()
    multi.add("casper/vmlinuz", bytes_of("k"))
    multi.multi_extent.append("casper/vmlinuz")
    var iso = _open("multi", multi.build())
    var multi_error = _find_error(iso, "casper/vmlinuz")
    assert_equal(multi_error.kind, IsoError.MALFORMED)
    assert_equal(multi_error.text, "the file is recorded in more than one extent")

    var plain = Image()
    plain.add("casper/vmlinuz", bytes_of("k"))
    var good = plain.build()
    var not_cd = good.copy()
    not_cd[PVD + 1] = UInt8(ord("X"))
    assert_equal(_open_text("not-cd", not_cd), "sector 16 is not a volume descriptor")
    var terminated = good.copy()
    terminated[PVD] = 255
    assert_equal(_open_text("terminated", terminated), "no primary volume descriptor")
    var block = good.copy()
    block[PVD + 129] = 0
    assert_equal(_open_text("block-size", block), "the logical block size is not 2048")
    var root = good.copy()
    root[PVD + 156] = 40
    assert_equal(_open_text("root-length", root), "a directory record is shorter than its name")
    assert_equal(_open_text("empty", List[UInt8]()), "a read runs past the end of the image")


def test_lengths_and_offsets_outside_the_image_are_refused() raises:
    """Proves lengths and offsets that point outside what holds them are refused, never followed: a file extent past the end
    of the image, a directory larger than 16 MiB, a record longer than the rest of its directory, a system use entry longer
    than its area or shorter than its head, a continuation area past the end of the image, and a chain of more than 16
    continuations. Catches a wrong pin that makes the reader read past the image, or loop."""
    var plain = Image()
    plain.add("f", bytes_of("x"))
    var base = plain.build()
    var iso = _open("base", base)
    var root = iso.root.copy()
    var records = iso.records(root)
    var file = records[len(records) - 1].copy()

    assert_equal(
        _within_text(iso, Extent(file.extent.offset, 1 << 30)), "an extent runs past the end of the image"
    )
    var huge = Record(Extent(0, MAX_DIRECTORY_BYTES + 1), root.flags, root.iso_name.copy(), root.system_use.copy())
    assert_equal(_records_text(iso, huge), "a directory is larger than 16 MiB")

    # A directory whose one record claims more bytes than the directory holds: the record is in sector 0, which the reader
    # never reads otherwise.
    var cut = record(0, 0, 0, bytes_of("A"), List[UInt8]())
    cut[0] = 200
    var image = base.copy()
    for i in range(len(cut)):
        image[i] = cut[i]
    var dir = Record(Extent(0, 100), root.flags, root.iso_name.copy(), root.system_use.copy())
    var cut_iso = _open("cut", image)
    assert_equal(_records_text(cut_iso, dir), "a directory record runs past its directory")

    var name_data = List[UInt8]()
    name_data.append(0)
    name_data.extend(bytes_of("name"))
    var long = entry("NM", name_data)
    long[2] = 60
    assert_equal(_name_text(iso, _with(file, long^)), "a system use entry runs past its area")
    var short = entry("NM", name_data)
    short[2] = 2
    assert_equal(_name_text(iso, _with(file, short^)), "a system use entry runs past its area")
    assert_equal(
        _name_text(iso, _with(file, continuation(1 << 20, 0, 10))),
        "an extent runs past the end of the image",
    )
    # A continuation area that points to itself: sector 0 of the image holds a CE entry to sector 0.
    var looping = base.copy()
    var ce = continuation(0, 0, 28)
    for i in range(len(ce)):
        looping[i] = ce[i]
    var loop_iso = _open("loop", looping)
    assert_equal(_name_text(loop_iso, _with(file, ce.copy())), "more than 16 continuation areas")
    var short_ce = List[UInt8]()
    for i in range(20):
        short_ce.append(ce[i])
    short_ce[2] = 20
    assert_equal(_name_text(iso, _with(file, short_ce^)), "a field runs past its record")


def test_a_failed_read_is_an_io_error() raises:
    """Proves a failed read of the image is its I/O error. Catches an I/O failure reported as a malformed image."""
    var dir = scratch("io")
    var path = join(dir, "dir")
    mkdir(path)
    var directory = open_nofollow(path, False)
    var failed = Optional[IsoError]()
    try:
        _ = read_at(directory.raw(), 4096, 0, 16)
    except e:
        failed = Optional[IsoError](e.copy())
    assert_true(Bool(failed))
    assert_equal(failed.value().kind, IsoError.IO)
    assert_true(String(failed.value()).byte_length() > 0)
    _ = directory^


def test_an_extent_is_read_in_pieces_and_stops_at_its_end() raises:
    """Proves an extent reads back in whatever pieces are asked for, and gives nothing after its last byte, even when a larger
    file follows it. Catches a reader that runs on into the next file."""
    var image = Image()
    image.add("a", bytes_of("0123456789"))
    image.add("b", bytes_of("next file"))
    var iso = _open("pieces", image.build())
    var reader = iso.reader(iso.find("a"))
    assert_true(reader.read(4) == bytes_of("0123"))
    assert_true(reader.read(4) == bytes_of("4567"))
    assert_true(reader.read(4) == bytes_of("89"))
    assert_equal(len(reader.read(4)), 0)
    assert_equal(String(IsoError.malformed("x")), "x")
    _ = iso^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
