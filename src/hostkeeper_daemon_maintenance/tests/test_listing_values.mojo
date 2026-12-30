# =============================================================================
# test_listing_values.mojo -- the value types the look parsers return and the hook's Ending: their equality, inequality and
# printed form, which the other tests use only where they agree.
# =============================================================================
#
# Tests:
#   test_apk_values_compare_and_print  -- an ApkUpdate and an ApkListing equal themselves, differ by unparsed count, length and
#       one element, and print as the Rust Debug does. Catches a listing that equals one with another unparsed count or element.
#   test_apt_values_compare_and_print  -- the same for AptUpdate (each of its five fields) and AptListing. Catches a field left
#       out of the comparison.
#   test_dnf_values_compare_and_print  -- the same for DnfUpdate, UpdateListing and SecurityListing. Catches a package list
#       compared without its count of unknown lines.
#   test_needrestart_listing_prints  -- the printed form of a NeedrestartListing. Catches a changed field name.
#   test_ending_prints_its_reason_and_detail  -- an Ending prints Some(..) for a given text and None for a missing one, and
#       the comparison tells a missing text from an empty one. Catches a missing detail printed as empty.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_daemon_maintenance.hook import Ending
from hostkeeper_daemon_maintenance.look_apk import ApkListing, ApkUpdate
from hostkeeper_daemon_maintenance.look_apt import AptListing, AptUpdate
from hostkeeper_daemon_maintenance.look_dnf import DnfUpdate, SecurityListing, UpdateListing
from hostkeeper_daemon_maintenance.reboot import NeedrestartListing
from hostkeeper_hook import Outcome


def test_apk_values_compare_and_print() raises:
    var a = ApkUpdate("busybox", "1.36.1-r29", "1.36.1-r31")
    assert_true(a == ApkUpdate("busybox", "1.36.1-r29", "1.36.1-r31"))
    assert_true(a != ApkUpdate("busybox", "1.36.1-r29", "1.36.1-r32"))
    assert_equal(String(a), "ApkUpdate { name: busybox, from: 1.36.1-r29, to: 1.36.1-r31 }")
    var one = List[ApkUpdate]()
    one.append(a.copy())
    var two = List[ApkUpdate]()
    two.append(a.copy())
    two.append(ApkUpdate("musl", "1", "2"))
    var other = List[ApkUpdate]()
    other.append(ApkUpdate("musl", "1", "2"))
    var l1 = ApkListing(one.copy(), 0)
    assert_true(l1 == ApkListing(one.copy(), 0))
    assert_true(l1 != ApkListing(one.copy(), 1))
    assert_true(l1 != ApkListing(two.copy(), 0))
    assert_true(l1 != ApkListing(other.copy(), 0))
    assert_equal(
        String(ApkListing(two^, 3)),
        "ApkListing { updates: [ApkUpdate { name: busybox, from: 1.36.1-r29, to: 1.36.1-r31 }, ApkUpdate { name: musl, from: 1,"
        " to: 2 }], unparsed: 3 }",
    )


def test_apt_values_compare_and_print() raises:
    var a = AptUpdate("curl", "1", "2", True, False)
    assert_true(a == AptUpdate("curl", "1", "2", True, False))
    assert_true(a != AptUpdate("wget", "1", "2", True, False))
    assert_true(a != AptUpdate("curl", "0", "2", True, False))
    assert_true(a != AptUpdate("curl", "1", "3", True, False))
    assert_true(a != AptUpdate("curl", "1", "2", False, False))
    assert_true(a != AptUpdate("curl", "1", "2", True, True))
    assert_equal(String(a), "AptUpdate { package: curl, from: 1, to: 2, security: True, kernel: False }")
    var one = List[AptUpdate]()
    one.append(a.copy())
    var two = List[AptUpdate]()
    two.append(a.copy())
    two.append(AptUpdate("zlib", "", "5", False, False))
    var other = List[AptUpdate]()
    other.append(AptUpdate("zlib", "", "5", False, False))
    var l1 = AptListing(one.copy(), 0)
    assert_true(l1 == AptListing(one.copy(), 0))
    assert_true(l1 != AptListing(one.copy(), 2))
    assert_true(l1 != AptListing(two.copy(), 0))
    assert_true(l1 != AptListing(other.copy(), 0))
    assert_equal(
        String(AptListing(two^, 1)),
        "AptListing { updates: [AptUpdate { package: curl, from: 1, to: 2, security: True, kernel: False }, AptUpdate {"
        " package: zlib, from: , to: 5, security: False, kernel: False }], unparsed: 1 }",
    )


def test_dnf_values_compare_and_print() raises:
    var a = DnfUpdate("openssl", "1:3.2.2-6")
    assert_true(a == DnfUpdate("openssl", "1:3.2.2-6"))
    assert_true(a != DnfUpdate("openssl", "1:3.2.2-7"))
    assert_equal(String(a), "DnfUpdate { name: openssl, to: 1:3.2.2-6 }")
    var one = List[DnfUpdate]()
    one.append(a.copy())
    var two = List[DnfUpdate]()
    two.append(a.copy())
    two.append(DnfUpdate("bash", "5"))
    var other = List[DnfUpdate]()
    other.append(DnfUpdate("bash", "5"))
    var l1 = UpdateListing(one.copy(), 0)
    assert_true(l1 == UpdateListing(one.copy(), 0))
    assert_true(l1 != UpdateListing(one.copy(), 1))
    assert_true(l1 != UpdateListing(two.copy(), 0))
    assert_true(l1 != UpdateListing(other.copy(), 0))
    assert_equal(
        String(UpdateListing(two^, 4)),
        "UpdateListing { updates: [DnfUpdate { name: openssl, to: 1:3.2.2-6 }, DnfUpdate { name: bash, to: 5 }], unparsed: 4 }",
    )
    var names = List[String]()
    names.append("bash")
    names.append("curl")
    var s = SecurityListing(names.copy(), 2)
    assert_true(s == SecurityListing(names.copy(), 2))
    assert_true(s != SecurityListing(names.copy(), 3))
    assert_equal(String(s), "SecurityListing { packages: [bash, curl], unparsed: 2 }")


def test_needrestart_listing_prints() raises:
    assert_equal(String(NeedrestartListing(True, 2)), "NeedrestartListing { reboot: True, unparsed: 2 }")


def test_ending_prints_its_reason_and_detail() raises:
    var e = Ending.failed("kind_failed", "why")
    assert_equal(String(e), String("Ending { outcome: ", Outcome.FAILURE, ", reason: Some(kind_failed), detail: Some(why) }"))
    var none = Ending.done()
    assert_equal(String(none), String("Ending { outcome: ", Outcome.SUCCESS, ", reason: None, detail: None }"))
    assert_true(e != none)
    assert_true(Ending(Outcome.FAILURE, Optional[String](String()), None) != Ending(Outcome.FAILURE, None, None))
    assert_false(e == Ending.failed("kind_failed", "other"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
