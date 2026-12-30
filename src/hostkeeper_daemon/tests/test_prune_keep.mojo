# =============================================================================
# test_prune_keep.mojo -- what a prune after a confirmed switch keeps besides what the records use (design section 4.7 and Q14):
# the versions `current` and `previous` name, the version the service's pin names (`pins/<service>` beside the state directory),
# and the newest `--keep-versions` others, newest by the time each was staged; and that it deletes nothing while an update of the
# service is on trial.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/prune_keep.rs, all six tests:
# a_prune_keeps_current_previous_the_pin_and_the_newest_four, the_count_is_the_daemons_and_the_pin_needs_no_newline,
# a_pin_that_cannot_be_read_prunes_nothing, nothing_is_pruned_while_an_update_is_on_trial,
# updates_keep_current_previous_and_the_newest_four_and_a_pin_holds_the_next and
# the_keep_versions_flag_reaches_the_daemon_within_its_range.
#
# Not ported: none. The last test also belongs to the command-line file (test_cli_flags, which API_index.md lists as holding the
# `--keep-versions` cases); it is held here whole, so both files prove the flag: the cli's parser is exercised through
# `testing_cli.settings_of`, which parses `hostkeeper daemon <args>` as the Rust `parsed` does.
#
# The time of a seal is `mtime_ns`, the nanoseconds since the epoch, where the Rust has a `SystemTime`; the sets of the Rust test
# are lists here, compared sorted.
# =============================================================================

from byte_buffer.file_identity import set_file_mtime_ns
from hostkeeper_config.names import Version
from hostkeeper_daemon.locks import Package
from hostkeeper_daemon.order_types import HookedVerb, PackageDigest
from hostkeeper_daemon.pin import PINNED_RETRY_SECS, path as pin_path
from hostkeeper_daemon.ports import DaemonPorts
from hostkeeper_daemon.prune import DEFAULT_KEEP_VERSIONS, MAX_KEEP_VERSIONS
from hostkeeper_daemon.prune_confirm import confirmed_switch
from hostkeeper_daemon.reply import Reply
from hostkeeper_daemon.start import startup
from hostkeeper_daemon.executor import Daemon
from hostkeeper_daemon.testing_assert import alerting, lines, name, snapshot, succeeded
from hostkeeper_daemon.testing_cli import settings_of
from hostkeeper_daemon.testing_force import WEB
from hostkeeper_daemon.testing_host import StdHost
from hostkeeper_daemon.testing_launcher import NoHook
from hostkeeper_daemon.testing_manifest import manifest_text
from hostkeeper_daemon.testing_orders import d, own_version
from hostkeeper_daemon.testing_prune import RecordingPrune
from hostkeeper_daemon.testing_rig import PlainRig, layout_daemon
from hostkeeper_hook import Verdict
from hostkeeper_steps._sys import chmod, join, list_names, lstat, mkdir, mkdir_p, remove_tree, unlink, unlink_if_there, write_private
from hostkeeper_steps.clock import Stamp
from hostkeeper_steps.layout import Layout
from hostkeeper_steps.prune import PruneReport
from hostkeeper_steps.record import State
from hostkeeper_steps.record_store import RecordStore
from libc.path_calls import FileKind
from std.testing import TestSuite, assert_equal, assert_false, assert_true


# A version, from a literal.
def _version(text: String) raises -> Version:
    return Version.parse(text)


# `texts` sorted by byte order: the sets of the Rust test, as lists, made comparable.
def _sorted(texts: List[String]) -> List[String]:
    var out = texts.copy()
    for i in range(1, len(out)):
        var j = i
        while j > 0 and out[j - 1] > out[j]:
            var held = out[j - 1].copy()
            out[j - 1] = out[j].copy()
            out[j] = held^
            j -= 1
    return out^


# The names as one text, for a comparison that says what differed.
def _joined(texts: List[String]) -> String:
    var out = String()
    for i in range(len(texts)):
        out += texts[i] + "|"
    return out^


# The two lists hold the same names, in the same order.
def _same(actual: List[String], expected: List[String], what: String) raises:
    assert_equal(_joined(actual), _joined(expected), what)


# The two lists hold the same names, whatever the order: the Rust sets.
def _same_set(actual: List[String], expected: List[String], what: String) raises:
    assert_equal(_joined(_sorted(actual)), _joined(_sorted(expected)), what)


# `<n>.0.0` for each of `ns`.
def _numbered(*ns: Int) -> List[String]:
    var out = List[String]()
    for i in range(len(ns)):
        out.append(String(ns[i]) + ".0.0")
    return out^


# The names `texts`, as a set.
def _set(*texts: String) -> List[String]:
    var out = List[String]()
    for i in range(len(texts)):
        out.append(texts[i])
    return out^


# The major number of a version directory's name.
def _major(text: String) raises -> Int:
    return Int(String(text.split(".")[0]))


# The version directories of `web` under `packages_dir`, by name, ordered by their major number.
def _versions(packages_dir: String) raises -> List[String]:
    var dir = join(packages_dir, WEB)
    var found = List[String]()
    var names = list_names(dir)
    for i in range(len(names)):
        if names[i].startswith("."):
            continue
        var stat = lstat(join(dir, names[i]))
        if stat and stat.value().kind == FileKind.DIRECTORY:
            found.append(names[i])
    for i in range(1, len(found)):
        var j = i
        while j > 0 and _major(found[j - 1]) > _major(found[j]):
            var held = found[j - 1].copy()
            found[j - 1] = found[j].copy()
            found[j] = held^
            j -= 1
    return found^


# The path of `web`'s pin, under the state directory `state`.
def _pin_of(state: String) -> String:
    return pin_path(state, name(WEB))


# The reply of an order the pin holds.
def _pinned() -> Reply:
    return Reply.finished(Verdict.deferred(Optional[UInt64](PINNED_RETRY_SECS)), Optional[String]("pinned"), False)


# The bytes of `text`.
def _bytes(text: String) -> List[UInt8]:
    return List[UInt8](text.as_bytes())


# Writes `bytes` as `web`'s pin under the state directory `state`, mode 0600, whatever was at its path.
def _pin_web(state: String, bytes: List[UInt8]) raises:
    var path = _pin_of(state)
    mkdir_p(String(path.removesuffix("/" + WEB)))
    _ = unlink_if_there(path)
    write_private(path, Span(bytes))
    chmod(path, 0o600)


# Version `<n>.0.0` of `web` staged on `rig` and never switched to, its seal written at second `n`.
def _staged(rig: PlainRig, n: Int) raises:
    var text = String(n) + ".0.0"
    rig.add_with(WEB, text, manifest_text(WEB, text))
    var layout = Layout.package(join(rig.packages_dir, WEB))
    assert_true(set_file_mtime_ns(layout.seal_path(text), n * 1000000000))


# The confirmed switch of `web` to `text` on `daemon`, under its lock.
def _confirm[P: DaemonPorts](daemon: Daemon[P], text: String) raises -> Optional[PruneReport]:
    var service = name(WEB)
    var held = Package(HookedVerb.UPDATE, _version(text), PackageDigest.new(d()).value().copy())
    var guard = daemon.ctx.locks.take(service, held^)
    var report = confirmed_switch(daemon.ctx, guard, service, _version(text))
    guard^.release()
    return report^


# Proves a prune keeps each reason to keep a version and no other: with 1.0.0 to 9.0.0 staged in turn, `current` 9.0.0, `previous`
# 8.0.0 and the pin naming 1.0.0, the oldest, a daemon on the default of 4 keeps 9.0.0, 8.0.0, 1.0.0 and the 4 newest others, 4.0.0
# to 7.0.0, and deletes 2.0.0 and 3.0.0 with their seals. Once the pin is gone, a switch to 10.0.0 lets 1.0.0 go with 4.0.0, the
# oldest of the others now, which shows the pin, not its place among the newest, kept 1.0.0. Catches a prune that drops any one
# reason to keep a version, or keeps one for no reason.
def test_a_prune_keeps_current_previous_the_pin_and_the_newest_four() raises:
    var rig = PlainRig.new("keep-reasons", NoHook())
    var daemon = layout_daemon(rig)
    assert_equal(Int(daemon.ctx.keep_versions()), 4)
    assert_equal(Int(DEFAULT_KEEP_VERSIONS), 4)
    var layout = Layout.package(join(rig.packages_dir, WEB))
    for n in range(1, 10):
        _staged(rig, n)
    layout.switch("8.0.0")
    layout.switch("9.0.0")
    _pin_web(rig.state, _bytes("1.0.0\n"))
    var report = _confirm(daemon, "9.0.0").value().copy()
    _same_set(report.deleted, _set("2.0.0", "3.0.0"), "deleted")
    assert_equal(len(report.failed), 0)
    _same(_versions(rig.packages_dir), _numbered(1, 4, 5, 6, 7, 8, 9), "kept")
    for gone in ["2.0.0", "3.0.0"]:
        assert_false(Bool(lstat(join(join(rig.packages_dir, WEB), String(gone) + ".seal"))))

    unlink(_pin_of(rig.state))
    _staged(rig, 10)
    layout.switch("10.0.0")
    var second = _confirm(daemon, "10.0.0").value().copy()
    _same_set(second.deleted, _set("1.0.0", "4.0.0"), "deleted without the pin")
    _same(_versions(rig.packages_dir), _numbered(5, 6, 7, 8, 9, 10), "kept without the pin")


# Proves the count is the daemon's and the pin is read with no newline: a daemon keeping 1 other, of 1.0.0 to 5.0.0 with `current`
# 5.0.0, `previous` 4.0.0 and a pin of 1.0.0 written with no newline, keeps 1.0.0 and 3.0.0, the newest other; a pin of a version
# that is not on the host keeps nothing more; and a daemon keeping none deletes every other version. Catches a count that is not the
# daemon's, or a pin read only with a newline.
def test_the_count_is_the_daemons_and_the_pin_needs_no_newline() raises:
    var rig = PlainRig.new("keep-count", NoHook())
    var layout = Layout.package(join(rig.packages_dir, WEB))
    for n in range(1, 6):
        _staged(rig, n)
    layout.switch("4.0.0")
    layout.switch("5.0.0")
    _pin_web(rig.state, _bytes("1.0.0"))
    var one = layout_daemon(rig).keeping_versions(1)
    assert_equal(Int(one.ctx.keep_versions()), 1)
    var report = _confirm(one, "5.0.0").value().copy()
    _same_set(report.deleted, _set("2.0.0"), "deleted keeping one")
    _same(_versions(rig.packages_dir), _numbered(1, 3, 4, 5), "kept keeping one")

    _pin_web(rig.state, _bytes("0.9.0\n"))
    var none = layout_daemon(rig).keeping_versions(0)
    var emptied = _confirm(none, "5.0.0").value().copy()
    _same_set(emptied.deleted, _set("1.0.0", "3.0.0"), "deleted keeping none")
    _same(_versions(rig.packages_dir), _numbered(4, 5), "kept keeping none")


# The alert a prune that could not go on raises for `why`.
def _failed(why: String) -> String:
    return (
        "hostkeeper daemon: level=error alert=prune_failed service=web: the old versions of web could not be pruned: "
        + why
    )


# Proves a pin that cannot be read is not taken for no pin, which could delete the version it names: a pin that is empty, a bare
# newline, a version with a second line, a word with a space, a name that is no version, bytes that are not UTF-8 or longer than any
# version, a directory where the pin is, and a file where the pins directory is, each make the confirmed switch the alert that
# names the pin, with nothing deleted. Catches a pin that cannot be read taken for no pin.
def test_a_pin_that_cannot_be_read_prunes_nothing() raises:
    var rig = PlainRig.new("keep-bad-pin", NoHook())
    var layout = Layout.package(join(rig.packages_dir, WEB))
    for n in range(1, 5):
        _staged(rig, n)
    layout.switch("3.0.0")
    layout.switch("4.0.0")
    var armed = alerting(layout_daemon(rig).keeping_versions(0))
    var daemon = armed[0].copy()
    var alerts = armed[1].copy()
    var before = snapshot(rig.packages_dir)
    var path = _pin_of(rig.state)
    var malformed = _failed("the pin " + path + " does not hold a version")
    var expected = List[String]()
    var contents = List[List[UInt8]]()
    contents.append(_bytes(""))
    contents.append(_bytes("\n"))
    contents.append(_bytes("1.0.0\n\n"))
    contents.append(_bytes("1.0.0 2.0.0"))
    contents.append(_bytes("-1.0.0"))
    var not_utf8 = _bytes("1.0.")
    not_utf8.append(UInt8(0xFF))
    contents.append(not_utf8^)
    var long = List[UInt8]()
    for _ in range(2000):
        long.append(UInt8(ord("1")))
    contents.append(long^)
    for n in range(len(contents)):
        _pin_web(rig.state, contents[n])
        assert_false(Bool(_confirm(daemon, "4.0.0")), "case " + String(n))
        _same(snapshot(rig.packages_dir), before, "snapshot, case " + String(n))
        expected.append(malformed)
        _same(lines(alerts), expected, "alerts, case " + String(n))

    unlink(path)
    mkdir(path)
    assert_false(Bool(_confirm(daemon, "4.0.0")))
    expected.append(
        _failed(
            "the file " + path + " is not a pin: it is not a regular file (a link, a directory or a device)"
        )
    )
    _same(lines(alerts), expected, "alerts, a directory")
    remove_tree(path)

    var pins = String(path.removesuffix("/" + WEB))
    remove_tree(pins)
    write_private(pins, Span(_bytes("")))
    assert_false(Bool(_confirm(daemon, "4.0.0")))
    expected.append(_failed("the pin " + path + " cannot be read: Not a directory (os error 20)"))
    _same(lines(alerts), expected, "alerts, a file for the pins directory")
    _same(snapshot(rig.packages_dir), before, "snapshot, a file for the pins directory")

    unlink(pins)
    var report = _confirm(daemon, "4.0.0").value().copy()
    _same_set(report.deleted, _set("1.0.0", "2.0.0"), "deleted with no pin")
    _same(lines(alerts), expected, "no alert more")
    _ = rig^


# Proves a confirmed switch prunes nothing while an update is on trial: with `web`'s step record holding an update that is not over
# (`pending`, `running`, or `done` between two steps) and not in the post-success watch, a confirmed switch deletes nothing, calls no
# prune and alerts nothing, though 1.0.0 is beyond what is kept. The same record in the post-success watch, whose commit has
# happened, is pruned, and so is the update that ends `Succeeded` once the record is over. Catches a prune during a trial.
def test_nothing_is_pruned_while_an_update_is_on_trial() raises:
    var farm = StdHost.new("keep-trial")
    for text in ["1.0.0", "2.0.0", "3.0.0"]:
        _ = farm.publish(WEB, String(text))
    var installing = farm.daemon()
    assert_equal(installing.order(farm.install(WEB, "1.0.0", 1)), succeeded())
    assert_equal(installing.order(farm.update(WEB, "2.0.0", 2)), succeeded())
    assert_equal(installing.order(farm.update(WEB, "3.0.0", 3)), succeeded())
    var finished = farm.record(WEB)
    var store = RecordStore(join(farm.state, WEB))
    var pruner = RecordingPrune.new()
    var armed = alerting(farm.daemon_recording(pruner).keeping_versions(0))
    var daemon = armed[0].copy()
    var alerts = armed[1].copy()
    var before = snapshot(farm.rig.packages_dir)
    var trials = List[State]()
    trials.append(State.pending())
    trials.append(State.running(Stamp.now(farm.clock), 100, False))
    trials.append(State.done(Optional[Int32](0), Optional[String]()))
    for n in range(len(trials)):
        var rec = finished.copy()
        rec.state = trials[n].copy()
        rec.progress.watching = Optional[Stamp]()
        store.save(rec)
        assert_false(Bool(_confirm(daemon, "3.0.0")), "state " + String(trials[n].kind))
        _same(snapshot(farm.rig.packages_dir), before, "snapshot, state " + String(trials[n].kind))
        assert_equal(len(pruner.calls()), 0, "prune calls, state " + String(trials[n].kind))
    assert_equal(len(lines(alerts)), 0, _joined(lines(alerts)))

    var watched = finished.copy()
    watched.state = State.pending()
    watched.progress.watching = Optional[Stamp](Stamp.now(farm.clock))
    store.save(watched)
    var report = _confirm(daemon, "3.0.0").value().copy()
    _same_set(report.deleted, _set("1.0.0"), "deleted in the watch")
    _same(pruner.calls(), _set(WEB), "prune calls in the watch")

    store.save(finished)
    _ = farm.publish(WEB, "4.0.0")
    assert_equal(daemon.order(farm.update(WEB, "4.0.0", 4)), succeeded())
    _same(pruner.calls(), _set(WEB, WEB), "prune calls after the update")
    _same(_versions(farm.rig.packages_dir), _numbered(3, 4), "kept after the update")
    _ = farm^


# Proves the keep holds for the orders, not for a direct call only: eight orders of `web` through a daemon on the default leave
# `current` 8.0.0, `previous` 7.0.0 and the 4 staged before them, 3.0.0 to 6.0.0; the pin then names 3.0.0, the oldest, and the two
# updates after it are deferred `pinned` (a pin holds the service's orders), so nothing is deleted. Of the others each prune here
# chooses among (none past 8.0.0), the one staged later has the greater name, so two seals written in the same tick of the file
# system's clock are still ordered as they were staged. Catches a keep that holds for a direct call only.
def test_updates_keep_current_previous_and_the_newest_four_and_a_pin_holds_the_next() raises:
    var farm = StdHost.new("keep-orders")
    var daemon = farm.daemon_layout_prune()
    for n in range(1, 11):
        _ = farm.publish(WEB, String(n) + ".0.0")
    assert_equal(daemon.order(farm.install(WEB, "1.0.0", 1)), succeeded())
    for n in range(2, 9):
        var order = farm.update(WEB, String(n) + ".0.0", UInt64(n))
        assert_equal(daemon.order(order), succeeded(), String(n) + ".0.0")
    _same(_versions(farm.rig.packages_dir), _numbered(3, 4, 5, 6, 7, 8), "kept after eight orders")

    _pin_web(farm.state, _bytes("3.0.0\n"))
    for n in range(9, 11):
        var order = farm.update(WEB, String(n) + ".0.0", UInt64(n))
        assert_equal(daemon.order(order), _pinned(), String(n) + ".0.0")
    _same(_versions(farm.rig.packages_dir), _numbered(3, 4, 5, 6, 7, 8), "kept with the pin holding")
    _ = farm^


# Proves a flag reaches the daemon and takes a count within its range only: with no flag the settings keep 4, `--keep-versions` takes
# 0 and 32 as given, and 33, -1 and a word are usage errors (exit 2, as clap reports them); a daemon started with 2 keeps 2. Catches
# a flag that does not reach the daemon, or takes a count outside its range.
def test_the_keep_versions_flag_reaches_the_daemon_within_its_range() raises:
    assert_equal(Int(settings_of(List[String]()).keep_versions), 4)
    for count in [0, Int(MAX_KEEP_VERSIONS)]:
        var given = String(count)
        var args = List[String]()
        args.append("--keep-versions")
        args.append(given)
        assert_equal(Int(settings_of(args).keep_versions), count)
    assert_equal(Int(MAX_KEEP_VERSIONS), 32)
    for refused in ["33", "-1", "four"]:
        var args = List[String]()
        args.append("--keep-versions")
        args.append(String(refused))
        var raised = False
        try:
            _ = settings_of(args)
        except e:
            raised = True
            assert_equal(Int(e.exit_code()), 2, String(refused))
        assert_true(raised, String(refused))

    var rig = PlainRig.new("keep-flag", NoHook())
    var settings = rig.settings()
    settings.keep_versions = 2
    var started = startup(settings, rig.ports(), own_version())
    assert_equal(Int(started.daemon.ctx.keep_versions()), 2)
    started^.end()
    _ = rig^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
