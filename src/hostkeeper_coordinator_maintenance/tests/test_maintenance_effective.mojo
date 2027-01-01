# =============================================================================
# test_maintenance_effective.mojo -- a group's maintenance settings as a run of one host reads them (maintenance_effective.mojo).
# =============================================================================
#
# Ports the three tests of crates/hostkeeper-coordinator/src/maintenance_effective_tests.rs:
# a_group_with_the_default_policy_resolves_to_every_default, a_group_naming_every_key_resolves_to_them and
# a_group_naming_every_default_resolves_as_one_naming_none. Not ported: none.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire import Platform

from hostkeeper_coordinator_store.policy_maintenance import LinuxScope, Maintenance, XcodeDefault

from hostkeeper_coordinator_maintenance.maintenance_effective import (
    Effective,
    LINUX_RETURN_SECS,
    MAC_RETURN_SECS,
    effective,
    effective_of,
)
from hostkeeper_coordinator_maintenance.testing import group_with, web_group


def _want(return_secs: UInt64) -> Effective:
    return Effective(0, XcodeDefault(), False, LinuxScope.SECURITY, 1, 1, Optional[UInt64](), return_secs)


# Proves: a group with the default policy resolves to every default: no Xcode kept, `latest`, no major macOS, security
# updates, a batch of 1, 1 serving, no drain deadline, and a `return_secs` of 3600 on a Mac and 1200 on either Linux platform.
# Catches: a default resolved wrong, or one platform's return time given to another.
def test_a_group_with_the_default_policy_resolves_to_every_default() raises:
    var group = web_group()
    assert_true(effective(group, Platform.DARWIN_ARM64) == _want(3600))
    assert_true(effective(group, Platform.LINUX_X86_64) == _want(1200))
    assert_true(effective(group, Platform.LINUX_ARM64) == _want(1200))
    assert_equal(MAC_RETURN_SECS, 3600)
    assert_equal(LINUX_RETURN_SECS, 1200)


# Proves: a group that names every key resolves to those keys, a drain deadline as some, and its `return_secs` on every
# platform. Catches: a key of the table dropped on the way to a run, or the platform default winning over the group's
# `return_secs`.
def test_a_group_naming_every_key_resolves_to_them() raises:
    var group = group_with(
        Maintenance(2, XcodeDefault.of_version_text("26.1"), True, LinuxScope.ALL, 3, 0, 900, 1800)
    )
    var platforms = Platform.all()
    for i in range(len(platforms)):
        var platform = platforms[i]
        var got = effective(group, platform)
        assert_equal(got.xcode_keep, 2)
        assert_equal(got.xcode_default.as_text(), "26.1")
        assert_true(got.macos_major)
        assert_true(got.linux_scope == LinuxScope.ALL)
        assert_equal(got.batch, 3)
        assert_equal(got.min_serving, 0)
        assert_true(got.drain_deadline_secs)
        assert_equal(got.drain_deadline_secs.value(), 900)
        assert_equal(got.return_secs, 1800)
        var want = Effective(
            2, XcodeDefault.of_version_text("26.1"), True, LinuxScope.ALL, 3, 0, Optional[UInt64](UInt64(900)), 1800
        )
        assert_true(got == want)


# Proves: a group whose table names every default explicitly (a batch of 1, `latest`, a `return_secs` of the platform's own)
# resolves the same as a group with no table. Catches: a group that says its defaults reading differently from one that says
# nothing.
def test_a_group_naming_every_default_resolves_as_one_naming_none() raises:
    var none = web_group()
    var named = group_with(Maintenance(0, XcodeDefault(), False, LinuxScope.SECURITY, 1, 1, 0, 0))
    var platforms = Platform.all()
    for i in range(len(platforms)):
        var platform = platforms[i]
        assert_true(effective(named, platform) == effective(none, platform))
    var on_a_mac = Maintenance()
    on_a_mac.return_secs = 3600
    assert_true(
        effective(group_with(on_a_mac^), Platform.DARWIN_ARM64) == effective(none, Platform.DARWIN_ARM64)
    )


# Proves: the table of a host in no group is the table of every default, read by `effective_of` directly, and a drain
# deadline of 0 is none while any other is kept. Catches: a deadline of 0 kept as a wait of 0 seconds.
def test_effective_of_reads_a_table_and_a_deadline_of_zero_is_none() raises:
    var table = Maintenance()
    assert_true(effective_of(table, Platform.LINUX_ARM64) == _want(1200))
    table.drain_deadline_secs = 1
    assert_equal(effective_of(table, Platform.LINUX_ARM64).drain_deadline_secs.value(), 1)
    table.drain_deadline_secs = 0
    assert_false(Bool(effective_of(table, Platform.LINUX_ARM64).drain_deadline_secs))


# Proves: two settings differ when any one key differs, and a deadline of some is not a deadline of none. Catches: a key left out
# of the comparison, so that two groups that read differently compare equal.
def test_settings_differ_by_each_key() raises:
    var base = effective(web_group(), Platform.LINUX_X86_64)
    assert_false(base != _want(1200))
    var other = Maintenance()
    other.batch = 2
    assert_true(base != effective(group_with(other^), Platform.LINUX_X86_64))
    var deadline = Maintenance()
    deadline.drain_deadline_secs = 5
    assert_true(base != effective(group_with(deadline^), Platform.LINUX_X86_64))
    assert_true(effective(group_with(Maintenance()), Platform.LINUX_X86_64) == base)
    var a = effective(web_group(), Platform.LINUX_X86_64)
    var b = effective(web_group(), Platform.LINUX_X86_64)
    a.drain_deadline_secs = Optional[UInt64](UInt64(5))
    b.drain_deadline_secs = Optional[UInt64](UInt64(6))
    assert_true(a != b)
    assert_true(b != base)
    assert_true(a != base)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
