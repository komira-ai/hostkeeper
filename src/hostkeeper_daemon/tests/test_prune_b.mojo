# =============================================================================
# test_prune_b.mojo -- the prune after a confirmed switch, second half: a promotion pending counts as confirmed, a version that
# cannot be staged prunes nothing, the prune takes no step lock, a removal that fails is reported and does not fail the update,
# the prune writes no field another release reads, and a prune that cannot read what protects a version, or has no steps of the
# service's installer, deletes nothing and says so.
# =============================================================================
#
# The port of the last seven tests of crates/hostkeeper-daemon/tests/prune.rs (871 lines, split in two files: test_prune_a.mojo
# holds the first eight): a_promotion_pending_success_counts_as_confirmed, a_version_that_cannot_be_staged_prunes_nothing,
# prune_does_not_take_the_step_lock, a_failed_removal_is_reported_and_does_not_fail_the_update, prune_adds_no_persisted_field,
# a_record_that_cannot_be_read_prunes_nothing and a_service_of_an_installer_without_steps_prunes_nothing. Not ported: nothing.
#
# How the Rust seams read here:
#
#   * `daemon_on(&farm, placed_fs, Arc::new(LayoutPrune))` is `farm.daemon_layout_prune()`, and `daemon_on(.., pruner)` is
#     `farm.daemon_recording(pruner)`, with `.keeping_versions(0)` chained as in Rust.
#   * The Rust `Probe` (a prune that notes how many times `verify` of `web` had run when it was called, then prunes as the host
#     does) is a `RecordingPrune` told to note a `LaunchCount` of the launcher's `verify` runs of `web` (`noting`/`noted`).
#   * `pruner.fault_next(|step| matches!(step, PruneStep::Removing { .. }))` is `fault_next(PruneStep.REMOVING)`: each removal of
#     the next call is refused with `the removal was refused`.
#   * `farm.apt.host.set_health(URI, Unreachable)` is `farm.make_repository_unreachable()`.
#   * The guard of the service's lock is ended with `release()`, where Rust drops it. A `BTreeSet` of deleted versions is a sorted
#     list here (`_sorted`).
# =============================================================================

from libc.path_calls import FileKind
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config.names import Version

from hostkeeper_daemon.locks import Package
from hostkeeper_daemon.order_types import HookedVerb, PackageDigest
from hostkeeper_daemon.prune_confirm import confirmed_switch
from hostkeeper_daemon.reply import Reply
from hostkeeper_daemon.testing_assert import alerting, lines, name, snapshot, succeeded
from hostkeeper_daemon.testing_host import StdHost, TestDaemon
from hostkeeper_daemon.testing_manifest import manifest_text
from hostkeeper_daemon.testing_orders import d
from hostkeeper_daemon.testing_prune import RecordingPrune
from hostkeeper_daemon.testing_threads import spawn_order
from hostkeeper_hook import Step, VerdictKind
from hostkeeper_steps._sys import join, list_names, lstat, mkdir_p, read_file, write_private
from hostkeeper_steps.clock import Stamp
from hostkeeper_steps.prune import PRUNE_PREFIX, PruneReport, PruneStep
from hostkeeper_steps.record import RECORD_FILE, Record, State
from hostkeeper_steps.record_store import RecordStore

# The service every test here switches.
comptime WEB = "web"
# The last line of a `verify` whose promotion is pending.
comptime PENDING_LINE = '{"promotion_pending":true}'


def _strs(*names: String) -> List[String]:
    """The names, as a list."""
    var out = List[String]()
    for i in range(len(names)):
        out.append(names[i].copy())
    return out^


def _webs(times: Int) -> List[String]:
    """`web` written `times` times: what the calls of a recording prune are when it was asked for `web` that often."""
    var out = List[String]()
    for _ in range(times):
        out.append(WEB)
    return out^


def _sorted(names: List[String]) -> List[String]:
    """The names in byte order (the Rust `BTreeSet` of a report's deleted versions)."""
    var out = names.copy()
    for i in range(1, len(out)):
        var j = i
        while j > 0 and out[j] < out[j - 1]:
            var moved = out[j].copy()
            out[j] = out[j - 1].copy()
            out[j - 1] = moved^
            j -= 1
    return out^


def _package(verb: HookedVerb, version_text: String) raises -> Package:
    """What a service's lock is held for: an order of `verb` for `version_text`."""
    return Package(verb, Version.parse(version_text), PackageDigest.new(d()).value())


def _web(farm: StdHost, version_text: String) raises:
    """`version_text` of `web`, with the one unit it runs, published to order next."""
    _ = farm.publish(WEB, version_text)


def _web_dir(farm: StdHost) -> String:
    """`web`'s package directory."""
    return join(farm.rig.packages_dir, WEB)


def _versions(farm: StdHost) raises -> List[String]:
    """The version directories of `web`, by name: what is a real directory and does not start with a dot."""
    var found = List[String]()
    var names = list_names(_web_dir(farm))
    for i in range(len(names)):
        if names[i].startswith("."):
            continue
        var stat = lstat(join(_web_dir(farm), names[i]))
        if stat and stat.value().kind == FileKind.DIRECTORY:
            found.append(names[i].copy())
    return found^


def _two_forced(farm: StdHost, daemon: TestDaemon) raises:
    """`web` forced to 1.0.0, then to 2.0.0, each fetched just before: `current` 2.0.0, `previous` 1.0.0."""
    _web(farm, "1.0.0")
    farm.forced(daemon, "1.0.0", 1)
    _web(farm, "2.0.0")
    farm.forced(daemon, "2.0.0", 2)


def _stale(farm: StdHost, version_text: String) raises:
    """A version of `web` staged and never switched to, sealed."""
    farm.rig.add_with(WEB, version_text, manifest_text(WEB, version_text))


def _leftovers(farm: StdHost) raises -> Int:
    """The leftovers of a prune that stopped, in `web`'s package directory."""
    var found = 0
    var names = list_names(_web_dir(farm))
    for i in range(len(names)):
        if names[i].startswith(PRUNE_PREFIX):
            found += 1
    return found


def _write_text(path: String, text: String) raises:
    """`text` as the whole of the file `path`."""
    write_private(path, text.as_bytes())


def _bytes_of(files: List[String]) raises -> List[List[UInt8]]:
    """The bytes of each of `files`."""
    var out = List[List[UInt8]]()
    for i in range(len(files)):
        out.append(read_file(files[i]))
    return out^


def _confirm_as(
    daemon: TestDaemon, service_text: String, verb: HookedVerb, held_for: String, switched_to: String
) raises -> Optional[PruneReport]:
    """The confirmed switch of `service_text` to `switched_to` on `daemon`, under a lock held for an order of `verb` for `held_for`."""
    var service = name(service_text)
    var guard = daemon.ctx.locks.take(service, _package(verb, held_for))
    var report = confirmed_switch(daemon.ctx, guard, service, Version.parse(switched_to))
    guard^.release()
    return report^


def _confirm(daemon: TestDaemon) raises -> Optional[PruneReport]:
    """The confirmed switch of `web` to 3.0.0 on `daemon`, under its lock."""
    return _confirm_as(daemon, WEB, HookedVerb.UPDATE, "3.0.0", "3.0.0")


def _confirmed(daemon: TestDaemon) raises -> PruneReport:
    """The report of the confirmed switch of `web` to 3.0.0; a switch that gave none is an error of the test."""
    var report = _confirm(daemon)
    if not report:
        raise Error("the confirmed switch gave no report")
    return report.take()


def _recorded(farm: StdHost) raises -> Record:
    """`web` at 1.0.0 to 4.0.0, sealed, `current` 3.0.0 and `previous` 2.0.0, and the record of a finished update to 3.0.0 that
    replaced 2.0.0; returns that record. 1.0.0 to 3.0.0 are installed in turn by orders of a daemon that prunes nothing, and 4.0.0
    is a version staged and never switched to."""
    _web(farm, "1.0.0")
    _web(farm, "2.0.0")
    _web(farm, "3.0.0")
    var daemon = farm.daemon()
    assert_equal(daemon.order(farm.install(WEB, "1.0.0", 1)), succeeded())
    assert_equal(daemon.order(farm.update(WEB, "2.0.0", 2)), succeeded())
    assert_equal(daemon.order(farm.update(WEB, "3.0.0", 3)), succeeded())
    _stale(farm, "4.0.0")
    return farm.record(WEB)


def _save(farm: StdHost, service: String, rec: Record) raises:
    """`rec` as the step record of `service`."""
    RecordStore(join(farm.rig.state, service)).save(rec)


def _fetch_failed(reply: Reply) -> Bool:
    """Whether `reply` is an order that ran to `Deferred` for `fetch_failed`."""
    return (
        reply.kind == Reply.FINISHED
        and reply.verdict.kind == VerdictKind.DEFERRED
        and Bool(reply.reason)
        and reply.reason.value() == "fetch_failed"
    )


# Proves an update whose first `verify` says `promotion_pending` is pruned right after that `verify`, before the watcher's, once;
# the watcher then runs to `Succeeded` (three `verify` runs in all), and the update's target is kept with the release it replaced,
# now `previous` (design section 4.7: 1.0.0 goes when 3.0.0 is confirmed). Catches a prune that waits for the promotion.
def test_a_promotion_pending_success_counts_as_confirmed() raises:
    var farm = StdHost.new("prune-promotion")
    var probe = RecordingPrune.new()
    probe.noting(farm.launcher.counter(WEB, Step.VERIFY))
    var daemon = farm.daemon_layout_prune().keeping_versions(0)
    _two_forced(farm, daemon)
    _stale(farm, "0.9.0")
    _web(farm, "3.0.0")
    var probing = farm.daemon_recording(probe).keeping_versions(0)
    farm.launcher.replies_seq(WEB, Step.VERIFY, [0, 0, 0], _strs(PENDING_LINE, PENDING_LINE, ""))
    assert_equal(probing.order(farm.update(WEB, "3.0.0", 3)), succeeded())
    assert_equal(probe.noted(), [1])
    var ran = farm.launcher.steps(WEB)
    var verifies = 0
    for i in range(len(ran)):
        if ran[i] == Step.VERIFY:
            verifies += 1
    assert_equal(verifies, 3)
    assert_equal(_versions(farm), _strs("2.0.0", "3.0.0"))


# Proves a package that cannot be staged, by an update or by a force (the repository cannot be reached), leaves every tree and seal
# as it was and prunes nothing. Catches a prune used to make room.
def test_a_version_that_cannot_be_staged_prunes_nothing() raises:
    var farm = StdHost.new("prune-unstageable")
    var pruner = RecordingPrune.new()
    var daemon = farm.daemon_recording(pruner).keeping_versions(0)
    _two_forced(farm, daemon)
    _stale(farm, "0.9.0")
    var before = snapshot(farm.rig.packages_dir)
    _web(farm, "3.0.0")
    farm.make_repository_unreachable()
    var reply = daemon.order(farm.update(WEB, "3.0.0", 3))
    assert_true(_fetch_failed(reply), String(reply))
    reply = daemon.order(farm.force(WEB, "3.0.0", 4, 0))
    assert_true(_fetch_failed(reply), String(reply))
    assert_equal(snapshot(farm.rig.packages_dir), before)
    assert_equal(pruner.calls(), _webs(2))


# Proves that with the host's step lock held by another service's running `prepare` (db's), a force of `web` that moves `current`
# still runs its prune to the end (three prunes of `web` in all); the other service's update then finishes. Catches a prune that
# takes the step lock.
def test_prune_does_not_take_the_step_lock() raises:
    var farm = StdHost.new("prune-step-lock")
    var pruner = RecordingPrune.new()
    var daemon = farm.daemon_recording(pruner).keeping_versions(0)
    _two_forced(farm, daemon)
    _stale(farm, "0.9.0")
    _ = farm.publish("db", "0.9.0")
    _ = farm.publish("db", "1.0.0")
    assert_equal(daemon.order(farm.install("db", "0.9.0", 1)), succeeded())
    var gate = farm.launcher.hold("db", Step.PREPARE)
    var updating = spawn_order(daemon, farm.update("db", "1.0.0", 2))
    gate.entered(updating)
    _web(farm, "3.0.0")
    farm.forced(daemon, "3.0.0", 3)
    assert_equal(_versions(farm), _strs("2.0.0", "3.0.0"))
    var calls = pruner.calls()
    var pruned_web = 0
    for i in range(len(calls)):
        if calls[i] == WEB:
            pruned_web += 1
    assert_equal(pruned_web, 3)
    gate.release()
    assert_equal(updating.join(), succeeded())
    # The host's scratch directory goes with the last use of `farm`; the update runs on it until it is joined: keep it to the end.
    _ = farm^


# Proves the removals of the trees of 0.9.0 and of 1.0.0 (no longer `previous` once the update switched `current` to 3.0.0) being
# refused leave the update `Succeeded`, the alert names both versions, and the next confirmed switch removes what was left. Catches
# a removal error that fails the update, goes unreported, or is never tried again.
def test_a_failed_removal_is_reported_and_does_not_fail_the_update() raises:
    var farm = StdHost.new("prune-removal-fails")
    var pruner = RecordingPrune.new()
    var plain = farm.daemon_recording(pruner).keeping_versions(0)
    _two_forced(farm, plain)
    _stale(farm, "0.9.0")
    _web(farm, "3.0.0")
    var pair = alerting(plain^)
    var daemon = pair[0].copy()
    var alerts = pair[1].copy()
    pruner.fault_next(PruneStep.REMOVING)
    assert_equal(daemon.order(farm.update(WEB, "3.0.0", 3)), succeeded())
    assert_equal(
        lines(alerts),
        _strs(
            "hostkeeper daemon: level=error alert=prune_failed service=web: the old versions of web could not be pruned: 0.9.0: the"
            + " removal was refused; 1.0.0: the removal was refused"
        ),
    )
    assert_equal(_leftovers(farm), 2)
    assert_equal(_versions(farm), _strs("2.0.0", "3.0.0"))

    _web(farm, "4.0.0")
    assert_equal(daemon.order(farm.update(WEB, "4.0.0", 4)), succeeded())
    assert_equal(_leftovers(farm), 0)
    assert_equal(_versions(farm), _strs("3.0.0", "4.0.0"))
    assert_equal(len(lines(alerts)), 1)


# Proves the step record, the seals of the versions kept and `placed.json` are the same bytes after a prune as before it, and the
# prune was told to keep the version switched to. Catches a prune that writes a file another release reads.
def test_prune_adds_no_persisted_field() raises:
    var farm = StdHost.new("prune-no-field")
    var pruner = RecordingPrune.new()
    var daemon = farm.daemon_recording(pruner).keeping_versions(0)
    _two_forced(farm, daemon)
    _stale(farm, "0.9.0")
    var files = List[String]()
    files.append(join(join(farm.rig.state, WEB), RECORD_FILE))
    files.append(join(_web_dir(farm), "1.0.0.seal"))
    files.append(join(_web_dir(farm), "2.0.0.seal"))
    files.append(farm.placed_record_path())
    var before = _bytes_of(files)
    var report = _confirm_as(daemon, WEB, HookedVerb.FORCE, "2.0.0", "2.0.0")
    assert_true(Bool(report), "a report")
    assert_equal(report.value().deleted, _strs("0.9.0"))
    var after = _bytes_of(files)
    assert_equal(len(after), len(before))
    for i in range(len(files)):
        assert_true(after[i] == before[i], files[i])
    var protected = pruner.protected()
    assert_true(len(protected) > 0, "a call")
    var told = protected[len(protected) - 1].copy()
    assert_true("2.0.0" in told.switch_targets, "the prune was told to keep 2.0.0")
    # The host's scratch directory goes with the last use of `farm`, which would be the list of files: keep it to the end.
    _ = farm^


# Proves a step record of a newer schema, a step record that does not parse, a `placed.json` that does not parse, and an unfinished
# record in the post-success watch of a service with no package directory each make the confirmed switch an alert, with nothing
# deleted. Catches a prune that guesses when it cannot read what protects a version.
def test_a_record_that_cannot_be_read_prunes_nothing() raises:
    var farm = StdHost.new("prune-unreadable")
    var rec = _recorded(farm)
    var plain = farm.daemon_layout_prune().keeping_versions(0)
    var pair = alerting(plain^)
    var daemon = pair[0].copy()
    var alerts = pair[1].copy()
    var record = join(join(farm.rig.state, WEB), RECORD_FILE)
    var before = snapshot(farm.rig.packages_dir)
    var texts = _strs('{"schema":99}', "not a record")
    for i in range(len(texts)):
        _write_text(record, texts[i])
        assert_false(Bool(_confirm(daemon)), texts[i])
    _save(farm, WEB, rec)
    _write_text(farm.rig.dir.join("placed/placed.json"), "not JSON")
    assert_false(Bool(_confirm(daemon)))
    assert_equal(snapshot(farm.rig.packages_dir), before)

    var unfinished = rec.copy()
    unfinished.service = "ghost"
    unfinished.state = State.pending()
    unfinished.progress.watching = Optional[Stamp](Stamp.now(farm.clock))
    mkdir_p(join(farm.rig.state, "ghost"))
    _save(farm, "ghost", unfinished)
    assert_false(Bool(_confirm_as(daemon, "ghost", HookedVerb.UPDATE, "1.0.0", "1.0.0")))
    var alerted = lines(alerts)
    assert_equal(len(alerted), 4, msg=String(len(alerted)))
    assert_equal(
        alerted[0],
        "hostkeeper daemon: level=error alert=prune_failed service=web: the old versions of web could not be pruned: the step"
        + " record has schema 99, newer than this daemon",
    )
    for i in range(len(alerted)):
        assert_true("alert=prune_failed" in alerted[i], alerted[i])


# Proves a service `placed.json` records with an installer this daemon has no steps of (one a newer binary installed, before a
# fallback, or `hostkeeper-archive`, which no daemon of this release runs) has nothing pruned, and the confirmed switch is the alert
# naming the installer; a service with no installer recorded has its old versions deleted. Catches a prune that deletes the
# versions of a service whose installer it has no steps of.
def test_a_service_of_an_installer_without_steps_prunes_nothing() raises:
    var farm = StdHost.new("prune-installer")
    _ = _recorded(farm)
    var plain = farm.daemon_layout_prune().keeping_versions(0)
    var pair = alerting(plain^)
    var daemon = pair[0].copy()
    var alerts = pair[1].copy()
    var placed = farm.rig.dir.join("placed/placed.json")
    var before = snapshot(farm.rig.packages_dir)
    var expected = List[String]()
    var installers = _strs("oci-image", "hostkeeper-archive")
    for i in range(len(installers)):
        var installer = installers[i].copy()
        _write_text(placed, '{"schema":1,"installed":{"web":{"installer":"' + installer + '"}}}')
        assert_false(Bool(_confirm(daemon)), installer)
        assert_equal(snapshot(farm.rig.packages_dir), before, msg=installer)
        expected.append(
            String(
                "hostkeeper daemon: level=error alert=prune_failed service=web: the old versions of web could not be pruned: web is"
                + ' installed by the installer "',
                installer,
                '", which this daemon has no steps of',
            )
        )
        assert_equal(lines(alerts), expected)

    _write_text(placed, '{"schema":1,"installed":{}}')
    var report = _confirmed(daemon)
    assert_equal(_sorted(report.deleted), _strs("1.0.0", "4.0.0"))
    assert_equal(_versions(farm), _strs("2.0.0", "3.0.0"))
    assert_equal(lines(alerts), expected, msg="nothing failed")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
