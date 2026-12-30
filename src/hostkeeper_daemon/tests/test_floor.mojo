# =============================================================================
# test_floor.mojo -- a release of hostkeeper judged against the daemon's oldest reader (docs/design/two-programs.md, sections 4.2
# and 4.4): the backward rule (`judge`) against `oldest_reader()`, the forward rule the manifest loader keeps by the release's
# floor, no probe of the new binary, and the built-in steps run for a floor at or below `LEGACY_FLOOR` or above it.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/floor.rs: the_backward_rule_judges_a_release_by_the_oldest_reader_alone,
# a_floor_above_the_daemon_is_deferred_before_any_step, a_floor_at_the_legacy_floor_is_accepted_and_handed_over_to,
# a_floor_above_the_legacy_floor_runs_builtin_steps, a_release_older_than_the_oldest_reader_is_refused_before_anything_is_staged,
# the_running_version_is_installed_without_either_check and builtin_steps_cut_by_a_crash_are_resumed_built_in. All seven are
# ported; none is left out.
#
# Deviations from the Rust, all of the shape of the language: `LEGACY_FLOOR` and `OLDEST_READER` are the functions
# `legacy_floor()` and `oldest_reader()`; `judge` and `builtin_steps` are in `selfupdate_consts` (the Rust `selfupdate`); the host
# is a `SelfRig` handle with the daemon's binary staged (`_host`) and a daemon is built at the point of use, so no daemon type is
# named; a missing step record is `_record_of(...)` giving none (Rust's `rig.record(HK)` is an `Option`); the crash seam is
# `crash_at(CrashPoint.after_write(3))`, the third write of any step record durable and the daemon dead after it.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config.names import ServiceName
from hostkeeper_hook import Class, Step, VerdictKind
from hostkeeper_steps._sys import write_private
from hostkeeper_steps.reader import oldest_reader
from hostkeeper_steps.record import CrashPoint, Record, State

from hostkeeper_daemon.boot import boot_pass
from hostkeeper_daemon.refusal import Refusal
from hostkeeper_daemon.reply import Reply
from hostkeeper_daemon.selfupdate_consts import (
    REASON_PROTOCOL_UNSUPPORTED,
    Judgement,
    binary_dir,
    builtin_steps,
    judge,
    legacy_floor,
)
from hostkeeper_daemon.testing_assert import snapshot
from hostkeeper_daemon.testing_seams import crash_at
from hostkeeper_daemon.testing_selfupdate import (
    HK,
    SelfRig,
    awaiting,
    binary_text,
    own,
    refused_before_commit,
)

# The version of the daemon under test: above the oldest reader.
comptime DAEMON = "0.1.200"
# The version it is ordered to.
comptime TARGET = "0.1.210"
# A floor above the legacy one.
comptime ABOVE = "0.1.163"


def _host(name: String) raises -> SelfRig:
    """A host that runs hostkeeper's daemon of `DAEMON` (its binary directory's `current`)."""
    var host = SelfRig.new(name)
    var source = host.rig.dir.join("daemon-binary")
    var text = binary_text(DAEMON)
    write_private(source, text.as_bytes())
    host.layout().stage(DAEMON, source)
    host.layout().switch(DAEMON)
    return host^


def _release(host: SelfRig, version: String, floor: String) raises:
    """The release of hostkeeper at `version` whose package declares the floor `floor`, with its binary, published in the
    repository."""
    var entry = host.release_with_floor(version, floor)
    assert_true(Bool(entry.manifest))
    assert_equal(entry.manifest.value().min_hostkeeper, floor)


def _order(host: SelfRig, version: String) raises -> Reply:
    """The order to update hostkeeper to `version`, try 1, given to a daemon of `DAEMON`."""
    return host.daemon_at(DAEMON).order(host.order(version, 1))


def _record_of(host: SelfRig) -> Optional[Record]:
    """The step record of hostkeeper, none when there is none."""
    try:
        return Optional[Record](host.rig.record(HK))
    except:
        return Optional[Record]()


def _asserts_next(host: SelfRig, expected: String) raises:
    """The binary directory's `next` link names `expected`."""
    assert_equal(host.layout().next(), Optional[String](expected))


# Proves the backward rule judges a release by the oldest reader alone: the version that runs is accepted with no check, the oldest
# reader (0.1.194) and anything newer is accepted, whatever floor its package declares, and anything older, or a version that is
# not `major.minor.patch`, is unsupported; the running version is accepted though it is older than the oldest reader; and the
# built-in steps are for `hostkeeper` above the legacy floor only. The constants are the design's: the legacy floor 0.1.53, the
# oldest reader R2. Catches a backward rule that lets through a release older than this daemon's oldest reader, refuses one it can
# fall back to, or looks at the floor.
def test_the_backward_rule_judges_a_release_by_the_oldest_reader_alone() raises:
    assert_true(legacy_floor() == own("0.1.53"))
    assert_true(oldest_reader() == own("0.1.194"))
    var running = own(DAEMON)
    var versions = List[String]()
    var accepted = List[Bool]()
    versions.append(DAEMON)
    accepted.append(True)
    versions.append(TARGET)
    accepted.append(True)
    versions.append("0.1.194")
    accepted.append(True)
    versions.append("2.0.0")
    accepted.append(True)
    versions.append("0.1.193")
    accepted.append(False)
    versions.append("0.1.162")
    accepted.append(False)
    versions.append("0.1.53")
    accepted.append(False)
    versions.append("0.0.900")
    accepted.append(False)
    versions.append("1.0.0-rc1")
    accepted.append(False)
    versions.append("0.1")
    accepted.append(False)
    for i in range(len(versions)):
        var expected = Judgement.ACCEPTED if accepted[i] else Judgement.UNSUPPORTED
        assert_equal(judge(running, versions[i]), expected, versions[i])
    # The running version is accepted though it is older than the oldest reader.
    assert_equal(judge(own("0.1.100"), "0.1.100"), Judgement.ACCEPTED)
    var hostkeeper = ServiceName.parse(HK)
    var other = ServiceName.parse("web")
    assert_false(builtin_steps(hostkeeper, own("0.1.0")))
    assert_false(builtin_steps(hostkeeper, legacy_floor()))
    assert_true(builtin_steps(hostkeeper, own(ABOVE)))
    assert_false(builtin_steps(other, own(ABOVE)))


# Proves the forward rule: a release whose floor is above this daemon is deferred `daemon_too_old` by the manifest's loader, before
# any step, and nothing changes: no step is launched and the binary directory is as it was. Catches the forward rule lost.
def test_a_floor_above_the_daemon_is_deferred_before_any_step() raises:
    var host = _host("floor-forward")
    _release(host, TARGET, "0.1.201")
    var bin = binary_dir(host.rig.state)
    var before = snapshot(bin)
    var reply = _order(host, TARGET)
    assert_true(reply.refusal() == Optional[Refusal](Refusal.DAEMON_TOO_OLD), String(reply))
    assert_equal(len(host.hk_steps()), 0)
    assert_equal(snapshot(bin), before)
    # The host owns the scratch directory `bin` is in: it must live until the snapshot is taken.
    _ = host.rig.state


# Proves a release whose floor is the legacy floor (the releases before stage 2 declare it; R2 and later ones declare a higher
# floor) is accepted as the oldest reader or newer and is handed over to, and that its steps are built in whatever its floor:
# hostkeeper's own package carries no hook program (its tree is held to the package's own list), so no floor has a command to run,
# and the record waits for the restart at `cleanup` as the steps leave it. Catches a release at the legacy floor being refused or
# probed.
def test_a_floor_at_the_legacy_floor_is_accepted_and_handed_over_to() raises:
    var host = _host("floor-legacy")
    _release(host, TARGET, "0.1.53")
    var reply = _order(host, TARGET)
    assert_equal(reply, awaiting(False))
    assert_equal(len(host.hk_steps()), 0, String(len(host.hk_steps())) + " steps launched")
    var rec = host.rig.record(HK)
    assert_equal(rec.step, Step.CLEANUP)
    assert_equal(host.current(), Optional[String](DAEMON))
    _asserts_next(host, TARGET)


# Proves a release above the legacy floor has its steps built in: it is updated to with no step launched, the record waiting for
# the restart at `cleanup` exactly as a hand-over leaves it (`done` with code 0 and no last line, waiting for `TARGET` with `next`
# `TARGET` and no start yet), and `current` not moved. Catches a release above the legacy floor having its hook's command run.
def test_a_floor_above_the_legacy_floor_runs_builtin_steps() raises:
    var host = _host("floor-above")
    _release(host, TARGET, ABOVE)
    assert_equal(_order(host, TARGET), awaiting(False))
    assert_equal(len(host.hk_steps()), 0, String(len(host.hk_steps())) + " steps launched")
    var rec = host.rig.record(HK)
    assert_equal(rec.step, Step.CLEANUP)
    assert_true(rec.state == State.done(Optional[Int32](0), Optional[String]()))
    assert_true(Bool(rec.progress.awaiting_restart))
    var wait = rec.progress.awaiting_restart.value().copy()
    assert_equal(wait.version, TARGET)
    assert_equal(wait.next, Optional[String](TARGET))
    assert_equal(wait.starts, Optional[UInt32](0))
    assert_equal(host.current(), Optional[String](DAEMON))
    _asserts_next(host, TARGET)


# Proves the backward rule is kept for a package of either floor: a release older than this daemon's oldest reader is `Failed`
# before the commit, of class release, reason `protocol_unsupported`, with no step, no record and the binary directory as it was,
# whatever floor its package declares. Catches the backward rule lost.
def test_a_release_older_than_the_oldest_reader_is_refused_before_anything_is_staged() raises:
    var floors = List[String]()
    floors.append(ABOVE)
    floors.append("0.1.53")
    for n in range(len(floors)):
        var host = _host("floor-backward-" + String(n))
        _release(host, "0.1.193", floors[n])
        var bin = binary_dir(host.rig.state)
        var before = snapshot(bin)
        assert_equal(
            _order(host, "0.1.193"),
            refused_before_commit(Class.RELEASE, REASON_PROTOCOL_UNSUPPORTED),
            "floor " + floors[n],
        )
        assert_equal(len(host.hk_steps()), 0)
        assert_false(Bool(_record_of(host)))
        assert_equal(snapshot(bin), before)
        # The host owns the scratch directory `bin` is in: it must live until the snapshot is taken.
        _ = host.rig.state


# Proves the version that runs is not judged: an update of hostkeeper to the daemon's own version, its floor above the legacy one,
# launches no step, is finished `Succeeded` and is not a resend, and asks for no restart. Catches the running version judged or
# restarted into.
def test_the_running_version_is_installed_without_either_check() raises:
    var host = _host("floor-equal")
    _release(host, DAEMON, ABOVE)
    var daemon = host.daemon_at(DAEMON)
    var reply = daemon.order(host.order(DAEMON, 1))
    assert_equal(reply.kind, Reply.FINISHED, String(reply))
    assert_true(reply.verdict.kind == VerdictKind.SUCCEEDED, String(reply))
    assert_false(reply.resent, String(reply))
    assert_equal(len(host.hk_steps()), 0)
    assert_false(daemon.ctx.restart.requested())
    # The daemon works in the host's scratch directory: the host lives to the end.
    _ = host.rig.state


# Proves an update with built-in steps that a crash of the daemon in the middle of them is not turned back into one that launches
# the hook's command: the next start's boot pass rebuilds the order from the release's manifest with its steps built in, and the
# resend that follows finishes the hand-over (awaiting the restart, `current` not moved, `next` the target); no step is launched at
# any point. Catches a resumed update that runs a hook command.
def test_builtin_steps_cut_by_a_crash_are_resumed_built_in() raises:
    var host = _host("floor-crash")
    _release(host, TARGET, ABOVE)
    var crashed = host.daemon_at(DAEMON).with_stores(crash_at(CrashPoint.after_write(3)))
    assert_true(Bool(crashed.order(host.order(TARGET, 1)).refusal()))
    assert_equal(host.current(), Optional[String](DAEMON))
    var cut = _record_of(host)
    assert_true(Bool(cut), "the record of the cut update")
    assert_false(cut.value().state.kind == State.FINISHED, String(cut.value().state.kind))

    var daemon = host.daemon_at(DAEMON)
    _ = boot_pass(daemon)
    assert_equal(daemon.order(host.order(TARGET, 1)), awaiting(False))
    assert_equal(host.current(), Optional[String](DAEMON))
    _asserts_next(host, TARGET)
    assert_equal(len(host.hk_steps()), 0, String(len(host.hk_steps())) + " steps launched")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
