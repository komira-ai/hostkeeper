# =============================================================================
# test_kernel_sources_misc.mojo -- the kernel's sources built for a host (`at_root`), the boot they read in (`KernelBoot`), and
# the file reads under them (`kernel_fs`, `kernel_dumps`).
# =============================================================================
#
# The port of the two tests of crates/hostkeeper-daemon/src/kernel_sources_worker_tests.rs (of its 3) that do not need
# `hardware_sources::run` or the keeper: at_root_builds_the_log_and_the_files_without_reading_anything, and the `unix: 0x1234`
# half of a_kernel_boot_is_the_keepers_and_a_boot_with_no_id_is_named_by_its_start (as `from_facts`).
#
# Added here (the Rust has no test of them): a_boot_with_an_id_is_named_by_it, the_file_reads_follow_links_and_name_what_is_there,
# a_dump_directory_of_files_is_listed_by_its_dmesg_files_only, a_short_pstore_file_is_read_whole, ext4_errors_skips_what_has_no_
# count, a_listing_of_a_missing_directory_is_empty and a_pstore_file_of_many_times_the_bound_is_read_from_its_end.
# Not ported: the_log_is_read_every_poll_secs_by_its_worker (it needs `hardware_sources::run`, the sleeper and the keeper: the
# lead's), and the keeper half of the kernel boot test (`KernelBoot::of(keeper)`: the lead's, over `health_state`).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_steps._sys import IoError, symlink

from hostkeeper_daemon_health.kernel_dumps import EXT4_DIR, PSTORE_DIR, dumps, ext4_errors, tail
from hostkeeper_daemon_health.kernel_fs import is_dir, is_file, listed, mtime_secs
from hostkeeper_daemon_health.kernel_sources import KernelBoot, POLL_SECS, at_root
from hostkeeper_daemon_health.testing_kernel_host import BOOT_A, BOOT_UNIX, Host, put, put_at


# Proves a host's kernel sources are its log and its files, read every `POLL_SECS`, built without reading or making anything.
# Catches a source built over the wrong root, or a file made at build.
def test_at_root_builds_the_log_and_the_files_without_reading_anything() raises:
    var host = Host("kernel-atroot")
    var sources = at_root(host.root.path, KernelBoot(BOOT_A, BOOT_UNIX))
    assert_equal(sources.log.name(), "journal")
    assert_equal(sources.files.name(), "sysfs")
    assert_equal(sources.log.every_secs(), POLL_SECS)
    assert_equal(sources.files.every_secs(), POLL_SECS)
    assert_equal(sources.log.boot.id, BOOT_A)
    assert_equal(sources.files.boot.unix, BOOT_UNIX)
    assert_equal(sources.files.root, host.root.path)
    assert_equal(host.runs(), 0)
    assert_equal(len(listed(host.root.path)), 0)
    host.alive()


# Proves a boot with no id is named by when it began, as 16 hex digits, and one with an id by that id. Catches a boot with no id
# named by a number that is not padded, which could not follow its reads.
def test_a_boot_with_no_id_is_named_by_its_start() raises:
    assert_equal(KernelBoot.from_facts(Optional[String](), 0x1234).id, "0000000000001234")
    assert_equal(KernelBoot.from_facts(Optional[String](), 0x1234).unix, UInt64(0x1234))
    assert_equal(KernelBoot.from_facts(Optional[String](), UInt64.max).id, "ffffffffffffffff")
    assert_equal(KernelBoot.from_facts(Optional[String](), 0).id, "0000000000000000")


# Proves a boot with an id is named by that id and its start. Catches an id replaced by the start.
def test_a_boot_with_an_id_is_named_by_it() raises:
    var boot = KernelBoot.from_facts(Optional[String](BOOT_A), BOOT_UNIX)
    assert_equal(boot.id, BOOT_A)
    assert_equal(boot.unix, BOOT_UNIX)


# Proves the file reads follow a link for a directory or a file, say what is a file and what is a directory, and give 0 for the time
# of what is not there. Catches a link to a directory taken for none (`/var/log/journal` may be a link).
def test_the_file_reads_follow_links_and_name_what_is_there() raises:
    var host = Host("kernel-fs")
    put_at(host.root, "dir/file", "x", 4242)
    symlink(host.root.join("dir"), host.root.join("dirlink"))
    symlink(host.root.join("dir/file"), host.root.join("filelink"))
    assert_true(is_dir(host.root.join("dir")))
    assert_true(is_dir(host.root.join("dirlink")))
    assert_false(is_dir(host.root.join("dir/file")))
    assert_false(is_dir(host.root.join("nothing")))
    assert_true(is_file(host.root.join("dir/file")))
    assert_true(is_file(host.root.join("filelink")))
    assert_false(is_file(host.root.join("dir")))
    assert_false(is_file(host.root.join("nothing")))
    assert_equal(mtime_secs(host.root.join("dir/file")), UInt64(4242))
    assert_equal(mtime_secs(host.root.join("filelink")), UInt64(4242))
    assert_equal(mtime_secs(host.root.join("nothing")), UInt64(0))
    host.alive()


# Proves a directory is listed by the `dmesg-` files in it, and a directory of that name is not a file. Catches another file read
# as a dump, or a directory read as one.
def test_a_dump_directory_of_files_is_listed_by_its_dmesg_files_only() raises:
    var host = Host("kernel-dmesg")
    put_at(host.root, String(PSTORE_DIR) + "/dmesg-efi-1", "a\n", 70)
    put_at(host.root, String(PSTORE_DIR) + "/console-efi-1", "b\n", 70)
    host.make_dir_at(String(PSTORE_DIR) + "/dmesg-dir")
    var found = dumps(host.root.path)
    assert_equal(len(found), 1)
    assert_equal(found[0].name, "dmesg-efi-1")
    assert_equal(found[0].mtime, UInt64(70))
    assert_equal(len(found[0].paths), 1)
    host.alive()


# Proves a file shorter than the bound is read whole. Catches a short file cut.
def test_a_short_pstore_file_is_read_whole() raises:
    var host = Host("kernel-tail")
    put(host.root, "log", "short\n")
    assert_equal(tail(host.root.join("log")), "short\n")
    host.alive()


def _repeated(letter: String, count: Int) -> String:
    """`letter` written `count` times."""
    var out = String()
    for _ in range(count):
        out += letter
    return out^


# Proves a file of more than twice the bound is read from its end, its early bytes dropped as the chunks arrive. Catches a file
# read whole into memory, or one cut at its start.
def test_a_pstore_file_of_many_times_the_bound_is_read_from_its_end() raises:
    var host = Host("kernel-hugetail")
    put(host.root, "log", _repeated("A", 600_000) + _repeated("B", 262_144))
    var text = tail(host.root.join("log"))
    host.alive()
    assert_equal(text.byte_length(), 262_144)
    assert_true(text.find("A").or_else(-1) < 0)


# Proves a filesystem with no readable count is skipped, the last error time read when there, and the list sorted by name. Catches
# a filesystem with no count recorded as having 0.
def test_ext4_errors_skips_what_has_no_count() raises:
    var host = Host("kernel-ext4errors")
    put(host.root, String(EXT4_DIR) + "/sdb1/errors_count", "2\n")
    put(host.root, String(EXT4_DIR) + "/sda1/errors_count", "1\n")
    put(host.root, String(EXT4_DIR) + "/sda1/last_error_time", "77\n")
    put(host.root, String(EXT4_DIR) + "/sdc1/last_error_time", "5\n")
    var found = ext4_errors(host.root.join(EXT4_DIR))
    assert_equal(len(found), 2)
    assert_equal(found[0].device, "sda1")
    assert_equal(found[0].count, UInt64(1))
    assert_equal(found[0].last_error_unix, UInt64(77))
    assert_equal(found[1].device, "sdb1")
    assert_equal(found[1].last_error_unix, UInt64(0))
    host.alive()


# Proves a listing of a directory that is not there is empty, and any other failure is raised. Catches a missing directory called
# an error, or a file called a directory.
def test_a_listing_of_a_missing_directory_is_empty() raises:
    var host = Host("kernel-listed")
    assert_equal(len(listed(host.root.join("nothing"))), 0)
    put(host.root, "file", "x")
    var raised = False
    try:
        _ = listed(host.root.join("file"))
    except e:
        raised = True
        assert_true(e.kind != IoError.NOT_FOUND)
    assert_true(raised)
    host.alive()


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
