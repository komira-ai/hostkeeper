# =============================================================================
# test_fetch.mojo -- the fetch end to end, over a release made in memory (`testing_release`): the daemon's verifier
# (`GhVerifier`) over a fake `gh`, a fake network, a fake clock, and a scratch directory. Each refusal is held to its exact
# text, and to keeping nothing.
#
# The port of crates/hostkeeper-pxe/src/fetch_tests.rs, with the same 16 names: both_platforms_are_fetched_checked_and_sealed,
# only_the_platforms_asked_for_are_fetched, netboot_json_attested_by_another_signer_is_refused,
# a_deb_whose_attestation_does_not_verify_is_refused, an_attestation_that_cannot_be_checked_is_refused,
# a_missing_file_is_refused_by_name, a_size_or_digest_mismatch_is_refused_by_name,
# a_file_that_cannot_be_taken_out_is_refused_by_name, a_netboot_json_of_another_form_is_refused,
# an_asset_over_its_bound_or_cut_short_is_refused, the_directory_must_be_new, a_directory_that_cannot_be_removed_is_named,
# every_failure_maps_to_the_refusal_that_names_it, each_platform_takes_its_own_loaders,
# a_failed_copy_maps_to_the_refusal_that_names_it and a_file_name_taken_twice_is_refused. Every case and every assertion of the
# Rust tests is here, with these differences of text or form:
#   * a body that resets reads "connection reset", where Rust's `io::Error` reads "the connection was reset" (the Mojo
#     `ReadError` has a kind and no operating-system text);
#   * the full disk of the Rust (`ErrorKind::StorageFull`) is the operating system's own ENOSPC (os error 28), whose text both
#     sides compare;
#   * a `matches!` of a variant is the `kind` of the error.
#
# New in the Mojo port: the text of every `FetchError`, `Part` and `Taken`, and the URL of an asset below a release written with
# a trailing slash.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_package.ports import NetError
from hostkeeper_steps._sys import IoError, join, list_names, lstat, mkdir, read_file
from hostkeeper_steps.fakes import FakeClock
from json import JsonValue
from libc.path_calls import FileKind

from hostkeeper_pxe._sys import write_bytes
from hostkeeper_pxe.attest import AttestError
from hostkeeper_pxe.copy import CopyError
from hostkeeper_pxe.deb import DebError
from hostkeeper_pxe.download import DownloadError
from hostkeeper_pxe.fetch import (
    FetchError,
    FileId,
    Part,
    Taken,
    asset_url,
    copy_failure,
    deb_failure,
    discard,
    download_failure,
    fetch,
    iso_failure,
)
from hostkeeper_pxe.iso import IsoError
from hostkeeper_pxe.netboot import InDeb, NetbootInvalid, Pin
from hostkeeper_pxe.platform import BootPlatform
from hostkeeper_pxe.testing import Serve, bytes_of, scratch, sha256_hex
from hostkeeper_pxe.testing_bundle import COMMIT, FakeGh, GhMode, Signer, verifier
from hostkeeper_pxe.testing_deb import SYMLINK, Entry, deb
from hostkeeper_pxe.testing_release import (
    MAX_DEB_BYTES,
    RELEASE,
    PlatformFiles,
    Release,
    deb_url,
    grub_deb_path,
    grub_path,
    iso_name,
    iso_url,
    path_of,
    request,
    shim_deb_path,
    shim_path,
)

comptime ARM = BootPlatform.LINUX_ARM64
comptime X86 = BootPlatform.LINUX_X86_64


def _both() -> List[BootPlatform]:
    var out = List[BootPlatform]()
    out.append(ARM)
    out.append(X86)
    return out^


def _only(platform: BootPlatform) -> List[BootPlatform]:
    var out = List[BootPlatform]()
    out.append(platform)
    return out^


def _insert_sorted(mut found: List[String], name: String):
    var place = len(found)
    for i in range(len(found)):
        if name < found[i]:
            place = i
            break
    found.insert(place, name.copy())


def _listing(dir: String) raises -> List[String]:
    """The files of a directory and its subdirectories, by path, sorted."""
    var found = List[String]()
    for name in list_names(dir):
        var path = join(dir, name)
        if lstat(path).value().kind == FileKind.DIRECTORY:
            for inner in _listing(path):
                _insert_sorted(found, name + "/" + inner)
        else:
            _insert_sorted(found, name)
    return found^


def _same(got: List[String], want: List[String]) raises:
    assert_equal(len(got), len(want), String(len(got)) + " URLs, not " + String(len(want)))
    for i in range(len(got)):
        assert_equal(got[i], want[i])


def _sealed(name: String, bytes: List[UInt8]) -> String:
    """The sealed line of `bytes` named `name`."""
    return '{"bytes":' + String(len(bytes)) + ',"name":"' + name + '","sha256":"' + sha256_hex(bytes) + '"}'


def _seal_text(release: Release, platforms: List[BootPlatform]) -> String:
    """The seal's text for the platforms `platforms` of `release`."""
    var commit = String(COMMIT)
    var sets = List[String]()
    for platform in platforms:
        ref files = release.files[release.files_of(platform)]
        var p = platform.as_str()
        var efi = platform.efi_arch()
        var arch = platform.deb_arch()
        sets.append(
            '"'
            + p
            + '":{"deb":{"bytes":'
            + String(len(files.hostkeeper_deb))
            + ',"commit":"'
            + commit
            + '","name":"deb/hostkeeper_'
            + arch
            + '.deb","sha256":"'
            + sha256_hex(files.hostkeeper_deb)
            + '","source_ref":"refs/heads/main"},"grub":'
            + _sealed("hostkeeper/grub" + efi + ".efi", files.grub)
            + ',"initrd":'
            + _sealed("initrd-" + p, files.initrd)
            + ',"iso":'
            + _sealed(iso_name(platform), files.iso)
            + ',"kernel":'
            + _sealed("vmlinuz-" + p, files.kernel)
            + ',"shim":'
            + _sealed("hostkeeper/shim" + efi + ".efi", files.shim)
            + "}"
        )
    var joined = String()
    for i in range(len(sets)):
        if i > 0:
            joined += ","
        joined += sets[i]
    return (
        '{"netboot":{"commit":"'
        + commit
        + '","sha256":"'
        + sha256_hex(release.netboot_text())
        + '","source_ref":"refs/heads/main"},"platforms":{'
        + joined
        + '},"seal":1,"ubuntu":"26.04.1","version":"1.2.3"}\n'
    )


def _text_of(path: String) raises -> String:
    return String(unsafe_from_utf8=Span(read_file(path)))


def _text(value: String) -> JsonValue:
    return JsonValue.from_string(value.copy())


def _x86(*steps: String) -> List[String]:
    """The path of a member of the x86-64 boot set of `netboot.json`."""
    var out = path_of("platforms", "linux-x86_64")
    for step in steps:
        out.append(step.copy())
    return out^


def test_both_platforms_are_fetched_checked_and_sealed() raises:
    """Proves a fetch of both platforms writes, for each, the ISO, the four boot files under their served names and the deb,
    each byte for byte the release's, and the seal, whose text is exactly what each file measured; nothing else is kept (no
    bundle, no `netboot.json`, no `gh` home); `gh` ran three times (`netboot.json` and two debs), and the assets were asked
    for in the order of the steps. Catches a fetch that serves a file it did not check, a seal that names a file by another
    name or digest than the one written, a verification directory left behind, and a fetch that downloads an ISO before the
    debs are attested."""
    var release = Release()
    var run = release.run("both", _both(), GhMode.CHECKS)
    var seal = run.sealed()
    assert_equal(seal.to_json(), _seal_text(release, _both()))
    assert_equal(_text_of(join(run.dir, "seal.json")), _seal_text(release, _both()))
    var want = List[String]()
    want.append("deb/hostkeeper_amd64.deb")
    want.append("deb/hostkeeper_arm64.deb")
    want.append("hostkeeper/grubaa64.efi")
    want.append("hostkeeper/grubx64.efi")
    want.append("hostkeeper/shimaa64.efi")
    want.append("hostkeeper/shimx64.efi")
    want.append("initrd-linux-arm64")
    want.append("initrd-linux-x86_64")
    want.append("seal.json")
    want.append("ubuntu-26.04.1-live-server-amd64.iso")
    want.append("ubuntu-26.04.1-live-server-arm64.iso")
    want.append("vmlinuz-linux-arm64")
    want.append("vmlinuz-linux-x86_64")
    _same(_listing(run.dir), want)
    for platform in _both():
        ref files = release.files[release.files_of(platform)]
        var p = platform.as_str()
        var efi = platform.efi_arch()
        var names = List[String]()
        var contents = List[List[UInt8]]()
        names.append("vmlinuz-" + p)
        contents.append(files.kernel.copy())
        names.append("initrd-" + p)
        contents.append(files.initrd.copy())
        names.append("hostkeeper/shim" + efi + ".efi")
        contents.append(files.shim.copy())
        names.append("hostkeeper/grub" + efi + ".efi")
        contents.append(files.grub.copy())
        names.append(iso_name(platform))
        contents.append(files.iso.copy())
        names.append("deb/hostkeeper_" + platform.deb_arch() + ".deb")
        contents.append(files.hostkeeper_deb.copy())
        for i in range(len(names)):
            var path = join(run.dir, names[i])
            assert_true(read_file(path) == contents[i], names[i])
            assert_equal(lstat(path).value().mode & 0o777, 0o644, names[i])
    assert_equal(lstat(run.dir).value().mode & 0o777, 0o755)
    assert_equal(run.gh_runs, 3)
    var asked = List[String]()
    asked.append(String(RELEASE) + "/netboot.json")
    asked.append(String(RELEASE) + "/netboot.json.sigstore.json")
    asked.append(deb_url(ARM))
    asked.append(deb_url(ARM) + ".sigstore.json")
    asked.append(deb_url(X86))
    asked.append(deb_url(X86) + ".sigstore.json")
    asked.append(iso_url(ARM))
    asked.append(iso_url(X86))
    _same(run.asked, asked)


def test_only_the_platforms_asked_for_are_fetched() raises:
    """Proves a fetch of one platform asks for nothing of the other, keeps nothing of it, and seals only it; `netboot.json`
    may even lack the other's boot set, since the boot set of a platform not asked for is not read. Catches a farm of one
    architecture made to download and keep an ISO it never serves, and a reader that needs every boot set to fetch one."""
    var release = Release()
    release.drop_platform("linux-arm64")
    var run = release.run("one", _only(X86), GhMode.CHECKS)
    var seal = run.sealed()
    assert_equal(seal.to_json(), _seal_text(release, _only(X86)))
    for url in run.asked:
        assert_true("arm64" not in url, url)
    for name in _listing(run.dir):
        assert_true("arm64" not in name and "aa64" not in name, name)


def test_netboot_json_attested_by_another_signer_is_refused() raises:
    """Proves `netboot.json` attested by another organisation, by another workflow of the organisation, or on a ref the signer
    does not allow is refused, naming the attestation and why; nothing after its bundle is downloaded, and the directory is
    gone. The ref is refused before `gh` runs. Catches boot files pinned by an asset anyone could have attested, which `serve`
    would then put on a new machine's disk."""
    var trusted = Signer.trusted()
    var signers = List[Signer]()
    var texts = List[String]()
    var runs = List[Int]()
    signers.append(Signer("other-org", trusted.workflow, trusted.source_ref))
    texts.append("netboot.json: not attested by the trusted signer: gh: verification failed: --owner")
    runs.append(1)
    signers.append(Signer(trusted.organisation, ".github/workflows/release.yml", trusted.source_ref))
    texts.append("netboot.json: not attested by the trusted signer: gh: verification failed: --cert-identity-regex")
    runs.append(1)
    signers.append(Signer(trusted.organisation, trusted.workflow, "refs/heads/feature"))
    texts.append(
        "netboot.json: not attested by the trusted signer: the ref refs/heads/feature matches none of the trusted signer's"
        " refs"
    )
    runs.append(0)
    for i in range(len(signers)):
        var release = Release()
        release.netboot_signer = signers[i].copy()
        var run = release.run("netboot-signer", _both(), GhMode.CHECKS)
        assert_equal(run.refused(), texts[i])
        assert_equal(run.gh_runs, runs[i], texts[i])
        var asked = List[String]()
        asked.append(String(RELEASE) + "/netboot.json")
        asked.append(String(RELEASE) + "/netboot.json.sigstore.json")
        _same(run.asked, asked)


def test_a_deb_whose_attestation_does_not_verify_is_refused() raises:
    """Proves a deb whose attestation does not verify is refused, naming the deb: one whose bundle lists other bytes (refused
    before `gh` runs), and one attested by another organisation; no ISO is downloaded. Catches a deb installed on every new
    machine that the trusted signer never built."""
    var release = Release()
    release.deb_subject = Optional[String](sha256_hex(bytes_of("other bytes")))
    var run = release.run("deb-subject", _both(), GhMode.CHECKS)
    var arm_deb = sha256_hex(release.files[release.files_of(ARM)].hostkeeper_deb)
    assert_equal(
        run.refused(),
        "hostkeeper_1.2.3_arm64.deb: not attested: its bundle does not list its SHA-256 " + arm_deb,
    )
    assert_equal(run.gh_runs, 1)

    var other = Release()
    other.deb_signer = Signer("other-org", Signer.trusted().workflow, Signer.trusted().source_ref)
    var second = other.run("deb-signer", _only(X86), GhMode.CHECKS)
    assert_equal(
        second.refused(),
        "hostkeeper_1.2.3_amd64.deb: not attested by the trusted signer: gh: verification failed: --owner",
    )
    for url in second.asked:
        assert_true(not url.endswith(".iso"), url)


def test_an_attestation_that_cannot_be_checked_is_refused() raises:
    """Proves a bundle that is not a bundle is refused as unreadable, naming what it lacks, before `gh` runs; a `gh` that
    cannot be started, and one whose verdict comes after the deadline, are "could not be checked", never a pass. Catches an
    unreadable bundle taken as an attestation, a verifier that is down taken as a yes, and a verdict that came too late taken
    at all."""
    var release = Release()
    release.override(String(RELEASE) + "/netboot.json.sigstore.json", Serve.body(bytes_of("{}")))
    var run = release.run("bundle-unreadable", _both(), GhMode.CHECKS)
    assert_equal(
        run.refused(),
        "netboot.json: not attested: its bundle is unreadable: the bundle has no DSSE payload",
    )
    assert_equal(run.gh_runs, 0)
    var modes = List[Int]()
    var texts = List[String]()
    modes.append(GhMode.MISSING)
    texts.append("netboot.json: the verifier is unavailable")
    modes.append(GhMode.SLOW)
    texts.append("netboot.json: the verifier ran out of time")
    for i in range(len(modes)):
        var again = Release().run("gh-unavailable", _both(), modes[i])
        assert_equal(again.refused(), texts[i])


def _gone(url: String) raises -> Release:
    var release = Release()
    release.override(url, Serve.of_status(404))
    return release^


def test_a_missing_file_is_refused_by_name() raises:
    """Proves a missing file is refused by name: `netboot.json`, a deb, a bundle and an ISO the server does not have (404); a
    kernel whose path is not in the ISO; a shim whose path is not in its deb; a GRUB whose deb is not in the ISO's pool.
    Catches a fetch that seals a boot set with a file missing, which `serve` would then fail to serve to a machine
    mid-boot."""
    var urls = List[String]()
    urls.append(String(RELEASE) + "/netboot.json")
    urls.append(String(RELEASE) + "/netboot.json.sigstore.json")
    urls.append(deb_url(X86))
    urls.append(iso_url(ARM))
    for url in urls:
        var run = _gone(url).run("missing-download", _both(), GhMode.CHECKS)
        assert_equal(run.refused(), url + ": the server answered with status 404")

    var kernel = Release()
    kernel.set_member(_x86("kernel", "iso_path"), _text("casper/hwe-vmlinuz"))
    assert_equal(
        kernel.run("missing-kernel", _only(X86), GhMode.CHECKS).refused(),
        "linux-x86_64 kernel vmlinuz-linux-x86_64: casper/hwe-vmlinuz is not in ubuntu-26.04.1-live-server-amd64.iso",
    )

    var shim = Release()
    shim.set_member(
        path_of("platforms", "linux-arm64", "shim", "deb_path"), _text("usr/lib/shim/shimaa64.efi.signed.previous")
    )
    assert_equal(
        shim.run("missing-shim", _only(ARM), GhMode.CHECKS).refused(),
        "linux-arm64 shim hostkeeper/shimaa64.efi: usr/lib/shim/shimaa64.efi.signed.previous is not in "
        + shim_deb_path(ARM),
    )

    var grub = Release()
    grub.set_member(path_of("platforms", "linux-arm64", "grub", "iso_path"), _text("pool/main/g/none.deb"))
    assert_equal(
        grub.run("missing-grub-deb", _only(ARM), GhMode.CHECKS).refused(),
        "linux-arm64 grub hostkeeper/grubaa64.efi: pool/main/g/none.deb is not in ubuntu-26.04.1-live-server-arm64.iso",
    )


def _mismatch(part: String, key: String, var value: JsonValue, text: String) raises:
    var release = Release()
    release.set_member(_x86(part, key), value^)
    var run = release.run("mismatch", _only(X86), GhMode.CHECKS)
    assert_equal(run.refused(), text)


def test_a_size_or_digest_mismatch_is_refused_by_name() raises:
    """Proves a size mismatch and a digest mismatch are refused, naming the file and both values: an ISO longer than its pin
    (the download stops one byte past it), one shorter, one of the pinned size and another digest; a kernel, a shim and a GRUB
    likewise once taken out. Catches a tampered or stale boot file sealed as the release's."""
    var files = PlatformFiles(X86)
    var iso_bytes = UInt64(len(files.iso))
    var iso = "linux-x86_64 iso ubuntu-26.04.1-live-server-amd64.iso"
    var kernel_sha = sha256_hex(files.kernel)
    _mismatch(
        "iso",
        "bytes",
        JsonValue.from_u64(iso_bytes - 1),
        iso + ": more than " + String(iso_bytes - 1) + " bytes, but netboot.json pins " + String(iso_bytes - 1) + " bytes",
    )
    _mismatch(
        "iso",
        "bytes",
        JsonValue.from_u64(iso_bytes + 1),
        iso + ": " + String(iso_bytes) + " bytes, but netboot.json pins " + String(iso_bytes + 1) + " bytes",
    )
    _mismatch(
        "iso",
        "sha256",
        _text(String("0") * 64),
        iso + ": SHA-256 " + sha256_hex(files.iso) + ", but netboot.json pins " + String("0") * 64,
    )
    _mismatch(
        "kernel",
        "sha256",
        _text(String("a") * 64),
        "linux-x86_64 kernel vmlinuz-linux-x86_64: SHA-256 "
        + kernel_sha
        + ", but netboot.json pins "
        + String("a") * 64,
    )
    _mismatch(
        "kernel",
        "bytes",
        JsonValue.from_u64(3),
        "linux-x86_64 kernel vmlinuz-linux-x86_64: more than 3 bytes, but netboot.json pins 3 bytes",
    )
    _mismatch(
        "shim",
        "bytes",
        JsonValue.from_u64(UInt64(len(files.shim) + 5)),
        "linux-x86_64 shim hostkeeper/shimx64.efi: "
        + String(len(files.shim))
        + " bytes, but netboot.json pins "
        + String(len(files.shim) + 5)
        + " bytes",
    )
    _mismatch(
        "grub",
        "bytes",
        JsonValue.from_u64(2),
        "linux-x86_64 grub hostkeeper/grubx64.efi: more than 2 bytes, but netboot.json pins 2 bytes",
    )


def test_a_file_that_cannot_be_taken_out_is_refused_by_name() raises:
    """Proves an ISO that is not an image, a path that names a directory of the ISO, a pool deb that is not a deb and a shim
    that is a link in its deb are each refused by name. Catches a wrong pin that would make the fetch seal a directory
    listing, garbage or a link target as a boot file."""
    var image = Release()
    var junk = List[UInt8]()
    for _ in range(200):
        junk.extend(bytes_of("not an image"))
    image.files[image.files_of(X86)].iso = junk^
    image.netboot = image.make_netboot()
    assert_equal(
        image.run("not-an-iso", _only(X86), GhMode.CHECKS).refused(),
        "linux-x86_64 iso ubuntu-26.04.1-live-server-amd64.iso: ubuntu-26.04.1-live-server-amd64.iso cannot be read: a read"
        " runs past the end of the image",
    )

    var directory = Release()
    directory.set_member(_x86("initrd", "iso_path"), _text("casper"))
    assert_equal(
        directory.run("a-directory", _only(X86), GhMode.CHECKS).refused(),
        "linux-x86_64 initrd initrd-linux-x86_64: casper in ubuntu-26.04.1-live-server-amd64.iso is not a regular file",
    )

    var not_a_deb = Release()
    not_a_deb.set_member(_x86("grub", "iso_path"), _text("md5sum.txt"))
    assert_equal(
        not_a_deb.run("not-a-deb", _only(X86), GhMode.CHECKS).refused(),
        "linux-x86_64 grub hostkeeper/grubx64.efi: md5sum.txt cannot be read: not an ar archive",
    )

    var link = Release()
    var entries = List[Entry]()
    entries.append(Entry(shim_path(X86), List[UInt8](), SYMLINK))
    link.files[link.files_of(X86)].shim_deb = deb("data.tar.xz", entries)
    link.rebuild(X86)
    assert_equal(
        link.run("a-link", _only(X86), GhMode.CHECKS).refused(),
        "linux-x86_64 shim hostkeeper/shimx64.efi: "
        + shim_path(X86)
        + " in "
        + shim_deb_path(X86)
        + " is not a regular file",
    )


def test_a_netboot_json_of_another_form_is_refused() raises:
    """Proves a `netboot.json` the reader refuses, once attested, is refused naming its problem; so is one with no boot set for
    a platform asked for. No deb is downloaded. Catches a fetch that guesses at an asset of another form."""
    var form = Release()
    form.set_member(path_of("version"), _text("1.2"))
    var run = form.run("netboot-form", _both(), GhMode.CHECKS)
    assert_equal(run.refused(), 'netboot.json: version "1.2" is not X.Y.Z')
    assert_equal(len(run.asked), 2)

    var no_set = Release()
    no_set.drop_platform("linux-arm64")
    assert_equal(
        no_set.run("netboot-no-set", _both(), GhMode.CHECKS).refused(),
        "netboot.json: has no boot set for linux-arm64",
    )


def _with(url: String, var serve: Serve) raises -> Release:
    var release = Release()
    release.override(url, serve^)
    return release^


def test_an_asset_over_its_bound_or_cut_short_is_refused() raises:
    """Proves `netboot.json`, a bundle and a deb over their bounds are refused naming the URL and the bound; a body cut off
    mid-way and no connection are refused naming the URL. Catches an unbounded download of an asset that has no pin."""
    var spaces = List[UInt8](length=(1 << 20) + 1, fill=UInt8(ord(" ")))
    var netboot = String(RELEASE) + "/netboot.json"
    var bundle = String(RELEASE) + "/netboot.json.sigstore.json"
    var run = _with(netboot, Serve.body(spaces.copy())).run("bounds", _both(), GhMode.CHECKS)
    assert_equal(run.refused(), netboot + ": more than 1048576 bytes")
    run = _with(bundle, Serve.body(spaces.copy())).run("bounds", _both(), GhMode.CHECKS)
    assert_equal(run.refused(), bundle + ": more than 1048576 bytes")
    run = _with(deb_url(ARM), Serve.body(List[UInt8](length=Int(MAX_DEB_BYTES) + 1, fill=UInt8(0)))).run(
        "bounds", _both(), GhMode.CHECKS
    )
    assert_equal(run.refused(), deb_url(ARM) + ": more than " + String(MAX_DEB_BYTES) + " bytes")
    run = _with(deb_url(ARM), Serve.broken(bytes_of("part"))).run("bounds", _both(), GhMode.CHECKS)
    assert_equal(run.refused(), deb_url(ARM) + ": reading the body failed: connection reset")
    run = _with(iso_url(X86), Serve.fail(NetError.connect())).run("bounds", _both(), GhMode.CHECKS)
    assert_equal(run.refused(), iso_url(X86) + ": could not connect, or the request was not answered")


def test_the_directory_must_be_new() raises:
    """Proves a directory that already exists is refused and left as it was; a directory whose parent is missing is refused
    naming it; nothing is downloaded either way. Catches a fetch that writes into, or removes, a directory it did not make."""
    var base = scratch("exists")
    var dir = join(base, "boot")
    mkdir(dir)
    write_bytes(join(dir, "kept"), bytes_of("the operator's"))
    var transport = Release().routes()
    var clock = FakeClock()
    var checker = verifier(FakeGh(GhMode(GhMode.CHECKS), FakeClock()), dir)
    var refused = Optional[FetchError]()
    try:
        _ = fetch(transport, checker, clock, request(dir, _both()))
    except e:
        refused = Optional[FetchError](e^)
    assert_true(Bool(refused))
    assert_equal(String(refused.value()), dir + " already exists: fetch writes a new directory")
    assert_true(read_file(join(dir, "kept")) == bytes_of("the operator's"))

    var orphan = join(join(base, "no-parent"), "boot")
    var second = Optional[FetchError]()
    try:
        _ = fetch(transport, checker, clock, request(orphan, _both()))
    except e:
        second = Optional[FetchError](e^)
    assert_true(Bool(second))
    assert_equal(second.value().kind, FetchError.IO)
    assert_equal(second.value().path, orphan)
    assert_equal(second.value().io.kind, IoError.NOT_FOUND)
    assert_equal(len(transport.asked()), 0)


def test_a_directory_that_cannot_be_removed_is_named() raises:
    """Proves a refusal after which the directory cannot be removed says both. Catches a refused fetch that leaves files
    behind and says nothing of them."""
    var base = scratch("unremovable")
    var missing = join(base, "never-made")
    var refusal = discard(missing, FetchError.from_netboot(NetbootInvalid("broken")))
    var text = String(refusal)
    assert_true(
        text.startswith("netboot.json: broken; and " + missing + " could not be removed: "),
        text,
    )
    assert_equal(refusal.kind, FetchError.NOT_REMOVED)


def test_every_failure_maps_to_the_refusal_that_names_it() raises:
    """Proves each way a download or a copy out of a deb or the ISO can fail maps to the refusal that names it: a write that
    fails is the file's I/O error, a read that fails is the URL's or the container's, and a deb that is too large or
    unreadable names the deb. Catches a full disk reported as a bad release, and the reverse."""
    var path = "/the-dir/x"
    var refusal = download_failure(
        "https://u.example", path, DownloadError.from_body(CopyError.from_write(IoError.os(28)))
    )
    assert_equal(refusal.kind, FetchError.IO)
    assert_equal(refusal.path, path)
    refusal = download_failure("https://u.example", path, DownloadError.from_body(CopyError.too_large(7)))
    assert_equal(String(refusal), "https://u.example: more than 7 bytes")

    var id = FileId(X86, Part(Part.SHIM), "hostkeeper/shimx64.efi")
    var file = InDeb("pool/s.deb", "usr/s", Pin("hostkeeper/shimx64.efi", 9, String("0") * 64))
    refusal = deb_failure(id, file, path, DebError.from_copy(CopyError.from_write(IoError.os(28))))
    assert_equal(refusal.kind, FetchError.IO)
    assert_equal(refusal.path, path)
    refusal = deb_failure(id, file, path, DebError.from_copy(CopyError.from_read(IoError.other("bad xz"))))
    assert_equal(String(refusal), "linux-x86_64 shim hostkeeper/shimx64.efi: pool/s.deb cannot be read: bad xz")
    refusal = iso_failure(id, "pool/s.deb", "u.iso", IsoError.from_io(IoError.other("eio")))
    assert_equal(String(refusal), "linux-x86_64 shim hostkeeper/shimx64.efi: u.iso cannot be read: eio")
    assert_equal(String(Part(Part.DEB)), "deb")


def test_each_platform_takes_its_own_loaders() raises:
    """Proves the shim and GRUB are each taken out of the right deb even when the two debs hold files of the same name; the
    deb paths and pool paths of both platforms differ only by architecture. Catches an arm64 machine sealed with the x86-64
    shim."""
    var run = Release().run("loaders", _both(), GhMode.CHECKS)
    _ = run.sealed()
    for platform in _both():
        var efi = platform.efi_arch()
        assert_equal(
            _text_of(join(run.dir, "hostkeeper/shim" + efi + ".efi")), "the shim of " + String(platform) + "\n"
        )
        assert_equal(
            _text_of(join(run.dir, "hostkeeper/grub" + efi + ".efi")),
            "the network GRUB of " + String(platform) + "\n",
        )
        assert_true(platform.deb_arch() in grub_deb_path(platform))
        assert_true(efi in grub_path(platform))


def test_a_failed_copy_maps_to_the_refusal_that_names_it() raises:
    """Proves a copy out of the ISO or a deb that fails maps to the refusal naming it: a file past its pin is a size mismatch,
    a read that fails names the container, a write that fails is the file's I/O error, and a deb that is not of its form names
    the deb. Catches a full disk while a kernel is copied out reported as a bad ISO."""
    var id = FileId(ARM, Part(Part.KERNEL), "vmlinuz-linux-arm64")
    var pin = Pin(id.name, 5, String("0") * 64)
    var path = "/the-dir/vmlinuz-linux-arm64"
    var iso = "u.iso"
    assert_equal(
        String(copy_failure(id, pin, iso, path, CopyError.too_large(5))),
        "linux-arm64 kernel vmlinuz-linux-arm64: more than 5 bytes, but netboot.json pins 5 bytes",
    )
    assert_equal(
        String(copy_failure(id, pin, iso, path, CopyError.from_read(IoError.other("eio")))),
        "linux-arm64 kernel vmlinuz-linux-arm64: u.iso cannot be read: eio",
    )
    var full = copy_failure(id, pin, iso, path, CopyError.from_write(IoError.os(28)))
    assert_equal(String(full), "/the-dir/vmlinuz-linux-arm64: " + String(IoError.os(28)))
    var file = InDeb("pool/s.deb", "usr/s", pin.copy())
    assert_equal(
        String(deb_failure(id, file, path, DebError.malformed("not an ar archive"))),
        "linux-arm64 kernel vmlinuz-linux-arm64: pool/s.deb cannot be read: not an ar archive",
    )


def test_a_file_name_taken_twice_is_refused() raises:
    """Proves two boot sets that name one ISO file are refused when the second is made: a file is never written twice or
    replaced. Catches a fetch that overwrites one platform's ISO with the other's after checking it."""
    var release = Release()
    release.set_member(path_of("platforms", "linux-arm64", "iso", "name"), _text(iso_name(X86)))
    var run = release.run("one-name", _both(), GhMode.CHECKS)
    var refused = run.refused()
    var path = join(run.dir, iso_name(X86))
    assert_equal(refused, path + ": File exists (os error 17)")


def test_every_refusal_and_part_has_its_text() raises:
    """Proves each refusal of a fetch, each part of a boot set and each count of bytes writes the text the operator reads, and
    an asset below a release written with a trailing slash is asked for once. Catches a refusal that names the wrong value."""
    var id = FileId(X86, Part(Part.ISO), "u.iso")
    assert_equal(String(id), "linux-x86_64 iso u.iso")
    assert_equal(String(Part(Part.SHIM)), "shim")
    assert_equal(String(Part(Part.GRUB)), "grub")
    assert_equal(String(Part(Part.KERNEL)), "kernel")
    assert_equal(String(Part(Part.INITRD)), "initrd")
    assert_equal(String(Taken.exactly(3)), "3 bytes")
    assert_equal(String(Taken.more(3)), "more than 3 bytes")
    assert_true(Taken.exactly(3) == Taken.exactly(3))
    assert_true(Taken.exactly(3) != Taken.more(3))
    assert_true(id == id.copy())
    assert_true(Part(Part.ISO) != Part(Part.DEB))
    assert_equal(String(FetchError.dir_exists("/d")), "/d already exists: fetch writes a new directory")
    assert_equal(String(FetchError.at_path("/d/f", IoError.os(2))), "/d/f: " + String(IoError.os(2)))
    assert_equal(String(FetchError.download_failed("u", "why")), "u: why")
    assert_equal(String(FetchError.too_large("u", 9)), "u: more than 9 bytes")
    assert_equal(
        String(FetchError.attestation("a.deb", AttestError.not_listed(String("a") * 64))),
        "a.deb: not attested: its bundle does not list its SHA-256 " + String("a") * 64,
    )
    assert_equal(String(FetchError.from_netboot(NetbootInvalid("broken"))), "netboot.json: broken")
    assert_equal(
        String(FetchError.size(id, 5, Taken.exactly(4))), "linux-x86_64 iso u.iso: 4 bytes, but netboot.json pins 5 bytes"
    )
    assert_equal(
        String(FetchError.digest(id, "e", "g")), "linux-x86_64 iso u.iso: SHA-256 g, but netboot.json pins e"
    )
    assert_equal(String(FetchError.missing(id, "p", "i")), "linux-x86_64 iso u.iso: p is not in i")
    assert_equal(String(FetchError.not_a_file(id, "p", "i")), "linux-x86_64 iso u.iso: p in i is not a regular file")
    assert_equal(String(FetchError.unreadable(id, "i", "w")), "linux-x86_64 iso u.iso: i cannot be read: w")
    assert_equal(asset_url("https://r.example/v1//", "a.deb"), "https://r.example/v1/a.deb")
    assert_equal(asset_url("https://r.example/v1", "a.deb"), "https://r.example/v1/a.deb")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
