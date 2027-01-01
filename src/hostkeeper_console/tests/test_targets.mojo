# =============================================================================
# test_targets.mojo -- the console targets file: an address for each device's MAC (targets.mojo and address.mojo).
# =============================================================================
#
# Ports (crates/hostkeeper-console/src/targets_tests.rs): a_target_maps_a_mac_to_an_address,
# the_targets_file_is_read_from_disk_and_a_bad_file_is_refused. The third test of the Rust file,
# a_targets_file_that_breaks_a_rule_is_refused_naming_the_flag, is test_targets_refused.mojo.
#
# Differences from the Rust: the text of a refusal of the TOML is the Mojo one (toml_shape.mojo); the addresses are the Mojo
# `Address` (an IP address or a name), so the Rust `assert_eq!` on `Address::Ip(...)` is a comparison with `Address.parse`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config.ip import IpAddr
from hostkeeper_enrollment.names import MacAddress

from hostkeeper_console.address import Address, to_canonical
from hostkeeper_console.read_error import ReadError
from hostkeeper_console.targets import FLAG, MAX_FILE_BYTES, Targets, TargetsError
from hostkeeper_console.testing_files import Scratch


def mac(text: String) raises -> MacAddress:
    return MacAddress.parse(text)


def _address(text: String) raises -> Address:
    var found = Address.parse(text)
    assert_true(Bool(found), text)
    return found.take()


def _refused_read(path: String) -> TargetsError:
    try:
        _ = Targets.read(path)
    except e:
        return e^
    return TargetsError.parse(String("<read>"))


# Proves: a target maps its MAC, however it is spelt (either case, `:`, `-` or none), to its address: an IPv4 address, an IPv6
# address, or a DNS name in lower case; a MAC the file does not name has no address.
# Catches: a lookup that misses a MAC written in another spelling than the record's, an address read as another, and a MAC that
# is not in the file given some address.
def test_a_target_maps_a_mac_to_an_address() raises:
    var targets = Targets.parse(
        String(
            '[[target]]\nmac = "0C:C4:7A:00:00:02"\naddress = "192.0.2.12"\n',
            '[[target]]\nmac = "0c-c4-7a-00-00-03"\naddress = "2001:db8::3"\n',
            '[[target]]\nmac = "a85e45000001"\naddress = "Mac-01.Lab.example"\n',
        )
    )
    assert_equal(len(targets), 3)
    var v4 = targets.address_of(mac("0c:c4:7a:00:00:02"))
    assert_true(Bool(v4))
    assert_true(v4.value().is_ip())
    assert_true(v4.value().ip().value() == IpAddr.v4(192, 0, 2, 12))
    assert_equal(String(v4.value()), "192.0.2.12")
    var v6 = targets.address_of(mac("0c:c4:7a:00:00:03"))
    assert_true(v6.value() == _address("2001:db8::3"))
    assert_equal(String(v6.value()), "2001:db8::3")
    var named = targets.address_of(mac("a8:5e:45:00:00:01"))
    assert_true(Bool(named))
    assert_false(named.value().is_ip())
    assert_equal(named.value().name(), "mac-01.lab.example")
    assert_equal(String(named.value()), "mac-01.lab.example")
    assert_true(named.value() == Address(name=String("mac-01.lab.example")))
    assert_false(Bool(targets.address_of(mac("0c:c4:7a:00:00:09"))))
    assert_true(Targets.parse(String("")) == Targets())
    assert_equal(len(Targets()), 0)


# Proves: two files that name the same MACs at the same addresses are equal whatever order they write them in, and differ when
# an address or a MAC does.
# Catches: an equality that reads the order of the file, and one that ignores an address.
def test_targets_of_the_same_entries_are_equal() raises:
    var a = Targets.parse(
        String(
            '[[target]]\nmac = "0c:c4:7a:00:00:02"\naddress = "192.0.2.1"\n',
            '[[target]]\nmac = "0c:c4:7a:00:00:03"\naddress = "192.0.2.2"\n',
        )
    )
    var b = Targets.parse(
        String(
            '[[target]]\nmac = "0c:c4:7a:00:00:03"\naddress = "192.0.2.2"\n',
            '[[target]]\nmac = "0c:c4:7a:00:00:02"\naddress = "192.0.2.1"\n',
        )
    )
    var other_address = Targets.parse(
        String(
            '[[target]]\nmac = "0c:c4:7a:00:00:02"\naddress = "192.0.2.1"\n',
            '[[target]]\nmac = "0c:c4:7a:00:00:03"\naddress = "192.0.2.9"\n',
        )
    )
    var other_mac = Targets.parse(
        String(
            '[[target]]\nmac = "0c:c4:7a:00:00:02"\naddress = "192.0.2.1"\n',
            '[[target]]\nmac = "0c:c4:7a:00:00:04"\naddress = "192.0.2.2"\n',
        )
    )
    var shorter = Targets.parse(String('[[target]]\nmac = "0c:c4:7a:00:00:02"\naddress = "192.0.2.1"\n'))
    assert_true(a == b)
    assert_true(a != other_address)
    assert_true(a != other_mac)
    assert_true(a != shorter)


# Proves: an IPv4 address written as IPv6 is that IPv4 address, and no other IPv6 address (the compatible form, the loopback,
# a mapped prefix that is not) is turned into one.
# Catches: `to_canonical` that reads the compatible `::a.b.c.d` form as IPv4 (it would dial another host), and one that leaves a
# mapped address IPv6 (two spellings of one BMC dialled as two).
def test_an_ipv4_mapped_address_is_its_ipv4_address_and_no_other_is() raises:
    assert_true(_address("::ffff:192.0.2.5") == _address("192.0.2.5"))
    assert_equal(String(_address("::ffff:192.0.2.5")), "192.0.2.5")
    assert_true(_address("::192.0.2.5") != _address("192.0.2.5"))
    assert_false(_address("::192.0.2.5").ip().value().is_v4())
    assert_false(_address("::1").ip().value().is_v4())
    assert_false(_address("::fffe:192.0.2.5").ip().value().is_v4())
    assert_false(_address("1::ffff:192.0.2.5").ip().value().is_v4())
    assert_true(to_canonical(IpAddr.v4(10, 0, 0, 1)) == IpAddr.v4(10, 0, 0, 1))
    assert_true(_address("a.b") != _address("192.0.2.5"))
    assert_true(_address("a.b") == _address("A.B"))
    assert_true(_address("a.b") != _address("a.c"))


# Proves: the file is read from disk with the rules of the text, and a missing path, a directory, a file over the cap and one
# that is not UTF-8 are refused naming the flag.
# Catches: a targets file read without its cap, and a directory read as a file with no target.
def test_the_targets_file_is_read_from_disk_and_a_bad_file_is_refused() raises:
    var dir = Scratch.new("targets-read")
    var good = dir.put_text("good.toml", '[[target]]\nmac = "0c:c4:7a:00:00:02"\naddress = "192.0.2.12"\n', 0o644)
    var targets = Targets.read(good)
    assert_true(Bool(targets.address_of(mac("0c:c4:7a:00:00:02"))))
    assert_true(_refused_read(dir.path) == TargetsError.of_read(ReadError.not_a_file(String(FLAG))))
    var missing = _refused_read(dir.join("missing.toml"))
    assert_true(missing == TargetsError.of_read(ReadError.io(String(FLAG), String("entity not found"))))
    var big_bytes = List[UInt8]()
    for _ in range(Int(MAX_FILE_BYTES) + 1):
        big_bytes.append(35)
    var big = dir.put("big.toml", Span(big_bytes), 0o644)
    assert_true(_refused_read(big) == TargetsError.of_read(ReadError.too_long(String(FLAG), MAX_FILE_BYTES)))
    var binary_bytes = List[UInt8]()
    binary_bytes.append(0xC3)
    var binary = dir.put("binary.toml", Span(binary_bytes), 0o644)
    assert_true(_refused_read(binary) == TargetsError.of_read(ReadError.not_text(String(FLAG))))
    assert_true(dir.path not in String(missing))
    _ = dir^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
