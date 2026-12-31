# =============================================================================
# test_boot_params_declared.mojo -- the params of a `boot` step: the manifest's own `[params]` table as scalars, plus the two
# keys the daemon adds.
# =============================================================================
#
# Ports nothing whole: the Rust has no unit test of `boot_params` (its boot-step tests, test_boot_steps.mojo, run it with the
# manifest's scalars). These tests assert what the code does: the params of a `boot` step hold the manifest's scalars,
# `updater.staged_release` (the package directory) and `updater.target_version`; the two refusals (a manifest the daemon accepted
# never holds them) are tested against a manifest value built by hand.
#
# Deviations from the Rust: the table is a `TomlValue` set in a hand-built `Manifest` (the Rust holds a `toml::Table`), so a
# value that is not a table can be given too; the error is the `BootText` of the module. Not ported: the Rust's checks of the
# values of the reserved keys, which read the text of a params file (no counterpart here: the table holds no reserved key).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_config.hostkeeper_version import HostkeeperVersion
from hostkeeper_config.manifest import FileEntry, Hook, Manifest, Timeouts
from hostkeeper_config.names import ServiceName, Version
from hostkeeper_config.platform import Platform
from hostkeeper_hook import STAGED_RELEASE_KEY, TARGET_VERSION_KEY, Scalar
from toml import TomlValue, parse_toml

from hostkeeper_daemon.boot_params import boot_params


# A manifest of `web` at 1.0.0 whose `[params]` is `params`.
def _manifest(params: TomlValue) raises -> Manifest:
    var timeouts = Timeouts(
        Optional[UInt64](), UInt64(1), UInt64(1), UInt64(1), UInt64(1), Optional[UInt64]()
    )
    var hook = Hook(
        List[String](),
        Optional[String](),
        Optional[String](),
        Optional[String](),
        UInt64(1),
        Optional[UInt64](),
        UInt32(0),
        timeouts,
        Optional[UInt64](),
    )
    return Manifest(
        ServiceName.parse("web"),
        Version.parse("1.0.0"),
        Platform.current(),
        HostkeeperVersion.parse("0.1.0"),
        hook^,
        List[String](),
        List[String](),
        Optional[String](),
        List[FileEntry](),
        params.copy(),
    )


def _table(text: String) raises -> Manifest:
    return _manifest(parse_toml(text.as_bytes()))


# The text `boot_params` refuses the manifest with; the test fails when it does not refuse.
def _refused(manifest: Manifest) raises -> String:
    var version = Version.parse("1.2.3")
    try:
        _ = boot_params(manifest, "/pkg/web", version)
    except bad:
        return String(bad)
    raise Error("boot_params did not refuse the manifest")


# Proves the params of a `boot` step hold each scalar of the manifest's table (a boolean, an integer, a float and a string)
# unchanged, and the two keys the daemon adds: the package directory as `updater.staged_release` and the version as
# `updater.target_version`. Catches a walk that drops a kind of scalar, or one that leaves out a key the hook reads.
def test_the_params_hold_the_manifests_scalars_and_the_release_and_version() raises:
    var manifest = _table('flag = true\ncount = 7\nratio = 1.5\nname = "x"\n')
    var params = boot_params(manifest, "/pkg/web", Version.parse("1.2.3"))
    assert_true(params.get("flag").value() == Scalar.boolean(True))
    assert_true(params.get("count").value() == Scalar.integer(Int64(7)))
    assert_true(params.get("ratio").value() == Scalar.float(1.5))
    assert_true(params.get("name").value() == Scalar.text("x"))
    assert_true(params.get(STAGED_RELEASE_KEY).value() == Scalar.text("/pkg/web"))
    assert_true(params.get(TARGET_VERSION_KEY).value() == Scalar.text("1.2.3"))
    assert_true(not Bool(params.get("absent")))


# Proves a manifest with no `[params]` table content gives the two daemon keys alone. Catches a walk that needs a key.
def test_an_empty_table_gives_the_two_daemon_keys_alone() raises:
    var params = boot_params(_table(""), "/pkg/web", Version.parse("2.0.0"))
    assert_true(params.get(STAGED_RELEASE_KEY).value() == Scalar.text("/pkg/web"))
    assert_true(params.get(TARGET_VERSION_KEY).value() == Scalar.text("2.0.0"))
    assert_true(not Bool(params.get("flag")))


# Proves a value that is not a scalar is refused naming its key, and that when two are not scalars the first in byte order is
# named whatever the order the table was written in: an array written first and an inline table written second, the inline
# table's key sorts first. Catches a refusal that names the last, or the first written, key.
def test_a_value_that_is_not_a_scalar_is_refused_naming_the_first_key_in_byte_order() raises:
    var manifest = _table("zeta = [1, 2]\nmid = 3\nalpha = { x = 1 }\n")
    assert_equal(_refused(manifest), 'params key "alpha" is not a scalar (a dotted key must be quoted)')


# Proves a dotted key written without quotes (a table in TOML) is refused as not a scalar, naming its first label. Catches a
# dotted key read as a name in the `updater.` namespace.
def test_an_unquoted_dotted_key_is_a_table_and_refused_as_not_a_scalar() raises:
    var manifest = _table("updater.run_id = 1\n")
    assert_equal(_refused(manifest), 'params key "updater" is not a scalar (a dotted key must be quoted)')


# Proves a quoted key of the `updater.` namespace is refused naming it, the first in byte order of two. Catches a manifest
# that writes a key only the updater writes into a hook's params.
def test_a_key_in_the_updater_namespace_is_refused_naming_the_first_in_byte_order() raises:
    var manifest = _table('"updater.run_id" = "x"\n"updater.a" = 1\nfine = true\n')
    assert_equal(
        _refused(manifest),
        'params key "updater.a" is in the namespace `updater.`, which only the updater writes',
    )


# Proves a `[params]` that is not a table is refused with the text of the TOML error, not read as empty. Catches a manifest value
# of the wrong kind that gives a hook empty params.
def test_params_that_are_not_a_table_are_refused_with_the_toml_error() raises:
    var wrong = TomlValue(integer=Int64(5))
    var expected = String()
    try:
        _ = wrong.keys()
    except e:
        expected = String(e)
    assert_true(expected.byte_length() > 0)
    assert_equal(_refused(_manifest(wrong)), expected)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
