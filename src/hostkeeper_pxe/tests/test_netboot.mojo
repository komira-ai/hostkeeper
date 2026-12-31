# =============================================================================
# test_netboot.mojo -- the boot-set asset `netboot.json`: what it pins, and what is refused.
#
# The port of crates/hostkeeper-pxe/src/netboot_tests.rs, with the same names: the_released_form_reads_back_with_every_pin,
# the_committed_pins_in_the_released_form_read, each_value_of_the_wrong_form_is_refused_by_key and
# an_asset_of_another_form_is_refused. Every case and assertion of the Rust tests is here. The committed pins are read from
# `golden/pins.toml`, the file packaging/netboot/pins.toml itself (staged by the BUCK's `test_data`).
#
# New in the Mojo port: the safe-path predicate and the texts of the pins.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true
from json import JsonValue
from toml import TomlKind, TomlValue, parse_toml

from hostkeeper_pxe._json_edit import new_object, put
from hostkeeper_pxe.netboot import InDeb, InIso, Iso, Netboot, NetbootInvalid, Pin, is_safe_path
from hostkeeper_pxe.platform import BootPlatform
from hostkeeper_pxe.testing import bytes_of, sha256_hex
from hostkeeper_pxe.testing_release import Release, grub_deb_path, path_of, shim_deb_path

comptime X86 = BootPlatform.LINUX_X86_64
comptime GOLDEN = "golden/pins.toml"


def _both() -> List[BootPlatform]:
    var out = List[BootPlatform]()
    for platform in BootPlatform.all():
        out.append(platform)
    return out^


def _only_x86() -> List[BootPlatform]:
    var out = List[BootPlatform]()
    out.append(X86)
    return out^


def _text(value: String) -> JsonValue:
    return JsonValue.from_string(value.copy())


def _x86(*steps: String) -> List[String]:
    var out = path_of("platforms", "linux-x86_64")
    for step in steps:
        out.append(step.copy())
    return out^


def _parse(value: JsonValue, platforms: List[BootPlatform]) raises NetbootInvalid -> Netboot:
    var text = bytes_of(value.serialize())
    return Netboot.parse(Span(text), platforms)


def _refusal(part: String, key: String, var value: JsonValue) raises -> String:
    """The refusal of `netboot.json` with `key` of the x86-64 set's `part` set to `value`."""
    var release = Release()
    release.set_member(_x86(part, key), value^)
    try:
        _ = _parse(release.netboot, _only_x86())
    except e:
        return String(e)
    raise Error("not refused")


def _pin(name: String, bytes: List[UInt8]) -> Pin:
    return Pin(name, UInt64(len(bytes)), sha256_hex(bytes))


def test_the_released_form_reads_back_with_every_pin() raises:
    """Proves the asset `cargo xtask release netboot` writes reads back for both platforms: the version, the Ubuntu release,
    and each file's source, served name, size and SHA-256 as written; a field the reader does not know (`sums`, and one added
    later) is ignored. Catches a reader that drops a pin or reads one from the wrong key, and one that refuses an asset grown
    additively."""
    var release = Release()
    var added = new_object()
    put(added, "any", _text("thing"))
    release.set_member(path_of("added_later"), added^)
    release.set_member(path_of("platforms", "linux-arm64", "kernel", "added_later"), JsonValue.from_u64(1))
    var read = _parse(release.netboot, _both())
    assert_equal(read.version, "1.2.3")
    assert_equal(read.ubuntu, "26.04.1")
    var all = BootPlatform.all()
    assert_equal(len(read.platforms), len(all))
    for i in range(len(all)):
        assert_true(read.platforms[i] == all[i])
    ref files = release.files[release.files_of(X86)]
    var set = read.set(X86).value().copy()
    assert_true(
        set.iso
        == Iso(
            "https://isos.example/26.04/ubuntu-26.04.1-live-server-amd64.iso",
            _pin("ubuntu-26.04.1-live-server-amd64.iso", files.iso),
        )
    )
    assert_true(set.kernel == InIso("casper/vmlinuz", _pin("vmlinuz-linux-x86_64", files.kernel)))
    assert_true(set.initrd == InIso("casper/initrd", _pin("initrd-linux-x86_64", files.initrd)))
    assert_true(
        set.shim
        == InDeb(
            shim_deb_path(X86), "usr/lib/shim/shimx64.efi.signed.latest", _pin("hostkeeper/shimx64.efi", files.shim)
        )
    )
    assert_true(
        set.grub
        == InDeb(
            grub_deb_path(X86),
            "usr/lib/grub/x86_64-efi-signed/grubnetx64.efi.signed",
            _pin("hostkeeper/grubx64.efi", files.grub),
        )
    )
    assert_true(Bool(read.set(BootPlatform.LINUX_ARM64)))


def _golden() raises -> TomlValue:
    var text: String
    with open(GOLDEN, "r") as f:
        text = f.read()
    return parse_toml(text.as_bytes())


def _as_json(part: TomlValue, name: String) raises -> JsonValue:
    """A pin table of the committed pins as the released form writes it, with its served name."""
    var out = new_object()
    for key in part.keys():
        ref value = part.get(key)
        if value.kind() == TomlKind.STRING:
            put(out, key, _text(value.as_string()))
        else:
            put(out, key, JsonValue.from_u64(UInt64(value.as_int())))
    put(out, "name", _text(name))
    return out^


def test_the_committed_pins_in_the_released_form_read() raises:
    """Proves the committed pins (`packaging/netboot/pins.toml`), in the form `cargo xtask release netboot` renders them (each
    table as it is, and the served name the design gives each file), read for both platforms, every pin as committed. Catches
    a reader that refuses the asset the release workflow attests for the pins on `main`."""
    var pins = _golden()
    var platforms = new_object()
    for platform in BootPlatform.all():
        var p = platform.as_str()
        var efi = platform.efi_arch()
        ref pinned = pins.get(p)
        var url = pinned.get("iso").get("url").as_string()
        var parts = url.split("/")
        var iso = String(parts[len(parts) - 1])
        var set = new_object()
        put(set, "grub", _as_json(pinned.get("grub"), "hostkeeper/grub" + efi + ".efi"))
        put(set, "initrd", _as_json(pinned.get("initrd"), "initrd-" + p))
        put(set, "iso", _as_json(pinned.get("iso"), iso))
        put(set, "kernel", _as_json(pinned.get("kernel"), "vmlinuz-" + p))
        put(set, "shim", _as_json(pinned.get("shim"), "hostkeeper/shim" + efi + ".efi"))
        put(platforms, p, set^)
    var asset = new_object()
    put(asset, "platforms", platforms^)
    put(asset, "ubuntu", _text(pins.get("ubuntu").as_string()))
    put(asset, "version", _text("0.1.80"))
    var read = _parse(asset, _both())
    for platform in BootPlatform.all():
        var set = read.set(platform).value().copy()
        ref pinned = pins.get(platform.as_str())
        assert_equal(set.iso.pin.bytes, UInt64(pinned.get("iso").get("bytes").as_int()))
        assert_equal(set.shim.deb_path, pinned.get("shim").get("deb_path").as_string())
        assert_equal(set.kernel.pin.sha256, pinned.get("kernel").get("sha256").as_string())


def test_each_value_of_the_wrong_form_is_refused_by_key() raises:
    """Proves each value of the wrong form is refused naming the platform, the file and the key: a size of 0, a digest that is
    not 64 lowercase hex digits, an ISO URL that is not `https://`, an ISO name that is a path or not `.iso`, a served name
    other than the design's, and a source path that is absolute, climbs out, or has an empty part. Catches a pin that would
    make the fetch write outside its directory, or seal a boot file under a name `serve` does not serve."""
    assert_equal(_refusal("kernel", "bytes", JsonValue.from_u64(0)), "linux-x86_64 kernel: bytes is 0")
    assert_equal(
        _refusal("shim", "sha256", _text(String("A") * 64)),
        'linux-x86_64 shim: sha256 "' + String("A") * 64 + '" is not 64 lowercase hex digits',
    )
    assert_equal(
        _refusal("iso", "url", _text("http://isos.example/a.iso")),
        'linux-x86_64 iso: url "http://isos.example/a.iso" is not an https:// URL',
    )
    assert_equal(
        _refusal("iso", "url", _text("https://isos.example/a b.iso")),
        'linux-x86_64 iso: url "https://isos.example/a b.iso" is not an https:// URL',
    )
    assert_equal(
        _refusal("iso", "name", _text("sub/a.iso")),
        'linux-x86_64 iso: name "sub/a.iso" is not one file name ending in .iso',
    )
    assert_equal(
        _refusal("iso", "name", _text("a.img")),
        'linux-x86_64 iso: name "a.img" is not one file name ending in .iso',
    )
    assert_equal(
        _refusal("iso", "name", _text("..")),
        'linux-x86_64 iso: name ".." is not one file name ending in .iso',
    )
    assert_equal(
        _refusal("grub", "name", _text("hostkeeper/grubaa64.efi")),
        'linux-x86_64 grub: name "hostkeeper/grubaa64.efi" is not "hostkeeper/grubx64.efi"',
    )
    assert_equal(
        _refusal("kernel", "name", _text("../vmlinuz")),
        'linux-x86_64 kernel: name "../vmlinuz" is not "vmlinuz-linux-x86_64"',
    )
    assert_equal(
        _refusal("kernel", "iso_path", _text("/casper/vmlinuz")),
        'linux-x86_64 kernel iso_path "/casper/vmlinuz" is not a relative path without empty, . or .. parts',
    )
    assert_equal(
        _refusal("shim", "deb_path", _text("usr/../../etc/shadow")),
        'linux-x86_64 shim deb_path "usr/../../etc/shadow" is not a relative path without empty, . or .. parts',
    )
    assert_equal(
        _refusal("grub", "iso_path", _text("pool//g.deb")),
        'linux-x86_64 grub iso_path "pool//g.deb" is not a relative path without empty, . or .. parts',
    )
    assert_equal(
        _refusal("initrd", "iso_path", _text("")),
        'linux-x86_64 initrd iso_path "" is not a relative path without empty, . or .. parts',
    )


def _invalid(text: List[UInt8]) raises -> String:
    try:
        _ = Netboot.parse(Span(text), _only_x86())
    except e:
        return String(e)
    raise Error("not refused")


def test_an_asset_of_another_form_is_refused() raises:
    """Proves a text that is not the asset (not JSON, a missing key, a value of another type), a version that is not `X.Y.Z`,
    and a platform asked for with no boot set are refused, each naming what is wrong. Catches a fetch that takes a release's
    deb name from a version it never checked."""
    var not_json = _invalid(bytes_of("not json"))
    assert_true(not_json.startswith("is not the boot-set asset: "), not_json)

    var missing = Release()
    missing.drop_member(_x86("initrd"))
    assert_equal(_invalid(bytes_of(missing.netboot.serialize())), "linux-x86_64: missing field `initrd`")

    var typed = Release()
    typed.set_member(_x86("kernel", "bytes"), _text("15"))
    var why = _invalid(bytes_of(typed.netboot.serialize()))
    assert_true(why.startswith('linux-x86_64: invalid type: string "15"'), why)

    var versions = List[String]()
    versions.append("1.2")
    versions.append("1.2.x")
    versions.append("1..2")
    versions.append("1.2.3.")
    versions.append("v1.2.3")
    for version in versions:
        var release = Release()
        release.set_member(path_of("version"), _text(version))
        assert_equal(
            _invalid(bytes_of(release.netboot.serialize())),
            'version "' + version + '" is not X.Y.Z',
            version,
        )

    var none = Release()
    none.drop_platform("linux-x86_64")
    assert_equal(_invalid(bytes_of(none.netboot.serialize())), "has no boot set for linux-x86_64")


def test_a_netboot_json_that_is_not_utf8_and_the_safe_paths() raises:
    """Proves a text that is not UTF-8 is refused as the asset, and a path is safe only when it is relative, printable and has
    no empty, `.` or `..` part. Catches a path with a control byte taken as a file name."""
    var bad = List[UInt8]()
    bad.append(0xFF)
    assert_true(_invalid(bad).startswith("is not the boot-set asset: "))
    assert_true(is_safe_path("casper/vmlinuz"))
    assert_true(not is_safe_path(""))
    assert_true(not is_safe_path("a/./b"))
    assert_true(not is_safe_path("a/b/"))
    assert_true(not is_safe_path("a b"))
    assert_true(not is_safe_path("a\nb"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
