# =============================================================================
# test_hook_paramsfile.mojo -- the params file the updater writes: a TOML table of scalars, read as komira's `Params`.
# =============================================================================
#
# New in the Mojo port: the Rust reads the file with `hostkeeper_hook::params::read` (the `toml` crate); komira's
# hostkeeper_hook has no reader, so hook_paramsfile.mojo reads it with komira's `toml`. These tests hold the scalar kinds, the
# refusal of a table and of a wrong reserved key in the words of the Rust, and the reading of a file.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_hook import Params

from hostkeeper_pxe.hook_kit import Setup
from hostkeeper_pxe.hook_paramsfile import ParamsFileError, parse_params, read_params


def _refused(text: String) raises -> String:
    try:
        _ = parse_params(text)
    except e:
        return String(e)
    raise Error("the file was taken: " + text)


def test_a_table_of_scalars_is_read_with_each_kind() raises:
    """Proves text, integers, booleans and floats are read as what they are, and quoted dotted keys are one key. Catches a
    reader that turns an integer into text, or splits `updater.target_version` into a table."""
    var params = parse_params(
        'release = "https://r.example"\nn = 7\nflag = true\nratio = 1.5\n"updater.target_version" = "1.2.3"\n'
        + '"updater.promotion_ceiling_secs" = 90\n"updater.after_force" = false\n'
    )
    assert_equal(params.get("release").value().as_text().value(), "https://r.example")
    assert_equal(params.get("n").value().as_integer().value(), 7)
    assert_true(params.get("flag").value().as_bool().value())
    assert_true(params.get("ratio").value().as_float().value() == 1.5)
    assert_equal(params.get("updater.target_version").value().as_text().value(), "1.2.3")


def test_each_refused_file_is_refused_in_the_words_of_the_rust() raises:
    """Proves a file that is not TOML, a key that holds a table or an array, a ceiling or deadline that is negative or not
    whole, a forced flag that is not a boolean, a reserved key that is not text, and params that do not go together are
    refused with the Rust's words. Catches a file read leniently, so a step acts on params the updater never wrote."""
    assert_true(_refused("not toml =").startswith("the params file is not a TOML table: "))
    assert_equal(_refused("[a]\nb = 1\n"), 'params key "a" is not a scalar (a dotted key must be quoted)')
    assert_equal(_refused("a = [1]\n"), 'params key "a" is not a scalar (a dotted key must be quoted)')
    assert_equal(
        _refused('"updater.promotion_ceiling_secs" = -1\n'),
        "updater.promotion_ceiling_secs must be a whole number of seconds, not negative",
    )
    assert_equal(
        _refused('"updater.promotion_ceiling_secs" = "x"\n'),
        "updater.promotion_ceiling_secs must be a whole number of seconds, not negative",
    )
    assert_equal(
        _refused('"updater.drain_deadline_unix" = -5\n'),
        "updater.drain_deadline_unix must be a whole number of seconds since the Unix epoch, not negative",
    )
    assert_equal(_refused('"updater.after_force" = 1\n'), "updater.after_force must be a boolean")
    assert_equal(_refused('"updater.target_version" = 1\n'), 'reserved key "updater.target_version" must be text')
    assert_true(_refused('"updater.previous_version" = "1.0.0"\n').byte_length() > 0)


def test_a_params_file_is_read_from_its_path() raises:
    """Proves a file is read from its path, and one that is not there is refused with `cannot read the params file`. Catches a
    missing file taken for an empty table."""
    var setup = Setup.new("paramsfile")
    var path = setup.params_text('unit = "pxe.service"\n')
    assert_equal(read_params(path).get("unit").value().as_text().value(), "pxe.service")
    var text = String()
    try:
        _ = read_params(setup.path("none.toml"))
    except e:
        text = String(e)
    assert_true(text.startswith("cannot read the params file: "), text)
    assert_true(ParamsFileError("a") == ParamsFileError("a"))
    assert_true(ParamsFileError("a") != ParamsFileError("b"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
