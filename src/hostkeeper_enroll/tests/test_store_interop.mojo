# =============================================================================
# test_store_interop.mojo -- the store both ways: a pki directory the Rust
# enroller wrote is opened and read by the Mojo store, one a crash left behind is
# recovered the way the Rust store recovers it, and what the Mojo enroller writes
# has the names, modes and bytes the Rust store writes.
# =============================================================================
#
# The fixture is crates/hostkeeper-enroll/tests/fixtures/store (see its README):
# two pki directories laid out as the Rust store writes them, which the Rust test
# `a_committed_store_is_read_and_recovered_by_the_rust_store` also opens with the
# Rust store. What git cannot hold, these tests make: the `current` link (from
# `current.txt`) and the modes (0700 directories, 0600 keys, 0644 the rest).
#
# The Rust store cannot be run from here, so the reverse direction is held by the
# bytes: what the Mojo store writes is compared with the layout the fixture
# shows (the same names, modes, SCHEMA text, empty COMPLETE, relative link, key
# as a hard link), and the Mojo key of the scalar the fixture's key was made from
# is the fixture's key byte for byte, which the Rust test reads with the Rust
# crates (`SigningKey::from_pkcs8_der`) and holds to the request id of its facts.
# The fixture's certificate and key do not belong together (README), so no
# enroller is run over it; the enroller's own step over a store it wrote itself
# is the third test.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from crypto.cert import x509_parse_certificate
from encoding import pem_decode
from libc.path_calls import FileKind

from hostkeeper_steps._sys import chmod, join, list_names, lstat, mkdir_p, read_file, read_text, readlink, symlink
from hostkeeper_steps.fakes import scratch
from runtime_paths import test_tmpdir

from hostkeeper_enroll._certs import window
from hostkeeper_enroll._der import bytes_of
from hostkeeper_enroll._files import parent_of
from hostkeeper_enroll.enroller_types import Outcome
from hostkeeper_enroll.fakes import ScriptedEntropy, World, mode_of, write_private, write_text
from hostkeeper_enroll.fakes_coordinator import HOST
from hostkeeper_enroll.key import HostKey
from hostkeeper_enroll.store import PkiDir
from hostkeeper_enroll.verify import sha256_hex
from hostkeeper_enroll.testcerts import T0, WEEK

comptime _FIXTURE = "fixtures/store/"


def _joined(listed: List[String]) -> String:
    var out = String()
    for i in range(len(listed)):
        if i > 0:
            out += " "
        out += listed[i]
    return out^


def _enrolled_files() -> List[String]:
    return ["SCHEMA", "gen-1/cert.pem", "gen-1/ca.pem", "gen-1/key", "gen-1/COMPLETE"]


def _leftover_files() -> List[String]:
    return ["gen-2/cert.pem", "current.tmp", "pending/key.tmp", "pending/key"]


def _fact(facts: String, key: String) raises -> String:
    """The value of `key` in a `facts.txt`."""
    for line in facts.split("\n"):
        var text = String(line)
        if text.startswith(key + "="):
            return String(text[byte = key.byte_length() + 1 :])
    raise Error("no " + key + " in the facts")


def _install(root: String, fixture: String, files: List[String]) raises:
    """Lays the fixture's `files` out below `root` as the store writes them (directories 0700, keys 0600, the rest 0644) and
    points `current` where `current.txt` says."""
    mkdir_p(root)
    chmod(root, 0o700)
    for i in range(len(files)):
        var source = join(_FIXTURE + fixture, files[i])
        var path = join(root, files[i])
        var parent = parent_of(path)
        if parent != root:
            mkdir_p(parent)
            chmod(parent, 0o700)
        if files[i].endswith("key"):
            var bytes = read_file(source)
            write_private(path, Span(bytes))
        else:
            write_text(path, read_text(source), 0o644)
    symlink(read_text(join(_FIXTURE + fixture, "current.txt")), join(root, "current"))


def _der_of(pem_path: String) raises -> List[UInt8]:
    return pem_decode(read_text(pem_path), "CERTIFICATE")


# Proves the fixture holds the files its README names and no other: an added file would be read by no test. Catches a
# fixture file that nothing reads.
def test_the_fixture_is_the_files_the_tests_read() raises:
    assert_equal(_joined(list_names("fixtures/store")), "README.md enrolled leftovers")
    assert_equal(_joined(list_names("fixtures/store/enrolled")), "SCHEMA current.txt facts.txt gen-1")
    assert_equal(_joined(list_names("fixtures/store/enrolled/gen-1")), "COMPLETE ca.pem cert.pem key")
    assert_equal(
        _joined(list_names("fixtures/store/leftovers")),
        "SCHEMA current.tmp current.txt facts.txt gen-1 gen-2 pending",
    )
    assert_equal(_joined(list_names("fixtures/store/leftovers/gen-1")), "COMPLETE ca.pem cert.pem key")
    assert_equal(_joined(list_names("fixtures/store/leftovers/gen-2")), "cert.pem")
    assert_equal(_joined(list_names("fixtures/store/leftovers/pending")), "key key.tmp")
    assert_equal(read_text("fixtures/store/enrolled/current.txt"), "gen-1")


# Proves a store the Rust enroller wrote is opened by the Mojo store, its current generation is read byte for byte, the facts
# the files state hold (the certificate's window, the CA's pin, the request id of the key), and the ask for a renewal is
# written the way the Rust store writes it. Catches a Mojo store that cannot take over the pki directory of a host the
# Rust daemon enrolled.
def test_a_store_the_rust_enroller_wrote_is_opened_and_read() raises:
    var dir = scratch(test_tmpdir(), "interop_enrolled")
    var root = join(dir, "pki")
    _install(root, "enrolled", _enrolled_files())
    var facts = read_text(_FIXTURE + "enrolled/facts.txt")
    var store = PkiDir.new(root)
    var lock = store.open()
    var stored = store.current().value().copy()
    assert_equal(stored.number, UInt64(1))
    assert_equal(stored.cert_pem, read_text(_FIXTURE + "enrolled/gen-1/cert.pem"))
    assert_equal(stored.ca_pem, read_text(_FIXTURE + "enrolled/gen-1/ca.pem"))
    var key = read_file(_FIXTURE + "enrolled/gen-1/key")
    assert_true(stored.key_der == key)
    assert_equal(stored.dir, join(root, "gen-1"))

    var cert_der = _der_of(_FIXTURE + "enrolled/gen-1/cert.pem")
    var span = window(x509_parse_certificate(Span(cert_der)))
    assert_equal(String(span[0]), _fact(facts, "not_before"))
    assert_equal(String(span[1]), _fact(facts, "not_after"))
    assert_equal(sha256_hex(Span(_der_of(_FIXTURE + "enrolled/gen-1/ca.pem"))), _fact(facts, "ca_sha256"))
    assert_equal(HostKey.from_pkcs8(Span(key)).request_id().as_str(), _fact(facts, "request_id"))

    assert_false(Bool(store.pending_key()))
    assert_false(store.renewal_asked())
    store.prune(1)
    assert_equal(store.ask_renewal().value(), UInt64(1))
    assert_true(store.renewal_asked())
    assert_equal(mode_of(join(root, "RENEW")), 0o600)
    assert_equal(len(read_file(join(root, "RENEW"))), 0)
    _ = lock^


# Proves a store a crash left behind (a generation without COMPLETE, a half-made link, a half-written key, and the key of an
# open request) is recovered as the Rust store recovers it: the three leftovers go, `current` is gen-1, the key of the open
# request is kept with its bytes. Catches a recovery that differs between the two implementations of one store.
def test_a_store_with_a_crash_left_behind_is_recovered_as_the_rust_store_recovers_it() raises:
    var dir = scratch(test_tmpdir(), "interop_leftovers")
    # The leftovers directory holds the files of the enrolled one and the leftovers, so install it whole.
    var files = _enrolled_files()
    files.extend(_leftover_files())
    var again = join(dir, "pki")
    _install(again, "leftovers", files)
    var store = PkiDir.new(again)
    var lock = store.open()
    assert_equal(_joined(list_names(again)), ".lock SCHEMA current gen-1 pending")
    assert_equal(readlink(join(again, "current")), "gen-1")
    assert_equal(_joined(list_names(join(again, "pending"))), "key")
    var facts = read_text(_FIXTURE + "leftovers/facts.txt")
    var kept = store.pending_key().value().copy()
    assert_true(kept == read_file(_FIXTURE + "leftovers/pending/key"))
    assert_equal(HostKey.from_pkcs8(Span(kept)).request_id().as_str(), _fact(facts, "pending_request_id"))
    assert_equal(store.current().value().copy().number, UInt64(1))
    _ = lock^


# Proves what the Mojo enroller writes has the names, modes and bytes the Rust store writes: the names of the directory and of
# a generation, the modes, SCHEMA "1\n", an empty COMPLETE, the relative link, and the key a hard link of the pending key
# (the same inode, one name once the pending key is gone, two after a renewal). Catches a layout the Rust store would not
# read, or a key that is copied where the Rust store links it.
def test_a_store_the_mojo_enroller_wrote_has_the_names_modes_and_bytes_the_rust_store_writes() raises:
    var world = World.new("interop-mojo-writes")
    var pki = world.pki()
    var enroller = world.open()
    assert_true(enroller.run_once().kind == Outcome.PENDING)
    var pending_key = join(pki, "pending/key")
    var pending = lstat(pending_key).value()
    assert_equal(pending.link_count, 1)
    assert_equal(mode_of(pending_key), 0o600)
    world.coordinator.approve(String(HOST))
    assert_true(enroller.run_once().kind == Outcome.ENROLLED)

    assert_equal(_joined(list_names(pki)), ".lock SCHEMA current gen-1 pending")
    assert_equal(_joined(list_names(join(pki, "gen-1"))), "COMPLETE ca.pem cert.pem key")
    assert_equal(len(list_names(join(pki, "pending"))), 0)
    assert_equal(mode_of(pki), 0o700)
    assert_equal(mode_of(join(pki, ".lock")), 0o600)
    assert_equal(mode_of(join(pki, "SCHEMA")), 0o644)
    assert_equal(read_text(join(pki, "SCHEMA")), read_text(_FIXTURE + "enrolled/SCHEMA"))
    assert_equal(read_text(join(pki, "SCHEMA")), "1\n")
    var link = lstat(join(pki, "current")).value()
    assert_true(link.kind == FileKind.SYMLINK)
    assert_equal(readlink(join(pki, "current")), read_text(_FIXTURE + "enrolled/current.txt"))
    assert_equal(mode_of(join(pki, "gen-1")), 0o700)
    var plain: List[String] = ["cert.pem", "ca.pem", "COMPLETE"]
    for i in range(len(plain)):
        assert_equal(mode_of(join(pki, "gen-1/" + plain[i])), 0o644, msg=plain[i])
    assert_equal(len(read_file(join(pki, "gen-1/COMPLETE"))), 0)
    assert_equal(len(read_file(_FIXTURE + "enrolled/gen-1/COMPLETE")), 0)
    assert_equal(mode_of(join(pki, "gen-1/key")), 0o600)
    var first = lstat(join(pki, "gen-1/key")).value()
    assert_equal(first.inode, pending.inode, msg="the pending key itself became the generation's key")
    assert_equal(first.link_count, 1)
    var key = read_file(join(pki, "gen-1/key"))
    _ = HostKey.from_pkcs8(Span(key))

    # A renewal: generation 2 links the key of generation 1.
    world.set_now(T0 + WEEK // 2)
    assert_true(enroller.run_once().kind == Outcome.RENEWED)
    var second = lstat(join(pki, "gen-2/key")).value()
    assert_equal(second.inode, first.inode)
    assert_equal(second.link_count, 2)
    assert_equal(readlink(join(pki, "current")), "gen-2")
    assert_equal(_joined(list_names(join(pki, "gen-2"))), "COMPLETE ca.pem cert.pem key")
    assert_equal(len(list_names(join(pki, "pending"))), 0)
    assert_equal(mode_of(join(pki, "gen-2")), 0o700)


# Proves the key the Mojo store writes is the PKCS#8 of the form RustCrypto reads: the header naming id-ecPublicKey and
# prime256v1 and 138 bytes, and the Mojo key of the scalar the fixture's key was made from is the fixture's key byte for
# byte. Catches a key encoding the Rust store's `SigningKey::from_pkcs8_der` would refuse.
def test_a_mojo_written_key_parses_as_the_p256_pkcs8_the_rust_store_reads() raises:
    var entropy = ScriptedEntropy([UInt8(0x01)])
    var mine = HostKey.generate(entropy).pkcs8_der()
    var header = bytes_of(
        0x30, 0x81, 0x87, 0x02, 0x01, 0x00, 0x30, 0x13, 0x06, 0x07, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01,
        0x06, 0x08, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x01, 0x07,
    )
    assert_equal(len(mine), 138)
    for i in range(len(header)):
        assert_equal(mine[i], header[i], msg="byte " + String(i))
    var rust_key = read_file(_FIXTURE + "enrolled/gen-1/key")
    assert_true(mine == rust_key, msg="the Mojo key of scalar 0x01.. is the Rust-written fixture key")
    var second = ScriptedEntropy([UInt8(0x02)])
    assert_true(
        HostKey.generate(second).pkcs8_der() == read_file(_FIXTURE + "leftovers/pending/key"),
        msg="the same for scalar 0x02..",
    )


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
