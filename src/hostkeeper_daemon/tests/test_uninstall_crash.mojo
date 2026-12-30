# =============================================================================
# test_uninstall_crash.mojo -- an uninstall stopped at every durable write of its sequence (design section 4.7: "a crash
# resumes at the tombstone; every step is idempotent"), and the daemon started again on the same directories.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/uninstall_crash.rs: a_crash_during_uninstall_resumes_at_the_tombstone, whole.
# Not ported: none. The crash is the placed filesystem's own: `FaultFs.failing_at(root, n, log)` fails the n-th write and every
# later one and changes nothing, as a daemon that died before it; the second daemon is built on the same directories by
# `daemon_with` and run through `boot_pass`, as the Rust test does. The sets of removed paths are lists without repeats.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_hook import VerdictKind
from hostkeeper_placed.fakes import Event, FaultFs, FsWrite, Log
from hostkeeper_placed.rig import there
from hostkeeper_steps._sys import join, mkdir_p

from hostkeeper_daemon.boot import boot_pass
from hostkeeper_daemon.reply import Reply
from hostkeeper_daemon.boot_types import Outcome
from hostkeeper_daemon.testing_host import StdHost, TestDaemon
from hostkeeper_daemon.testing_orders import uninstall_order


def _succeeded(reply: Reply) -> Bool:
    """Whether `reply` is a finished order whose verdict is `Succeeded`, whatever its promotion."""
    return reply.kind == Reply.FINISHED and reply.verdict.kind == VerdictKind.SUCCEEDED


def _installed(name: String) raises -> StdHost:
    """A host with `web` installed from a package that runs a unit, with an `uninstall` bound."""
    var farm = StdHost.new(name)
    _ = farm.publish_placed("web", "1.0.0", Optional[UInt64](300))
    var reply = farm.daemon().order(farm.install("web", "1.0.0", 1))
    assert_true(_succeeded(reply), String(reply))
    # The uninstall deletes the sealed, read-only version directory, as root does on a host.
    farm.open_up()
    return farm^


def _removed(log: Log) -> List[String]:
    """The paths removed in `log`, files and directories, each once."""
    var out = List[String]()
    for event in log.events():
        if event.kind != Event.FS:
            continue
        if event.write.kind == FsWrite.REMOVE or event.write.kind == FsWrite.REMOVE_DIR:
            var seen = False
            for path in out:
                if path == event.write.first:
                    seen = True
            if not seen:
                out.append(event.write.first)
    return out^


def _gone(farm: StdHost) raises -> Bool:
    """Whether nothing of `web` is left on the host: no package directory, state directory, installed package, enablement link,
    record of its installer or tombstone."""
    var record = farm.rig.placed_record()
    return (
        not there(join(farm.packages_dir, "web"))
        and not there(join(farm.state, "web"))
        and not farm.apt_installed("web")
        and not farm.rig.there("/etc/systemd/system/multi-user.target.wants/web.service")
        and not record.installed_entry("web")
        and not record.tombstone("web")
    )


# Proves a resumed uninstall continues from its tombstone: for every n from the first durable write of the uninstall to its
# last, an uninstall whose n-th write and every later one fail (as a daemon that died there) is followed by a start of the
# daemon on the same directories. Where the tombstone was durable the start resumes the uninstall without an order and
# finishes it; where it was not, nothing had changed and the coordinator's resend finishes it. Either way the service is gone,
# the hook ran again only when its success was not yet recorded, and nothing the first run removed is removed again. Catches a
# resumed uninstall that starts again from the beginning, runs the hook again after it was recorded done, removes again what
# was already removed, or leaves a link or directory.
def test_a_crash_during_uninstall_resumes_at_the_tombstone() raises:
    # How many writes a whole uninstall makes.
    var counted = _installed("crash-count")
    var counting = FaultFs.new(counted.rig.dir.path, Log())
    var daemon = counted.daemon_with(counting, counted.rig.units)
    var done = daemon.order(uninstall_order("web", 1))
    assert_true(_succeeded(done), String(done))
    assert_true(_gone(counted))
    var total = Int(counting.writes())
    assert_true(total > 20, String(total) + " writes")

    for n in range(1, total + 1):
        var farm = _installed("crash-" + String(n))
        ref rig = farm.rig
        var first = Log()
        var failing = FaultFs.failing_at(rig.dir.path, UInt64(n), first)
        var dying = farm.daemon_with(failing, rig.units)
        var reply = dying.order(uninstall_order("web", 1))
        assert_true((not _succeeded(reply)) or _gone(farm), "n=" + String(n) + ": " + String(reply))
        _ = dying^
        var tombstone = rig.placed_record().tombstone("web")
        # The hook runs again unless its success is recorded, or the uninstall had finished.
        var hook_again: Bool
        if tombstone:
            hook_again = not tombstone.value().hook_done
        else:
            hook_again = not _gone(farm)
        var hooks_before = len(rig.launcher.additive_runs())

        var second = Log()
        var fs = FaultFs.new(rig.dir.path, second)
        var restarted = farm.daemon_with(fs, rig.units)
        mkdir_p(rig.state)
        var report = boot_pass(restarted)
        if tombstone:
            var outcome = report.services.of("web").outcome.copy()
            assert_true(
                outcome.kind == Outcome.UNINSTALL
                and outcome.finished.value().verdict.kind == VerdictKind.SUCCEEDED,
                "n=" + String(n) + ": " + String(outcome),
            )
        else:
            if not _gone(farm):
                var resent = restarted.order(uninstall_order("web", 1))
                assert_true(_succeeded(resent), "n=" + String(n) + ": " + String(resent))
        assert_true(_gone(farm), "n=" + String(n) + ": something of web is left")
        var hooks_after = len(rig.launcher.additive_runs()) - hooks_before
        assert_equal(hooks_after, 1 if hook_again else 0, "n=" + String(n) + ": the hook's runs after the start")
        var again = List[String]()
        var gone_first = _removed(first)
        var gone_second = _removed(second)
        for path in gone_first:
            for other in gone_second:
                if path == other:
                    again.append(path)
        assert_equal(len(again), 0, "n=" + String(n) + ": removed twice")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
