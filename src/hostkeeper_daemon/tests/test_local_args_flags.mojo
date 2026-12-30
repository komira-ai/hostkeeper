# =============================================================================
# test_local_args_flags.mojo -- the flag tables of `renew` and `maintenance-hook`, and the refusals of the name readers.
# =============================================================================
#
# The Rust tests of the local verbs build their arguments directly (`RenewArgs { .. }`) and test what the verbs do (the tests
# of local_renew, pin, unpin and activate); the flag parsing is clap's. These are behaviour tests of the tables and readers of
# `local_args.mojo` that the tests of the verbs do not run: the `renew` and `maintenance-hook` tables, and the refusal of a
# service name or a version `activate_args`, `pin_args` and `unpin_args` judge once more.
#
# Deviations from the Rust: none beyond those of the module. Not ported: nothing, there is no Rust test to port.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_config.names import NameError

from hostkeeper_daemon.defaults import PKI_DIR
from hostkeeper_daemon.flag_table import Matches, read_flags
from hostkeeper_daemon.local_args import (
    HookArgs,
    RenewArgs,
    activate_args,
    hook_args,
    hook_table,
    pin_args,
    renew_args,
    renew_table,
    unpin_args,
)
from hostkeeper_daemon.settings import DEFAULT_PACKAGE_LOCK_WAIT_SECS
from hostkeeper_daemon.usage_error import UsageError

comptime _HINT = "\n\nFor more information, try '--help'.\n"
"""The tail of an error that is not a help text."""


def _words(*items: String) -> List[String]:
    """The items as a list."""
    var out = List[String]()
    for item in items:
        out.append(String(item))
    return out^


def _path(*items: String) -> List[String]:
    """The words of a command's path."""
    var out = List[String]()
    for item in items:
        out.append(String(item))
    return out^


def _activate_refused(matches: Matches) raises -> UsageError:
    """The usage error `activate_args` refuses `matches` with; the test fails when it reads them."""
    try:
        _ = activate_args(matches)
    except e:
        return e^
    raise Error("activate reads the matches")


def _pin_refused(matches: Matches) raises -> UsageError:
    """The usage error `pin_args` refuses `matches` with; the test fails when it reads them."""
    try:
        _ = pin_args(matches)
    except e:
        return e^
    raise Error("pin reads the matches")


def _unpin_refused(matches: Matches) raises -> UsageError:
    """The usage error `unpin_args` refuses `matches` with; the test fails when it reads them."""
    try:
        _ = unpin_args(matches)
    except e:
        return e^
    raise Error("unpin reads the matches")


# Proves `renew` with no flag renews the default pki directory and `--pki-dir` names another. Catches a default that is not
# applied.
def test_renew_reads_its_pki_directory() raises:
    var none = renew_args(read_flags(_words(), 0, renew_table(), "Usage: hostkeeper renew [OPTIONS]", _path("renew")))
    assert_true(none == RenewArgs(String(PKI_DIR)))
    var given = renew_args(
        read_flags(_words("--pki-dir", "/pki"), 0, renew_table(), "Usage: hostkeeper renew [OPTIONS]", _path("renew"))
    )
    assert_true(given == RenewArgs("/pki"))
    assert_equal(given.pki_dir, "/pki")


# Proves the maintenance hook's flags read to the params file and the wait, whose default is the daemon's, and leave the step
# empty for `cli_parse` to set. Catches a wait that is not read or a step set here.
def test_hook_reads_its_params_and_wait() raises:
    var usage = "Usage: hostkeeper maintenance-hook [OPTIONS] --params <PARAMS> <STEP>"
    var plain = hook_args(read_flags(_words("--params", "-"), 0, hook_table(), usage, _path("maintenance-hook")))
    assert_true(plain == HookArgs("", "-", DEFAULT_PACKAGE_LOCK_WAIT_SECS))
    var waits = hook_args(
        read_flags(
            _words("--package-lock-wait-secs=3600", "--params", "p.json"), 0, hook_table(), usage, _path("maintenance-hook")
        )
    )
    assert_true(waits == HookArgs("", "p.json", 3600))
    assert_equal(waits.package_lock_wait_secs, UInt64(3600))
    assert_true(not (waits == plain))


# Proves a wait outside 1 to 3600 is refused naming the range. Catches a hook that takes an hour and a second, or no seconds.
def test_hook_wait_out_of_range_is_refused() raises:
    var usage = "Usage: hostkeeper maintenance-hook [OPTIONS] --params <PARAMS> <STEP>"
    for value in _words("0", "3601"):
        try:
            _ = read_flags(
                _words("--params", "p", "--package-lock-wait-secs", value), 0, hook_table(), usage, _path("maintenance-hook")
            )
        except e:
            assert_equal(
                String(e),
                "error: invalid value '"
                + value
                + "' for '--package-lock-wait-secs <PACKAGE_LOCK_WAIT_SECS>': "
                + value
                + " is not in 1..=3600"
                + String(_HINT),
            )
            continue
        raise Error("a wait of " + value + " is accepted")


# Proves the readers of `activate`, `pin` and `unpin` refuse a service name or a version the matches hold that is not one (as a
# `Matches` built by hand can), with the text clap gives for a value parser's refusal, naming the flag and its value name. Catches
# a name read unchecked.
def test_name_readers_refuse_bad_names() raises:
    var bad_service = Matches()
    bad_service.put("--service", "a/b")
    bad_service.put("--version", "1.0.0")
    var service_text = (
        "error: invalid value 'a/b' for '--service <SERVICE>': " + String(NameError.service("a/b")) + String(_HINT)
    )
    var bad_version = Matches()
    bad_version.put("--service", "web")
    bad_version.put("--version", "1/0")
    var version_text = (
        "error: invalid value '1/0' for '--version <VERSION>': " + String(NameError.version("1/0")) + String(_HINT)
    )
    assert_equal(String(_activate_refused(bad_service)), service_text)
    assert_equal(String(_pin_refused(bad_service)), service_text)
    assert_equal(String(_unpin_refused(bad_service)), service_text)
    assert_equal(String(_activate_refused(bad_version)), version_text)
    assert_equal(String(_pin_refused(bad_version)), version_text)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
