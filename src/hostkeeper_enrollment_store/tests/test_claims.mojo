# =============================================================================
# test_claims.mojo -- the enrollment store's generated messages round-trip through komira's `proto_codec`.
# =============================================================================
#
# The library is generated from the `.proto` file the Rust crate compiles; this test is what makes it a library with tests
# (a mojo_library over the generated files), which is the form komira's rules build for macOS as well as for linux.
# =============================================================================

from std.testing import TestSuite, assert_equal

from proto_codec import decode_proto, encode_proto

from hostkeeper_enrollment_store.store import Claims


# Proves: a Claims message written to bytes and read back holds every field it was given, the list of addresses in order.
# Catches: a field dropped, renumbered or reordered by the generation or by the codec.
def test_claims_round_trip() raises:
    var addresses = List[String]()
    addresses.append("a")
    addresses.append("b")
    var claims = Claims("m-1", "serial", "uuid", addresses^, "mac-serial", "mac-uuid", "bmc")
    var back = decode_proto[Claims](encode_proto(claims))
    assert_equal(back.machine_id, "m-1")
    assert_equal(back.dmi_serial, "serial")
    assert_equal(back.dmi_product_uuid, "uuid")
    assert_equal(len(back.addresses), 2)
    assert_equal(back.addresses[0], "a")
    assert_equal(back.addresses[1], "b")
    assert_equal(back.mac_serial, "mac-serial")
    assert_equal(back.mac_platform_uuid, "mac-uuid")
    assert_equal(back.bmc_mac, "bmc")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
