# =============================================================================
# test_ssh_setup_reload.mojo -- the reload rule of the setup (design rule 4): when a record makes sshd read its files again.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/ssh_setup_reload_tests.rs, over `testing_host.FakeHost` and its `Rig`
# (`Rig.restarted` is the Rust `restarted`: a second setup over the rig's host and paths, holding nothing).
#
# Ported: a_record_again_changes_nothing, a_socket_is_reloaded_by_the_host_after_a_change,
# the_first_record_after_a_start_reloads_files_already_in_place,
# a_refused_first_record_leaves_the_reload_for_the_next_one_that_applies. Not ported: nothing.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_daemon_ssh.ssh_host import SshdUnit
from hostkeeper_daemon_ssh.testing_host import Rig, access


def _l(words: List[String]) -> List[String]:
    return words.copy()


def _from(calls: List[String], start: Int) -> List[String]:
    var out = List[String]()
    for i in range(start, len(calls)):
        out.append(calls[i].copy())
    return out^


# Proves the same generation again does nothing, and a new generation with the same content checks and reads the banner but writes
# nothing, reloads nothing and builds no new list.
# Catches: a heartbeat that asks sshd or the host again at the same generation; a new generation that reloads or rebuilds the
# revoked list when nothing changed.
def test_a_record_again_changes_nothing() raises:
    var rig = Rig("ssh-again")
    _ = rig.apply(access(1))
    var before = rig.host.calls()
    var effective_calls = rig.host.effective_calls()
    assert_equal(rig.apply(access(1)).applied_generation, UInt64(1))
    assert_equal(rig.host.calls(), before)
    assert_equal(rig.host.effective_calls(), effective_calls, "nothing was asked of sshd")

    var report = rig.apply(access(2))
    assert_equal(report.applied_generation, UInt64(2))
    assert_equal(report.state, "applied")
    assert_equal(_from(rig.host.calls(), len(before)), _l(["start", "check", "banner 127.0.0.1:22"]))


# Proves under socket activation a change asks the host to reload the socket's sshd before the banner, as for a service: whether a
# socket has a listening sshd to reload is the host's to say (`SystemHost.reload`), and the setup never takes it that one does not.
# Catches: a setup that skips the reload for a socket unit, so that a listener the socket started before the change keeps refusing
# every certificate.
def test_a_socket_is_reloaded_by_the_host_after_a_change() raises:
    var rig = Rig("ssh-socket")
    rig.host.set_unit(SshdUnit.socket())
    assert_equal(rig.apply(access(1)).state, "applied")
    assert_equal(rig.host.calls(), _l(["start", "revocations", "check", "reload Socket", "banner 127.0.0.1:22"]))


# Proves the first record a daemon takes up after it starts reloads sshd even when every file is already what the record asks for
# (an earlier start wrote them), and that the same content at a later generation then reloads nothing.
# Catches: a daemon upgraded from one that wrote the files and never had the listening sshd read them, which would stay `applied`
# with every certificate refused.
def test_the_first_record_after_a_start_reloads_files_already_in_place() raises:
    var rig = Rig("ssh-restart")
    _ = rig.apply(access(1))
    var written = rig.files()
    var restarted = rig.restarted()
    var before = len(rig.host.calls())
    restarted.apply(access(1))
    assert_equal(restarted.report().value().state, "applied")
    assert_equal(rig.files(), written)
    assert_equal(_from(rig.host.calls(), before), _l(["start", "revocations", "check", "reload", "banner 127.0.0.1:22"]))
    var again = len(rig.host.calls())
    restarted.apply(access(2))
    assert_equal(_from(rig.host.calls(), again), _l(["start", "check", "banner 127.0.0.1:22"]))


# Proves a record refused before any file is written does not count as the first record: a daemon that restarts over files already
# in place, whose first record is refused (`sshd -t` fails), still reloads at the next record that applies, though no file changes
# then.
# Catches: a listener that never reads the files because the reload was due only at the first record after a start, and that
# record was refused.
def test_a_refused_first_record_leaves_the_reload_for_the_next_one_that_applies() raises:
    var rig = Rig("ssh-restart-refused")
    _ = rig.apply(access(1))
    var restarted = rig.restarted()
    rig.host.set_candidate_fails(True)
    restarted.apply(access(2))
    assert_equal(restarted.report().value().state, "config_invalid")
    rig.host.set_candidate_fails(False)
    var before = len(rig.host.calls())
    restarted.apply(access(3))
    assert_equal(restarted.report().value().state, "applied")
    assert_true("reload" in _from(rig.host.calls(), before), "a reload followed")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
