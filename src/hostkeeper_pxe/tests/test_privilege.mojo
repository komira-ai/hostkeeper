# =============================================================================
# test_privilege.mojo -- the privilege drop, as an unprivileged test can make it.
#
# The port of crates/hostkeeper-pxe/src/privilege_tests.rs, with the same name:
# an_unprivileged_process_drops_to_itself_and_refuses_root_or_another_user. Every assertion of the Rust test is here. The
# test drops to its own user and group (komira's `libc` reads the effective ids, which are the real ones of an unprivileged
# process).
#
# New in the Mojo port: the error that a refused call writes, built from the system's own text for the same errno.
# =============================================================================

from libc.process_calls import getegid, geteuid
from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_steps._sys import IoError

from hostkeeper_pxe.privilege import DropTo, PrivilegeError, drop_to


def _refusal(to: DropTo) -> Optional[PrivilegeError]:
    try:
        drop_to(to)
    except e:
        return Optional[PrivilegeError](e.copy())
    return None


def test_an_unprivileged_process_drops_to_itself_and_refuses_root_or_another_user() raises:
    """Proves the test runs as an unprivileged user and drops to itself, so the drop succeeds and the thread is that user and
    group; that root is refused as a target before any call; and that a drop to another group, which an unprivileged process
    cannot make, is refused naming the call. Catches a drop that leaves the process able to become root, one that accepts
    root as the user to drop to, and one that reports success when a call failed."""
    var me = DropTo(geteuid(), getegid())
    assert_true(me.uid != 0, "the tests run unprivileged")
    assert_true(not _refusal(me))
    assert_equal(geteuid(), me.uid)
    assert_equal(getegid(), me.gid)
    var root_user = _refusal(DropTo(0, me.gid))
    assert_true(Bool(root_user))
    assert_true(root_user.value() == PrivilegeError.root())
    var root_group = _refusal(DropTo(me.uid, 0))
    assert_true(Bool(root_group))
    assert_true(root_group.value() == PrivilegeError.root())
    var other_gid = me.gid + 1
    if other_gid == 0:
        other_gid = 1
    var other = DropTo(me.uid, other_gid)
    var refused = _refusal(other)
    assert_true(Bool(refused))
    assert_equal(refused.value().kind, PrivilegeError.SET)
    assert_equal(refused.value().what, "group")
    assert_equal(refused.value().id, other.gid)
    assert_equal(
        String(refused.value()),
        "cannot set the group to " + String(other.gid) + ": " + String(IoError.os(1)),
    )
    assert_equal(
        String(PrivilegeError.root()),
        "--user-id and --group-id must name an unprivileged user and group, not root (0)",
    )
    assert_equal(
        String(PrivilegeError.not_dropped(5, 6, 7, 8)),
        "after the drop the process is uid 5 gid 6, not uid 7 gid 8",
    )
    assert_equal(
        String(PrivilegeError.regained(7)), "after the drop to uid 7 the process could become root again"
    )


def test_a_refusal_of_the_user_and_of_the_groups_write_their_text() raises:
    """Proves a refused set of the user and of the groups name what they set, and that the drop's records compare and write.
    Catches a refusal that names the wrong call."""
    assert_equal(
        String(PrivilegeError.set("user", 9, String(IoError.os(1)))),
        "cannot set the user to 9: Operation not permitted (os error 1)",
    )
    assert_equal(
        String(PrivilegeError.set("groups", 9, String(IoError.os(1)))),
        "cannot set the groups to 9: Operation not permitted (os error 1)",
    )
    assert_true(PrivilegeError.regained(1) != PrivilegeError.regained(2))
    assert_true(DropTo(1, 2) == DropTo(1, 2))
    assert_true(DropTo(1, 2) != DropTo(1, 3))
    assert_equal(String(DropTo(1, 2)), "DropTo { uid: 1, gid: 2 }")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
