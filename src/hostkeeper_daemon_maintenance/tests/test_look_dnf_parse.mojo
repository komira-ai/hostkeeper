# =============================================================================
# test_look_dnf_parse.mojo -- the two parsers of the `dnf` collector, over fixtures of a Rocky Linux 9 host and over the lines they
# do not know, and the one rule of a held lock.
# =============================================================================
#
# The port of the parser tests of crates/hostkeeper-daemon/src/maintenance_dnf_tests.rs (eight tests; the collector's tests are
# test_look_dnf_collect.mojo). Files read, staged by the BUCK `test_data` of this file:
# `fixtures/maintenance/dnf/{security,check_update}.txt` from //crates/hostkeeper-daemon:tests/fixtures/maintenance; the bytes
# matter (check_update.txt starts with an empty line, security.txt ends with one).
#
# Tests:
#   test_security_fixture_gives_the_package_names  -- six names, without epoch, version, release or architecture, byte-sorted,
#       each once; no unknown line. Catches a version left on a name, a package listed twice, an unsorted set.
#   test_security_lines_that_are_not_rows_are_counted  -- six bad lines counted (two fields, no `/Sec.`, no architecture, no
#       release, no name, free text), the one good row kept. Catches a bad row taken for a package.
#   test_check_update_fixture_gives_the_updates  -- ten updates in order with version and release: a wrapped name is one row,
#       the epoch stays, the obsoleting section gives its new package and skips the indented one, a `Security: ` line is known.
#       Catches a wrapped row split into two, an obsoleted package listed as an update, a known line counted.
#   test_check_update_lines_that_are_not_rows_are_counted  -- four lines counted (no architecture, wrong width, indented outside
#       the obsoleting section, free text). Catches a stray indented line read as a continuation.
#   test_a_wrapped_name_without_its_continuation_is_counted  -- a long name whose next line is not its version and repository is
#       counted and the next line is read as itself. Catches a name joined with an unrelated next line.
#   test_a_wrapped_name_at_the_end_is_counted  -- a name alone on the last line is counted. Catches an index out of range or a
#       silent drop at the end.
#   test_nothing_listed_is_nothing  -- an empty listing and one empty line give no updates and no unknown line. Catches a blank
#       line counted.
#   test_only_exit_200_is_a_held_lock  -- exit 200 is a held lock; 0, 1, 100 and a signal are not even with dnf's words.
#       Catches `check-update`'s exit 100 (updates listed) taken for a held lock.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_daemon_maintenance.look_dnf import (
    DnfLockHeld,
    DnfUpdate,
    SecurityListing,
    UpdateListing,
    lock_held,
    parse_dnf_check_update,
    parse_dnf_security,
)
from hostkeeper_steps._sys import read_text

comptime SECURITY_FILE = "fixtures/maintenance/dnf/security.txt"
comptime CHECK_FILE = "fixtures/maintenance/dnf/check_update.txt"

# What dnf 4 writes to its standard error when another holds its lock and `exit_on_lock` is set, as it exits 200.
comptime METADATA_LOCKED = "metadata already locked by 2413341\n  The application with PID 2413341 is: dnf\n"


def _update(name: String, to: String) -> DnfUpdate:
    return DnfUpdate(name, to)


# Proves the fixture of `dnf updateinfo list --security -q` gives the names, without epoch, version, release or architecture, of
# the packages an advisory covers, and no unknown line.
#
# Catches a version left on a name, a package listed twice, and a set that is not byte-sorted.
def test_security_fixture_gives_the_package_names() raises:
    var packages: List[String] = ["hostkeeper", "kernel", "kernel-core", "kernel-modules", "openssl", "openssl-libs"]
    assert_equal(parse_dnf_security(read_text(SECURITY_FILE)), SecurityListing(packages^, 0))


# Proves a line that is not an advisory row is counted: a row of two fields, a row whose severity does not end `/Sec.`, and a
# package string that has no architecture, no release, or no name.
#
# Catches a malformed row taken for a package.
def test_security_lines_that_are_not_rows_are_counted() raises:
    var text = String(
        "RLSA-2026:1 Important/Sec.\n"
        "RLBA-2026:2 bugfix bash-5.1.8-9.el9.x86_64\n"
        "RLSA-2026:3 Low/Sec. nodots\n"
        "RLSA-2026:4 Low/Sec. onlyname.x86_64\n"
        "RLSA-2026:5 Low/Sec. -1-2.x86_64\n"
        "something else entirely here\n"
        "RLSA-2026:6 Low/Sec. tzdata-2024b-2.el9.noarch\n"
    )
    var packages: List[String] = ["tzdata"]
    assert_equal(parse_dnf_security(text), SecurityListing(packages^, 6))


# Proves the fixture of `dnf check-update -q` gives every update with its version and release: a name wrapped onto two lines is
# one row, the epoch stays in the version, the obsoleting section gives its new package and skips the indented line of the one it
# replaces, and a `Security: ` line is known.
#
# Catches a wrapped row split into two, an obsoleted package listed as an update, and a known line counted.
def test_check_update_fixture_gives_the_updates() raises:
    var updates = List[DnfUpdate]()
    updates.append(_update("kernel", "5.14.0-503.14.1.el9_5"))
    updates.append(_update("kernel-core", "5.14.0-503.14.1.el9_5"))
    updates.append(_update("kernel-modules", "5.14.0-503.14.1.el9_5"))
    updates.append(_update("openssl", "1:3.2.2-6.el9_5"))
    updates.append(_update("openssl-libs", "1:3.2.2-6.el9_5"))
    updates.append(_update("bash", "5.1.8-9.el9"))
    updates.append(_update("hostkeeper", "1.9.0-1"))
    updates.append(_update("python3-libs-with-a-rather-long-package-name", "3.9.19-8.el9_5.1"))
    updates.append(_update("tzdata", "2024b-2.el9"))
    updates.append(_update("grub2-tools", "1:2.06-94.el9_5"))
    assert_equal(parse_dnf_check_update(read_text(CHECK_FILE)), UpdateListing(updates^, 0))


# Proves the lines `check-update` does not know are counted: a row without an architecture, a row of the wrong width, and an
# indented line outside the obsoleting section.
#
# Catches a stray indented line read as a continuation, and a row of the wrong width taken for an update.
def test_check_update_lines_that_are_not_rows_are_counted() raises:
    var text = String(
        "Last metadata expiration check: 0:01:00 ago on Fri 20 Nov 2026 06:41:09 AM UTC.\n"
        "noarch 1.0-1 baseos\n"
        "bash.x86_64 5.1.8-9.el9\n"
        "\tstray.x86_64 1.0-1 baseos\n"
        "what is this line\n"
        "tzdata.noarch 2024b-2.el9 baseos\n"
    )
    var updates = List[DnfUpdate]()
    updates.append(_update("tzdata", "2024b-2.el9"))
    assert_equal(parse_dnf_check_update(text), UpdateListing(updates^, 4))


# Proves a long name alone on a line whose next line is not its version and repository is counted, and the next line is read as
# itself.
#
# Catches a name joined with an unrelated next line.
def test_a_wrapped_name_without_its_continuation_is_counted() raises:
    var text = String(
        "a-very-long-name.x86_64\n"
        "bash.x86_64 5.1.8-9.el9 baseos\n"
        "b-very-long-name.x86_64\n"
        "\tone-field-only\n"
        "c-very-long-name.x86_64\n"
        "\t1.0-1 appstream\n"
    )
    var updates = List[DnfUpdate]()
    updates.append(_update("bash", "5.1.8-9.el9"))
    updates.append(_update("c-very-long-name", "1.0-1"))
    assert_equal(parse_dnf_check_update(text), UpdateListing(updates^, 3))


# Proves a name alone on the last line, with no continuation, is counted.
#
# Catches a read past the end, or a silent drop at the end of the listing.
def test_a_wrapped_name_at_the_end_is_counted() raises:
    assert_equal(parse_dnf_check_update("tzdata.noarch\n"), UpdateListing(List[DnfUpdate](), 1))


# Proves an empty listing is no updates and no unknown lines.
#
# Catches a blank line counted as unknown.
def test_nothing_listed_is_nothing() raises:
    assert_equal(parse_dnf_check_update(""), UpdateListing(List[DnfUpdate](), 0))
    assert_equal(parse_dnf_security("\n"), SecurityListing(List[String](), 0))


# Proves only exit 200 is a held lock: 0, 1, 100 (updates listed) and a signal are not.
#
# Catches `check-update`'s exit 100 taken for a held lock, which would make every look with updates wait for the bound.
def test_only_exit_200_is_a_held_lock() raises:
    assert_true(lock_held(Optional[Int](200), ""))
    assert_true(DnfLockHeld.held(Optional[Int](200), ""))
    var codes: List[Optional[Int]] = [Optional[Int](0), Optional[Int](1), Optional[Int](100), Optional[Int]()]
    for i in range(len(codes)):
        assert_false(lock_held(codes[i], METADATA_LOCKED), String(i))
        assert_false(DnfLockHeld.held(codes[i], METADATA_LOCKED), String(i))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
