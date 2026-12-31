# =============================================================================
# test_volume.mojo -- the seed volume read back by the crate's own ISO 9660 reader (`hostkeeper_pxe.iso`, which takes the boot
# files out of Ubuntu's ISOs by their Rock Ridge names), and its descriptors read byte by byte: the label, the sizes, the
# extents and the padding.
# =============================================================================
#
# The port of crates/hostkeeper-pxe/src/volume_tests.rs (the_volume_holds_the_seed_and_the_deb_under_their_names,
# the_volume_label_is_cidata, each_file_starts_a_sector_of_its_own_and_ends_in_zeros, the_same_files_make_the_same_image,
# a_failed_write_or_a_deb_cut_short_is_an_error, a_file_of_4_gib_or_more_is_refused).
#
# Where this differs from the Rust: `FillsUp` is a `ByteSink` that fails a write that does not fit in its room, where the Rust
# `io::Write` takes a part of it first and fails the next; the failing writes are the same, since `write_all` of the Rust
# retries the rest.
# =============================================================================

from std.memory import ArcPointer
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_pxe._sys import UNEXPECTED_EOF, write_bytes
from hostkeeper_pxe.copy import BytesSink, ByteSink
from hostkeeper_pxe.iso import Iso, IsoError

from hostkeeper_pxe.serve_sealed import OpenFile, Sealed, deb_name
from hostkeeper_pxe.testing import Failing, bytes_of, scratch, sha256_hex
from hostkeeper_pxe_seed.inputs import LinuxPlatform
from hostkeeper_pxe_seed.layout import VOLUME_DEB, VOLUME_LABEL
from hostkeeper_steps._sys import IoError, join, open_nofollow

from hostkeeper_pxe.serve_kit import seal_dir
from hostkeeper_pxe.volume import Volume, size_of, write
from hostkeeper_pxe.platform import BootPlatform


def amd64_deb() -> String:
    """The name the amd64 deb is sealed as."""
    return deb_name(BootPlatform.LINUX_X86_64)


struct HeldDeb(Movable):
    """The sealed directory of one platform, and its open deb."""

    var sealed: Sealed
    var file: ArcPointer[OpenFile]

    def __init__(out self, var sealed: Sealed, var file: ArcPointer[OpenFile]):
        self.sealed = sealed^
        self.file = file^


def sealed_with_deb(dir: String, deb: List[UInt8]) raises -> HeldDeb:
    """The sealed directory of one platform at `dir`, its deb replaced by `deb` and the seal by one that names it, checked;
    and the open deb."""
    var platforms = List[LinuxPlatform]()
    platforms.append(LinuxPlatform.X86_64)
    var seal = seal_dir(dir, platforms)
    write_bytes(join(dir, amd64_deb()), deb)
    var at = seal.platforms.index("linux-x86_64")
    assert_true(at >= 0)
    seal.platforms.sets[at].deb.bytes = UInt64(len(deb))
    seal.platforms.sets[at].deb.sha256 = sha256_hex(deb)
    write_bytes(join(dir, "seal.json"), bytes_of(seal.to_json()))
    var sealed = Sealed.open(dir)
    var file = sealed.file(amd64_deb())
    assert_true(Bool(file), "the deb is sealed")
    return HeldDeb(sealed^, file.take())


def deb_bytes(length: Int) -> List[UInt8]:
    """The bytes of a deb of `length` bytes."""
    var out = List[UInt8](capacity=length)
    for i in range(length):
        out.append(UInt8(i % 251 + 1))
    return out^


struct Image(Movable):
    """The image of a volume, written to memory, and its deb's digest."""

    var bytes: List[UInt8]
    var digest: String

    def __init__(out self, var bytes: List[UInt8], digest: String):
        self.bytes = bytes^
        self.digest = digest.copy()


def image(volume: Volume) raises -> Image:
    var out = BytesSink()
    var digest = write(volume, out)
    return Image(out.data.copy(), digest)


def opened(path: String, bytes: List[UInt8]) raises -> Iso:
    """The image `bytes`, written to `path` and opened by the ISO reader."""
    write_bytes(path, bytes)
    return Iso.open(open_nofollow(path, False))


struct Found(Movable):
    """A file of an image: its offset and its bytes."""

    var offset: UInt64
    var bytes: List[UInt8]

    def __init__(out self, offset: UInt64, var bytes: List[UInt8]):
        self.offset = offset
        self.bytes = bytes^


def read(iso: Iso, name: String) raises -> Found:
    """The file `name` of `iso`: its offset in the image and its bytes."""
    var extent = iso.find(name)
    var reader = iso.reader(extent)
    var out = List[UInt8]()
    while True:
        var chunk = reader.read(65536)
        if len(chunk) == 0:
            break
        out.extend(chunk^)
    return Found(extent.offset, out^)


def same(a: List[UInt8], b: List[UInt8]) -> Bool:
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i] != b[i]:
            return False
    return True


def text(bytes: List[UInt8], from_: Int, to: Int) -> String:
    var part = List[UInt8]()
    for i in range(from_, to):
        part.append(bytes[i])
    return String(unsafe_from_utf8=Span(part))


def u32_le(bytes: List[UInt8], at: Int) -> Int:
    return Int(bytes[at]) | (Int(bytes[at + 1]) << 8) | (Int(bytes[at + 2]) << 16) | (Int(bytes[at + 3]) << 24)


def u32_be(bytes: List[UInt8], at: Int) -> Int:
    return Int(bytes[at + 3]) | (Int(bytes[at + 2]) << 8) | (Int(bytes[at + 1]) << 16) | (Int(bytes[at]) << 24)


def test_the_volume_holds_the_seed_and_the_deb_under_their_names() raises:
    """Proves that the image holds `user-data`, `meta-data` and the deb at its root, each found by its Rock Ridge name and each
    the bytes given, and that the digest returned is the deb's, which is the seal's. Catches a file under another name than the
    one a NoCloud datasource or the volume seed's late-command opens, a file's bytes cut or mixed with another's, and a digest
    that is not of the bytes written."""
    var dir = scratch("volume-holds")
    var deb = deb_bytes(5000)
    var held = sealed_with_deb(join(dir, "boot"), deb)
    var volume = Volume("#cloud-config\nautoinstall:\n  version: 1\n", "instance-id: hostkeeper-new-1\n", held.file)
    var made = image(volume)
    var iso = opened(join(dir, "seed.iso"), made.bytes)
    assert_true(same(read(iso, "user-data").bytes, bytes_of(volume.user_data)))
    assert_true(same(read(iso, "meta-data").bytes, bytes_of(volume.meta_data)))
    assert_true(same(read(iso, "hostkeeper.deb").bytes, deb))
    assert_equal(made.digest, sha256_hex(deb))
    assert_equal(made.digest, held.file[].sha256())
    var missing = -1
    try:
        _ = iso.find("user_dat")
    except e:
        missing = e.kind
    assert_equal(missing, IsoError.NOT_FOUND, "a name that is not there is not found")


def test_the_volume_label_is_cidata() raises:
    """Proves that the volume identifier of the primary volume descriptor (sector 16) is `CIDATA` padded with spaces to its 32
    bytes, that the terminator follows, that the volume's size in sectors is the image's, that both path tables name the
    root's sector, that the root's first record carries Rock Ridge's `SP` and its `ER` entry, `RRIP_1991A`, and that the root's
    five records each have an even length, the odd ones padded with a zero byte. Catches a label in another case or with other
    padding (the installer finds the volume by `/dev/disk/by-label/CIDATA`), a volume size a reader would cut the files at, a
    volume that Linux would mount with ISO 9660 names in place of the Rock Ridge ones, and a record of odd length, which a
    strict ECMA-119 reader refuses."""
    var dir = scratch("volume-label")
    var held = sealed_with_deb(join(dir, "boot"), deb_bytes(300))
    var made = image(Volume("u\n", "m\n", held.file))
    var bytes = made.bytes.copy()
    var pvd = 16 * 2048
    assert_equal(text(bytes, pvd + 1, pvd + 6), "CD001")
    assert_equal(Int(bytes[pvd]), 1)
    assert_equal(Int(bytes[pvd + 6]), 1)
    assert_equal(text(bytes, pvd + 40, pvd + 72), "CIDATA                          ")
    assert_equal(text(bytes, pvd + 40, pvd + 72), String(VOLUME_LABEL) + String(" ") * (32 - String(VOLUME_LABEL).byte_length()))
    var sectors = u32_le(bytes, pvd + 80)
    assert_equal(u32_be(bytes, pvd + 84), sectors)
    assert_equal(sectors * 2048, len(bytes))
    var block: List[Int] = [0, 8, 8, 0]
    for i in range(4):
        assert_equal(Int(bytes[pvd + 128 + i]), block[i], "a block of 2048 both ways")
    assert_equal(Int(bytes[17 * 2048]), 0xFF)
    assert_equal(text(bytes, 17 * 2048 + 1, 17 * 2048 + 6), "CD001")
    var little: List[Int] = [1, 0, 20, 0, 0, 0, 1, 0, 0, 0]
    var big: List[Int] = [1, 0, 0, 0, 0, 20, 0, 1, 0, 0]
    for i in range(10):
        assert_equal(Int(bytes[18 * 2048 + i]), little[i], "the little-endian path table")
        assert_equal(Int(bytes[19 * 2048 + i]), big[i], "the big-endian path table")
    var root = 20 * 2048
    var dot = Int(bytes[root])
    var su: List[Int] = [ord("S"), ord("P"), 7, 1, 0xBE, 0xEF, 0]
    for i in range(7):
        assert_equal(Int(bytes[root + 34 + i]), su[i])
    var er = -1
    for i in range(dot - 1):
        if bytes[root + i] == UInt8(ord("E")) and bytes[root + i + 1] == UInt8(ord("R")):
            er = i
            break
    assert_true(er >= 0, "an ER entry")
    assert_equal(text(bytes, root + er + 8, root + er + 18), "RRIP_1991A")
    var lengths = List[Int]()
    var next = 0
    while bytes[root + next] != 0:
        lengths.append(Int(bytes[root + next]))
        next += Int(bytes[root + next])
    var expected: List[Int] = [180, 70, 104, 94, 94]
    assert_equal(len(lengths), 5, "., .., the deb, meta-data, user-data")
    for i in range(5):
        assert_equal(lengths[i], expected[i], "., .., the deb, meta-data, user-data")
    for i in range(16 * 2048):
        assert_equal(Int(bytes[i]), 0, "the system area")
    _ = opened(join(dir, "seed.iso"), bytes)


def all_zero(bytes: List[UInt8], from_: UInt64, to: UInt64) -> Bool:
    for i in range(Int(from_), Int(to)):
        if bytes[i] != 0:
            return False
    return True


def test_each_file_starts_a_sector_of_its_own_and_ends_in_zeros() raises:
    """Proves that for a deb of 1, 2047, 2048 and 2049 bytes and an empty `user-data` each file starts a sector of its own, in
    the order deb, `meta-data`, `user-data`, after the root's sector, that the bytes after each file to the end of its sector
    are zeros, and that the image ends at the end of the last file's last sector. Catches a file that overlaps the next at a
    sector boundary (a size that is a whole number of sectors, or one byte over), padding that is not zeros, and an image cut
    before its last file ends."""
    var dir = scratch("volume-sectors")
    for length in [1, 2047, 2048, 2049]:
        var deb = deb_bytes(length)
        var held = sealed_with_deb(join(dir, String("boot-", length)), deb)
        var meta = String("instance-id: hostkeeper-new-1\n")
        var made = image(Volume("", meta, held.file))
        var iso = opened(join(dir, String("seed-", length, ".iso")), made.bytes)
        var read_deb = read(iso, "hostkeeper.deb")
        var read_meta = read(iso, "meta-data")
        var read_user = read(iso, "user-data")
        assert_true(same(read_deb.bytes, deb), String(length))
        assert_true(same(read_meta.bytes, bytes_of(meta)), String(length))
        assert_equal(len(read_user.bytes), 0)
        var deb_sectors = (UInt64(length) + 2047) // 2048
        assert_equal(read_deb.offset, UInt64(21 * 2048), String(length))
        assert_equal(read_meta.offset, (21 + deb_sectors) * 2048, String(length))
        assert_equal(read_user.offset, (22 + deb_sectors) * 2048, String(length))
        assert_equal(UInt64(len(made.bytes)), read_user.offset, String(length, ": the empty user-data takes no sector"))
        assert_true(
            all_zero(made.bytes, read_deb.offset + UInt64(length), read_meta.offset), String(length, ": the deb's padding")
        )
        assert_true(
            all_zero(made.bytes, read_meta.offset + UInt64(meta.byte_length()), read_user.offset),
            String(length, ": meta-data's padding"),
        )


def test_the_same_files_make_the_same_image() raises:
    """Proves that the same files make the same image, byte for byte: no date or random identifier is written. Catches a clock
    or a counter reaching the image, which would make two images of one seed differ."""
    var dir = scratch("volume-same")
    var held = sealed_with_deb(join(dir, "boot"), deb_bytes(4097))
    var volume = Volume("u\n", "m\n", held.file)
    var first = image(volume)
    var second = image(volume)
    assert_true(same(first.bytes, second.bytes))
    assert_equal(first.digest, second.digest)


struct FillsUp(ByteSink, Movable):
    """A writer that takes `room` bytes and then fails every write: a disk that fills up part way."""

    var room: Int

    def __init__(out self, room: Int):
        self.room = room

    def write_all(mut self, data: List[UInt8]) raises IoError:
        if len(data) == 0:
            return
        if len(data) > self.room:
            self.room = 0
            raise IoError.os(28)
        self.room -= len(data)

    def flush(mut self) raises IoError:
        pass


def test_a_failed_write_or_a_deb_cut_short_is_an_error() raises:
    """Proves that a write that fails is the write's error, wherever in the image it fails: at the first byte, and at every
    sector's start of an image whose deb spans two sectors (the descriptor, the terminator, each path table, the root
    directory, each of the deb's sectors, its padding, `meta-data` and `user-data`), and that a deb cut short after its check
    is the read's error. Catches a failed write or a short read taken for a whole image, at any step of the writer."""
    var dir = scratch("volume-errors")
    var boot = join(dir, "boot")
    var held = sealed_with_deb(boot, deb_bytes(3000))
    var volume = Volume("u\n", "m\n", held.file)
    var failing = Failing.writes(IoError.os(28))
    var errno = -1
    try:
        _ = write(volume, failing)
    except e:
        errno = e.errno
    assert_equal(errno, 28, "the write fails")
    var whole = image(volume)
    assert_equal(len(whole.bytes) % 2048, 0)
    for room in range(0, len(whole.bytes), 2048):
        var full = FillsUp(room)
        var failed_with = -1
        try:
            _ = write(volume, full)
        except e:
            failed_with = e.errno
        assert_equal(failed_with, 28, String("the disk fills up after ", room, " bytes"))
    var fits = FillsUp(len(whole.bytes))
    _ = write(volume, fits)
    write_bytes(join(boot, amd64_deb()), bytes_of("short"))
    var sink = BytesSink()
    var read_kind = -1
    try:
        _ = write(volume, sink)
    except e:
        read_kind = e.kind
    assert_equal(read_kind, UNEXPECTED_EOF, "the read fails")


def test_a_file_of_4_gib_or_more_is_refused() raises:
    """Proves that a file of 4 GiB or more is refused by name, before anything is written, and that one byte less is a size a
    record holds. Catches a deb whose size would wrap in the record's 32-bit field and make a volume whose deb is cut short."""
    var kind = -1
    var said = String()
    try:
        _ = size_of(VOLUME_DEB, UInt64(1) << 32)
    except e:
        kind = e.kind
        said = String(e)
    assert_equal(kind, IoError.INVALID_INPUT, "too big")
    assert_equal(said, "hostkeeper.deb is 4294967296 bytes: a seed volume holds files under 4 GiB")
    assert_equal(size_of(VOLUME_DEB, UInt64(0xFFFFFFFF)), UInt32(0xFFFFFFFF))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
