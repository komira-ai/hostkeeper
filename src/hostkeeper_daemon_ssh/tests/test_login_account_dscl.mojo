# =============================================================================
# test_login_account_dscl.mojo -- what `dscl` writes read as values, and a `dscl` that fails, for the account of a Mac.
# =============================================================================
#
# Ports the tests of crates/hostkeeper-daemon/src/login_account_tests.rs about the text `dscl` writes (continuation lines, an
# absent key, a record without a home or a group) and about a `dscl` that exits non-zero, cannot be run, times out or is killed.
# `dscl` is `ArgsToolRunner` (testing_tools); no real directory service is read.
#
# Ported: dscl_values_are_read_with_their_continuation_lines, a_record_with_no_home_or_group_fails,
# a_dscl_that_fails_fails_the_account_with_its_exit_code.
# Not ported: nothing of this group. The other tests of login_account_tests.rs are in test_login_account_linux.mojo and
# test_login_account_mac.mojo.
#
# Deviations from the Rust: a tool that cannot be run is `ToolFailure.spawn(why)` and one that times out `ToolFailure.timed_out()`
# (the Rust `LaunchctlError::Spawn { args, why }` and `TimedOut { args }`; the failure holds no arguments here, and the reasons
# never held them). A tool ended by a signal is `ToolOutput.signaled()`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_daemon_maintenance.tool_runner import ToolFailure, ToolOutput

from hostkeeper_daemon_ssh.login_account import AccountError, MacAdmin, dscl_value, group_members
from hostkeeper_daemon_ssh.testing_tools import (
    ArgsToolRunner,
    Record,
    account_error,
    dscl_admins_args,
    dscl_list_args,
    dscl_user_args,
    mac_dscl,
)

comptime ALICE = "NFSHomeDirectory: /Volumes/homes/alice\nPrimaryGroupID: 20\nNo such key: IsHidden\n"
"""The record of alice, a visible administrator."""


def _admin(dscl: ArgsToolRunner) -> MacAdmin[ArgsToolRunner]:
    """The source over `dscl`."""
    return MacAdmin(dscl.copy(), 30)


def _alice_mac() -> ArgsToolRunner:
    """A `dscl` with alice as the one administrator."""
    return mac_dscl("alice 501\n", "GroupMembership: alice\n", [Record("alice", ALICE)])


def _value_is(text: String, key: String, expected: String) raises:
    """Asserts `dscl_value` of `key` in `text` is `expected`."""
    var value = dscl_value(text, key)
    assert_true(Bool(value))
    assert_equal(value.value(), expected)


# Proves the group's members and a record's values are read whether `dscl` writes them after the key, on the lines that follow (each
# starting with a space), or on the next line; a key it says is absent has no value. Catches a continuation line not joined, a value
# that runs on into the next key, and an absent key that reads as an empty value.
def test_dscl_values_are_read_with_their_continuation_lines() raises:
    var dscl = mac_dscl(
        "alice 501\n",
        "GroupMembership: root\n alice\n daemon\nNext: line\n",
        [Record("alice", "NFSHomeDirectory:\n /Volumes/homes/alice\nPrimaryGroupID: 20\nIsHidden:\n 0\n")],
    )
    assert_equal(_admin(dscl).login_account().home, "/Volumes/homes/alice")
    assert_equal(len(dscl.calls()), 3)
    assert_equal(group_members("GroupMembership:\n root alice\n"), [String("root"), String("alice")])
    assert_equal(len(group_members("No such key: GroupMembership\n")), 0)
    _value_is("Key: a\n\tb\nOther: c\n", "Key", "a b")
    assert_false(Bool(dscl_value("Other: c\n", "Key")))
    _value_is("Key:\nOther: c\n", "Key", "")


# Proves a candidate whose record has no home or no primary group fails (a tool answered something this cannot use), never refuses.
# Catches a record with no home or group that is refused or that gives an account with an empty field, a relative home taken, and
# a group that is not a number taken.
def test_a_record_with_no_home_or_group_fails() raises:
    var failed = AccountError.failed(
        "dscl did not give the home directory and the primary group of an administrator account"
    )
    var records = [
        "PrimaryGroupID: 20\nNo such key: IsHidden\n",
        "NFSHomeDirectory: relative\nPrimaryGroupID: 20\n",
        "NFSHomeDirectory: /Volumes/homes/alice\n",
        "NFSHomeDirectory: /Volumes/homes/alice\nPrimaryGroupID: staff\n",
    ]
    for record in records:
        var dscl = mac_dscl("alice 501\n", "GroupMembership: alice\n", [Record("alice", record.copy())])
        assert_equal(account_error(_admin(dscl)), failed, record)


# Proves a `dscl` that exits non-zero, cannot be run, times out or is killed fails with the step and the exit code; the steps that
# name no account add the first line of the standard error, and the read of a user record, whose arguments name the account, never
# does. Catches a reason that carried the tool's standard error for an account's record, which names the account, to the coordinator.
def test_a_dscl_that_fails_fails_the_account_with_its_exit_code() raises:
    var dscl = _alice_mac()
    dscl.always(dscl_list_args(), ToolOutput.exit(70, "dscl_cmd: no list\nsecond line\n"))
    assert_equal(
        account_error(_admin(dscl)), AccountError.failed("dscl list of users failed with exit code 70: dscl_cmd: no list")
    )

    dscl = _alice_mac()
    dscl.always(dscl_admins_args(), ToolOutput.exit(56, ""))
    assert_equal(
        account_error(_admin(dscl)), AccountError.failed("dscl read of the admin group failed with exit code 56")
    )

    dscl = _alice_mac()
    dscl.always(dscl_user_args("alice"), ToolOutput.exit(56, "record alice is gone\n"))
    var error = account_error(_admin(dscl))
    assert_equal(error.kind, AccountError.FAILED)
    assert_equal(error.reason, "dscl read of a user record failed with exit code 56")

    dscl = _alice_mac()
    dscl.always_failure(dscl_user_args("alice"), ToolFailure.spawn("no such program"))
    assert_equal(
        account_error(_admin(dscl)), AccountError.failed("dscl read of a user record could not be run: no such program")
    )

    dscl.always_failure(dscl_user_args("alice"), ToolFailure.timed_out())
    assert_equal(
        account_error(_admin(dscl)),
        AccountError.failed("dscl read of a user record did not finish within its deadline"),
    )

    dscl.always(dscl_user_args("alice"), ToolOutput.signaled())
    assert_equal(
        account_error(_admin(dscl)), AccountError.failed("dscl read of a user record was ended by a signal")
    )


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
