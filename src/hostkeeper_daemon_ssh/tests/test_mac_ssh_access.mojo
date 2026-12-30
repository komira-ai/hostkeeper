# =============================================================================
# test_mac_ssh_access.mojo -- the ssh access group of a Mac: the login account added only when the group exists and lacks it, and
# `ensure` over both steps.
# =============================================================================
#
# Ports the tests of crates/hostkeeper-daemon/src/mac_ssh_tests.rs about `ensure_access` and `ensure`: the three programs are
# scripted tools (`ArgsToolRunner`, held by `MacRig` of testing_tools), and the tests assert the exact arguments each step runs them
# with and the lines it logs. Nothing of a real Mac is touched.
#
# Ported: a_mac_with_no_access_group_needs_nothing, a_member_of_the_access_group_needs_nothing,
# an_account_that_is_not_a_member_is_added_to_the_access_group, a_failing_access_group_step_is_an_error_without_the_account,
# ensure_runs_remote_login_then_the_access_group.
# Not ported: nothing of this group. The other tests of mac_ssh_tests.rs are in test_mac_ssh_remote_login.mojo.
#
# Deviations from the Rust: a tool with no answer for a call fails with `no answer` (testing_tools), where the Rust fake says `the
# fake has no answer`, so the reason of the group read that cannot be run ends with that text. The Rust `matches!` on the error of
# `ensure` is the `kind` of the error here.
# =============================================================================

from std.testing import TestSuite, assert_equal

from hostkeeper_daemon_maintenance.tool_runner import ToolOutput

from hostkeeper_daemon_ssh.mac_ssh import MacSshError
from hostkeeper_daemon_ssh.testing_tools import (
    LOADED,
    MacRig,
    add_args,
    alice,
    enable_args,
    group_read_args,
    print_args,
)


def _same(actual: List[List[String]], expected: List[List[String]]) raises:
    """Asserts the calls made are the ones expected, each list of arguments in order."""
    assert_equal(len(actual), len(expected))
    for i in range(len(expected)):
        assert_equal(actual[i], expected[i])


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    for b in text.as_bytes():
        out.append(b)
    return out^


def _access_group(error: MacSshError, reason: String) raises:
    """Asserts `error` is an access group error with `reason`, reading as `the login account is not allowed to use ssh: <reason>`."""
    assert_equal(error.kind, MacSshError.ACCESS_GROUP)
    assert_equal(error.reason, reason)
    assert_equal(String(error), "the login account is not allowed to use ssh: " + reason)


# Proves a Mac with no `com.apple.access_ssh` group (dscl says eDSRecordNotFound, or -14136, on its standard error or its standard
# output) needs nothing: every account may use ssh, and no group is edited. Catches a missing group that is an error or is created,
# and a mark looked for in the standard error alone.
def test_a_mac_with_no_access_group_needs_nothing() raises:
    var said_all = [
        "<dscl_cmd> DS Error: -14136 (eDSRecordNotFound)\n",
        "something eDSRecordNotFound\n",
        "DS Error: -14136\n",
    ]
    for said in said_all:
        var rig = MacRig()
        rig.dscl.always(group_read_args(), ToolOutput.exit(56, said))
        rig.access(alice())
        _same(rig.dscl.arg_lists(), [group_read_args()])
        assert_equal(len(rig.dseditgroup.calls()), 0)
        assert_equal(len(rig.lines()), 0)
    var rig = MacRig()
    rig.dscl.always(
        group_read_args(), ToolOutput(Optional[Int](56), _bytes("-14136 on standard output\n"), List[UInt8]())
    )
    rig.access(alice())
    assert_equal(len(rig.dseditgroup.calls()), 0)


# Proves an account that is among the members of the group needs nothing: no group is edited and nothing is logged. Catches a
# member added again.
def test_a_member_of_the_access_group_needs_nothing() raises:
    var rig = MacRig()
    rig.dscl.always(group_read_args(), ToolOutput.success("GroupMembership: bob alice\n"))
    rig.access(alice())
    assert_equal(len(rig.dseditgroup.calls()), 0)
    assert_equal(len(rig.lines()), 0)


# Proves an account that is not a member is added with exactly `dseditgroup -o edit -a <name> -t user com.apple.access_ssh` and the
# change is logged without the name; a name that only starts like a member's is not a member. Catches a membership test by prefix,
# other arguments, and a log line that names the account.
def test_an_account_that_is_not_a_member_is_added_to_the_access_group() raises:
    var records = ["GroupMembership: bob aliceb\n", "No such key: GroupMembership\n"]
    for record in records:
        var rig = MacRig()
        rig.dscl.always(group_read_args(), ToolOutput.success(record))
        rig.dseditgroup.always(add_args(), ToolOutput.success(""))
        rig.access(alice())
        _same(rig.dseditgroup.arg_lists(), [add_args()])
        assert_equal(rig.lines(), [String("operator keys: the login account added to com.apple.access_ssh")])


# Proves a `dseditgroup` that fails, a group read that fails for another reason, and one that cannot be run are errors naming the
# step and the exit code, never the account: the group read keeps the first line of the standard error, `dseditgroup` (whose
# arguments name the account) does not. Catches a `dseditgroup` reason that carried the tool's standard error, which may name the
# account.
def test_a_failing_access_group_step_is_an_error_without_the_account() raises:
    var rig = MacRig()
    rig.dscl.always(group_read_args(), ToolOutput.success("GroupMembership: bob\n"))
    rig.dseditgroup.always(add_args(), ToolOutput.exit(66, "not authorized\n"))
    _access_group(
        rig.access_error(alice()), "dseditgroup add to the ssh access group failed with exit code 66"
    )
    assert_equal(len(rig.lines()), 0)

    var rig2 = MacRig()
    rig2.dscl.always(group_read_args(), ToolOutput.exit(70, "dscl broke\n"))
    _access_group(rig2.access_error(alice()), "dscl read of the ssh access group failed with exit code 70: dscl broke")

    var rig3 = MacRig()
    _access_group(rig3.access_error(alice()), "dscl read of the ssh access group could not be run: no answer")


# Proves `ensure` makes sure of Remote Login first and then of the account, and stops at the first error without running the second
# step. Catches the steps in the other order, and an access step run after Remote Login failed.
def test_ensure_runs_remote_login_then_the_access_group() raises:
    var rig = MacRig()
    rig.launchctl.always(print_args(), ToolOutput.success(LOADED))
    rig.dscl.always(group_read_args(), ToolOutput.success("GroupMembership: alice\n"))
    rig.ensure(alice())
    _same(rig.launchctl.arg_lists(), [print_args()])
    _same(rig.dscl.arg_lists(), [group_read_args()])

    var rig2 = MacRig()
    rig2.launchctl.always(print_args(), ToolOutput.exit(1, ""))
    rig2.launchctl.always(enable_args(), ToolOutput.exit(1, ""))
    var error = rig2.ensure_error(alice())
    assert_equal(error.kind, MacSshError.REMOTE_LOGIN)
    assert_equal(len(rig2.dscl.calls()), 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
