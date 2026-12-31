# =============================================================================
# test_serve_sealed.mojo -- the seal check at start: a sealed directory opens, and every difference from its seal is refused,
# naming the file. This is the step's named test "a boot set whose seal does not match is not served": a file of the wrong
# size, the wrong SHA-256, a missing file, a link instead of a file, a directory instead of a file, a part sealed under
# another name, each refused with the Rust text.
#
# The port of crates/hostkeeper-pxe/src/serve/tests/sealed.rs, with the same names:
# a_sealed_directory_opens_with_every_file_by_its_served_name, a_directory_of_one_platform_holds_only_its_set,
# a_missing_unreadable_newer_or_empty_seal_is_refused, a_part_sealed_under_another_name_is_refused and
# a_file_that_differs_from_its_seal_is_refused. Every case and every assertion of the Rust tests is here. The kit of the Rust
# tests (`seal_dir`, `content`, `iso_name` of serve/tests/kit.rs) is at the top of this file; its `LinuxPlatform` is
# `BootPlatform` (hostkeeper_pxe_seed is another package), whose order here is the Rust `LinuxPlatform`'s: x86-64, arm64.
#
# New in the Mojo port: a seal of a key it needs missing, a seal file that is not UTF-8, a file a seal names that is
# renamed over after the start (the open descriptor is read, not the name), and the texts of every `SealError`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_steps._sys import IoError, join, mkdir, mkdir_p, rename, symlink, unlink

from hostkeeper_pxe._sys import UNEXPECTED_EOF, remove_dir_all, write_bytes
from hostkeeper_pxe.platform import BootPlatform
from hostkeeper_pxe.seal import Seal, SealedDeb, SealedFile, SealedNetboot, SealedPlatforms, SealedSet
from hostkeeper_pxe.serve_sealed import (
    BootSet,
    Sealed,
    SealError,
    deb_name,
    initrd_name,
    is_iso_name,
    kernel_name,
    loader_names,
)
from hostkeeper_pxe.testing import bytes_of, scratch, sha256_hex

comptime SHIM_BYTES: Int = 1500
"""The sizes the parts of a sealed set are made with: the shim takes three TFTP blocks of the default size and a short one,
the ISO more than one HTTP chunk."""
comptime ISO_BYTES: Int = (1 << 20) + 4096
comptime X86 = BootPlatform.LINUX_X86_64
comptime ARM = BootPlatform.LINUX_ARM64


def _all() -> List[BootPlatform]:
    """Both platforms in the order of the Rust `LinuxPlatform::ALL`."""
    var out = List[BootPlatform]()
    out.append(X86)
    out.append(ARM)
    return out^


def iso_name(platform: BootPlatform) -> String:
    """The ISO name of a platform's set."""
    return "ubuntu-26.04.1-live-server-" + platform.deb_arch() + ".iso"


def content(platform: BootPlatform, part: String, length: Int) -> List[UInt8]:
    """The bytes of a sealed file of `platform`: its part's name repeated to `length` bytes."""
    var pattern = bytes_of(part + " of " + platform.as_str() + "; ")
    var out = List[UInt8]()
    for i in range(length):
        out.append(pattern[i % len(pattern)])
    return out^


def _slice(bytes: List[UInt8], start: Int, end: Int) -> List[UInt8]:
    """The bytes from `start` up to `end`."""
    var out = List[UInt8]()
    for i in range(start, end):
        out.append(bytes[i])
    return out^


def _write(dir: String, name: String, bytes: List[UInt8]) raises -> SealedFile:
    """Writes `bytes` as `name` under `dir`, and what the seal says of it."""
    var path = join(dir, name)
    var cut = path.rfind("/").or_else(-1)
    mkdir_p(String(path[byte=:cut]))
    write_bytes(path, bytes)
    return SealedFile(UInt64(len(bytes)), name, sha256_hex(bytes))


def write_seal(dir: String, seal: Seal) raises:
    """Writes `seal` as the seal of `dir`."""
    write_bytes(join(dir, "seal.json"), bytes_of(seal.to_json()))


def seal_dir(dir: String, platforms: List[BootPlatform]) raises -> Seal:
    """Writes the sealed directory of `platforms` at `dir`, and its seal."""
    var sets = SealedPlatforms()
    for platform in platforms:
        var loaders = loader_names(platform)
        var deb = _write(dir, deb_name(platform), content(platform, "deb", 300))
        var set = SealedSet(
            SealedDeb(deb.bytes, "c0ffee", deb.name, deb.sha256, "refs/tags/v1.2.3"),
            _write(dir, loaders[1], content(platform, "grub", 700)),
            _write(dir, initrd_name(platform), content(platform, "initrd", 400)),
            _write(dir, iso_name(platform), content(platform, "iso", ISO_BYTES)),
            _write(dir, kernel_name(platform), content(platform, "kernel", 200)),
            _write(dir, loaders[0], content(platform, "shim", SHIM_BYTES)),
        )
        sets.insert(platform.as_str(), set^)
    var seal = Seal(
        SealedNetboot("c0ffee", String("0") * 64, "refs/tags/v1.2.3"), sets^, 1, "26.04.1", "1.2.3"
    )
    write_seal(dir, seal)
    return seal^


def _refusal(dir: String) raises -> String:
    """The text `Sealed.open(...)` of `dir` is refused with."""
    try:
        _ = Sealed.open(dir)
    except e:
        return String(e)
    raise Error("the directory was opened")


def _at(seal: Seal, key: String) -> Int:
    """The place of the set of `key` in the seal."""
    return seal.platforms.index(key)


def test_a_sealed_directory_opens_with_every_file_by_its_served_name() raises:
    """Proves a directory sealed for both platforms opens: every sealed file by its served name, each set with its ISO and
    loader names, the release's version, and a platform key this release does not serve skipped and named; that a sealed file
    reads back by offset, and a read past its end is an error, not a short answer. Catches a served name that differs from the
    one the menus and seeds name, and a truncated file sent as if whole."""
    var root = scratch("sealed-open")
    var dir = join(root, "boot")
    var seal = seal_dir(dir, _all())
    var extra = seal.platforms.sets[_at(seal, "linux-arm64")].copy()
    extra.iso.name = "riscv.iso"
    seal.platforms.insert("linux-riscv64", extra^)
    write_seal(dir, seal)
    var sealed = Sealed.open(dir)
    var names = List[String]()
    names.append("deb/hostkeeper_amd64.deb")
    names.append("deb/hostkeeper_arm64.deb")
    names.append("hostkeeper/grubaa64.efi")
    names.append("hostkeeper/grubx64.efi")
    names.append("hostkeeper/shimaa64.efi")
    names.append("hostkeeper/shimx64.efi")
    names.append("initrd-linux-arm64")
    names.append("initrd-linux-x86_64")
    names.append("ubuntu-26.04.1-live-server-amd64.iso")
    names.append("ubuntu-26.04.1-live-server-arm64.iso")
    names.append("vmlinuz-linux-arm64")
    names.append("vmlinuz-linux-x86_64")
    assert_true(sealed.names() == names)
    var skipped = List[String]()
    skipped.append("linux-riscv64")
    assert_true(sealed.skipped() == skipped)
    assert_equal(sealed.version(), "1.2.3")
    assert_true(sealed.platforms() == _all())
    var x86_set = sealed.set(X86).value().copy()
    assert_true(
        x86_set
        == BootSet(iso_name(X86), "hostkeeper/shimx64.efi", "hostkeeper/grubx64.efi")
    )
    var arm_set = sealed.set(ARM).value().copy()
    assert_true(
        arm_set
        == BootSet(iso_name(ARM), "hostkeeper/shimaa64.efi", "hostkeeper/grubaa64.efi")
    )
    assert_equal(sealed.set(ARM).value().shim, "hostkeeper/shimaa64.efi")
    var shim = sealed.file("hostkeeper/shimx64.efi").value()
    assert_equal(shim[].name(), "hostkeeper/shimx64.efi")
    assert_equal(shim[].bytes(), UInt64(SHIM_BYTES))
    assert_equal(shim[].sha256(), sha256_hex(content(X86, "shim", SHIM_BYTES)))
    var whole = content(X86, "shim", SHIM_BYTES)
    var block = shim[].read(512, 512)
    assert_true(block == _slice(whole, 512, 1024))
    var eof = Optional[IoError]()
    try:
        _ = shim[].read(UInt64(SHIM_BYTES) - 10, 11)
    except e:
        eof = Optional[IoError](e.copy())
    assert_true(Bool(eof))
    assert_equal(eof.value().kind, UNEXPECTED_EOF)
    assert_false(Bool(sealed.file("seal.json")))
    var iso = sealed.file(iso_name(ARM)).value()
    assert_equal(iso[].bytes(), UInt64(ISO_BYTES))


def test_a_directory_of_one_platform_holds_only_its_set() raises:
    """Proves a directory with only one platform sealed holds only that set. Catches a set reported for a platform that was
    never fetched."""
    var root = scratch("sealed-one")
    var dir = join(root, "boot")
    var only = List[BootPlatform]()
    only.append(ARM)
    _ = seal_dir(dir, only)
    var sealed = Sealed.open(dir)
    assert_true(sealed.platforms() == only)
    assert_false(Bool(sealed.set(X86)))
    assert_equal(len(sealed.skipped()), 0)


def test_a_missing_unreadable_newer_or_empty_seal_is_refused() raises:
    """Proves the seal itself: none (never sealed), one that is not JSON, one of another format, and one naming no platform
    this release serves are each refused. Catches a directory served that `fetch` never verified, and a seal of a newer format
    read as if this release understood it."""
    var root = scratch("sealed-seal")
    var dir = join(root, "boot")
    mkdir_p(dir)
    var none = _refusal(dir)
    assert_true(none.startswith("seal.json cannot be read ("))
    assert_true(none.endswith("): the directory was not sealed by pxe prepare"))
    write_bytes(join(dir, "seal.json"), bytes_of('{"seal":'))
    var unreadable = _refusal(dir)
    assert_true(unreadable.startswith("seal.json is not a seal: "))
    var seal = seal_dir(dir, _all())
    seal.seal = 2
    write_seal(dir, seal)
    assert_equal(_refusal(dir), "seal.json is of format 2; this release reads format 1")
    seal = seal_dir(dir, _all())
    var set = seal.platforms.remove("linux-x86_64").value().copy()
    seal.platforms.clear()
    seal.platforms.insert("linux-riscv64", set^)
    write_seal(dir, seal)
    assert_equal(
        _refusal(dir), "seal.json names no platform this release serves (linux-x86_64, linux-arm64)"
    )


def _renamed(dir: String, part: String, name: String) raises -> String:
    """The refusal of the directory sealed with `part` of the x86-64 set named `name`."""
    var seal = seal_dir(dir, _all())
    ref set = seal.platforms.sets[_at(seal, "linux-x86_64")]
    if part == "shim":
        set.shim.name = name.copy()
    elif part == "grub":
        set.grub.name = name.copy()
    elif part == "kernel":
        set.kernel.name = name.copy()
    elif part == "initrd":
        set.initrd.name = name.copy()
    else:
        set.iso.name = name.copy()
    write_seal(dir, seal)
    return _refusal(dir)


def test_a_part_sealed_under_another_name_is_refused() raises:
    """Proves a part sealed under another name than its platform's, and an ISO whose sealed name is not a file name ending in
    `.iso`, are refused, naming the part and both names. Catches a mixed set: the arm64 shim served as the x86-64 one, or an
    ISO name that would break the install menu."""
    var root = scratch("sealed-names")
    var dir = join(root, "boot")
    assert_equal(
        _renamed(dir, "shim", "hostkeeper/shimaa64.efi"),
        'the shim of linux-x86_64 is sealed as "hostkeeper/shimaa64.efi", not "hostkeeper/shimx64.efi"',
    )
    assert_equal(
        _renamed(dir, "kernel", "vmlinuz"),
        'the kernel of linux-x86_64 is sealed as "vmlinuz", not "vmlinuz-linux-x86_64"',
    )
    var seal = seal_dir(dir, _all())
    seal.platforms.sets[_at(seal, "linux-arm64")].deb.name = "deb/hostkeeper_amd64.deb"
    write_seal(dir, seal)
    assert_equal(
        _refusal(dir),
        'the deb of linux-arm64 is sealed as "deb/hostkeeper_amd64.deb", not "deb/hostkeeper_arm64.deb"',
    )
    assert_equal(
        _renamed(dir, "iso", "../boot.img"),
        'the ISO of linux-x86_64 is sealed as "../boot.img", which is not an ISO\'s file name',
    )
    assert_equal(
        _renamed(dir, "grub", "hostkeeper/grubaa64.efi"),
        'the grub of linux-x86_64 is sealed as "hostkeeper/grubaa64.efi", not "hostkeeper/grubx64.efi"',
    )
    assert_equal(
        _renamed(dir, "initrd", "initrd"),
        'the initrd of linux-x86_64 is sealed as "initrd", not "initrd-linux-x86_64"',
    )


def test_a_file_that_differs_from_its_seal_is_refused() raises:
    """Proves a sealed file that is missing, a link, a directory, of another size or of another digest is refused, naming it.
    Catches a tampered or stale download served, and a link followed out of the directory."""
    var root = scratch("sealed-files")
    var dir = join(root, "boot")
    var kernel = "vmlinuz-linux-x86_64"
    var kernel_path = join(dir, kernel)

    _ = seal_dir(dir, _all())
    unlink(kernel_path)
    assert_equal(_refusal(dir), kernel + ": " + String(IoError.os(2)))

    _ = seal_dir(dir, _all())
    rename(kernel_path, join(dir, "elsewhere"))
    symlink(join(dir, "elsewhere"), kernel_path)
    assert_equal(_refusal(dir), kernel + ": " + String(IoError.os(40)))
    unlink(kernel_path)

    _ = seal_dir(dir, _all())
    unlink(kernel_path)
    mkdir(kernel_path)
    assert_equal(_refusal(dir), kernel + ": not a regular file")
    remove_dir_all(kernel_path)

    var seal = seal_dir(dir, _all())
    var sealed = seal.platforms.sets[_at(seal, "linux-x86_64")].kernel.copy()
    write_bytes(kernel_path, bytes_of("short"))
    assert_equal(_refusal(dir), kernel + ": 5 bytes, and the seal says " + String(sealed.bytes))

    seal = seal_dir(dir, _all())
    sealed = seal.platforms.sets[_at(seal, "linux-x86_64")].kernel.copy()
    var bytes = content(X86, "kernel", 200)
    bytes[0] = bytes[0] ^ 1
    write_bytes(kernel_path, bytes)
    assert_equal(
        _refusal(dir),
        kernel + ": its SHA-256 is " + sha256_hex(bytes) + ", and the seal says " + sealed.sha256,
    )


def test_a_seal_that_lacks_a_key_or_is_not_text_is_refused() raises:
    """Proves a seal with a key it needs missing is `not a seal` and names the key, and a seal that is not UTF-8 cannot be
    read. Catches a seal read with a default in place of a missing field."""
    var root = scratch("sealed-shape")
    var dir = join(root, "boot")
    var seal = seal_dir(dir, _all())
    var text = seal.to_json()
    var cut = text.find('"ubuntu"').or_else(-1)
    var without = String(text[byte=:cut]) + String(text[byte = cut + ('"ubuntu":"26.04.1",').byte_length() :])
    write_bytes(join(dir, "seal.json"), bytes_of(without))
    assert_equal(_refusal(dir), "seal.json is not a seal: missing field `ubuntu`")
    var junk = List[UInt8]()
    junk.append(0xFF)
    write_bytes(join(dir, "seal.json"), junk)
    assert_true(_refusal(dir).startswith("seal.json cannot be read ("))
    write_seal(dir, seal)
    _ = Sealed.open(dir)


def test_a_file_renamed_over_after_the_start_is_not_what_is_served() raises:
    """Proves every answer reads the file that was checked: a file replaced after the start leaves the open descriptor on
    the file that matched the seal. Catches a server that opens the name again at each request."""
    var root = scratch("sealed-over")
    var dir = join(root, "boot")
    _ = seal_dir(dir, _all())
    var sealed = Sealed.open(dir)
    var shim_path = join(dir, "hostkeeper/shimx64.efi")
    write_bytes(join(dir, "other"), bytes_of("something else"))
    rename(join(dir, "other"), shim_path)
    var shim = sealed.file("hostkeeper/shimx64.efi").value()
    var got = shim[].read(0, 16)
    assert_true(got == content(X86, "shim", 16))


def test_each_refusal_writes_its_text() raises:
    """Proves each `SealError` writes the Rust text, word for word. Catches a refusal whose text drifts from the one an
    operator is told."""
    assert_equal(
        String(SealError.no_seal(IoError.os(2))),
        "seal.json cannot be read (No such file or directory (os error 2)): the directory was not sealed by pxe prepare",
    )
    assert_equal(String(SealError.unreadable("x")), "seal.json is not a seal: x")
    assert_equal(String(SealError.wrong_format(3)), "seal.json is of format 3; this release reads format 1")
    assert_equal(
        String(SealError.open("a", IoError.os(13))), "a: Permission denied (os error 13)"
    )
    assert_equal(String(SealError.not_regular("a")), "a: not a regular file")
    assert_equal(String(SealError.size("a", 5, 4)), "a: 4 bytes, and the seal says 5")
    assert_equal(String(SealError.digest("a", "s", "f")), "a: its SHA-256 is f, and the seal says s")
    assert_equal(
        String(SealError.no_platform()),
        "seal.json names no platform this release serves (linux-x86_64, linux-arm64)",
    )


def test_an_iso_name_is_one_file_name_ending_in_iso() raises:
    """Proves the served name of an ISO is one file name of letters, digits and `. _ + -`, not starting with a dot, ending
    `.iso`, of 1 to 255 bytes. Catches a name that would break the install menu or leave the directory."""
    assert_true(is_iso_name("ubuntu-26.04.1-live-server-amd64.iso"))
    assert_true(is_iso_name("a_b+c.iso"))
    assert_false(is_iso_name(""))
    assert_false(is_iso_name(".hidden.iso"))
    assert_false(is_iso_name("../boot.img"))
    assert_false(is_iso_name("a/b.iso"))
    assert_false(is_iso_name("a b.iso"))
    assert_false(is_iso_name("boot.img"))
    assert_false(is_iso_name(String("a") * 252 + ".iso"))
    assert_true(is_iso_name(String("a") * 251 + ".iso"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
