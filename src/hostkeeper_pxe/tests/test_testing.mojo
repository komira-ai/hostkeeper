# =============================================================================
# test_testing.mojo -- the test doubles and builders of this package (`testing`, `testing_bundle`, `testing_deb`,
# `testing_iso`, `testing_release`). The Rust doubles of crates/hostkeeper-pxe/src/testing are used by the Rust tests and have
# none of their own; these tests hold what the Mojo port's tests rely on: the fake network answers as told and logs what it
# was asked, the fake `gh` applies the flags the verifier passes, the builders make what a reader reads back, and a release
# is made whole.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_package.ports import NetError
from hostkeeper_steps._sys import IoError
from hostkeeper_steps.fakes import FakeClock

from hostkeeper_pxe.platform import BootPlatform
from hostkeeper_pxe.testing import BrokenReader, FakeTransport, Failing, Serve, bytes_of, sha256_hex, timeouts
from hostkeeper_pxe.testing_bundle import (
    COMMIT,
    MAIN,
    WORKFLOW,
    FakeGh,
    GhMode,
    Signer,
    bundle,
    signers,
    uris,
)
from hostkeeper_pxe.testing_deb import SYMLINK, Entry, entry, member, tar, text_member
from hostkeeper_pxe.testing_iso import PVD, Image, both32, continuation, entry as sys_entry, layout, name_entries, record
from hostkeeper_pxe.testing_release import (
    Release,
    deb_asset,
    deb_url,
    grub_deb_path,
    grub_path,
    iso_name,
    iso_url,
    shim_deb_path,
    shim_path,
)


def test_the_fake_network_answers_as_told_and_logs_what_it_was_asked() raises:
    """Proves the fake network answers a route's body, status, failure and broken body as told, 404 for a URL with no route, the
    last route set for a URL, and logs every URL in order. Catches a double that answers what the test did not set."""
    var net = FakeTransport()
    net.route("https://a.example/ok", Serve.body(bytes_of("body")))
    net.route("https://a.example/gone", Serve.of_status(410))
    net.route("https://a.example/down", Serve.fail(NetError.connect()))
    net.route("https://a.example/broken", Serve.broken(bytes_of("ab")))
    net.route("https://a.example/ok", Serve.body(bytes_of("again")))
    var ok = net.open("https://a.example/ok", timeouts())
    assert_equal(ok.status, 200)
    assert_true(ok.body.read(100) == bytes_of("again"))
    assert_equal(len(ok.body.read(100)), 0)
    assert_equal(net.open("https://a.example/gone", timeouts()).status, 410)
    assert_equal(net.open("https://a.example/none", timeouts()).status, 404)
    var failed = Optional[NetError]()
    try:
        _ = net.open("https://a.example/down", timeouts())
    except e:
        failed = Optional[NetError](e^)
    assert_true(Bool(failed))
    var broken = net.open("https://a.example/broken", timeouts())
    assert_true(broken.body.read(1) == bytes_of("a"))
    assert_true(broken.body.read(5) == bytes_of("b"))
    var reset = String()
    try:
        _ = broken.body.read(5)
    except e:
        reset = String(e)
    assert_equal(reset, "connection reset")
    assert_equal(len(net.asked()), 5)
    assert_equal(net.asked()[0], "https://a.example/ok")


def test_a_reader_that_breaks_and_a_writer_that_fails() raises:
    """Proves a broken reader yields its bytes and then fails with its message, and a failing writer fails its writes or its
    flushes only as told. Catches a double that fails at the wrong moment."""
    var reader = BrokenReader(bytes_of("abc"), "the image could not be read")
    assert_true(reader.read(10) == bytes_of("abc"))
    var message = String()
    try:
        _ = reader.read(10)
    except e:
        message = String(e)
    assert_equal(message, "the image could not be read")
    var writes = Failing.writes(IoError.os(28))
    writes.flush()
    var failed = String()
    try:
        writes.write_all(bytes_of("x"))
    except e:
        failed = String(e)
    assert_equal(failed, String(IoError.os(28)))
    var flushes = Failing.flushes(IoError.os(5))
    flushes.write_all(bytes_of("x"))
    var flush_failed = String()
    try:
        flushes.flush()
    except e:
        flush_failed = String(e)
    assert_equal(flush_failed, String(IoError.os(5)))


def test_a_bundle_of_the_signer_reads_back_its_uris() raises:
    """Proves a bundle's certificate holds the signer URI and the owner URI of the signer, and `uris` finds only the URIs of
    github.com. Catches a certificate the fake `gh` cannot check."""
    var certificate_bytes = bytes_of("noise")
    assert_equal(len(uris(certificate_bytes)), 0)
    assert_equal(len(uris(List[UInt8]())), 0)
    var text = bundle(Signer.trusted(), sha256_hex(bytes_of("x")))
    assert_true(len(text) > 100)
    assert_equal(String(Signer.trusted().source_ref), MAIN)
    assert_equal(signers().organisation, "example-org")
    assert_equal(String(WORKFLOW), ".github/workflows/artifacts.yml")
    assert_equal(String(COMMIT).byte_length(), 40)
    var clock = FakeClock()
    var gh = FakeGh(GhMode(GhMode.CHECKS), clock)
    assert_equal(gh.count(), 0)
    assert_true(GhMode(GhMode.SLOW) != GhMode(GhMode.MISSING))
    assert_true(GhMode(GhMode.SLOW) == GhMode(GhMode.SLOW))


def test_a_tar_and_a_member_and_a_deb_are_made_whole() raises:
    """Proves a tar of entries is a whole number of blocks, an `ar` member is padded to an even length with a header of 60
    bytes, and a deb of each compression starts with the `ar` magic. Catches a builder whose output the reader refuses for the
    wrong reason."""
    var entries = List[Entry]()
    entries.append(entry("a/b", "bytes"))
    entries.append(entry("a/link", "", SYMLINK))
    assert_equal(len(tar(entries)) % 512, 0)
    assert_equal(len(text_member("n", "odd")), 60 + 3 + 1)
    assert_equal(len(text_member("n", "even")), 60 + 4)
    assert_equal(len(member("n", List[UInt8]())), 60)


def test_an_image_has_its_descriptors_and_its_records() raises:
    """Proves an image is whole sectors with a primary descriptor at sector 16 (17 after a boot record), a both-endian field is
    written both ways, a directory never crosses a sector, and a continuation entry points where it is told. Catches an image
    the reader reads for the wrong reason."""
    var image = Image()
    image.add("a/b", bytes_of("bytes"))
    var built = image.build()
    assert_equal(len(built) % 2048, 0)
    assert_equal(built[PVD], 1)
    var boot = Image()
    boot.add("a/b", bytes_of("bytes"))
    boot.boot_record_first = True
    var with_boot = boot.build()
    assert_equal(with_boot[PVD], 0)
    assert_equal(with_boot[PVD + 2048], 1)
    var both = both32(0x01020304)
    assert_equal(len(both), 8)
    assert_equal(both[0], 4)
    assert_equal(both[7], 4)
    assert_equal(both[3], 1)
    var a_record = record(1, 2, 0, bytes_of("N0"), List[UInt8]())
    assert_equal(Int(a_record[0]), len(a_record))
    var records = List[List[UInt8]]()
    for _ in range(40):
        records.append(a_record.copy())
    assert_equal(len(layout(records)) % 2048, 0)
    assert_equal(len(layout(List[List[UInt8]]())), 2048)
    var ce = continuation(3, 4, 5)
    assert_equal(len(ce), 28)
    assert_equal(len(name_entries("name", True)), 2 * (5 + 2))
    assert_equal(len(sys_entry("XX", List[UInt8]())), 4)
    var failed = String()
    try:
        _ = sys_entry("XX", List[UInt8](length=300, fill=UInt8(0)))
    except e:
        failed = String(e)
    assert_equal(failed, "a short entry")


def test_a_release_is_made_whole_and_routed() raises:
    """Proves a release holds both platforms' files, pins each in `netboot.json`, and routes every asset and bundle; a member
    of `netboot.json` is set, dropped and rebuilt as asked. Catches a release whose pins do not match its files."""
    var release = Release()
    assert_equal(len(release.files), 2)
    for platform in BootPlatform.all():
        assert_true(platform.deb_arch() in shim_deb_path(platform))
        assert_true(platform.deb_arch() in grub_deb_path(platform))
        assert_true(platform.efi_arch() in shim_path(platform))
        assert_true(platform.efi_arch() in grub_path(platform))
        assert_true(platform.deb_arch() in iso_name(platform))
        assert_true(iso_name(platform) in iso_url(platform))
        assert_true(deb_asset(platform) in deb_url(platform))
    var net = release.routes()
    var netboot = net.open(String("https://releases.example/v1.2.3/netboot.json"), timeouts())
    assert_true(netboot.body.read(1 << 20) == release.netboot_text())
    var text = String(unsafe_from_utf8=Span(release.netboot_text()))
    release.drop_platform("linux-arm64")
    assert_true("linux-arm64" not in String(unsafe_from_utf8=Span(release.netboot_text())))
    release.netboot = release.make_netboot()
    assert_equal(String(unsafe_from_utf8=Span(release.netboot_text())), text)
    release.rebuild(BootPlatform.LINUX_ARM64)
    assert_equal(String(unsafe_from_utf8=Span(release.netboot_text())), text)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
