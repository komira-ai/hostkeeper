# =============================================================================
# testing_release.mojo -- a whole release of both platforms, made in memory: for each, an ISO holding the kernel, the initrd and
# the two pool debs (the shim's with an xz `data.tar`, GRUB's with zstd, as Ubuntu 26.04's are), the hostkeeper deb, and
# `netboot.json` pinning it all, each asset with its bundle by the trusted signer. A test changes what it needs (`Release`'s
# fields, then `Release.routes`) and runs the fetch on it (`Release.run(...)`). The port of
# crates/hostkeeper-pxe/src/testing/release.rs.
#
# Deviations from the Rust: `netboot` is a komira `JsonValue` edited by `set_member`/`drop_platform`/`set_version` (the Rust
# edits a `serde_json::Value` by indexing); the files are a list in the order of `BootPlatform`; a `Run` keeps the transport
# and the fake `gh` it ran with, to answer `asked()` and `gh_runs()`.
# =============================================================================

from json import JsonValue

from hostkeeper_steps._sys import lstat
from hostkeeper_steps._sys import join
from hostkeeper_steps.fakes import FakeClock

from hostkeeper_pxe._json_edit import index_of, new_object, put, remove, replace
from hostkeeper_pxe.fetch import GH_HOME, VERIFY_DIR, FetchError, Request, fetch
from hostkeeper_pxe.platform import BootPlatform
from hostkeeper_pxe.seal import Seal
from hostkeeper_pxe.testing import FakeTransport, Serve, bytes_of, scratch, sha256_hex, timeouts
from hostkeeper_pxe.testing_bundle import FakeGh, GhMode, Signer, bundle, signers, verifier
from hostkeeper_pxe.testing_deb import FILE, Entry, deb, entry
from hostkeeper_pxe.testing_iso import Image

comptime RELEASE = "https://releases.example/v1.2.3"
"""The release's directory of assets."""
comptime VERSION = "1.2.3"
"""The release's version."""
comptime MAX_DEB_BYTES: UInt64 = 1 << 20
"""The most bytes of a deb the tests allow."""


def shim_deb_path(platform: BootPlatform) -> String:
    """The path of a platform's shim deb in its ISO."""
    return "pool/main/s/shim-signed/shim-signed_1.59+15.8-0ubuntu2_" + platform.deb_arch() + ".deb"


def grub_deb_path(platform: BootPlatform) -> String:
    """The path of a platform's GRUB deb in its ISO."""
    var arch = platform.deb_arch()
    return "pool/main/g/grub2-signed/grub-efi-" + arch + "-signed_1.215+2.14-2ubuntu1_" + arch + ".deb"


def shim_path(platform: BootPlatform) -> String:
    """The path of a platform's shim in its deb."""
    return "usr/lib/shim/shim" + platform.efi_arch() + ".efi.signed.latest"


def grub_path(platform: BootPlatform) -> String:
    """The path of a platform's GRUB in its deb."""
    var grub_arch = "arm64" if platform == BootPlatform.LINUX_ARM64 else "x86_64"
    return "usr/lib/grub/" + grub_arch + "-efi-signed/grubnet" + platform.efi_arch() + ".efi.signed"


def iso_name(platform: BootPlatform) -> String:
    """The ISO's name."""
    return "ubuntu-26.04.1-live-server-" + platform.deb_arch() + ".iso"


def iso_url(platform: BootPlatform) -> String:
    """The ISO's URL."""
    return "https://isos.example/26.04/" + iso_name(platform)


def deb_asset(platform: BootPlatform) -> String:
    """The hostkeeper deb's asset name."""
    return "hostkeeper_" + String(VERSION) + "_" + platform.deb_arch() + ".deb"


def deb_url(platform: BootPlatform) -> String:
    """The hostkeeper deb's URL."""
    return String(RELEASE) + "/" + deb_asset(platform)


struct PlatformFiles(Copyable, Movable):
    """The files of one platform."""

    var platform: BootPlatform
    var kernel: List[UInt8]
    var initrd: List[UInt8]
    var shim: List[UInt8]
    var grub: List[UInt8]
    var shim_deb: List[UInt8]
    var grub_deb: List[UInt8]
    var iso: List[UInt8]
    var hostkeeper_deb: List[UInt8]

    def __init__(out self, platform: BootPlatform) raises:
        """The files of `platform`, with the ISO built of the others."""
        var p = platform.as_str()
        self.platform = platform
        self.shim = bytes_of("the shim of " + p + "\n")
        self.grub = bytes_of("the network GRUB of " + p + "\n")
        var shim_entries = List[Entry]()
        shim_entries.append(entry("usr/lib/shim/shim.efi.dualsigned", "another shim"))
        shim_entries.append(Entry(shim_path(platform), self.shim.copy(), FILE))
        self.shim_deb = deb("data.tar.xz", shim_entries)
        var grub_entries = List[Entry]()
        grub_entries.append(Entry(grub_path(platform), self.grub.copy(), FILE))
        self.grub_deb = deb("data.tar.zst", grub_entries)
        self.kernel = bytes_of("the kernel of " + p + "\n")
        self.initrd = bytes_of("the initrd of " + p + ", somewhat longer\n")
        self.hostkeeper_deb = bytes_of("the hostkeeper deb of " + p + "\n")
        self.iso = List[UInt8]()
        self.iso = self.image().build()

    def image(self) -> Image:
        """The image of the ISO."""
        var image = Image()
        image.add("casper/vmlinuz", self.kernel.copy())
        image.add("casper/initrd", self.initrd.copy())
        image.add("md5sum.txt", bytes_of("sums"))
        image.add(shim_deb_path(self.platform), self.shim_deb.copy())
        image.add(grub_deb_path(self.platform), self.grub_deb.copy())
        return image^


def _text(value: String) -> JsonValue:
    return JsonValue.from_string(value.copy())


def _pin(name: String, bytes: List[UInt8]) -> JsonValue:
    var pin = new_object()
    put(pin, "bytes", JsonValue.from_u64(UInt64(len(bytes))))
    put(pin, "name", _text(name))
    put(pin, "sha256", _text(sha256_hex(bytes)))
    return pin^


def _set_at(mut node: JsonValue, path: List[String], depth: Int, var value: JsonValue):
    """Sets the member at `path` below `node`."""
    if depth == len(path) - 1:
        replace(node, path[depth], value^)
        return
    var at = index_of(node, path[depth])
    if at >= 0:
        _set_at(node.children[at], path, depth + 1, value^)


def _remove_at(mut node: JsonValue, path: List[String], depth: Int):
    """Removes the member at `path` below `node`."""
    if depth == len(path) - 1:
        _ = remove(node, path[depth])
        return
    var at = index_of(node, path[depth])
    if at >= 0:
        _remove_at(node.children[at], path, depth + 1)


def path_of(*steps: String) -> List[String]:
    """The steps of a path into `netboot.json`."""
    var out = List[String]()
    for step in steps:
        out.append(step.copy())
    return out^


def request(dir: String, platforms: List[BootPlatform]) -> Request:
    """The request of a fetch of `platforms` into `dir`."""
    return Request(String(RELEASE), dir, platforms.copy(), signers(), 60, MAX_DEB_BYTES, timeouts())


struct Run(Movable):
    """What a run did."""

    var seal: Optional[Seal]
    var refusal: Optional[FetchError]
    var asked: List[String]
    """The URLs asked for, in order."""
    var gh_runs: Int
    var dir: String
    """The directory the fetch was asked to make."""

    def __init__(
        out self,
        var seal: Optional[Seal],
        var refusal: Optional[FetchError],
        var asked: List[String],
        gh_runs: Int,
        dir: String,
    ):
        self.seal = seal^
        self.refusal = refusal^
        self.asked = asked^
        self.gh_runs = gh_runs
        self.dir = dir.copy()

    def sealed(self) raises -> Seal:
        """The seal; raises with the refusal when the fetch was refused."""
        if self.refusal:
            raise Error("refused: " + String(self.refusal.value()))
        return self.seal.value().copy()

    def refused(self) raises -> String:
        """The refusal's text, after checking that the directory is gone."""
        if not self.refusal:
            raise Error("not refused")
        if lstat(self.dir):
            raise Error("a refused fetch keeps nothing")
        return String(self.refusal.value())


struct Release(Movable):
    """A release, and what the tests change in it."""

    var files: List[PlatformFiles]
    """The files of each platform, in the order of `BootPlatform`."""
    var netboot: JsonValue
    """`netboot.json` as a value; `Release.make_netboot` fills it from the files."""
    var netboot_signer: Signer
    """Who signs `netboot.json`'s bundle."""
    var deb_signer: Signer
    """Who signs each deb's bundle."""
    var deb_subject: Optional[String]
    """The SHA-256 each deb's bundle lists, when not the deb's own."""
    var override_urls: List[String]
    var override_serves: List[Serve]
    """Routes that replace the release's own, applied last."""

    def __init__(out self) raises:
        self.files = List[PlatformFiles]()
        for platform in BootPlatform.all():
            self.files.append(PlatformFiles(platform))
        self.netboot = new_object()
        self.netboot_signer = Signer.trusted()
        self.deb_signer = Signer.trusted()
        self.deb_subject = None
        self.override_urls = List[String]()
        self.override_serves = List[Serve]()
        self.netboot = self.make_netboot()

    def files_of(self, platform: BootPlatform) -> Int:
        """The place of `platform`'s files."""
        for i in range(len(self.files)):
            if self.files[i].platform == platform:
                return i
        return 0

    def override(mut self, url: String, var serve: Serve):
        """Answers `url` with `serve` in place of the release's own answer."""
        self.override_urls.append(url.copy())
        self.override_serves.append(serve^)

    def rebuild(mut self, platform: BootPlatform) raises:
        """Builds `platform`'s ISO again from its files, and pins everything again."""
        var at = self.files_of(platform)
        self.files[at].iso = self.files[at].image().build()
        self.netboot = self.make_netboot()

    def make_netboot(self) -> JsonValue:
        """`netboot.json` of the files, as `cargo xtask release netboot` writes it."""
        var platforms = new_object()
        for i in range(len(self.files)):
            ref files = self.files[i]
            var platform = files.platform
            var p = platform.as_str()
            var efi = platform.efi_arch()
            var iso = _pin(iso_name(platform), files.iso)
            put(iso, "sums", _text("https://isos.example/26.04/SHA256SUMS"))
            put(iso, "url", _text(iso_url(platform)))
            var shim = _pin("hostkeeper/shim" + efi + ".efi", files.shim)
            put(shim, "deb_path", _text(shim_path(platform)))
            put(shim, "iso_path", _text(shim_deb_path(platform)))
            var grub = _pin("hostkeeper/grub" + efi + ".efi", files.grub)
            put(grub, "deb_path", _text(grub_path(platform)))
            put(grub, "iso_path", _text(grub_deb_path(platform)))
            var kernel = _pin("vmlinuz-" + p, files.kernel)
            put(kernel, "iso_path", _text("casper/vmlinuz"))
            var initrd = _pin("initrd-" + p, files.initrd)
            put(initrd, "iso_path", _text("casper/initrd"))
            var one = new_object()
            put(one, "grub", grub^)
            put(one, "initrd", initrd^)
            put(one, "iso", iso^)
            put(one, "kernel", kernel^)
            put(one, "shim", shim^)
            put(platforms, p, one^)
        var root = new_object()
        put(root, "platforms", platforms^)
        put(root, "ubuntu", _text("26.04.1"))
        put(root, "version", _text(VERSION))
        return root^

    def set_member(mut self, path: List[String], var value: JsonValue):
        """Sets the member of `netboot.json` at `path` (`platforms`, a platform, a part, a key)."""
        _set_at(self.netboot, path, 0, value^)

    def drop_member(mut self, path: List[String]):
        """Removes the member of `netboot.json` at `path`."""
        _remove_at(self.netboot, path, 0)

    def drop_platform(mut self, platform: String):
        """Removes the boot set of `platform` from `netboot.json`."""
        self.drop_member(path_of("platforms", platform))

    def netboot_text(self) -> List[UInt8]:
        """The text of `netboot.json`."""
        return bytes_of(self.netboot.serialize())

    def routes(self) -> FakeTransport:
        """The network that serves this release."""
        var netboot = self.netboot_text()
        var transport = FakeTransport()
        transport.route(String(RELEASE) + "/netboot.json", Serve.body(netboot.copy()))
        transport.route(
            String(RELEASE) + "/netboot.json.sigstore.json",
            Serve.body(bundle(self.netboot_signer, sha256_hex(netboot))),
        )
        for i in range(len(self.files)):
            ref files = self.files[i]
            var subject = sha256_hex(files.hostkeeper_deb)
            if self.deb_subject:
                subject = self.deb_subject.value().copy()
            transport.route(iso_url(files.platform), Serve.body(files.iso.copy()))
            transport.route(deb_url(files.platform), Serve.body(files.hostkeeper_deb.copy()))
            transport.route(
                deb_url(files.platform) + ".sigstore.json", Serve.body(bundle(self.deb_signer, subject))
            )
        for i in range(len(self.override_urls)):
            transport.route(self.override_urls[i], self.override_serves[i].copy())
        return transport^

    def run(self, name: String, platforms: List[BootPlatform], mode: Int) raises -> Run:
        """Runs a fetch of `platforms` of this release into a new directory of a new scratch directory, with the daemon's
        verifier over a fake `gh` behaving as `mode`."""
        var base = scratch(name)
        var dir = join(base, "boot")
        var transport = self.routes()
        var clock = FakeClock()
        var gh = FakeGh(GhMode(mode), clock)
        var runs = gh.copy()
        var checker = verifier(gh^, join(join(dir, VERIFY_DIR), GH_HOME))
        var seal = Optional[Seal]()
        var refusal = Optional[FetchError]()
        try:
            seal = Optional[Seal](fetch(transport, checker, clock, request(dir, platforms)))
        except e:
            refusal = Optional[FetchError](e^)
        return Run(seal^, refusal^, transport.asked(), runs.count(), dir)
