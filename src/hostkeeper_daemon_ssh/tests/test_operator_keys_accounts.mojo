# =============================================================================
# test_operator_keys_accounts.mojo -- `HostAccounts`, the account source `at_host` gives the operator keys sink.
# =============================================================================
#
# The Rust `at_host` boxes `LinuxRoot` or `MacAdmin` as a `Box<dyn AccountSource>`, so the Rust has no type of its own to test here;
# `HostAccounts` is the Mojo stand-in for that box (see operator_keys.mojo), and these tests hold it to answering what the source it
# holds answers. Its Linux side reads a passwd file in a scratch directory and its Mac side a scripted `dscl`; no real passwd file
# is read and no tool is run.
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal

from hostkeeper_steps._sys import join, write_private
from hostkeeper_steps.fakes import scratch

from hostkeeper_daemon_ssh.login_account import Account, AccountError, LinuxRoot, MacAdmin
from hostkeeper_daemon_ssh.operator_keys import HostAccounts
from hostkeeper_daemon_ssh.testing_tools import ArgsToolRunner, Record, account_error, dscl_user_args, mac_dscl

comptime ROOT_LINE = "daemon:x:1:1:daemon:/usr/sbin:/usr/sbin/nologin\nroot:x:0:0:root:/root:/bin/bash\n"
"""A passwd file whose root line is the account `root`, uid 0, group 0, home `/root`."""

comptime ALICE = "NFSHomeDirectory: /Volumes/homes/alice\nPrimaryGroupID: 20\nNo such key: IsHidden\n"
"""The record of alice, a visible administrator."""


def _root(dir: String, text: String) raises -> LinuxRoot:
    """The Linux source of a passwd file with `text`, written in `dir`."""
    var path = join(dir, "passwd")
    write_private(path, text.as_bytes())
    return LinuxRoot(path)


def _alice_dscl() -> ArgsToolRunner:
    """A `dscl` whose one local administrator is alice, uid 501."""
    return mac_dscl("root 0\nalice 501\n", "GroupMembership: root alice\n", [Record("alice", ALICE)])


# Proves the Linux source of a host answers the whole account of the passwd file's root line: name, uid, group and home. Catches a
# source that answers another account, drops a field, or asks the Mac side on a Linux host.
def test_a_linux_host_accounts_answers_the_root_of_its_passwd_file() raises:
    var dir = scratch(test_tmpdir(), "ha_linux")
    var accounts = HostAccounts[ArgsToolRunner].linux(_root(dir, ROOT_LINE))
    assert_equal(accounts.login_account(), Account("root", 0, 0, "/root"))


# Proves the Linux source passes the passwd file's refusal through as it is, kind and reason. Catches a refusal turned into a
# failure (the sink would try the set again on every heartbeat) or one whose reason is lost.
def test_a_linux_host_accounts_passes_a_refusal_through() raises:
    var dir = scratch(test_tmpdir(), "ha_linux_refused")
    var accounts = HostAccounts[ArgsToolRunner].linux(_root(dir, "daemon:x:1:1::/:/bin/sh\n"))
    assert_equal(account_error(accounts), AccountError.refused("the passwd file has no root account"))


# Proves the Mac source of a host answers the whole account of the one local administrator `dscl` finds, and reads that record.
# Catches a Mac source that answers another account, drops a field, or never asks `dscl`.
def test_a_mac_host_accounts_answers_its_one_local_administrator() raises:
    var dscl = _alice_dscl()
    var accounts = HostAccounts[ArgsToolRunner].macos(MacAdmin(dscl.copy(), UInt64(30)))
    assert_equal(accounts.login_account(), Account("alice", 501, 20, "/Volumes/homes/alice"))
    var calls = dscl.arg_lists()
    assert_equal(calls[len(calls) - 1], dscl_user_args("alice"))


# Proves a source given both sides asks the Linux one and never runs `dscl`. Catches a source that asks the Mac side first, or
# both.
def test_a_host_accounts_with_both_sources_asks_the_linux_one() raises:
    var dir = scratch(test_tmpdir(), "ha_both")
    var dscl = _alice_dscl()
    var accounts = HostAccounts[ArgsToolRunner](
        Optional[LinuxRoot](_root(dir, ROOT_LINE)), Optional[MacAdmin[ArgsToolRunner]](MacAdmin(dscl.copy(), UInt64(30)))
    )
    assert_equal(accounts.login_account(), Account("root", 0, 0, "/root"))
    assert_equal(len(dscl.arg_lists()), 0)


# Proves a source with neither side fails (the next set tries again) and says it has no source. Catches a source with nothing to
# ask that answers an account, refuses, or stops the daemon.
def test_a_host_accounts_with_no_source_fails() raises:
    var accounts = HostAccounts[ArgsToolRunner](Optional[LinuxRoot](), Optional[MacAdmin[ArgsToolRunner]]())
    assert_equal(account_error(accounts), AccountError.failed("no account source"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
