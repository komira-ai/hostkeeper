# =============================================================================
# test_maintain_edges_b.mojo -- the edges of a host's maintenance turn, second half: the clock at its end, the run's parameters
# that are gone or cannot be written, a record damaged under a step, every way a release cannot be read, a leftover archive version
# and the package steps and uninstalls that hold the host.
# =============================================================================
#
# The port of the last ten tests of crates/hostkeeper-daemon/tests/maintain_edges.rs that do not need the heartbeat's link (the
# first ten are test_maintain_edges_a.mojo; the runner of an order, `DaemonMaintain`, is H18's and its one test is not ported):
#   * test_a_drain_deadline_past_the_end_of_time_is_told_as_the_largest_deadline: with the unix clock at `UInt64.max` and a
#     deadline of 5 seconds the drain is bounded by 5 seconds and told 9223372036854775807. Catches a deadline that wraps.
#   * test_a_resumed_turn_without_readable_parameters_halts_at_the_step_that_needs_them: the parameters gone, the `cutover` is not
#     launched and the turn halts saying the file; garbage halts saying they are unreadable; a drain halts the same way. Catches a
#     resumed turn that goes on without the run's parameters.
#   * test_a_params_file_that_cannot_be_written_halts_the_step_that_needs_it: a directory where the temporary file goes halts the
#     drain, or the cutover, with the write's error and no launch. Catches a params file that cannot be written being launched over.
#   * test_a_new_turn_that_cannot_be_written_is_refused_and_launches_nothing: the parameters' file, the record's file and the
#     record's directory blocked in turn are each `store_failed` with the error, nothing launched and no record. Catches a new turn
#     that starts when its parameters or its record cannot be written.
#   * test_a_record_damaged_while_a_step_runs_stops_the_turn: the record overwritten while the `cutover` runs; the answer is an
#     interruption `store_failed` and nothing is launched after. Catches a turn that goes on when its record is damaged under it.
#   * test_every_way_a_release_cannot_be_read_refuses_the_turn: seven breakages each `release_unreadable` with the words that
#     name them, nothing launched and no record. Catches a service passed over when its release cannot be read.
#   * test_a_leftover_archive_version_is_passed_over_and_the_turn_goes_on: `hello`'s `current` an archive version naming no drain
#     (a `[hook]` of other keys, or none) is passed over, said once in the log, its files left. Catches one leftover package
#     refusing every maintenance turn of its host.
#   * test_a_leftover_version_that_is_not_an_archive_version_still_refuses_the_turn: nothing at all, a directory named
#     `manifest.toml`, a manifest naming a `drain` or a `resume`, or garbage still refuses the turn. Catches the pass-over taken for
#     more than an archive version that names no drain.
#   * test_a_finished_step_record_does_not_hold_the_host_and_an_unreadable_one_does: a finished step record lets the turn run; one
#     that does not read, or is of a newer schema, refuses it `busy`. Catches a finished package step holding the host.
#   * test_an_uninstall_under_way_refuses_the_turn: a tombstone of `web` in `placed.json` is `busy` naming it. Catches a turn started
#     over an uninstall half done.
#
# Deviations from the Rust, none of them a weaker assertion: file modes and removals are the `_sys` calls of the package; a
# breakage is a case index (Mojo has no closure table); the shared `Rig.packages` is `packages_dir`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_hook import Verdict
from hostkeeper_steps.launcher import Bound
from hostkeeper_placed.store import PlacedRecord, Tombstone
from hostkeeper_steps._sys import chmod, join, mkdir_p, read_text, remove_tree, symlink, unlink, write_private
from hostkeeper_steps.maintenance_record import MAINTENANCE_RECORD_FILE
from hostkeeper_steps.record import RECORD_FILE, State
from hostkeeper_steps.record_store import RecordStore

from hostkeeper_daemon_maintenance.unix_source import UnixSource
from hostkeeper_daemon.refusal import Refusal
from hostkeeper_daemon.repository_ports import parent_path
from hostkeeper_daemon.reply import Reply
from hostkeeper_daemon.testing_assert import alerting, halted, lines, name, succeeded
from hostkeeper_daemon.testing_launcher import NoHook
from hostkeeper_daemon.testing_launcher_maintain import during_additive_damage_record, launched, params_integer
from hostkeeper_daemon.testing_maintain import (
    ORDER,
    done_over,
    draining,
    halted_with,
    linux_kinds,
    maintain,
    order_of,
    record,
    resumed,
    step_record,
    stopped_after_the_stage,
    strings,
    terms,
    assert_no_record,
    assert_record,
    count_of,
)
from hostkeeper_daemon.testing_rig import PlainRig

comptime _PARAMS = "maintain-params.json"
"""The run's parameters, in the maintenance directory."""
comptime _HELLO = "name = \"hello\"\nversion = \"0.1.92\"\n[hook]\nprogram = \"bin/hello-hook\"\n"
"""The manifest of the `hello` of a release before `target.json`: placed units and a hook that names no drain."""


comptime DRAIN_DEADLINE_KEY = "updater.drain_deadline_unix"
comptime RUN_ID_KEY = "updater.run_id"
comptime SERVICE_KEY = "updater.service"


def _blocked(rig: PlainRig, leaf: String) raises:
    """A directory where the file `leaf` of the maintenance directory would go."""
    mkdir_p(join(rig.maintenance_dir(), leaf))


# Proves that with the unix clock at `UInt64.max` and a deadline of 5 seconds the drain is bounded by 5 seconds and told
# 9223372036854775807, the largest deadline a params file holds. Catches a drain deadline that wraps when the clock is at its end.
def test_a_drain_deadline_past_the_end_of_time_is_told_as_the_largest_deadline() raises:
    var rig = PlainRig.new("edges-deadline-saturates", NoHook())
    draining(rig, "alpha", "1.0.0")
    var daemon = rig.daemon().with_unix_clock(UnixSource.manual(UInt64.max))
    var order = order_of(String(ORDER), 1, terms(linux_kinds(), Optional[UInt64](5)))
    assert_equal(daemon.order(order), succeeded())
    var drain = rig.launcher.additive_ran()[1].copy()
    assert_equal(drain.service, "alpha")
    assert_equal(drain.step, "drain")
    assert_equal(drain.bound, Bound(False, 5))
    var told = params_integer(drain.params, DRAIN_DEADLINE_KEY)
    assert_true(Bool(told), "a deadline in the params")
    assert_equal(told.value(), UInt64(9223372036854775807))
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves a resumed turn without readable parameters halts at the step that needs them: with the file gone the `cutover` is not
# launched and the turn halts saying the parameters and where they were (ending `No such file or directory (os error 2)`); with the
# file not the order's JSON it halts saying the parameters are unreadable; a drain halts the same way. Catches a resumed turn that
# goes on without the run's parameters.
def test_a_resumed_turn_without_readable_parameters_halts_at_the_step_that_needs_them() raises:
    var rig = PlainRig.new("edges-params-missing", NoHook())
    stopped_after_the_stage(rig, maintain(linux_kinds()))
    var params = join(rig.maintenance_dir(), _PARAMS)
    unlink(params)
    var why = halted_with(resumed(rig))
    assert_true(why.startswith("apply linux: the run's parameters " + params + ": "), why)
    assert_true(why.endswith("No such file or directory (os error 2)"), why)
    assert_equal(launched(rig.launcher), strings("hostkeeper prepare"))
    assert_equal(record(rig).value().halted, Optional[String](why))

    var other = PlainRig.new("edges-params-unreadable", NoHook())
    stopped_after_the_stage(other, maintain(linux_kinds()))
    write_private(join(other.maintenance_dir(), _PARAMS), String("not json").as_bytes())
    why = halted_with(resumed(other))
    assert_true(why.startswith("apply linux: the run's parameters: "), why)
    assert_equal(launched(other.launcher), strings("hostkeeper prepare"))
    assert_equal(record(other).value().halted, Optional[String](why))

    var third = PlainRig.new("edges-params-drain", NoHook())
    draining(third, "alpha", "1.0.0")
    stopped_after_the_stage(third, maintain(linux_kinds()))
    unlink(join(third.maintenance_dir(), _PARAMS))
    why = halted_with(resumed(third))
    assert_true(why.startswith("drain alpha: the run's parameters "), why)
    assert_equal(launched(third.launcher), strings("hostkeeper prepare"))
    _ = rig.state  # the scratch directory goes with the last use: keep it until here
    _ = other.state  # the scratch directory goes with the last use: keep it until here
    _ = third.state  # the scratch directory goes with the last use: keep it until here
    _ = rig.state  # the scratch directory goes with the last use: keep it until here
    _ = other.state  # the scratch directory goes with the last use: keep it until here
    _ = third.state  # the scratch directory goes with the last use: keep it until here


# Proves a directory where the temporary file of `alpha`'s params goes halts the drain with the write's error and does not launch
# it, and the same for the `cutover`'s params. Catches a params file that cannot be written being launched over.
def test_a_params_file_that_cannot_be_written_halts_the_step_that_needs_it() raises:
    var blocked = strings("alpha.params.tmp", "maintain-cutover.json.tmp")
    var whys = strings("drain alpha: Is a directory (os error 21)", "apply linux: Is a directory (os error 21)")
    var ran = List[List[String]]()
    ran.append(strings("hostkeeper prepare"))
    ran.append(strings("hostkeeper prepare", "alpha drain"))
    for i in range(len(blocked)):
        var rig = PlainRig.new("edges-write-" + blocked[i], NoHook())
        draining(rig, "alpha", "1.0.0")
        _blocked(rig, blocked[i])
        var daemon = rig.daemon()
        assert_equal(daemon.order(maintain(linux_kinds())), halted(whys[i]), blocked[i])
        assert_equal(launched(rig.launcher), ran[i], blocked[i])
        _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves a new turn whose parameters or record cannot be written is refused `store_failed` with the error, nothing launched and no
# record left: the parameters' file and the record's file each blocked by a directory, and the maintenance directory itself a file.
# Catches a new turn that starts when its parameters or its record cannot be written.
def test_a_new_turn_that_cannot_be_written_is_refused_and_launches_nothing() raises:
    var blocked = strings("maintain-params.json.tmp", "maintenance-record.json.tmp")
    var details = strings(
        "Is a directory (os error 21)",
        "cannot use the maintenance directory: Is a directory (os error 21)",
    )
    for i in range(len(blocked)):
        var rig = PlainRig.new("edges-new-" + blocked[i], NoHook())
        _blocked(rig, blocked[i])
        var daemon = rig.daemon()
        assert_equal(daemon.order(maintain(linux_kinds())), Reply.refused(Refusal.STORE_FAILED, details[i]), blocked[i])
        assert_equal(len(launched(rig.launcher)), 0, blocked[i])
        assert_no_record(rig, blocked[i])
        _ = rig.state  # the scratch directory goes with the last use: keep it until here
    var rig = PlainRig.new("edges-new-dir-is-a-file", NoHook())
    var dir = rig.maintenance_dir()
    mkdir_p(parent_path(dir))
    write_private(dir, String("in the way").as_bytes())
    var daemon = rig.daemon()
    assert_equal(
        daemon.order(maintain(linux_kinds())),
        Reply.refused(Refusal.STORE_FAILED, "cannot use the maintenance directory: Not a directory (os error 20)"),
    )
    assert_equal(len(launched(rig.launcher)), 0)
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves a record overwritten while the `cutover` runs stops the turn with the record as it is (nothing launched after the
# `cutover`) and an answer that is an interruption `store_failed` whose detail starts `maintenance run run-1: `. Catches a turn that
# goes on when its record is damaged under it.
def test_a_record_damaged_while_a_step_runs_stops_the_turn() raises:
    var rig = PlainRig.new("edges-record-damaged", NoHook())
    var file = join(rig.maintenance_dir(), String(MAINTENANCE_RECORD_FILE))
    during_additive_damage_record(rig.launcher, "cutover", file)
    var daemon = rig.daemon()
    var reply = daemon.order(maintain(linux_kinds()))
    assert_true(reply.refusal() == Optional[Refusal](Refusal.STORE_FAILED), String(reply))
    assert_true(reply.kind == Reply.INTERRUPTED, String(reply))
    assert_true(reply.detail.startswith("maintenance run run-1: "), reply.detail)
    assert_equal(launched(rig.launcher), strings("hostkeeper prepare", "hostkeeper cutover"))
    assert_equal(read_text(file), "garbage")
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


def _break(rig: PlainRig, which: Int) raises:
    """The `which`-th way a release breaks, on a host whose `alpha` drains."""
    var alpha = join(rig.packages_dir, "alpha")
    if which == 0:
        unlink(join(alpha, "1.0.0.seal"))
    elif which == 1:
        chmod(join(alpha, "1.0.0.seal"), 0o644)
        write_private(join(alpha, "1.0.0.seal"), String("garbage").as_bytes())
    elif which == 2:
        # The sealed tree's files are read-only: made writable to break the manifest.
        var target = join(alpha, "1.0.0/target.json")
        chmod(target, 0o644)
        write_private(target, String("garbage").as_bytes())
    elif which == 3:
        unlink(join(alpha, "1.0.0/target.json"))
    elif which == 4:
        unlink(join(alpha, "current"))
        write_private(join(alpha, "current"), String("a file").as_bytes())
    elif which == 5:
        rig.link("alpha", "current", "../elsewhere")
    else:
        remove_tree(rig.packages_dir)
        write_private(rig.packages_dir, String("a file").as_bytes())


def _says(which: Int, detail: String) -> Bool:
    """Whether `detail` is what the `which`-th breakage says."""
    if which <= 2:
        return detail.startswith("alpha: ")
    if which == 3:
        return detail.startswith("alpha: the manifest cannot be read: target.json is not an entry: ") and detail.endswith(
            "alpha/1.0.0 holds no target.json"
        )
    if which == 4:
        return detail.startswith("alpha: `current` is not a link: ")
    if which == 5:
        return detail == "alpha: `current` links to ../elsewhere, not to a version directory beside it"
    return detail == "Not a directory (os error 20)"


# Proves each way a release breaks (no seal, a seal that is not one, a manifest that is not one, no `target.json` in a version
# that is not an archive version, a `current` that is a file or names a path, a packages directory that is not a directory)
# refuses the order `release_unreadable` naming the service where there is one, with nothing launched and no record. Catches a
# service passed over when its release cannot be read.
def test_every_way_a_release_cannot_be_read_refuses_the_turn() raises:
    var labels = strings(
        "no-seal", "bad-seal", "bad-manifest", "no-target", "current-is-a-file", "current-names-a-path", "packages-is-a-file"
    )
    for which in range(len(labels)):
        var rig = PlainRig.new("edges-release-" + labels[which], NoHook())
        draining(rig, "alpha", "1.0.0")
        var daemon = rig.daemon()
        _break(rig, which)
        var reply = daemon.order(maintain(linux_kinds()))
        assert_true(reply.kind == Reply.REFUSED, labels[which] + ": " + String(reply))
        assert_true(reply.refusal() == Optional[Refusal](Refusal.RELEASE_UNREADABLE), labels[which] + ": " + String(reply))
        assert_true(_says(which, reply.detail), labels[which] + ": " + reply.detail)
        assert_equal(len(launched(rig.launcher)), 0, labels[which])
        assert_no_record(rig, labels[which])
        _ = rig.state  # the scratch directory goes with the last use: keep it until here


def _leftover_hello(rig: PlainRig, top: Int, text: String) raises -> String:
    """A version `0.1.92` of `hello` that `current` names, left by an earlier release in the layout before `target.json`; `top`
    is 0 for a `manifest.toml` of `text`, 1 for a directory of that name, 2 for nothing; the directory."""
    var dir = join(rig.packages_dir, "hello/0.1.92")
    mkdir_p(dir)
    if top == 0:
        write_private(join(dir, "manifest.toml"), text.as_bytes())
    elif top == 1:
        mkdir_p(join(dir, "manifest.toml"))
    rig.link("hello", "current", "0.1.92")
    return dir


# Proves `hello`'s `current` naming an archive version (a `manifest.toml` and no `target.json`) that names no `drain` and no
# `resume` (a `[hook]` of other keys, or none) does not refuse a `linux` turn: its record plans `alpha` alone, `alpha` is drained,
# `hello`'s files are left as they were, and the log says once that `hello` is passed over, and why. Catches one leftover package
# refusing every maintenance turn of its host.
def test_a_leftover_archive_version_is_passed_over_and_the_turn_goes_on() raises:
    var labels = strings("hook", "no-hook")
    var texts = strings(_HELLO, "name = \"hello\"\n")
    for i in range(len(labels)):
        var rig = PlainRig.new("edges-archive-leftover-" + labels[i], NoHook())
        draining(rig, "alpha", "1.0.0")
        var dir = _leftover_hello(rig, 0, texts[i])
        var made = alerting(rig.daemon())
        var daemon = made[0].copy()
        var log = made[1].copy()
        var reply = daemon.order(maintain(linux_kinds()))
        assert_true(not Bool(reply.refusal()), labels[i] + ": " + String(reply))
        var held = record(rig).value().copy()
        assert_equal(len(held.services), 1, labels[i])
        assert_equal(held.services[0], name("alpha"), labels[i])
        assert_true("alpha drain" in launched(rig.launcher), labels[i])
        assert_equal(read_text(join(dir, "manifest.toml")), texts[i], labels[i])
        var note = (
            "hostkeeper daemon: maintenance: hello is not drained: "
            + dir
            + " is an archive version, which holds no target.json and names no drain"
        )
        assert_equal(count_of(lines(log), note), 1, labels[i])
        _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves a leftover `current` with no `target.json` and no `manifest.toml` file (nothing at all, or a directory of that name), or an
# archive version whose manifest names a `drain` or a `resume`, or cannot be parsed, still refuses the turn `release_unreadable`
# naming the service and the directory, with nothing launched and no record. Catches the pass-over taken for more than an archive
# version that names no drain.
def test_a_leftover_version_that_is_not_an_archive_version_still_refuses_the_turn() raises:
    var labels = strings("empty", "manifest-dir", "drains", "resumes", "garbage")
    var tops = [2, 1, 0, 0, 0]
    var texts = strings("", "", "[hook]\ndrain = \"drain\"\n", "[hook]\nresume = \"resume\"\n", "[hook\n")
    for i in range(len(labels)):
        var rig = PlainRig.new("edges-leftover-" + labels[i], NoHook())
        draining(rig, "alpha", "1.0.0")
        var dir = _leftover_hello(rig, tops[i], texts[i])
        var reply = rig.daemon().order(maintain(linux_kinds()))
        assert_equal(
            reply,
            Reply.refused(
                Refusal.RELEASE_UNREADABLE,
                "hello: the manifest cannot be read: target.json is not an entry: " + dir + " holds no target.json",
            ),
            labels[i],
        )
        assert_equal(len(launched(rig.launcher)), 0, labels[i])
        assert_no_record(rig, labels[i])
        _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves `web`'s finished last update does not hold the host (the turn runs, its record done over no service), while a step record
# that does not read, or is of a newer schema, refuses the order `busy` naming `web`, with nothing launched and no record. Catches a
# finished package step holding the host.
def test_a_finished_step_record_does_not_hold_the_host_and_an_unreadable_one_does() raises:
    var rig = PlainRig.new("edges-step-finished", NoHook())
    var dir = join(rig.state, "web")
    mkdir_p(dir)
    RecordStore(dir).save(step_record(dir, State.finished(Verdict.succeeded(False), Optional[String]())))
    var daemon = rig.daemon()
    assert_equal(daemon.order(maintain(linux_kinds())), succeeded())
    assert_record(rig, done_over(List[String]()))

    var labels = strings("garbage", "newer")
    var texts = strings("not json", '{"schema":999}')
    for i in range(len(labels)):
        var other = PlainRig.new("edges-step-" + labels[i], NoHook())
        var held = join(other.state, "web")
        mkdir_p(held)
        write_private(join(held, String(RECORD_FILE)), texts[i].as_bytes())
        assert_equal(
            other.daemon().order(maintain(linux_kinds())),
            Reply.refused(Refusal.BUSY, "a package step of web is unfinished"),
            labels[i],
        )
        assert_equal(len(launched(other.launcher)), 0, labels[i])
        assert_no_record(other, labels[i])
        _ = other.state  # the scratch directory goes with the last use: keep it until here
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves a tombstone of `web` in `placed.json` refuses the order `busy` naming it, with nothing launched and no record. Catches a
# turn started over an uninstall that is half done.
def test_an_uninstall_under_way_refuses_the_turn() raises:
    var rig = PlainRig.new("edges-uninstalling", NoHook())
    var placed = PlacedRecord()
    placed.put_tombstone("web", Tombstone())
    rig.save_placed(placed)
    var daemon = rig.daemon()
    assert_equal(
        daemon.order(maintain(linux_kinds())), Reply.refused(Refusal.BUSY, "the uninstall of web is unfinished")
    )
    assert_equal(len(launched(rig.launcher)), 0)
    assert_no_record(rig)
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
