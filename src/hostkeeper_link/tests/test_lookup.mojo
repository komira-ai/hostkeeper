# =============================================================================
# test_lookup.mojo -- the system lookup.
# =============================================================================
#
# The port of the_system_lookup_reads_an_address_as_itself of crates/hostkeeper-link/tests/heartbeat/reach.rs. The two tests of
# the background lookup (a lookup still running at its bound, a lookup answered within it) are not ported: the Mojo lookup is
# komira's resolver called inline and has no background thread to bound.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_link.reach import SystemLookup


# Proves an IPv4 address is looked up as itself, with the port asked, and no resolver is asked. Catches a literal sent to the
# network.
def test_the_system_lookup_reads_an_address_as_itself() raises:
    var lookup = SystemLookup()
    var found = lookup.lookup("192.0.2.4", UInt16(8443))
    assert_equal(len(found), 1)
    assert_equal(String(found[0]), "192.0.2.4:8443")


# Proves an IPv6 address is read as itself too, written as a socket address is (with brackets); refusing to dial it is the
# dial's. Catches an address of the second family turned away by the lookup.
def test_the_system_lookup_reads_an_ipv6_address_as_itself() raises:
    var lookup = SystemLookup()
    var found = lookup.lookup("::1", UInt16(443))
    assert_equal(len(found), 1)
    assert_equal(String(found[0]), "[::1]:443")


# Proves the name `localhost` is looked up as the loopback address with the port asked, with no network. Catches a name sent to
# the network or an address read in the wrong byte order.
def test_the_system_lookup_reads_localhost_as_the_loopback_address() raises:
    var lookup = SystemLookup()
    var found = lookup.lookup("localhost", UInt16(8443))
    assert_true(len(found) >= 1)
    assert_equal(String(found[0]), "127.0.0.1:8443")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
