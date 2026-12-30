# =============================================================================
# test_macos_record.mojo -- the record of a service the `macos-pkg` installer installed, and its JSON form.
# =============================================================================
#
# The port of crates/hostkeeper-install/src/macos_pkg/record_tests.rs (all its tests, under the same names). The serde derive
# of the Rust is `to_json` (compact, the fields in declaration order, `pending` only when true) and `from_json` (which reads
# an absent `created_dirs` or `pending` as none, and the set sorted).
#
# New in the Mojo port: a record that is not JSON, not an object or lacks a field, and the order of `created_dirs`.
#
# No fixture file is read.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_install.macos_record import INSTALLER, PkgRecord, PkgRecordError


# Proves a settled record serialises without `pending`. Catches a `pending: false` written, which an older reader refuses.
def test_a_settled_record_serialises_without_pending() raises:
    var record = PkgRecord.new("com.example.hello", "1.2.0")
    record.add_dir("/Library/Application Support/hello")
    assert_equal(
        record.to_json(),
        '{"installer":"macos-pkg","identifier":"com.example.hello","version":"1.2.0","created_dirs":["/Library/Application'
        ' Support/hello"]}',
    )


# Proves a pending record serialises with `pending` true. Catches a pending mark that is not stored.
def test_a_pending_record_serialises_with_pending_true() raises:
    var record = PkgRecord.new("a.b", "1")
    record.pending = True
    assert_equal(
        record.to_json(),
        '{"installer":"macos-pkg","identifier":"a.b","version":"1","created_dirs":[],"pending":true}',
    )


# Proves a record without `created_dirs` or `pending` reads with their defaults. Catches a record written before they existed
# refused on read.
def test_a_record_without_created_dirs_or_pending_reads_with_their_defaults() raises:
    var record = PkgRecord.from_json('{"installer":"macos-pkg","identifier":"a.b","version":"1"}')
    assert_true(record == PkgRecord.new("a.b", "1"))


# Proves a new record names the installer and has no created directory. Catches a record with another installer's name.
def test_a_new_record_names_the_installer_and_has_no_created_directory() raises:
    var record = PkgRecord.new("a.b", "2")
    assert_equal(record.installer, INSTALLER)
    assert_equal(len(record.created_dirs), 0)
    assert_false(record.pending)


# Proves a record error displays its text. Catches a changed report text.
def test_a_record_error_displays_its_text() raises:
    assert_equal(String(PkgRecordError("disk full")), "the installed record: disk full")


# Proves the directories are kept as a set: sorted by bytes, each once, whatever the order they were added or read in. Catches
# a record whose bytes depend on the order the directories were made in.
def test_the_created_directories_are_a_sorted_set() raises:
    var record = PkgRecord.new("a.b", "1")
    record.add_dir("/b")
    record.add_dir("/a")
    record.add_dir("/b")
    assert_equal(len(record.created_dirs), 2)
    assert_equal(record.created_dirs[0], "/a")
    assert_equal(
        record.to_json(),
        '{"installer":"macos-pkg","identifier":"a.b","version":"1","created_dirs":["/a","/b"]}',
    )
    var read = PkgRecord.from_json(record.to_json())
    assert_true(read == record)
    record.remove_dir("/a")
    assert_equal(len(record.created_dirs), 1)
    assert_equal(record.created_dirs[0], "/b")


# Proves a pending record survives a round trip. Catches a pending mark lost on read.
def test_a_pending_record_reads_back_pending() raises:
    var record = PkgRecord.new("a.b", "1")
    record.pending = True
    assert_true(PkgRecord.from_json(record.to_json()).pending)


# Proves a text that is no record is refused with the installed record's words. Catches a broken store read as a record.
def test_a_text_that_is_no_record_is_refused() raises:
    var texts: List[String] = ["not json", "[1]", '{"installer":"macos-pkg","identifier":"a.b"}']
    for text in texts:
        var refused = False
        try:
            _ = PkgRecord.from_json(text)
        except e:
            refused = True
            assert_true(String(e).startswith("the installed record: "))
        assert_true(refused)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
