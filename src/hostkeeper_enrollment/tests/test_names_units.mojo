# =============================================================================
# test_names_units.mojo -- the small value types the enrollment store adds to the
# names of H7: the MACs a host's claims name, the byte order of key hashes and
# MACs, the hash of a Mac nonce, and the keys and places of the store's records.
# =============================================================================
#
# The port of the one test of crates/hostkeeper-enrollment/tests/macs.rs that H7's
# test_names.mojo does not hold (`the_macs_a_host_claims_are_its_mac_shaped_addresses_
# and_its_bmc_mac`, here over the generated `Claims` and the free functions
# `data_macs`, `bmc`, `all_macs` of `hostkeeper_enrollment.rows`), and of the part of
# tests/units.rs `a_key_hash_has_one_spelling` that relates a key's hash to the key
# (`hash == key.p256().key_hash()`; the spelling is in test_names.mojo).
#
# What the tests of units.rs (`names_follow_their_grammars`, `a_key_hash_has_one_
# spelling`, `a_validity_window_fits_a_certificate`) and macs.rs (`a_mac_reads_in_every_
# spelling_and_is_written_in_one`, `only_a_universally_administered_unicast_mac_is_the_
# makers`) assert about the names and the validity window is already in test_names.mojo
# and test_validity.mojo (H7) and is not repeated. Not ported: the file-system port of
# `the_file_system_port_does_what_it_says` (units.rs; no file system in this port) and
# the `Debug` text of `KeyHash`/`MacAddress` (a Mojo value writes as itself).
#
# The `__lt__` of `KeyHash` and `MacAddress`, the `MacNonceHash` and the `RecordKey`
# are what Mojo adds to the Rust types (the Rust ones derive `Ord` and `Debug`): their
# tests assert what that derive gave, so the records list in the order the Rust
# `BTreeMap` did.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from crypto import hex_lower, sha256

from hostkeeper_enrollment.names import HostId, KeyHash, MacAddress
from hostkeeper_enrollment.profile import P256Key
from hostkeeper_enrollment.record_key import MacNonceHash, RecordKey
from hostkeeper_enrollment.rows import all_macs, bmc, data_macs
from hostkeeper_enrollment.testing import HostKey, claims


def _mac(text: String) raises -> MacAddress:
    return MacAddress.parse(text)


def _texts(macs: List[MacAddress]) -> List[String]:
    var out = List[String]()
    for i in range(len(macs)):
        out.append(String(macs[i]))
    return out^


def _hash_of(first: UInt8, last: UInt8) raises -> KeyHash:
    """A key hash whose first and last bytes are the given ones and whose others are zero."""
    var bytes = List[UInt8](length=32, fill=UInt8(0))
    bytes[0] = first
    bytes[31] = last
    var held = KeyHash.from_bytes(Span(bytes))
    if not held:
        raise Error("32 bytes are a key hash")
    return held.take()


def _nonce_hash(text: String) raises -> MacNonceHash:
    return MacNonceHash.of(Span(text.as_bytes()))


# Proves: the MACs a host claims are the claimed addresses that read as MAC addresses
# (an InfiniBand address is left out), each in its one spelling, sorted and without
# duplicates (one interface in two spellings is one MAC); the BMC MAC is the claimed
# one when it reads as a MAC; `all_macs` is the data MACs and the BMC MAC, sorted;
# and a BMC claim that is no MAC is no BMC, and a claim of no address is no MAC.
# Catches: an IPoIB or other non-MAC address read as a MAC, one interface's MAC claimed
# twice in two spellings, and a BMC MAC that is not a MAC used as one.
def test_the_macs_a_host_claims_are_its_mac_shaped_addresses_and_its_bmc_mac() raises:
    var claimed = claims("")
    claimed.addresses.append("0c:c4:7a:00:00:02")
    claimed.addresses.append("80:00:02:08:fe:80:00:00:00:00:00:00:0c:c4:7a:00:00:02")
    claimed.addresses.append("0C-C4-7A-00-00-02")
    claimed.addresses.append("0c:c4:7a:00:00:01")
    claimed.bmc_mac = "0C:C4:7A:00:00:FF"
    var data = _texts(data_macs(claimed))
    assert_equal(len(data), 2)
    assert_equal(data[0], "0c:c4:7a:00:00:01")
    assert_equal(data[1], "0c:c4:7a:00:00:02")
    var bmc_mac = bmc(claimed)
    assert_true(Bool(bmc_mac))
    assert_true(bmc_mac.value() == _mac("0c:c4:7a:00:00:ff"))
    var every = _texts(all_macs(claimed))
    assert_equal(len(every), 3)
    assert_equal(every[0], "0c:c4:7a:00:00:01")
    assert_equal(every[1], "0c:c4:7a:00:00:02")
    assert_equal(every[2], "0c:c4:7a:00:00:ff")

    var unreadable = claims("")
    unreadable.bmc_mac = "not a mac"
    assert_false(Bool(bmc(unreadable)))
    assert_equal(len(all_macs(unreadable)), 0)
    assert_equal(len(data_macs(claims("m-1"))), 0)
    # The BMC MAC is also a data MAC: it is listed once.
    var twice = claims("")
    twice.addresses.append("0c:c4:7a:00:00:ff")
    twice.bmc_mac = "0C-C4-7A-00-00-FF"
    assert_equal(len(all_macs(twice)), 1)


# Proves: a key hash is the SHA-256 of the key's SubjectPublicKeyInfo whether it is
# taken from the DER or from the parsed key.
# Catches: a key hash that is not the SHA-256 of the key, or two paths to it that
# disagree.
def test_a_key_hash_is_the_sha256_of_the_key_by_either_path() raises:
    var key = HostKey.new()
    var spki = key.spki()
    var parsed = P256Key.from_spki(Span(spki))
    var hash = key.key_hash()
    assert_true(hash == parsed.key_hash())
    assert_true(hash == KeyHash.of_spki(Span(spki)))
    assert_equal(hash.to_hex(), hex_lower(Span(sha256(Span(spki)))))


# Proves: key hashes order by their bytes from the first: a smaller first byte is
# smaller whatever follows, equal hashes are neither smaller, and the last byte
# decides between hashes equal before it.
# Catches: an order that looks only at a prefix or compares from the end, which would
# list the requests of the store in another order than the Rust store did.
def test_key_hashes_order_by_their_bytes() raises:
    var low = _hash_of(1, 255)
    var high = _hash_of(2, 0)
    assert_true(low < high)
    assert_false(high < low)
    assert_false(low < low)
    assert_true(_hash_of(7, 3) < _hash_of(7, 4))
    assert_false(_hash_of(7, 4) < _hash_of(7, 3))
    assert_true(_hash_of(0, 0) < _hash_of(0, 1))


# Proves: MAC addresses order by their six octets from the first, equal ones are
# neither smaller, and the order is that of the octets, not of the text.
# Catches: an order by spelling (`0c:..:ff` against `0c:..:0a` is decided by the octet
# value) or from the last octet, which would list the bound MACs in the wrong order.
def test_macs_order_by_their_octets() raises:
    assert_true(_mac("0c:c4:7a:00:00:01") < _mac("0c:c4:7a:00:00:02"))
    assert_false(_mac("0c:c4:7a:00:00:02") < _mac("0c:c4:7a:00:00:01"))
    assert_false(_mac("0c:c4:7a:00:00:01") < _mac("0c:c4:7a:00:00:01"))
    assert_true(_mac("0c:c4:7a:00:00:0a") < _mac("0c:c4:7a:00:00:ff"))
    assert_true(_mac("0c:c4:7a:00:00:ff") < _mac("0d:00:00:00:00:00"))
    assert_true(_mac("00:ff:ff:ff:ff:ff") < _mac("01:00:00:00:00:00"))


# Proves: a Mac nonce hash is the SHA-256 of the nonce, read back from 32 bytes only
# (31 and 33 are none), compared and ordered by its bytes, and written without the
# hash (`MacNonceHash(..)`), so a log line or a failed assertion never shows it.
# Catches: a hash of anything but the nonce's bytes, a hash read from the wrong
# length, a hash that prints itself and an order that is not by bytes.
def test_a_mac_nonce_hash_is_the_sha256_of_the_nonce() raises:
    var nonce = String("nonce-one-0123456789abcdef012345")
    var hash = _nonce_hash(nonce)
    var expected = List[UInt8]()
    var digest = sha256(Span(nonce.as_bytes()))
    for i in range(32):
        expected.append(digest[i])
    assert_equal(hash.as_bytes(), expected)
    assert_equal(String(hash), "MacNonceHash(..)")
    var again = MacNonceHash.from_bytes(Span(expected))
    assert_true(Bool(again))
    assert_true(again.value() == hash)
    assert_false(Bool(MacNonceHash.from_bytes(Span(List[UInt8](expected[:31])))))
    var long = List[UInt8](expected)
    long.append(0)
    assert_false(Bool(MacNonceHash.from_bytes(Span(long))))
    assert_false(hash == _nonce_hash("another nonce"))
    var other = _nonce_hash("another nonce")
    assert_true(hash < other or other < hash)
    assert_false(hash < hash)
    var low = List[UInt8](length=32, fill=UInt8(0))
    var high = List[UInt8](length=32, fill=UInt8(0))
    high[31] = 1
    assert_true(MacNonceHash.from_bytes(Span(low)).value() < MacNonceHash.from_bytes(Span(high)).value())


# Proves: the keys of the store's records order by kind (request, issued, host, deny,
# Mac nonce, serial), then by hash bytes, then by host id; equal keys are equal; and
# each key names its place the way the fake does (`memory/requests/<hex>`, `memory/
# issued/<hex>`, `memory/hosts/<id>`, `memory/deny/<id>`, `memory/mac-nonces/<hex>`,
# `memory/serial`).
# Catches: records listed or locked in another order than the Rust store's keys gave
# (two coordinators locking in different orders can deadlock), and a place that names
# the wrong kind of record in an error text.
def test_record_keys_order_by_kind_then_hash_then_host_and_name_their_place() raises:
    var low = _hash_of(1, 0)
    var high = _hash_of(2, 0)
    var nonce = _nonce_hash("a nonce")
    var web = HostId.parse("web-1")
    var db = HostId.parse("db-1")
    var kinds = List[RecordKey]()
    kinds.append(RecordKey.request(low))
    kinds.append(RecordKey.issued(low))
    kinds.append(RecordKey.host_key(web))
    kinds.append(RecordKey.deny(web))
    kinds.append(RecordKey.mac_nonce(nonce))
    kinds.append(RecordKey.serial())
    for i in range(len(kinds)):
        for j in range(len(kinds)):
            assert_equal(kinds[i] < kinds[j], i < j, String(i) + " < " + String(j))
    assert_true(RecordKey.request(low) < RecordKey.request(high))
    assert_false(RecordKey.request(high) < RecordKey.request(low))
    assert_true(RecordKey.host_key(db) < RecordKey.host_key(web))
    assert_false(RecordKey.host_key(web) < RecordKey.host_key(db))
    assert_true(RecordKey.request(low) == RecordKey.request(low))
    assert_false(RecordKey.request(low) == RecordKey.issued(low))
    assert_false(RecordKey.host_key(web) == RecordKey.deny(web))
    assert_equal(RecordKey.request(low).place(), "memory/requests/" + low.to_hex())
    assert_equal(RecordKey.issued(low).place(), "memory/issued/" + low.to_hex())
    assert_equal(RecordKey.host_key(web).place(), "memory/hosts/web-1")
    assert_equal(RecordKey.deny(web).place(), "memory/deny/web-1")
    assert_equal(
        RecordKey.mac_nonce(nonce).place(),
        "memory/mac-nonces/" + hex_lower(Span(nonce.as_bytes())),
    )
    assert_equal(RecordKey.serial().place(), "memory/serial")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
