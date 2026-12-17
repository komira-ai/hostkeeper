# =============================================================================
# test_fixtures.mojo -- the fixtures of hostkeeper_testkit, held to what they claim.
# =============================================================================
#
# The testkit is what every test of hostkeeper_release builds its inputs from, so a fixture that is wrong makes a
# test pass or fail for the wrong reason. These tests hold the fixtures to values written out here: the real
# keyring's two fingerprints as gpg printed them, the packet frames of RFC 9580 section 4.2 at each length boundary,
# fingerprints computed with Python's hashlib from the exact bytes, and the field values crates/hostkeeper-release's
# tests/manifest/support.rs gives. Nothing here imports hostkeeper_release.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config import Platform
from hostkeeper_testkit import (
    LINUX,
    REAL_PRIMARY,
    REAL_SUBKEY,
    attested_artifact,
    bare_manifest,
    bounds,
    container,
    container_manifest,
    digest,
    entry,
    hook,
    key,
    list_of,
    location,
    manifest,
    named,
    named_list,
    native_hook,
    new_packet,
    old,
    pad_manifest_to,
    place,
    placed_manifest,
    platform_of,
    real_keyring,
    repository,
    repository_entry,
    subkey,
    targets,
    text,
    unhex,
    unlisted,
    upper,
    v4_body,
    v4_print,
    v6_body,
    v6_print,
    version,
    web,
    with_keys,
)
from hostkeeper_proto.release import Manifest, TargetList
from proto_codec import encode_proto


def _bytes(*values: Int) -> List[UInt8]:
    var out = List[UInt8]()
    for v in values:
        out.append(UInt8(v))
    return out^


def _filled(count: Int, value: Int) -> List[UInt8]:
    var out = List[UInt8]()
    for _ in range(count):
        out.append(UInt8(value))
    return out^


def _strings(*values: String) -> List[String]:
    var out = List[String]()
    for v in values:
        out.append(v)
    return out^


def _same(a: List[UInt8], b: List[UInt8]) -> Bool:
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i] != b[i]:
            return False
    return True


def _slice(a: List[UInt8], start: Int, end: Int) -> List[UInt8]:
    var out = List[UInt8]()
    for i in range(start, end):
        out.append(a[i])
    return out^


# --- the real keyring ------------------------------------------------------------------------------------------


def test_the_real_keyring_fingerprints_are_the_ones_gpg_printed() raises:
    # Walks the real keyring's packets here (old and new formats), takes the primary key packet (tag 6) and the
    # subkey packet (tag 14), and hashes each body the way RFC 9580 5.5.4 says; the results are REAL_PRIMARY and
    # REAL_SUBKEY, as gpg --with-colons printed them. Catches a keyring or a constant that was mistyped, and a
    # v4_print that hashes the wrong bytes.
    assert_equal(REAL_PRIMARY, "A6F3B9868560597857453C993544451951CD76B5")
    assert_equal(REAL_SUBKEY, "DB6C3E808B8066B8721E8C6263D5F4D2CC60B367")
    var ring = real_keyring()
    var tags = List[Int]()
    var bodies = List[List[UInt8]]()
    var at = 0
    while at < len(ring):
        var first = Int(ring[at])
        assert_true(first & 0x80 != 0)
        var tag: Int
        var length: Int
        var header: Int
        if first & 0x40 != 0:
            tag = first & 0x3F
            var b1 = Int(ring[at + 1])
            if b1 < 192:
                length = b1
                header = 2
            elif b1 < 224:
                length = ((b1 - 192) << 8) + Int(ring[at + 2]) + 192
                header = 3
            else:
                assert_equal(b1, 255)
                length = (
                    (Int(ring[at + 2]) << 24)
                    | (Int(ring[at + 3]) << 16)
                    | (Int(ring[at + 4]) << 8)
                    | Int(ring[at + 5])
                )
                header = 6
        else:
            tag = (first >> 2) & 15
            var kind = first & 3
            assert_true(kind < 3)
            var width = 1 if kind == 0 else (2 if kind == 1 else 4)
            length = 0
            for i in range(width):
                length = (length << 8) | Int(ring[at + 1 + i])
            header = 1 + width
        tags.append(tag)
        bodies.append(_slice(ring, at + header, at + header + length))
        at += header + length
    assert_equal(at, len(ring))
    assert_equal(len(tags), 5)
    assert_equal(tags[0], 6)
    assert_equal(tags[1], 13)
    assert_equal(tags[2], 2)
    assert_equal(tags[3], 14)
    assert_equal(tags[4], 2)
    assert_equal(len(bodies[0]), 51)
    assert_equal(len(bodies[3]), 56)
    assert_equal(v4_print(bodies[0]), REAL_PRIMARY)
    assert_equal(v4_print(bodies[3]), REAL_SUBKEY)


def test_the_real_keyring_starts_with_its_primary_key_packet() raises:
    # The keyring is the 816 hex digits of tests/registry/real.rs: 408 bytes, the first an old format packet of tag
    # 6 with a one byte length (0x98 0x33). Catches a keyring cut short or re-flowed wrongly.
    var ring = real_keyring()
    assert_equal(len(ring), 408)
    assert_equal(Int(ring[0]), 0x98)
    assert_equal(Int(ring[1]), 0x33)
    assert_equal(Int(ring[len(ring) - 1]), 0x05)


# --- hex helpers -----------------------------------------------------------------------------------------------


def test_unhex_and_upper_are_inverse_for_both_cases() raises:
    # unhex reads lower and upper case digits and upper writes upper case with two digits per byte. Catches a
    # dropped leading zero (0x0A written as A) and a case handled only one way.
    var read = unhex("00ff0Aa5")
    assert_true(_same(read, _bytes(0, 255, 10, 165)))
    assert_equal(upper(read), "00FF0AA5")
    assert_equal(upper(List[UInt8]()), "")
    assert_equal(len(unhex("")), 0)


def test_unhex_refuses_an_odd_length_and_a_non_hex_digit() raises:
    # Catches fixtures that silently drop a trailing digit or read a stray character as zero.
    var odd = String()
    try:
        _ = unhex("abc")
    except e:
        odd = String(e)
    assert_equal(odd, "hex of an odd length")
    var bad = String()
    try:
        _ = unhex("zz")
    except e:
        bad = String(e)
    assert_equal(bad, "not a hex digit: 122")


# --- bodies and fingerprints -----------------------------------------------------------------------------------


def test_v4_and_v6_bodies_are_the_header_then_the_seed() raises:
    # A v4 body is 4, creation time 0 0 0 1, algorithm 22, then pad seed bytes; a v6 body is 6, 0 0 0 1, 27, then
    # the pad. Catches a wrong version or algorithm byte, and a pad of the wrong length.
    assert_true(_same(v4_body(UInt8(7), 3), _bytes(4, 0, 0, 0, 1, 22, 7, 7, 7)))
    assert_true(_same(v6_body(UInt8(9), 0), _bytes(6, 0, 0, 0, 1, 27)))
    assert_equal(len(v4_body(UInt8(1), 300)), 306)
    assert_equal(len(v6_body(UInt8(1), 300)), 306)


def test_v4_print_is_sha1_over_0x99_length_and_body() raises:
    # The literals are hashlib.sha1(b"\x99" + len.to_bytes(2, "big") + body) in upper case, for a bare header, a ten
    # byte pad and a 300 byte pad (a length over 255 in the two length bytes). Catches a wrong tag byte, a
    # little-endian length and a one byte length.
    assert_equal(v4_print(v4_body(UInt8(0), 0)), "0A1DE254F60C32FFD6B8757E575F64033FB2DFD3")
    assert_equal(v4_print(v4_body(UInt8(7), 10)), "5B88AA004749BF536EBBC03A22A77339C7F13933")
    assert_equal(v4_print(v4_body(UInt8(0xAB), 300)), "E515330551A6DE16462DD2F314517A4DC7FCD689")


def test_v4_print_refuses_a_body_longer_than_two_length_bytes() raises:
    # A v4 length is two bytes; a longer body must not be hashed with a truncated length.
    var said = String()
    try:
        _ = v4_print(v4_body(UInt8(1), 70000))
    except e:
        said = String(e)
    assert_equal(said, "a version 4 body is at most 65535 bytes")


def test_v6_print_is_sha256_over_0x9b_length_and_body() raises:
    # The literals are hashlib.sha256(b"\x9b" + len.to_bytes(4, "big") + body) in upper case, for a bare header, a
    # ten byte pad and a 300 byte pad. Catches a wrong tag byte, a two byte length and a SHA-1 in place of SHA-256.
    assert_equal(
        v6_print(v6_body(UInt8(0), 0)),
        "B7A0E3C915CAD89901D1A4E989C07448A352CA32374769565B4D2D2929784DF3",
    )
    assert_equal(
        v6_print(v6_body(UInt8(9), 10)),
        "C598BEA0241A5D42D6617A472DD4C5DD7BA7CC03083D7A6B5EF63B46D8305D15",
    )
    assert_equal(
        v6_print(v6_body(UInt8(0xCD), 300)),
        "C20BADEBA519F454190F69AE1D892FC013D550EB8B53F92048DC939B57B6E499",
    )


# --- packet frames ---------------------------------------------------------------------------------------------


def _check_new(length: Int, header: List[UInt8]) raises:
    var body = _filled(length, 0x5A)
    var framed = new_packet(UInt8(6), body)
    assert_equal(len(framed), len(header) + length)
    assert_true(_same(_slice(framed, 0, len(header)), header))
    assert_true(_same(_slice(framed, len(header), len(framed)), body))


def test_new_packets_use_the_shortest_length_form() raises:
    # RFC 9580 4.2.1: under 192 one byte; 192 to 8383 two bytes (192 + (m >> 8), m & 255 for m = n - 192); 8384 and
    # over five bytes (255 then four bytes). Checks the tag byte 0xC0|6 and each side of both boundaries. Catches an
    # off-by-one at 191/192 or 8383/8384 and a wrong 192 bias.
    _check_new(0, _bytes(0xC6, 0))
    _check_new(1, _bytes(0xC6, 1))
    _check_new(191, _bytes(0xC6, 191))
    _check_new(192, _bytes(0xC6, 192, 0))
    _check_new(193, _bytes(0xC6, 192, 1))
    _check_new(448, _bytes(0xC6, 193, 0))
    _check_new(8383, _bytes(0xC6, 223, 255))
    _check_new(8384, _bytes(0xC6, 255, 0, 0, 0x20, 0xC0))
    _check_new(70000, _bytes(0xC6, 255, 0, 1, 0x11, 0x70))


def test_key_and_subkey_are_new_packets_of_tags_6_and_14() raises:
    # key frames its body as tag 6 and subkey as tag 14, each as new_packet does. Catches swapped tags.
    var body = v4_body(UInt8(3), 4)
    assert_true(_same(key(body), new_packet(UInt8(6), body)))
    assert_true(_same(subkey(body), new_packet(UInt8(14), body)))
    assert_equal(Int(key(body)[0]), 0xC6)
    assert_equal(Int(subkey(body)[0]), 0xCE)


def test_old_packets_write_the_length_in_the_width_asked() raises:
    # RFC 9580 4.2.2: the tag byte is 0x80 | tag << 2 | kind, kind 0, 1 and 2 for a length of 1, 2 and 4 bytes,
    # followed by the length big-endian. Catches a wrong kind bits mapping, a little-endian length and a width that
    # is ignored.
    var body = _filled(5, 0x11)
    var w1 = old(UInt8(6), UInt8(1), body)
    assert_true(_same(w1, _bytes(0x98, 5, 0x11, 0x11, 0x11, 0x11, 0x11)))
    var w2 = old(UInt8(6), UInt8(2), body)
    assert_true(_same(w2, _bytes(0x99, 0, 5, 0x11, 0x11, 0x11, 0x11, 0x11)))
    var w4 = old(UInt8(6), UInt8(4), body)
    assert_true(_same(w4, _bytes(0x9A, 0, 0, 0, 5, 0x11, 0x11, 0x11, 0x11, 0x11)))
    var sub = old(UInt8(14), UInt8(2), _filled(300, 0x22))
    assert_equal(len(sub), 303)
    assert_equal(Int(sub[0]), 0xB9)
    assert_equal(Int(sub[1]), 1)
    assert_equal(Int(sub[2]), 44)


# --- the repository fixtures -----------------------------------------------------------------------------------


def test_a_repository_entry_has_the_values_of_support_rs() raises:
    # entry(name) is a valid apt entry: the name, kind apt, the uri, suites testing and stable, component main, the
    # real keyring and its primary fingerprint, and nothing else set. Catches a fixture a test would have to patch
    # before it is valid.
    var r = repository("example")
    assert_equal(r.name, "example")
    assert_equal(r.kind, "apt")
    assert_equal(r.uri, "https://repo.example.com/debian")
    assert_equal(len(r.suites), 2)
    assert_equal(r.suites[0], "testing")
    assert_equal(r.suites[1], "stable")
    assert_equal(len(r.components), 1)
    assert_equal(r.components[0], "main")
    assert_equal(len(r.fingerprints), 1)
    assert_equal(r.fingerprints[0], REAL_PRIMARY)
    assert_true(_same(r.keyring, real_keyring()))
    assert_equal(r.access, "")
    assert_equal(r.credential_file, "")
    assert_equal(len(r.descriptor), 0)
    assert_equal(r.base_uri, "")


def test_with_keys_replaces_the_keyring_and_the_fingerprints_only() raises:
    # with_keys keeps everything of the valid entry but the keyring and the fingerprints it is given. Catches a
    # fixture that ignores its arguments or resets another field.
    var fingerprints = _strings("AA", "BB")
    var r = with_keys("other", _bytes(1, 2, 3), fingerprints)
    assert_equal(r.name, "other")
    assert_equal(r.kind, "apt")
    assert_equal(r.uri, "https://repo.example.com/debian")
    assert_equal(len(r.suites), 2)
    assert_equal(len(r.fingerprints), 2)
    assert_equal(r.fingerprints[0], "AA")
    assert_equal(r.fingerprints[1], "BB")
    assert_true(_same(r.keyring, _bytes(1, 2, 3)))


# --- the manifest fixtures -------------------------------------------------------------------------------------


def test_the_service_platforms_and_version_fixtures() raises:
    # web is the service "web"; macos-pkg fixtures are for macOS arm64 and the others for Linux x86_64; LINUX is
    # Linux x86_64; version reads 0.4.0 as 0.4.0; digest is 64 copies of the character. Catches a wrong platform
    # for the launchd fixtures and a digest of the wrong length.
    assert_equal(web().as_str(), "web")
    assert_true(platform_of("macos-pkg") == Platform.MACOS_ARM64)
    assert_true(platform_of("apt") == Platform.LINUX_X86_64)
    assert_true(LINUX() == Platform.LINUX_X86_64)
    var v = version("0.4.0")
    assert_equal(v.major, UInt64(0))
    assert_equal(v.minor, UInt64(4))
    assert_equal(v.patch, UInt64(0))
    var d = digest("a")
    assert_equal(len(d.as_bytes()), 64)
    assert_equal(d, "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")


def test_the_hook_and_bounds_fixtures_have_the_values_of_support_rs() raises:
    # hook has the program bin/web update-hook, boot restore, no drain or resume, bounds 0/10/20/30/40 with
    # uninstall 5, deadline 50 (verify plus rollback), ceiling 3600, 3 cleanup retries and a rollback deferral of
    # 960; native_hook differs by its command alone; bounds are 60/120/3600. Catches any drifted number.
    var h = hook()
    assert_equal(len(h.command), 2)
    assert_equal(h.command[0], "bin/web")
    assert_equal(h.command[1], "update-hook")
    assert_equal(h.boot.value(), "restore")
    assert_false(Bool(h.drain))
    assert_false(Bool(h.resume))
    var t = h.timeout_secs.value().copy()
    assert_equal(t.prepare, UInt64(0))
    assert_equal(t.cutover, UInt64(10))
    assert_equal(t.verify, UInt64(20))
    assert_equal(t.rollback, UInt64(30))
    assert_equal(t.cleanup, UInt64(40))
    assert_equal(t.uninstall.value(), UInt64(5))
    assert_equal(h.verify_deadline_secs, UInt64(50))
    assert_equal(h.promotion_ceiling_secs.value(), UInt64(3600))
    assert_equal(h.cleanup_retries.value(), UInt32(3))
    assert_equal(h.rollback_defer_secs.value(), UInt64(960))
    var n = native_hook()
    assert_equal(n.command[0], "/usr/bin/web")
    assert_equal(n.command[1], "update-hook")
    assert_equal(len(n.command), 2)
    assert_equal(n.boot.value(), "restore")
    assert_equal(n.verify_deadline_secs, UInt64(50))
    var b = bounds()
    assert_equal(b.stage_secs, UInt64(60))
    assert_equal(b.activate_secs, UInt64(120))
    assert_equal(b.remove_secs, UInt64(3600))


def test_text_place_location_and_container_fixtures() raises:
    # text is a text param (oneof case 1); place and location carry their arguments; container is web-api.service
    # with --port 8080, port 8080 to 8080 loopback only and the /var/lib/web/data volume at /data, writable.
    var p = text("hi")
    assert_equal(p._oneof0_case, 1)
    assert_equal(p.text.value(), "hi")
    var pl = place("unit", "units/web.service", "web.service")
    assert_equal(pl.kind, "unit")
    assert_equal(pl.source, "units/web.service")
    assert_equal(pl.path, "web.service")
    var loc = location("lan", "a/b")
    assert_equal(loc.store, "lan")
    assert_equal(loc.locator, "a/b")
    var c = container()
    assert_equal(c.unit, "web-api.service")
    assert_equal(len(c.args), 2)
    assert_equal(c.args[0], "--port")
    assert_equal(c.args[1], "8080")
    assert_equal(len(c.ports), 1)
    assert_equal(c.ports[0].host, UInt32(8080))
    assert_equal(c.ports[0].container, UInt32(8080))
    assert_true(c.ports[0].loopback_only)
    assert_equal(len(c.volumes), 1)
    assert_equal(c.volumes[0].host_path, "/var/lib/web/data")
    assert_equal(c.volumes[0].container_path, "/data")
    assert_false(c.volumes[0].read_only)


def _check_shared(m: Manifest) raises:
    assert_equal(m.min_hostkeeper, "0.4.0")
    assert_equal(m.health_url.value(), "http://127.0.0.1:8080/healthz")
    assert_equal(m.installer_bounds.value().stage_secs, UInt64(60))
    assert_equal(len(m.params), 4)
    assert_equal(m.params["listen"].text.value(), "8080")
    assert_equal(m.params["listen"]._oneof0_case, 1)
    assert_equal(m.params["workers"].integer.value(), Int64(4))
    assert_equal(m.params["workers"]._oneof0_case, 2)
    assert_equal(m.params["ratio"].float.value(), 0.5)
    assert_equal(m.params["ratio"]._oneof0_case, 3)
    assert_false(m.params["debug"].flag.value())
    assert_equal(m.params["debug"]._oneof0_case, 4)


def test_the_installer_manifests_have_the_values_of_support_rs() raises:
    # manifest("apt") names the package web and runs web.service and web-cache.timer; manifest("macos-pkg") names
    # dev.web.server and runs web and web.worker; both carry the native hook, the shared bounds, health URL and
    # four params, and no place, container or readiness. An unknown installer is refused.
    var a = manifest("apt")
    _check_shared(a)
    assert_equal(a.package.value(), "web")
    assert_equal(len(a.run), 2)
    assert_equal(a.run[0], "web.service")
    assert_equal(a.run[1], "web-cache.timer")
    assert_equal(a.hook.value().command[0], "/usr/bin/web")
    assert_equal(len(a.place), 0)
    assert_equal(len(a.containers), 0)
    var m = manifest("macos-pkg")
    _check_shared(m)
    assert_equal(m.package.value(), "dev.web.server")
    assert_equal(len(m.run), 2)
    assert_equal(m.run[0], "web")
    assert_equal(m.run[1], "web.worker")
    assert_equal(m.hook.value().command[0], "/usr/bin/web")
    var said = String()
    try:
        _ = manifest("tarball")
    except e:
        said = String(e)
    assert_equal(said, "no fixture manifest for the installer tarball")


def test_the_placed_container_and_bare_manifests() raises:
    # placed_manifest: no package, run web.service, four place entries (two units, two files) and the program hook
    # bin/web; container_manifest: no hook program and no boot, run web-api.service, one container; bare_manifest:
    # min_hostkeeper 0.4.0 and nothing else.
    var p = placed_manifest()
    _check_shared(p)
    assert_false(Bool(p.package))
    assert_equal(len(p.run), 1)
    assert_equal(p.run[0], "web.service")
    assert_equal(len(p.place), 4)
    assert_equal(p.place[0].kind, "unit")
    assert_equal(p.place[0].source, "units/web.service")
    assert_equal(p.place[0].path, "web.service")
    assert_equal(p.place[1].source, "units/web@.service")
    assert_equal(p.place[1].path, "web@.service")
    assert_equal(p.place[2].kind, "file")
    assert_equal(p.place[2].source, "files/web.conf")
    assert_equal(p.place[2].path, "/etc/web/web.conf")
    assert_equal(p.place[3].source, "files/share")
    assert_equal(p.place[3].path, "/opt/web/share")
    assert_equal(p.hook.value().command[0], "bin/web")
    var c = container_manifest()
    _check_shared(c)
    assert_equal(len(c.hook.value().command), 0)
    assert_false(Bool(c.hook.value().boot))
    assert_equal(c.hook.value().verify_deadline_secs, UInt64(50))
    assert_equal(len(c.run), 1)
    assert_equal(c.run[0], "web-api.service")
    assert_equal(len(c.containers), 1)
    assert_equal(c.containers[0].unit, "web-api.service")
    var b = bare_manifest()
    assert_equal(b.min_hostkeeper, "0.4.0")
    assert_false(Bool(b.package))
    assert_false(Bool(b.hook))
    assert_equal(len(b.run), 0)
    assert_equal(len(b.params), 0)
    assert_false(Bool(b.installer_bounds))
    assert_false(Bool(b.health_url))


def test_the_entry_fixtures_have_the_values_of_support_rs() raises:
    # An artifact entry has two locations, digest 64 a, 48812032 bytes and an attestation of digest 64 b, 7311 bytes
    # and one location; entry("macos-pkg") drops the attestation; the repository entry is apt with digest 64 d, the
    # repository komira-testing, package version 1:1.6.0-1, no location, size or attestation; entry("apt") is that
    # entry; unlisted and named carry their name with the placed and the apt-with-program manifest.
    var a = attested_artifact("tarball", bare_manifest())
    assert_equal(a.installer, "tarball")
    assert_equal(len(a.locations), 2)
    assert_equal(a.locations[0].store, "lan")
    assert_equal(a.locations[0].locator, "releases/web/1.6.0/web.bin")
    assert_equal(a.locations[1].store, "github")
    assert_equal(a.locations[1].locator, "example-org/web/releases/download/v1.6.0/web.bin")
    assert_equal(a.digest, digest("a"))
    assert_equal(a.bytes, UInt64(48_812_032))
    var att = a.attestation.value().copy()
    assert_equal(att.digest, digest("b"))
    assert_equal(att.bytes, UInt64(7311))
    assert_equal(len(att.locations), 1)
    assert_equal(att.locations[0].store, "github")
    assert_equal(
        att.locations[0].locator,
        "example-org/web/releases/download/v1.6.0/web.bin.sigstore.json",
    )
    assert_equal(a.manifest.value().min_hostkeeper, "0.4.0")
    assert_false(Bool(a.repository))
    assert_false(Bool(a.package_version))

    var r = repository_entry()
    assert_equal(r.installer, "apt")
    assert_equal(r.digest, digest("d"))
    assert_equal(len(r.locations), 0)
    assert_equal(r.bytes, UInt64(0))
    assert_false(Bool(r.attestation))
    assert_equal(r.repository.value(), "komira-testing")
    assert_equal(r.package_version.value(), "1:1.6.0-1")
    assert_equal(r.manifest.value().package.value(), "web")
    assert_equal(len(encode_proto(entry("apt"))), len(encode_proto(r)))

    var mac = entry("macos-pkg")
    assert_equal(mac.installer, "macos-pkg")
    assert_false(Bool(mac.attestation))
    assert_equal(len(mac.locations), 2)
    assert_equal(mac.manifest.value().package.value(), "dev.web.server")

    var u = unlisted("deb")
    assert_equal(u.installer, "deb")
    assert_equal(len(u.manifest.value().place), 4)
    assert_true(Bool(u.attestation))

    var n = named("rpm")
    assert_equal(n.installer, "rpm")
    assert_equal(n.manifest.value().package.value(), "web")
    assert_equal(n.manifest.value().hook.value().command[0], "bin/web")
    assert_true(Bool(n.attestation))


def test_lists_and_targets_keep_the_order_and_keys_given() raises:
    # named_list and list_of hold one entry per name in the order given; targets keys each list by its key and
    # refuses keys and lists of different counts. Catches a reordered list or a key paired with the wrong list.
    var nl = named_list(_strings("deb", "rpm"))
    assert_equal(len(nl.entries), 2)
    assert_equal(nl.entries[0].installer, "deb")
    assert_equal(nl.entries[1].installer, "rpm")
    var li = list_of(_strings("macos-pkg", "apt"))
    assert_equal(len(li.entries), 2)
    assert_equal(li.entries[0].installer, "macos-pkg")
    assert_equal(li.entries[1].installer, "apt")
    var lists = List[TargetList]()
    lists.append(nl.copy())
    lists.append(li.copy())
    var t = targets(_strings("linux-x86_64", "macos-arm64"), lists)
    assert_equal(len(t), 2)
    assert_equal(len(t["linux-x86_64"].entries), 2)
    assert_equal(t["linux-x86_64"].entries[0].installer, "deb")
    assert_equal(t["macos-arm64"].entries[0].installer, "macos-pkg")
    var said = String()
    try:
        _ = targets(_strings("only"), lists)
    except e:
        said = String(e)
    assert_equal(said, "targets: one key for each list")


def test_pad_manifest_to_encodes_to_exactly_the_size_asked() raises:
    # Pads the param pad so the encoding is exactly the byte count asked, at sizes whose pad takes a two and a three
    # byte length prefix, and repads a manifest already padded. Catches an encoding one byte over or
    # under where the prefix grows.
    var sizes = List[Int]()
    sizes.append(600)
    sizes.append(1000)
    sizes.append(70000)
    sizes.append(1 << 20)
    for size in sizes:
        var m = manifest("apt")
        pad_manifest_to(m, size)
        assert_equal(len(encode_proto(m)), size)
        assert_true("pad" in m.params)
    var again = manifest("apt")
    pad_manifest_to(again, 5000)
    pad_manifest_to(again, 3000)
    assert_equal(len(encode_proto(again)), 3000)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
