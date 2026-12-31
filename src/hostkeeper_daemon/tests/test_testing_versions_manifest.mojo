# =============================================================================
# test_testing_versions_manifest.mojo -- the entry `testing_versions.entry_of` builds from the TOML text of a manifest: its hook
# bounds, its optional hook fields, its tables that are not tables and its params.
# =============================================================================
#
# The port of the manifest reading of crates/hostkeeper-daemon/tests/support/versions.rs (`entry_of`); the Rust has no test of its
# own for it (it is a helper of the daemon's tests), so each test below asserts what the Mojo reader does with the manifests the
# daemon's tests write and with the ones they could write by mistake.
# Not ported: none. The version directories `Versions` makes are exercised by the tests that use them (test_archive_versions.mojo).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_daemon.testing_versions import INSTALLER, entry_of


# The error text of `entry_of` of `manifest`, or "" when it builds an entry.
def _error_of(manifest: String) -> String:
    try:
        _ = entry_of("web", "1.0.0", manifest)
    except e:
        return String(e)
    return String()


# Proves a bound of the step table that is not there, or is not an integer, is 0 (and `verify_deadline_secs` the same), a bound
# that is there is kept, and `uninstall` is kept only when given. Catches a missing bound read as an error or as another bound.
def test_a_missing_or_non_integer_bound_is_zero() raises:
    var text = String(
        'min_hostkeeper = "0.1.0"\n[hook]\ncommand = ["bin/hook"]\nverify_deadline_secs = "soon"\n'
        + "[hook.timeout_secs]\nprepare = 10\ncutover = \"later\"\nrollback = 7\ncleanup = 9\nuninstall = 5\n"
    )
    var made = entry_of("web", "1.0.0", text)
    assert_true(made.hook)
    ref hook = made.entry.manifest.value().hook.value()
    assert_equal(hook.verify_deadline_secs, UInt64(0))
    ref bounds = hook.timeout_secs.value()
    assert_equal(bounds.prepare, UInt64(10))
    assert_equal(bounds.cutover, UInt64(0))
    assert_equal(bounds.verify, UInt64(0))
    assert_equal(bounds.rollback, UInt64(7))
    assert_equal(bounds.cleanup, UInt64(9))
    assert_equal(bounds.uninstall.value(), UInt64(5))


# Proves a negative bound is an error naming it, in the exact text, and a bound of 0 is not. Catches a negative bound wrapped to a
# huge unsigned one.
def test_a_negative_bound_is_an_error() raises:
    var text = String('[hook]\ncommand = ["bin/hook"]\n[hook.timeout_secs]\nprepare = -1\n')
    assert_equal(_error_of(text), "a bound that is negative: -1")
    var zero = String('[hook]\ncommand = ["bin/hook"]\n[hook.timeout_secs]\nprepare = 0\n')
    assert_equal(_error_of(zero), "")


# Proves the integers `promotion_ceiling_secs`, `cleanup_retries` and `rollback_defer_secs` of the hook are kept, and the strings
# `boot`, `drain` and `resume` too. Catches an optional field of the hook that is dropped.
def test_the_optional_hook_fields_are_kept() raises:
    var text = String(
        '[hook]\ncommand = ["bin/hook"]\nverify_deadline_secs = 30\npromotion_ceiling_secs = 400\ncleanup_retries = 3\n'
        + 'rollback_defer_secs = 11\nboot = "boot-step"\ndrain = "drain-step"\nresume = "resume-step"\n'
    )
    var made = entry_of("web", "1.0.0", text)
    ref hook = made.entry.manifest.value().hook.value()
    assert_equal(hook.verify_deadline_secs, UInt64(30))
    assert_equal(hook.promotion_ceiling_secs.value(), UInt64(400))
    assert_equal(hook.cleanup_retries.value(), UInt32(3))
    assert_equal(hook.rollback_defer_secs.value(), UInt64(11))
    assert_equal(hook.boot.value(), "boot-step")
    assert_equal(hook.drain.value(), "drain-step")
    assert_equal(hook.resume.value(), "resume-step")
    assert_equal(len(hook.command), 1)
    assert_equal(hook.command[0], "/usr/lib/web/hostkeeper-hook")


# Proves an optional hook field of the wrong type (a string for an integer, a boolean, a float, a number or a list for a string) is
# left unset, not an error. Catches a field of the wrong type that is read as 0 or as an empty text.
def test_an_optional_hook_field_of_the_wrong_type_is_unset() raises:
    var text = String(
        '[hook]\ncommand = ["bin/hook"]\npromotion_ceiling_secs = "soon"\ncleanup_retries = true\n'
        + 'rollback_defer_secs = 1.5\nboot = 5\ndrain = ["x"]\n'
    )
    var made = entry_of("web", "1.0.0", text)
    ref hook = made.entry.manifest.value().hook.value()
    assert_false(Bool(hook.promotion_ceiling_secs))
    assert_false(Bool(hook.cleanup_retries))
    assert_false(Bool(hook.rollback_defer_secs))
    assert_false(Bool(hook.boot))
    assert_false(Bool(hook.drain))
    assert_false(Bool(hook.resume))


# Proves a `hook`, a `health`, a `params` and a `units` that are not tables, and a `min_hostkeeper` that is not a string, are read as
# if absent: no hook program, no health url, no params, no units to run and the default minimum 0.1.0. Catches a value that is not
# a table taken for one.
def test_a_table_that_is_not_a_table_is_read_as_absent() raises:
    var text = String('min_hostkeeper = 3\nhook = 1\nhealth = "x"\nparams = 2\nunits = 4\n')
    var made = entry_of("web", "1.0.0", text)
    assert_false(made.hook)
    ref manifest = made.entry.manifest.value()
    assert_equal(manifest.min_hostkeeper, "0.1.0")
    assert_false(Bool(manifest.health_url))
    assert_equal(len(manifest.params), 0)
    assert_equal(len(manifest.run), 0)
    assert_equal(String(made.entry.installer), INSTALLER)


# Proves every scalar a `[params]` table holds becomes the param of its kind (a string, an integer, a float, a boolean) under its
# key, and that the entry names the service, the version `<version>-1` and the `[health] url` and `[units] run` of the manifest.
# Catches a param read as another kind or under another key.
def test_params_become_the_params_of_their_kind() raises:
    var text = String(
        '[units]\nrun = ["web.service", "db.service"]\n[health]\nurl = "http://health.example/h"\n'
        + '[params]\nname = "web"\ncount = 3\nratio = 1.5\non = true\n'
    )
    var made = entry_of("web", "2.5.0", text)
    ref manifest = made.entry.manifest.value()
    assert_equal(len(manifest.params), 4)
    assert_equal(manifest.params["name"]._oneof0_case, 1)
    assert_equal(manifest.params["name"].text.value(), "web")
    assert_equal(manifest.params["count"]._oneof0_case, 2)
    assert_equal(manifest.params["count"].integer.value(), Int64(3))
    assert_equal(manifest.params["ratio"]._oneof0_case, 3)
    assert_equal(manifest.params["ratio"].float.value(), Float64(1.5))
    assert_equal(manifest.params["on"]._oneof0_case, 4)
    assert_true(manifest.params["on"].flag.value())
    assert_equal(manifest.package.value(), "web")
    assert_equal(made.entry.package_version.value(), "2.5.0-1")
    assert_equal(manifest.health_url.value(), "http://health.example/h")
    assert_equal(len(manifest.run), 2)
    assert_equal(manifest.run[1], "db.service")
    assert_false(made.hook)


# Proves a param that is no scalar (a list) is an error with the exact text. Catches a list param that is dropped.
def test_a_param_that_is_no_scalar_is_an_error() raises:
    assert_equal(_error_of("[params]\nlist = [1, 2]\n"), "a param that is no scalar")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
