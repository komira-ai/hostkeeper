# =============================================================================
# hello tests: the params file (port of the tests of hook/settings.rs).
# =============================================================================
#
# What the hook reads from the params file, and each refusal: a missing key, a
# key of the wrong kind, a value out of its range, a file that is not TOML.
# Every refusal is a failure of class `environment` naming the key.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hello.settings import Units, read_settings

comptime _GOOD = 'units = "systemd"\nport = 9310\nrecord_dir = "/var/lib/hello"\n'


def _refusal(text: String) raises -> String:
    try:
        _ = read_settings(text, "/p.toml")
    except e:
        assert_equal(e.code, 1)
        assert_equal(String(e.said.class_.as_str()), "environment")
        return e.said.detail.value()
    raise Error("the params were taken")


def test_the_settings_are_read() raises:
    var s = read_settings(_GOOD + '"updater.target_version" = "2.0.0"\nother = 1\n', "/p.toml")
    assert_true(s.units == Units.SYSTEMD)
    assert_equal(s.port, 9310)
    assert_equal(s.record_dir, "/var/lib/hello")
    assert_equal(s.target_version.value(), "2.0.0")


def test_launchd_and_no_target_version() raises:
    var s = read_settings('units = "launchd"\nport = 1\nrecord_dir = "/r"\n', "/p.toml")
    assert_true(s.units == Units.LAUNCHD)
    assert_equal(s.port, 1)
    assert_false(Bool(s.target_version))


def test_a_missing_key_is_named() raises:
    assert_equal(_refusal('port = 1\nrecord_dir = "/r"\n'), 'params key "units" is missing')
    assert_equal(_refusal('units = "systemd"\nrecord_dir = "/r"\n'), 'params key "port" is missing')
    assert_equal(_refusal('units = "systemd"\nport = 1\n'), 'params key "record_dir" is missing')


def test_a_key_of_the_wrong_kind_is_named() raises:
    assert_equal(
        _refusal('units = 1\nport = 1\nrecord_dir = "/r"\n'), 'params key "units" must be text'
    )
    assert_equal(
        _refusal(_GOOD + '"updater.target_version" = 2\n'),
        'params key "updater.target_version" must be text',
    )


def test_a_value_out_of_its_range_is_refused() raises:
    assert_equal(
        _refusal('units = "openrc"\nport = 1\nrecord_dir = "/r"\n'),
        'params key "units" must be "systemd" or "launchd"',
    )
    var ports: List[String] = ["0", "65536", "-1", '"80"', "8.5"]
    for i in range(len(ports)):
        assert_equal(
            _refusal('units = "systemd"\nport = ' + ports[i] + '\nrecord_dir = "/r"\n'),
            'params key "port" must be an integer from 1 to 65535',
        )
    assert_equal(
        _refusal('units = "systemd"\nport = 1\nrecord_dir = "r"\n'),
        'params key "record_dir" must be an absolute path',
    )


def test_a_file_that_is_not_toml_is_malformed() raises:
    assert_true(_refusal("units = \n").startswith("the params file /p.toml is malformed: "))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
