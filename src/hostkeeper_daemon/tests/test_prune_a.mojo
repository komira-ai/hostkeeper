# =============================================================================
# test_prune_a.mojo -- the prune after a confirmed switch, first half: an update that ends `Succeeded` and a force that moved
# `current` prune the service's package directory to `current` and `previous` under the service's lock alone, keeping what the
# records still use; nothing else prunes. Every daemon here keeps no newest others (`keeping_versions(0)`), so what is left is
# exactly what these reasons keep.
# =============================================================================
#
# The port of the first eight tests of crates/hostkeeper-daemon/tests/prune.rs (871 lines, split in two files: this one holds the
# helpers and the first eight tests, test_prune_b.mojo the helpers it needs and the last seven):
# a_confirmed_switch_leaves_exactly_current_and_previous, the_design_table_rows_hold_in_sequence,
# a_switch_after_a_rollback_keeps_the_version_rolled_back_from, a_prune_racing_a_force_never_removes_the_target,
# prune_never_removes_the_previous_release_of_an_unfinished_record, prune_never_removes_the_target_of_a_switch_under_way,
# a_staged_but_unswitched_tree_survives_until_the_next_confirmed_switch and a_failed_or_deferred_update_prunes_nothing.
# The other seven (a_promotion_pending_success_counts_as_confirmed ... a_service_of_an_installer_without_steps_prunes_nothing) are
# in test_prune_b.mojo. Not ported: nothing.
#
# How the Rust seams read here:
#
#   * `Ports { prune, ..farm.ports() }` is `farm.daemon_layout_prune()` (the production `LayoutPrune`) or
#     `farm.daemon_recording(pruner)` (a `RecordingPrune` that deletes as the host's prune does and records the service of each
#     call); `.keeping_versions(0)` is chained on the result as in Rust.
#   * The Rust `Racer` (a `ForceLockPoint` that runs a second prune from another thread, between a force's switch and its prune)
#     is `TestLockPoint`: it parks the force in `after_switch_before_prune` on a `Gate`, and the test thread does the second prune
#     while the force is parked, reads where `current` is, then releases the force. The force holds the same lock at the same point.
#   * The guard of the service's lock is ended with `release()`, where Rust drops it. A lock refused is the raised `Held`.
#   * A `BTreeSet` of deleted versions is a sorted list here (`_sorted`).
#   * `forced` is `NativeHost.forced`, which asserts the force `Succeeded`; the placed log it clears afterwards is read by no
#     test of this file.
#   * The plain `Rig::new` of the first test is a `StdHost` whose apt fake is never asked.
# =============================================================================

from libc.path_calls import FileKind
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config.names import Version

from hostkeeper_daemon.boot import boot_pass
from hostkeeper_daemon.locks import Package
from hostkeeper_daemon.order_types import HookedVerb, PackageDigest
from hostkeeper_daemon.prune_confirm import confirmed_switch
from hostkeeper_daemon.reply import Reply
from hostkeeper_daemon.testing_assert import name, snapshot, succeeded
from hostkeeper_daemon.testing_host import StdHost, TestDaemon
from hostkeeper_daemon.testing_manifest import manifest_text
from hostkeeper_daemon.testing_orders import d
from hostkeeper_daemon.testing_prune import RecordingPrune, TestLockPoint
from hostkeeper_daemon.testing_threads import spawn_order
from hostkeeper_hook import Class, Phase, Step, Verdict, VerdictKind
from hostkeeper_steps._sys import chmod, join, list_names, lstat, mkdir_p, readlink, write_private
from hostkeeper_steps.artifact import tree_digest
from hostkeeper_steps.clock import Stamp
from hostkeeper_steps.force import ForcePhase, ForceRecord, ForceVerdict
from hostkeeper_steps.layout import Layout
from hostkeeper_steps.prune import PruneReport
from hostkeeper_steps.record import REASON_FORCED_OVER, Record, State
from hostkeeper_steps.record_store import RecordStore

# The service every test here switches.
comptime WEB = "web"


def _strs(*names: String) -> List[String]:
    """The names, as a list."""
    var out = List[String]()
    for i in range(len(names)):
        out.append(names[i].copy())
    return out^


def _ints(*numbers: Int) -> List[Int]:
    """The numbers, as a list."""
    var out = List[Int]()
    for i in range(len(numbers)):
        out.append(numbers[i])
    return out^


def _webs(times: Int) -> List[String]:
    """`web` written `times` times: what the calls of a recording prune are when it was asked for `web` that often."""
    var out = List[String]()
    for _ in range(times):
        out.append(WEB)
    return out^


def _joined(names: List[String]) -> String:
    """The names on one line, for a message."""
    var out = String()
    for i in range(len(names)):
        if i > 0:
            out += ", "
        out += names[i]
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


def _link_of(farm: StdHost, link: String) -> Optional[String]:
    """The version the link `link` (`current`, `previous`) of `web` names; none when there is no such link."""
    try:
        return Optional[String](readlink(join(_web_dir(farm), link)))
    except:
        return Optional[String]()


def _assert_row(farm: StdHost, current: String, previous: String, versions: List[String], label: String = "") raises:
    """What a row of the design's table reads: `current`, `previous`, and the versions on disk."""
    assert_equal(_link_of(farm, "current").or_else(""), current, msg=label + " current")
    assert_equal(_link_of(farm, "previous").or_else(""), previous, msg=label + " previous")
    assert_equal(_versions(farm), versions, msg=label + " versions")


def _two_forced(farm: StdHost, daemon: TestDaemon) raises:
    """`web` forced to 1.0.0, then to 2.0.0, each fetched just before: `current` 2.0.0, `previous` 1.0.0."""
    _web(farm, "1.0.0")
    farm.forced(daemon, "1.0.0", 1)
    _web(farm, "2.0.0")
    farm.forced(daemon, "2.0.0", 2)


def _stale(farm: StdHost, version_text: String) raises:
    """A version of `web` staged and never switched to, sealed."""
    farm.rig.add_with(WEB, version_text, manifest_text(WEB, version_text))


def _is_deferred(reply: Reply) -> Bool:
    """Whether `reply` is an order that ran to `Deferred`."""
    return reply.kind == Reply.FINISHED and reply.verdict.kind == VerdictKind.DEFERRED and not reply.resent


def _write_text(path: String, text: String) raises:
    """`text` as the whole of the file `path`."""
    write_private(path, text.as_bytes())


def _confirm_as(
    daemon: TestDaemon, service_text: String, verb: HookedVerb, held_for: String, switched_to: String
) raises -> Optional[PruneReport]:
    """The confirmed switch of `service_text` to `switched_to` on `daemon`, under a lock held for an order of `verb` for `held_for`."""
    var service = name(service_text)
    var hold = daemon.ctx.locks.take(service, _package(verb, held_for))
    var report = confirmed_switch(daemon.ctx, hold, service, Version.parse(switched_to))
    hold^.release()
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


def _confirmed_to(daemon: TestDaemon, version_text: String) raises -> PruneReport:
    """The confirmed switch of `web` to `version_text`, under a lock held for an update to it; a switch that gave none is an
    error of the test."""
    var report = _confirm_as(daemon, WEB, HookedVerb.UPDATE, version_text, version_text)
    if not report:
        raise Error("the confirmed switch to " + version_text + " gave no report")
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


def _second_prune(daemon: TestDaemon) raises -> String:
    """A prune of `web` by another order: it needs the service's lock, which it never waits for. `locked` when a force holds it
    (anything else holding it is an error of the test), `pruned` when it had the lock."""
    var service = name(WEB)
    var package = _package(HookedVerb.UPDATE, "9.0.0")
    var to = Version.parse("9.0.0")
    try:
        var hold = daemon.ctx.locks.take(service, package)
        _ = confirmed_switch(daemon.ctx, hold, service, to)
        hold^.release()
    except held:
        assert_true(held.is_force(), String(held.holder))
        return "locked"
    return "pruned"


struct Raced(Copyable, Movable):
    """What the second prune found while a force was parked between its switch and its prune, and where `current` was then."""

    var tried: String
    var current: String

    def __init__(out self, var tried: String, var current: String):
        self.tried = tried^
        self.current = current^


def _race_forced(
    farm: StdHost, daemon: TestDaemon, point: TestLockPoint, version_text: String, order_try: UInt64
) raises -> Raced:
    """A force of `web` to `version_text` parked between its switch and its prune; the second prune is tried there, then the
    force goes on and ends `Succeeded`."""
    var gate = point.park_next()
    var forcing = spawn_order(daemon, farm.force(WEB, version_text, order_try, 0))
    gate.entered(forcing)
    var tried = _second_prune(daemon)
    var current = _link_of(farm, "current").or_else("")
    gate.release()
    assert_equal(forcing.result(), succeeded(), msg="the force of " + version_text)
    return Raced(tried^, current^)


def _path_of(entry: String) -> String:
    """The path an entry of a snapshot starts with: its text up to the first newline."""
    var at = entry.find("\n").or_else(-1)
    if at < 0:
        return entry.copy()
    return String(entry[byte=0:at])


def _without_3(entries: List[String]) -> List[String]:
    """The entries of a snapshot of the packages directory but those of 3.0.0 (its tree, its files and its seal)."""
    var out = List[String]()
    for i in range(len(entries)):
        var path = _path_of(entries[i])
        if path == "web/3.0.0" or path.startswith("web/3.0.0/") or path == "web/3.0.0.seal":
            continue
        out.append(entries[i].copy())
    return out^


def _ended(code: Int, verdict: Verdict) -> Bool:
    """Whether `verdict` is what a `prepare` that exits `code` ends in: 1 is `Failed`, 75 `Deferred`, 76 `Halt`."""
    if code == 1:
        return verdict.kind == VerdictKind.FAILED
    if code == 75:
        return verdict.kind == VerdictKind.DEFERRED
    return verdict.kind == VerdictKind.HALT


# Proves a confirmed switch leaves exactly the second and third versions with their seals and the two links: three versions
# switched to in turn, each switch followed by the confirmed-switch call under the service's lock, delete nothing for the first two
# and one version (the first) for the third. Catches a confirmed switch that leaves a third version, or deletes one of the two.
def test_a_confirmed_switch_leaves_exactly_current_and_previous() raises:
    var farm = StdHost.new("prune-confirmed")
    var daemon = farm.daemon_layout_prune().keeping_versions(0)
    var layout = Layout.package(_web_dir(farm))
    var texts = _strs("1.0.0", "2.0.0", "3.0.0")
    for n in range(len(texts)):
        var text = texts[n].copy()
        _stale(farm, text)
        layout.switch(text)
        var report = _confirmed_to(daemon, text)
        assert_equal(len(report.deleted), 1 if n == 2 else 0, msg=text)
    assert_equal(
        list_names(_web_dir(farm)), _strs("2.0.0", "2.0.0.seal", "3.0.0", "3.0.0.seal", "current", "previous")
    )
    assert_equal(_link_of(farm, "current").or_else(""), "3.0.0")
    assert_equal(_link_of(farm, "previous").or_else(""), "2.0.0")


# Proves every row of the design's table: forces to A, B and C give (C, B, B and C on disk); a force back to B, which is on the
# host, gives (B, C, both kept) and asks the repository for nothing (no `apt-get update`, no `apt-get download`); a force to A,
# fetched again, gives (A, B), C and its seal deleted. Catches any row of the design's table going wrong.
def test_the_design_table_rows_hold_in_sequence() raises:
    var farm = StdHost.new("prune-table")
    var pruner = RecordingPrune.new()
    var daemon = farm.daemon_recording(pruner).keeping_versions(0)
    _two_forced(farm, daemon)
    _web(farm, "3.0.0")
    farm.forced(daemon, "3.0.0", 3)
    _assert_row(farm, "3.0.0", "2.0.0", _strs("2.0.0", "3.0.0"), "after C")
    var seen = farm.apt_calls()
    farm.forced(daemon, "2.0.0", 4)
    _assert_row(farm, "2.0.0", "3.0.0", _strs("2.0.0", "3.0.0"), "back to B")
    var tools = farm.apt_labels_since(seen)
    for i in range(len(tools)):
        assert_false(
            tools[i] == "apt-get update" or tools[i] == "apt-get download", "nothing was fetched: " + _joined(tools)
        )
    # 1.0.0 was deleted by the prune: the force stages it from the repository again.
    seen = farm.apt_calls()
    farm.forced(daemon, "1.0.0", 5)
    tools = farm.apt_labels_since(seen)
    assert_true("apt-get download" in tools, _joined(tools))
    _assert_row(farm, "1.0.0", "2.0.0", _strs("1.0.0", "2.0.0"), "to A again")
    assert_false(Bool(lstat(join(_web_dir(farm), "3.0.0.seal"))))


# Proves a switch after a rollback keeps the version rolled back from: after C and a rollback to B, `previous` names C and C stays;
# a further switch to D leaves D and B, `previous` being B, the version left, and C is deleted. Catches a prune that keeps an old
# `previous`, or deletes the version rolled back from.
def test_a_switch_after_a_rollback_keeps_the_version_rolled_back_from() raises:
    var farm = StdHost.new("prune-after-rollback")
    var pruner = RecordingPrune.new()
    var daemon = farm.daemon_recording(pruner).keeping_versions(0)
    _two_forced(farm, daemon)
    _web(farm, "3.0.0")
    farm.forced(daemon, "3.0.0", 3)
    farm.forced(daemon, "2.0.0", 4)
    _assert_row(farm, "2.0.0", "3.0.0", _strs("2.0.0", "3.0.0"), "after the rollback")
    _web(farm, "4.0.0")
    farm.forced(daemon, "4.0.0", 5)
    _assert_row(farm, "4.0.0", "2.0.0", _strs("2.0.0", "4.0.0"), "after D")


# Proves a second prune tried between each force's switch and its prune cannot have the service's lock, which the force holds;
# `current` already names the target there; the force's own prune keeps the target and deletes the version two back; and once the
# force is over, the second prune has the lock. A force to a version an update staged and never switched to keeps that tree.
# Catches a prune that takes no lock, the wrong lock, or a keep set made before the switch.
def test_a_prune_racing_a_force_never_removes_the_target() raises:
    var farm = StdHost.new("prune-race")
    var point = TestLockPoint.new()
    var daemon = farm.daemon_with_point(point).keeping_versions(0)
    _web(farm, "1.0.0")
    var first = _race_forced(farm, daemon, point, "1.0.0", 1)
    _web(farm, "2.0.0")
    var second = _race_forced(farm, daemon, point, "2.0.0", 2)
    _web(farm, "3.0.0")
    var third = _race_forced(farm, daemon, point, "3.0.0", 3)
    assert_equal(first.tried, "locked")
    assert_equal(first.current, "1.0.0")
    assert_equal(second.tried, "locked")
    assert_equal(second.current, "2.0.0")
    assert_equal(third.tried, "locked")
    assert_equal(third.current, "3.0.0")
    assert_equal(_versions(farm), _strs("2.0.0", "3.0.0"))
    assert_equal(_second_prune(daemon), "pruned")

    var staged = StdHost.new("prune-race-staged")
    var staged_point = TestLockPoint.new()
    var staged_daemon = staged.daemon_with_point(staged_point).keeping_versions(0)
    _two_forced(staged, staged_daemon)
    _web(staged, "3.0.0")
    staged.launcher.exits(WEB, Step.PREPARE, 75)
    var reply = staged_daemon.order(staged.update(WEB, "3.0.0", 3))
    assert_true(_is_deferred(reply), String(reply))
    assert_equal(_versions(staged), _strs("1.0.0", "2.0.0", "3.0.0"))
    var last = _race_forced(staged, staged_daemon, staged_point, "3.0.0", 4)
    assert_equal(_versions(staged), _strs("2.0.0", "3.0.0"))
    assert_equal(_link_of(staged, "current").or_else(""), "3.0.0")
    assert_equal(last.tried, "locked")
    assert_equal(last.current, "3.0.0")


# Proves a running record in the post-success watch (the one unfinished record a prune runs under; any other is a trial, see
# test_prune_keep) whose `previous_digest` is the tree of 4.0.0 (neither `current` nor `previous`) keeps 4.0.0; the same record
# closed lets it go, which shows the record, not a blanket keep, protected it; and a watched record with no previous release keeps
# nothing extra. A seal that does not read names no release. Catches a prune that deletes the release an unfinished update may
# still return to, or keeps it for good.
def test_prune_never_removes_the_previous_release_of_an_unfinished_record() raises:
    var farm = StdHost.new("prune-unfinished")
    var rec = _recorded(farm)
    var daemon = farm.daemon_layout_prune().keeping_versions(0)
    var digest = tree_digest(join(_web_dir(farm), "4.0.0"))
    _write_text(join(_web_dir(farm), "5.0.0.seal"), "not a seal")
    rec.previous_digest = Optional[String](digest)
    rec.progress.watching = Optional[Stamp](Stamp.now(farm.clock))
    rec.state = State.running(Stamp.now(farm.clock), 100, False)
    _save(farm, WEB, rec)
    var report = _confirmed(daemon)
    assert_equal(_sorted(report.deleted), _strs("1.0.0", "5.0.0"))
    assert_equal(_versions(farm), _strs("2.0.0", "3.0.0", "4.0.0"))

    rec.state = State.finished(Verdict.succeeded(False), Optional[String]())
    _save(farm, WEB, rec)
    _ = _confirmed(daemon)
    assert_equal(_versions(farm), _strs("2.0.0", "3.0.0"))

    _stale(farm, "4.0.0")
    rec.previous_digest = Optional[String]()
    rec.state = State.pending()
    _save(farm, WEB, rec)
    _ = _confirmed(daemon)
    assert_equal(_versions(farm), _strs("2.0.0", "3.0.0"))


# Proves a force record with no verdict whose target is 4.0.0 keeps it, and the force's verdict written lets it go. Catches a prune
# that looks at `current` and `previous` only.
def test_prune_never_removes_the_target_of_a_switch_under_way() raises:
    var farm = StdHost.new("prune-under-way")
    var rec = _recorded(farm)
    var daemon = farm.daemon_layout_prune().keeping_versions(0)
    var journal = ForceRecord(
        "4.0.0",
        d(),
        Optional[String]("3.0.0"),
        ForcePhase.UNITS_STOPPED,
        2,
        0,
        Optional[String](),
        Optional[ForceVerdict](),
    )
    rec.force = Optional[ForceRecord](journal.copy())
    _save(farm, WEB, rec)
    _ = _confirmed(daemon)
    assert_equal(_versions(farm), _strs("2.0.0", "3.0.0", "4.0.0"))
    journal.verdict = Optional[ForceVerdict](ForceVerdict.succeeded())
    rec.force = Optional[ForceRecord](journal^)
    _save(farm, WEB, rec)
    _ = _confirmed(daemon)
    assert_equal(_versions(farm), _strs("2.0.0", "3.0.0"))


# Proves an update that defers after staging 3.0.0 leaves it whole and sealed, a retry of the update finds it so (the package store
# answers from the host for a sealed version) and defers again, neither prunes, and the next confirmed switch, a force to 4.0.0,
# deletes it. Catches a staged tree deleted when the update that staged it fails to switch, or kept for good.
def test_a_staged_but_unswitched_tree_survives_until_the_next_confirmed_switch() raises:
    var farm = StdHost.new("prune-staged")
    var pruner = RecordingPrune.new()
    var daemon = farm.daemon_recording(pruner).keeping_versions(0)
    _two_forced(farm, daemon)
    _web(farm, "3.0.0")
    var layout = Layout.package(_web_dir(farm))
    farm.launcher.exits_seq(WEB, Step.PREPARE, [75, 75])
    var reply = daemon.order(farm.update(WEB, "3.0.0", 3))
    assert_true(_is_deferred(reply), String(reply))
    layout.check_tree("3.0.0")
    reply = daemon.order(farm.update(WEB, "3.0.0", 4))
    assert_true(_is_deferred(reply), String(reply))
    layout.check_tree("3.0.0")
    assert_equal(pruner.calls(), _webs(2))
    _web(farm, "4.0.0")
    farm.forced(daemon, "4.0.0", 5)
    assert_equal(_versions(farm), _strs("2.0.0", "4.0.0"))
    assert_equal(pruner.calls(), _webs(3))


# The update the force closes `forced_over`: `update` is stopped at its cutover by a force of `web` to 2.0.0, which waits for it;
# neither the update nor the wait prunes, and the force then prunes once.
def _update_closed_by_a_force() raises:
    var farm = StdHost.new("prune-forced-over")
    _web(farm, "0.9.0")
    _web(farm, "1.0.0")
    _web(farm, "2.0.0")
    var pruner = RecordingPrune.new()
    var daemon = farm.daemon_recording(pruner).keeping_versions(0)
    mkdir_p(farm.rig.state)
    chmod(farm.rig.state, 0o700)
    _ = boot_pass(daemon)
    # `web` runs 0.9.0; the prune of the install that put it there is not the update's.
    assert_equal(daemon.order(farm.install(WEB, "0.9.0", 1)), succeeded())
    var installed = pruner.calls()
    var gate = farm.launcher.hold(WEB, Step.CUTOVER)
    var stops = farm.launcher.stops_seen()
    var updating = spawn_order(daemon, farm.update(WEB, "1.0.0", 2))
    gate.entered(updating)
    var waiting = farm.clock.park_next_sleep()
    var forcing = spawn_order(daemon, farm.force(WEB, "2.0.0", 3, 0))
    assert_equal(stops.wait(forcing), "updater-web-cutover-2", msg="the force's stop of the cutover")
    waiting.entered(forcing)
    gate.release()
    assert_equal(
        updating.join(),
        Reply.finished(
            Verdict.failed(Phase.BEFORE_COMMIT, Class.ENVIRONMENT), Optional[String](REASON_FORCED_OVER), False
        ),
    )
    assert_equal(pruner.calls(), installed)
    waiting.release()
    assert_equal(forcing.join(), succeeded())
    var pruned = installed.copy()
    pruned.append(WEB)
    assert_equal(pruner.calls(), pruned)
    # The host's scratch directory goes with the last use of `farm`, which would be the force order above: keep it to the end.
    _ = farm^


# Proves updates that end `Failed` (a `prepare` that exits 1), `Deferred` (75) and halted (76) prune nothing and leave the package
# directory as it was (but for the 3.0.0 the update staged: every other tree and seal is as it was), and an update closed
# `forced_over` by a force prunes nothing itself (the force then prunes once). Catches a prune wired into the generic end of an
# order.
def test_a_failed_or_deferred_update_prunes_nothing() raises:
    var farm = StdHost.new("prune-not-confirmed")
    var pruner = RecordingPrune.new()
    var daemon = farm.daemon_recording(pruner).keeping_versions(0)
    _two_forced(farm, daemon)
    _stale(farm, "0.9.0")
    _web(farm, "3.0.0")
    var before = snapshot(farm.rig.packages_dir)
    # A deferred update is run again by the same order; a failed one is final for its package.
    var codes = _ints(75, 1, 76)
    var tries = _ints(3, 4, 5)
    for i in range(len(codes)):
        var code = codes[i]
        farm.launcher.exits(WEB, Step.PREPARE, code)
        var reply = daemon.order(farm.update(WEB, "3.0.0", UInt64(tries[i])))
        if reply.kind != Reply.FINISHED:
            raise Error(String(reply))
        assert_true(_ended(code, reply.verdict), String(code) + ": " + String(reply))
        assert_equal(pruner.calls(), _webs(2), msg=String(code))
        assert_equal(_without_3(snapshot(farm.rig.packages_dir)), before, msg=String(code))
        assert_equal(_versions(farm), _strs("0.9.0", "1.0.0", "2.0.0", "3.0.0"), msg=String(code))
    _update_closed_by_a_force()


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
