# =============================================================================
# test_look_apt_parse.mojo -- the parser of `apt-get --simulate -qq dist-upgrade` and the one rule of what is due.
# =============================================================================
#
# The port of four tests of crates/hostkeeper-daemon/src/maintenance_apt_tests.rs: lines_of_another_shape_are_counted,
# known_lines_are_not_counted, security_is_judged_per_origin and is_due_follows_the_scope_the_installed_state_and_the_own_packages
# (the collector's tests are test_look_apt_collect.mojo, the lock's test_look_apt_lock.mojo). No fixture file is read.
#
# Tests:
#   test_lines_of_another_shape_are_counted  -- ten lines, each an `Inst` line of another shape or a line that only resembles a
#       known one, give no update and ten unparsed. Catches a malformed Inst line read as an update, and a near-known line
#       skipped.
#   test_known_lines_are_not_counted  -- the simulation note, progress lines with and without `Done`, the summary, lists and
#       removals give nothing and no unparsed line. Catches a known line of an unquiet run counted as unknown.
#   test_security_is_judged_per_origin  -- a label `Debian-Security` is security without a suite, a suite ending `-security` is,
#       any one of several origins is enough, a plain origin is not; a linux-image package, with its architecture suffix, is a
#       kernel. Catches an origin judged by the first one only, or a security archive missed.
#   test_is_due_follows_the_scope_the_installed_state_and_the_own_packages  -- the eight cases of the rule under each scope.
#       Catches a package not installed reported under the security scope, an own package reported, and an update left out
#       under the scope all.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_daemon_maintenance.collect import Look
from hostkeeper_daemon_maintenance.linux_scope import LinuxScope
from hostkeeper_daemon_maintenance.look_apt import AptListing, AptUpdate, parse_apt_simulation


def _lines(lines: List[String]) -> String:
    var text = String()
    for i in range(len(lines)):
        if i > 0:
            text += "\n"
        text += lines[i]
    return text^


# Proves `Inst` lines of the wrong shape, one for each way a part can be missing, and lines that only resemble the known ones, are
# each counted and give no update.
#
# Catches a malformed Inst line read as an update, and a line that only resembles a known one skipped.
def test_lines_of_another_shape_are_counted() raises:
    var text = _lines(
        [
            "Inst lonely",
            "Inst x [1.0 (2 o [amd64])",
            "Inst x [1] nope",
            "Inst x [1] (2 o [amd64]",
            "Inst x [1] (2)",
            "Inst x [1] (2 o)",
            "Inst x [1] (2 o])",
            "The following packages",
            "Reading package lists... Finished",
            "upgraded, newly installed, to remove and not upgraded.!",
        ]
    )
    assert_equal(parse_apt_simulation(text), AptListing(List[AptUpdate](), 10))


# Proves the known lines of an unquiet run are not counted: the simulation note, progress lines with and without `Done`, the
# summary, lists, and removals.
#
# Catches a known line counted as unknown, which would mark every unquiet look as unparsed.
def test_known_lines_are_not_counted() raises:
    var text = String(
        "NOTE: This is only a simulation!\n"
        "      apt-get needs root privileges for real execution.\n"
        "Reading package lists... Done\n"
        "Building dependency tree... Done\n"
        "Reading state information...\n"
        "Calculating upgrade... Done\n"
        "The following packages will be upgraded:\n"
        "  a b\n"
        "12 upgraded, 3 newly installed, 0 to remove and 1 not upgraded.\n"
        "\n"
        "Conf a (1 Debian:12/stable [amd64])\n"
        "Remv c [1]\n"
        "Purg d [1]\n"
    )
    assert_equal(parse_apt_simulation(text), AptListing(List[AptUpdate](), 0))


# Proves the origins are judged one by one: a label `Debian-Security` is security without a suite, a suite ending `-security` is
# security, any one of several origins is enough, and an origin without a `/` that is not `Debian-Security` is not.
#
# Catches an origin judged by the first one only, or a security archive missed.
def test_security_is_judged_per_origin() raises:
    var text = String(
        "Inst a [1] (2 Debian-Security:12 [amd64])\n"
        "Inst b [1] (2 Ubuntu:24.04/noble-updates, Ubuntu:24.04/noble-security [amd64])\n"
        "Inst c [1] (2 hostkeeper:stable [amd64])\n"
        "Inst d [1] (2 Ubuntu:24.04/noble-updates [amd64])\n"
        "Inst linux-image-6.8.0-45-generic:amd64 (2 Ubuntu:24.04/noble-updates [amd64])\n"
    )
    var parsed = parse_apt_simulation(text)
    var packages: List[String] = ["a", "b", "c", "d", "linux-image-6.8.0-45-generic:amd64"]
    var security: List[Bool] = [True, True, False, False, False]
    var kernel: List[Bool] = [False, False, False, False, True]
    assert_equal(len(parsed.updates), 5)
    assert_equal(parsed.unparsed, UInt32(0))
    for i in range(5):
        assert_equal(parsed.updates[i].package, packages[i])
        assert_equal(parsed.updates[i].security, security[i], packages[i])
        assert_equal(parsed.updates[i].kernel, kernel[i], packages[i])


def _update(package: String, from_: String, security: Bool, kernel: Bool) -> AptUpdate:
    return AptUpdate(package, from_, "2", security, kernel)


# Proves the rule is one for the look and the install: for each update, `AptUpdate.is_due` is true exactly when the package is not
# hostkeeper's own and, under `security`, is installed and a security update or a kernel image; under `all` whatever it is.
#
# Catches a package not installed reported under the security scope (the install would never install it), an own package
# reported, and an update left out under the scope all.
def test_is_due_follows_the_scope_the_installed_state_and_the_own_packages() raises:
    var own: List[String] = ["hostkeeper"]
    var security = Look(LinuxScope(LinuxScope.SECURITY), own.copy())
    var every = Look(LinuxScope(LinuxScope.ALL), own^)
    # (update, due under security, due under all)
    var updates = List[AptUpdate]()
    var under_security = List[Bool]()
    var under_all = List[Bool]()
    updates.append(_update("a", "1", True, False))
    under_security.append(True)
    under_all.append(True)
    updates.append(_update("a", "1", False, True))
    under_security.append(True)
    under_all.append(True)
    updates.append(_update("a", "1", False, False))
    under_security.append(False)
    under_all.append(True)
    updates.append(_update("a", "", True, False))
    under_security.append(False)
    under_all.append(True)
    updates.append(_update("a", "", False, True))
    under_security.append(False)
    under_all.append(True)
    updates.append(_update("a", "", False, False))
    under_security.append(False)
    under_all.append(True)
    updates.append(_update("hostkeeper", "1", True, True))
    under_security.append(False)
    under_all.append(False)
    updates.append(_update("hostkeeper:amd64", "", True, True))
    under_security.append(False)
    under_all.append(False)
    for i in range(len(updates)):
        var shown = String(updates[i])
        assert_equal(updates[i].is_due(security), under_security[i], shown)
        assert_equal(updates[i].is_due(every), under_all[i], shown)
    assert_true(len(updates) == 8)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
