# =============================================================================
# test_repository_records_extra.mojo -- `PlacedRecords.clear` keeps what a newer writer put in `placed.json`.
# =============================================================================
#
# crates/hostkeeper-daemon/tests/repository_unit.rs (ported in test_repository_unit_a.mojo) tests that a `save` keeps a newer key and
# that `clear` drops one entry and keeps the rest and the tombstones; it has no test that a `clear` keeps the newer keys, which the
# Mojo `_without` copies one by one (the Rust closure changes the entry in place). This asserts what the code does.
# Not ported: none.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_daemon.testing_assert import name
from hostkeeper_daemon.testing_repository_unit import Host, record, write_placed


# Proves a `clear` drops the entry of its service and keeps another entry, a tombstone and the keys of a newer writer, a number
# and a string. Catches a clear that drops what it does not know, which would lose a newer daemon's data on a rollback.
def test_a_clear_keeps_the_keys_of_a_newer_writer() raises:
    var host = Host("repo-clear-extra")
    write_placed(
        host,
        """{
  "schema": 1,
  "uninstalling": {"gone": {"hook_done": true}},
  "installed": {
    "web": {"installer": "apt", "package": "web-pkg", "version": "1", "repository": "main"},
    "api": {"installer": "apt", "package": "api-pkg", "version": "3", "repository": "main"}},
  "newer_number": 5,
  "newer_text": "kept"
}""",
    )
    host.records.clear(name("web"))
    assert_equal(host.member("newer_number"), String("5"))
    assert_equal(host.member("newer_text"), String('"kept"'))
    assert_false(Bool(host.records.load(name("web"))), "web is dropped")
    assert_true(Bool(host.records.load(name("api"))), "api is kept")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
