# =============================================================================
# test_verbs_force_locked_resume.mojo -- a force whose service lock another force holds: refused `busy` by the order that waits for
# the lock, and by the start pass's resume; a force record that names no digest; and the answer of a package store that refused.
# =============================================================================
#
# The port of the paths of crates/hostkeeper-daemon/src/verbs/force/mod.rs (`run`, `resume`, `fetch_failed` of `obtain`) that its
# tests (tests/force.rs, tests/force_resume.rs, ported as test_force_a, test_force_b and test_force_resume) do not reach: the `Err`
# of `locked` in `run` and in `resume`, a record whose digest is not a digest, and the closure that answers a refusal of the
# package store. The Rust has no test of its own for them; each test below asserts what the daemon answers, and that the lock it
# was refused is left to the force that holds it.
#
# Deviations from the Rust: the `Err` of `locked` in `run` happens while the order waits on the daemon's clock for a hooked
# update to let go of the lock and another force takes it meanwhile; the test parks that wait (`TestClock.park_next_sleep`), takes
# the lock over from the hooked update itself, and lets the wait go on. The journal of a force with no verdict is left by a
# crash at the first write of the force record (`CrashGate.across`), as test_force_resume does.
# Not ported: none.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config.names import Version
from hostkeeper_hook import Class, Phase, Verdict
from hostkeeper_steps.record import CrashPoint
from hostkeeper_steps.record_store import CrashGate

from hostkeeper_daemon.locks import Holder, Package, ServiceGuard
from hostkeeper_daemon.order_types import HookedVerb, PackageDigest
from hostkeeper_daemon.packages import PackageError
from hostkeeper_daemon.ports import StoreSeam
from hostkeeper_daemon.refusal import Refusal
from hostkeeper_daemon.reply import Reply
from hostkeeper_daemon.testing_assert import name
from hostkeeper_daemon.testing_force import WEB
from hostkeeper_daemon.testing_host import StdHost, TestDaemon
from hostkeeper_daemon.testing_orders import d
from hostkeeper_daemon.testing_threads import spawn_order
from hostkeeper_daemon.verbs_force import ForceFetchFailed, resume


def _package(verb: HookedVerb, version: String) raises -> Package:
    """The package of an order of `verb` to `version`, with the digest most orders name."""
    return Package(verb, Version.parse(version), PackageDigest.new(d()).value().copy())


def _held_by(daemon: TestDaemon, verb: HookedVerb, version: String) raises -> ServiceGuard:
    """The lock of `web`, taken as an order of `verb` to `version` holds it."""
    var package = _package(verb, version)
    try:
        return daemon.ctx.locks.take(name(WEB), package)
    except taken:
        raise Error("the lock of web is held by " + String(taken))


def _busy(version: String) raises -> Reply:
    """The answer to a force of `web` while another force, to `version`, holds the lock."""
    return Reply.refused(
        Refusal.BUSY, "web is locked by " + String(Holder.of_package(_package(HookedVerb.FORCE, version)))
    )


def _journaled(label: String) raises -> StdHost:
    """`web` forced to 1.0.0, then a force to 2.0.0 (try 2) stopped at the first write of its force record: the record holds the
    journal of a force with no verdict, which a resend and the start pass run again from its top."""
    var host = StdHost.new(label)
    host.forced(host.daemon(), "1.0.0", 1)
    var seam = StoreSeam.crashing(CrashGate.across(CrashPoint.after_write(1)))
    var first = host.daemon().with_stores(seam^).order(host.force(WEB, "2.0.0", 2, 0))
    assert_true(first.refusal() == Optional(Refusal.STORE_FAILED), String(first))
    var rec = host.record(WEB)
    assert_true(Bool(rec.force), "the record holds a force journal")
    assert_false(Bool(rec.force.value().verdict), "the journal has no verdict")
    return host^


# Proves a refusal of the package store ends a force `Failed` before the commit with the refusal's token, blamed on the class the
# error carries: the release for a package the store does not have, the host for a full disk. Catches a force that answers a
# refusal of the store as a refusal of the order, or blames the wrong side.
def test_a_package_store_that_refused_fails_the_force_before_the_commit() raises:
    var fetch = ForceFetchFailed()
    assert_equal(
        fetch.reply(PackageError.not_found("no such package")),
        Reply.finished(
            Verdict.failed(Phase.BEFORE_COMMIT, Class.RELEASE), Optional[String](Refusal.PACKAGE_NOT_FOUND.token()), False
        ),
    )
    assert_equal(
        fetch.reply(PackageError.no_space("disk full")),
        Reply.finished(
            Verdict.failed(Phase.BEFORE_COMMIT, Class.ENVIRONMENT), Optional[String](Refusal.NO_SPACE.token()), False
        ),
    )


# Proves the start pass does not resume a force record whose digest is not a package digest: it answers `record_unreadable`
# naming the service, takes no lock, and changes nothing. Catches a resume that switches to a digest it cannot name.
def test_the_start_pass_refuses_a_force_record_whose_digest_is_no_digest() raises:
    var host = _journaled("force-resume-no-digest")
    var daemon = host.daemon()
    var rec = host.record(WEB)
    var force = rec.force.value().copy()
    force.target_digest = String("not a digest")
    var reply = resume(daemon.ctx, name(WEB), rec^, force^)
    assert_equal(
        reply,
        Reply.refused(
            Refusal.RECORD_UNREADABLE, "the force record of web names no version and digest to switch to"
        ),
    )
    assert_false(Bool(daemon.ctx.locks.holder(name(WEB))))
    _ = host^


# Proves the start pass does not resume a force while another force holds the lock of the service: it answers `busy` naming the
# holder, and the holder keeps the lock. Catches a resume that runs a force under a lock it was refused.
def test_the_start_pass_does_not_resume_a_force_while_another_force_holds_the_lock() raises:
    var host = _journaled("force-resume-locked")
    var daemon = host.daemon()
    var rec = host.record(WEB)
    var force = rec.force.value().copy()
    var guard = _held_by(daemon, HookedVerb.FORCE, "9.0.0")
    var reply = resume(daemon.ctx, name(WEB), rec^, force^)
    assert_equal(reply, _busy("9.0.0"))
    var holder = daemon.ctx.locks.holder(name(WEB))
    assert_true(Bool(holder) and holder.value().is_force(), "the other force still holds the lock")
    guard^.release()
    assert_false(Bool(daemon.ctx.locks.holder(name(WEB))))
    _ = host^


# Proves a resend of a force whose journal has no verdict, while a hooked update holds the lock and another force takes it before
# the resend gets it, is answered `busy` naming that force. Catches a resend that waits on for a lock a force holds.
def test_a_resent_force_that_waits_for_a_hooked_update_is_refused_when_another_force_takes_the_lock() raises:
    var host = _journaled("force-run-locked")
    var daemon = host.daemon()
    var update = _held_by(daemon, HookedVerb.UPDATE, "7.0.0")
    var waiting = host.clock.park_next_sleep()
    var forcing = spawn_order(daemon, host.force(WEB, "2.0.0", 2, 0))
    waiting.entered(forcing)
    update^.release()
    var other = _held_by(daemon, HookedVerb.FORCE, "9.0.0")
    waiting.release()
    var reply = forcing.join()
    assert_equal(reply, _busy("9.0.0"))
    other^.release()
    assert_false(Bool(daemon.ctx.locks.holder(name(WEB))))
    _ = host^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
