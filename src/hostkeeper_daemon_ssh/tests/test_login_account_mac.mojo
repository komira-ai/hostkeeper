# =============================================================================
# test_login_account_mac.mojo -- the account of a Mac: its one local administrator, found through a scripted `dscl`.
# =============================================================================
#
# Ports the tests of crates/hostkeeper-daemon/src/login_account_tests.rs that pick the account among the users `dscl` lists:
# who is left out, who is hidden, and none or two. `dscl` is `ArgsToolRunner` (testing_tools), a scripted tool that answers by
# its arguments; no real directory service is read.
#
# Ported: a_mac_takes_its_one_local_administrator, a_mac_leaves_out_system_accounts_and_non_members,
# a_mac_leaves_out_a_hidden_account, a_mac_leaves_out_an_account_dscl_marks_hidden_with_the_native_prefix,
# a_mac_with_no_administrator_or_with_two_is_refused.
# Not ported: nothing of this group. The other tests of login_account_tests.rs are in test_login_account_linux.mojo and
# test_login_account_dscl.mojo.
#
# Deviations from the Rust: the three `dscl` reads are held as the lists of arguments the Rust holds, and every call is also kept
# with its program (`/usr/bin/dscl`) and its deadline, which `a_mac_takes_its_one_local_administrator` asserts. The Rust fake keys
# its answers by argument list too, so the scripted `always` answers are the same.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_daemon_ssh.login_account import Account, AccountError, MacAdmin, dscl_value, is_hidden
from hostkeeper_daemon_ssh.mac_tools import DSCL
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

comptime DEADLINE: UInt64 = 30


def _admin(dscl: ArgsToolRunner) -> MacAdmin[ArgsToolRunner]:
    """The source over `dscl`."""
    return MacAdmin(dscl.copy(), DEADLINE)


def _three_reads(dscl: ArgsToolRunner, name: String) raises:
    """Asserts the three reads asked were the list, the admins and the record of `name`, in this order."""
    var calls = dscl.arg_lists()
    assert_equal(len(calls), 3)
    assert_equal(calls[0], dscl_list_args())
    assert_equal(calls[1], dscl_admins_args())
    assert_equal(calls[2], dscl_user_args(name))


# Proves the one local administrator is found: its name, uid, primary group and home are read, and the three `dscl` reads are the
# ones asked, in order, of the program `dscl` with the deadline the source was given. Catches a source that reads another record,
# in another order, or that takes a field from the wrong key.
def test_a_mac_takes_its_one_local_administrator() raises:
    var dscl = mac_dscl("root 0\ndaemon 1\nalice 501\n", "GroupMembership: root alice\n", [Record("alice", ALICE)])
    var source = _admin(dscl)
    assert_equal(source.login_account(), Account("alice", 501, 20, "/Volumes/homes/alice"))
    _three_reads(dscl, "alice")
    for call in dscl.calls():
        assert_equal(call.program, DSCL)
        assert_equal(call.deadline_secs, DEADLINE)


# Proves who is left out: a uid under 501, a name that starts with `_`, a user that is not in `admin`, and a line that is not `name
# uid`; only the one that passes every rule has its record read. Catches a rule dropped (a system account taken, a non-admin taken)
# and a malformed line that stops the listing.
def test_a_mac_leaves_out_system_accounts_and_non_members() raises:
    var dscl = mac_dscl(
        "root 0\n_spotlight 600\ncarol 502\ndave 500\nbroken\nerin notanumber\nalice 501\n",
        "GroupMembership: root _spotlight dave erin alice\n",
        [Record("alice", ALICE)],
    )
    assert_equal(_admin(dscl).login_account().name, "alice")
    _three_reads(dscl, "alice")


# Proves a hidden account is left out, however `dscl` spells hidden (1, YES, true, in any case), and one marked 0 or with no such
# key is not hidden. Catches a hidden administrator counted as visible, a spelling not read, and `0` read as hidden.
def test_a_mac_leaves_out_a_hidden_account() raises:
    var spellings = ["1", "YES", "yes", "true", "True"]
    for hidden in spellings:
        var record = "NFSHomeDirectory: /Volumes/homes/bob\nPrimaryGroupID: 20\nIsHidden: " + hidden + "\n"
        var dscl = mac_dscl(
            "alice 501\nbob 502\n", "GroupMembership: alice bob\n", [Record("alice", ALICE), Record("bob", record.copy())]
        )
        assert_equal(_admin(dscl).login_account().name, "alice", hidden)
    var record = "NFSHomeDirectory: /Volumes/homes/bob\nPrimaryGroupID: 21\nIsHidden: 0\n"
    var dscl = mac_dscl("bob 502\n", "GroupMembership: bob\n", [Record("bob", record.copy())])
    assert_equal(_admin(dscl).login_account().gid, 21)


# Proves a hidden administrator is left out on macOS 27, whose `dscl -read` writes the key with its native prefix, as read on a
# farm Mac (`dsAttrTypeNative:IsHidden: 1`, before the other keys): the Mac's one visible administrator is still the login account,
# where two would leave the operator keys with none. Catches a prefixed key read as absent, so a hidden account counts as visible.
def test_a_mac_leaves_out_an_account_dscl_marks_hidden_with_the_native_prefix() raises:
    var record = "dsAttrTypeNative:IsHidden: 1\nNFSHomeDirectory: /Volumes/homes/bob\nPrimaryGroupID: 20\n"
    var dscl = mac_dscl(
        "alice 501\nbob 502\n", "GroupMembership: alice bob\n", [Record("alice", ALICE), Record("bob", record.copy())]
    )
    assert_equal(_admin(dscl).login_account().name, "alice")
    assert_true(is_hidden("dsAttrTypeNative:IsHidden: 1\nRecordName: bob\n"))
    assert_false(is_hidden("dsAttrTypeNative:IsHidden: 0\nRecordName: bob\n"))
    var joined = dscl_value("dsAttrTypeNative:IsHidden:\n 1\nRecordName: bob\n", "IsHidden")
    assert_true(Bool(joined))
    assert_equal(joined.value(), "1")
    assert_false(Bool(dscl_value("dsAttrTypeNative:Other: 1\n", "IsHidden")))


# Proves a Mac with no administrator the rule picks is refused, and one with two is refused with their number; neither reason
# holds a name. Catches a count that is wrong, a refusal that is a failure, and a reason that names an account.
def test_a_mac_with_no_administrator_or_with_two_is_refused() raises:
    var none = mac_dscl("root 0\nalice 501\n", "GroupMembership: root\n", List[Record]())
    assert_equal(
        account_error(_admin(none)),
        AccountError.refused("no local administrator account: uid 501 or more, in admin, not hidden"),
    )
    var bob = "NFSHomeDirectory: /Volumes/homes/bob\nPrimaryGroupID: 20\n"
    var two = mac_dscl(
        "alice 501\nbob 502\n", "GroupMembership: alice bob\n", [Record("alice", ALICE), Record("bob", bob.copy())]
    )
    assert_equal(
        account_error(_admin(two)),
        AccountError.refused("2 local administrator accounts: the managed block takes exactly one"),
    )


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
