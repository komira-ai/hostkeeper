# =============================================================================
# test_activate.mojo -- `hostkeeper activate` (docs/admin.md, "Roll a service back on the host"): root's switch of a service to a
# version the host keeps, with no coordinator and no network, run on the daemon's own state as the force's journal.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/activate.rs. Every test of the Rust file is ported, none is left out:
# activate_switches_to_a_kept_release_with_the_network_unreachable, activate_refuses_an_unkept_release_and_lists_the_kept_ones,
# activate_reverifies_the_tree_digest_and_refuses_a_modified_release, activate_executes_nothing_from_the_release_being_left,
# a_crash_at_every_kill_point_of_activate_resumes_to_the_target_or_the_previous_release,
# activate_whose_units_do_not_start_stays_on_the_target_and_reports_start_failed,
# activate_with_pin_writes_the_pin_and_the_daemon_then_holds_the_coordinators_orders and
# activate_refuses_hostkeeper_an_unreadable_record_and_a_pin_it_cannot_write.
#
# Changes from the Rust: the daemon `hostkeeper activate` puts together is the rig's own daemon (`rig.daemon()`), whose prune is
# `NoPrune`, which deletes nothing, as the Rust `KeepAll` does; `activate_on` is `run_activate_on`, which gives the exit status
# and the two texts; a crash is `StoreSeam.crashing` over a `CrashGate` shared by every store of the daemon, `across` for the
# point and `never` for the count of the writes (the gate counts the writes that began); a file the test changes in place is
# opened by komira's `openat` (the sealed tree's directories are read-only, so a write that goes through a rename would fail).
# No test asserts a time.
# =============================================================================

from libc.at_calls import OpenFlags, at_cwd, openat
from libc.fd_write_all import write_all_fd
from libc.path_calls import FileKind
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config.names import Version
from hostkeeper_daemon.local_args import ActivateArgs
from hostkeeper_daemon.pin import PINNED_RETRY_SECS, PINS_DIR
from hostkeeper_daemon.pin import path as pin_path
from hostkeeper_daemon.ports import StoreSeam
from hostkeeper_daemon.reply import Reply
from hostkeeper_daemon.testing_assert import name
from hostkeeper_daemon.testing_cli import run_activate_on
from hostkeeper_daemon.testing_force import HostState, UNIT, WEB, host_state, link_of
from hostkeeper_daemon.testing_host import StdHost, TestDaemon, runs, unit
from hostkeeper_hook import Verdict
from hostkeeper_install.repository_tools import Network
from hostkeeper_steps._sys import chmod, join, list_entries, lstat, read_text, unlink, write_private
from hostkeeper_steps.force import ForceFailure, ForceVerdict
from hostkeeper_steps.record import RECORD_FILE, CrashPoint
from hostkeeper_steps.record_store import CrashGate


def _two_kept(rig_name: String) raises -> StdHost:
    """`web` forced to 1.0.0 and then to 2.0.0 by the coordinator, with no prune: 2.0.0 is `current`, 1.0.0 `previous`, and both
    are kept whole. Each version runs `UNIT` and a unit of its own (`web-old.service`, `web-new.service`)."""
    var rig = StdHost.new(rig_name)
    var old_units: List[String] = [UNIT, unit(WEB, "old")]
    var new_units: List[String] = [UNIT, unit(WEB, "new")]
    rig.manifest(WEB, "1.0.0", runs(WEB, "1.0.0", old_units))
    rig.manifest(WEB, "2.0.0", runs(WEB, "2.0.0", new_units))
    var daemon = rig.daemon()
    rig.forced(daemon, "1.0.0", 1)
    rig.forced(daemon, "2.0.0", 2)
    return rig^


def _local(rig: StdHost) -> TestDaemon:
    """The daemon `hostkeeper activate` puts together on the rig: its ports, and a prune that keeps every version."""
    return rig.daemon()


def _args(rig: StdHost, service: String, version: String, pin: Bool) raises -> ActivateArgs:
    """`hostkeeper activate --service <service> --version <version> [--pin]` on the rig's directories."""
    return ActivateArgs(rig.rig.config, rig.rig.state, rig.rig.packages_dir, name(service), Version.parse(version), pin)


def _pin_of(rig: StdHost) raises -> String:
    """The path of the pin of `web`."""
    return pin_path(rig.rig.state, name(WEB))


def _pin_text(rig: StdHost) raises -> String:
    """What the pin of `web` holds, read while the rig (and with it its directory) is still borrowed: a path taken from a rig
    and read after the rig's last use finds the directory already removed."""
    return read_text(_pin_of(rig))


def _deferred(reason: String) -> Reply:
    """The reply of an order the pin holds."""
    return Reply.finished(Verdict.deferred(Optional[UInt64](PINNED_RETRY_SECS)), Optional[String](reason), False)


def _exists(path: String) raises -> Bool:
    """Whether anything is at `path`, a link included."""
    return Bool(lstat(path))


def _parent(path: String) -> String:
    """The directory `path` is in."""
    var cut = path.rfind("/").or_else(-1)
    return String(path[byte=:cut])


def _has(items: List[String], item: String) -> Bool:
    """Whether `item` is one of `items`."""
    for i in range(len(items)):
        if items[i] == item:
            return True
    return False


def _set(names: List[String]) -> List[String]:
    """The names in byte order, as the fake service manager lists its active units (a `BTreeSet`)."""
    var out = List[String]()
    for i in range(len(names)):
        var at = len(out)
        while at > 0 and out[at - 1] > names[i]:
            at -= 1
        out.insert(at, names[i])
    return out^


def _joined(items: List[String]) -> String:
    """The items in one line, for the message of an assertion."""
    var out = String()
    for i in range(len(items)):
        if i > 0:
            out += ", "
        out += items[i]
    return out^


def _files_under(dir: String) raises -> List[String]:
    """The regular files under `dir`, in name order."""
    var found = List[String]()
    var entries = list_entries(dir)
    for i in range(len(entries)):
        var path = join(dir, entries[i].path)
        var kind = entries[i].stat.kind
        if kind == FileKind.DIRECTORY:
            var inner = _files_under(path)
            for j in range(len(inner)):
                found.append(inner[j].copy())
        elif kind == FileKind.REGULAR:
            found.append(path^)
    return found^


def _append(path: String, text: String) raises:
    """`text` appended to the file `path`, in place."""
    var fd = openat(at_cwd(), path, OpenFlags.WRITE_ONLY | OpenFlags.APPEND, 0o600)
    _ = write_all_fd(fd.raw(), text.as_bytes(), "write " + path)
    _ = fd^  # the descriptor stays open until the write is done


def _is_link(rig: StdHost, link: String, version: String) -> Bool:
    """Whether the link `link` of `web` names `version`."""
    return link_of(rig, WEB, link) == Optional[String](version)


# Proves an activate that fetches, or asks the package store or the network for anything: with the host's package manager unable
# to download or refresh, `web` goes back from 2.0.0 to 1.0.0, which it keeps; every run of the package manager is offline, none
# downloads and the package store is asked nothing; `current` is 1.0.0 and `previous` 2.0.0, 1.0.0's units run and 2.0.0's do
# not; the force record names no order and keeps the try of the coordinator's last order; and 2.0.0 is still kept. Catches an
# activate that fetches, or asks the package store or the network for anything.
def test_activate_switches_to_a_kept_release_with_the_network_unreachable() raises:
    var rig = _two_kept("activate-offline")
    rig.apt.host.cannot_run("apt-get download")
    rig.apt.host.cannot_run("apt-get update")
    var seen = len(rig.apt.host.calls())
    var asked = len(rig.packages.fetched())
    var said = run_activate_on(_local(rig), _args(rig, WEB, "1.0.0", False))
    assert_equal(said.code, UInt8(0))
    assert_equal(said.out, "web: 1.0.0 is current, 2.0.0 previous\n")
    assert_equal(said.err, "")
    var calls = rig.apt.host.calls()
    var labels = List[String]()
    for i in range(seen, len(calls)):
        labels.append(calls[i].label)
    for i in range(seen, len(calls)):
        assert_true(calls[i].run.network == Network.OFFLINE, msg=_joined(labels))
    assert_false(_has(labels, "apt-get download"), msg=_joined(labels))
    assert_equal(len(rig.packages.fetched()), asked)
    assert_true(_is_link(rig, "current", "1.0.0"))
    assert_true(_is_link(rig, "previous", "2.0.0"))
    var active: List[String] = [UNIT, unit(WEB, "old")]
    assert_equal(rig.units.active(), _set(active))
    var record = rig.record(WEB)
    assert_true(record.order_try == Optional[UInt64](2))
    var force = record.force.value().copy()
    assert_equal(force.target_version, "1.0.0")
    assert_true(force.from_version == Optional[String]("2.0.0"))
    assert_false(Bool(force.order_id))
    assert_equal(force.order_try, UInt64(2))
    assert_equal(force.verdict.value(), ForceVerdict.succeeded())
    assert_true(_exists(rig.version_dir(WEB, "2.0.0")))
    assert_false(_exists(_pin_of(rig)))


# Proves an activate that stages, or switches to, a version the host does not keep, or one that says nothing of what it keeps: a
# version published but not on the host is refused `not_kept`, naming the versions kept, newest first, and which is current;
# nothing on the host changes, the step record included, and `--pin` writes no pin; and a service the host keeps nothing of is
# refused naming none. Catches an activate that stages or switches to a version the host does not keep, or says nothing of what
# it keeps.
def test_activate_refuses_an_unkept_release_and_lists_the_kept_ones() raises:
    var rig = _two_kept("activate-unkept")
    _ = rig.pin(WEB, "3.0.0")
    var before = host_state(rig)
    var record = rig.record(WEB)
    var said = run_activate_on(_local(rig), _args(rig, WEB, "3.0.0", True))
    assert_equal(said.code, UInt8(1))
    assert_equal(said.out, "")
    assert_equal(
        said.err,
        "hostkeeper activate: refused: not_kept: web 3.0.0 is not kept on this host, which keeps 2.0.0 (current), 1.0.0\n",
    )
    assert_equal(host_state(rig), before)
    assert_true(rig.record(WEB) == record)
    assert_false(_exists(_pin_of(rig)))
    assert_false(_exists(rig.version_dir(WEB, "3.0.0")))

    var other = run_activate_on(_local(rig), _args(rig, "api", "1.0.0", False))
    assert_equal(other.code, UInt8(1))
    assert_equal(other.out, "")
    assert_equal(other.err, "hostkeeper activate: refused: not_kept: api 1.0.0 is not kept on this host, which keeps none\n")


# Proves an activate that trusts a seal without looking at the tree again: one byte appended to a file of the kept 1.0.0 makes
# the activate of it refused `release_unreadable`, with nothing on the host changed and no pin written. Catches an activate that
# trusts a seal without looking at the tree again.
def test_activate_reverifies_the_tree_digest_and_refuses_a_modified_release() raises:
    var rig = _two_kept("activate-modified")
    var files = _files_under(rig.version_dir(WEB, "1.0.0"))
    assert_true(len(files) > 0, msg="a file of 1.0.0")
    var file = files[0].copy()
    var mode = lstat(file).value().mode
    chmod(file, 0o600)
    _append(file, "\n")
    chmod(file, mode)
    var before = host_state(rig)
    var said = run_activate_on(_local(rig), _args(rig, WEB, "1.0.0", True))
    assert_equal(said.code, UInt8(1))
    assert_equal(said.out, "")
    assert_true(
        said.err.startswith("hostkeeper activate: refused: release_unreadable: web 1.0.0 is not as its seal says: "),
        msg=said.err,
    )
    assert_equal(host_state(rig), before)
    assert_false(_exists(_pin_of(rig)))


# Proves an activate that runs anything of the release it leaves: going back from 2.0.0 to 1.0.0, no hook step of either release
# runs, no run of the package manager names 2.0.0's version directory in its arguments or as its working directory, and 2.0.0's
# own unit is stopped by name only. Catches an activate that runs anything of the release it leaves.
def test_activate_executes_nothing_from_the_release_being_left() raises:
    var rig = _two_kept("activate-left")
    var left = rig.version_dir(WEB, "2.0.0")
    var seen = len(rig.apt.host.calls())
    var ran = len(rig.launcher.runs())
    var said = run_activate_on(_local(rig), _args(rig, WEB, "1.0.0", False))
    assert_equal(said.code, UInt8(0))
    assert_equal(said.err, "")
    assert_equal(len(rig.launcher.runs()), ran)
    var calls = rig.apt.host.calls()
    for i in range(seen, len(calls)):
        var args = calls[i].run.args.copy()
        for j in range(len(args)):
            assert_false(left in args[j], msg=calls[i].label + ": " + _joined(args))
        if calls[i].run.working_dir:
            var dir = calls[i].run.working_dir.value().copy()
            assert_false(dir == left or dir.startswith(left + "/"), msg=calls[i].label)
    assert_false(_has(rig.units.active(), unit(WEB, "new")))


struct _Baselines(Movable):
    """The host as a start leaves it, untouched and after an uninterrupted `activate --pin` of 1.0.0, and how many record
    writes that activate makes."""

    var previous: HostState
    var target: HostState
    var writes: Int

    def __init__(out self, var previous: HostState, var target: HostState, writes: Int):
        self.previous = previous^
        self.target = target^
        self.writes = writes


def _baselines() raises -> _Baselines:
    """The two hosts a crashed activate may leave after the start pass, and the writes of an activate that is not cut short."""
    var first = _two_kept("activate-crash-previous")
    _ = first.booted()
    var previous = host_state(first)
    var rig = _two_kept("activate-crash-target")
    var gate = CrashGate.never()
    var daemon = _local(rig).with_stores(StoreSeam.crashing(gate))
    var said = run_activate_on(daemon, _args(rig, WEB, "1.0.0", True))
    assert_equal(said.code, UInt8(0))
    assert_equal(said.err, "")
    _ = daemon^
    _ = rig.booted()
    return _Baselines(previous^, host_state(rig), gate.before_writes())


# Proves an activate whose crash leaves the host between two releases, or loses the pin: a crash before and after each of the
# eight writes of its force record, with `--pin`, followed by the daemon's start, leaves the host as an activate that ran to its
# end and a start leave it (1.0.0), or, when the crash came before the force record was first written, as the host was (2.0.0);
# and the pin, written before the record, names 1.0.0 every time. Catches an activate whose crash leaves the host between two
# releases, or loses the pin.
def test_a_crash_at_every_kill_point_of_activate_resumes_to_the_target_or_the_previous_release() raises:
    var base = _baselines()
    assert_equal(base.writes, 8)
    assert_true(base.previous.current == Optional[String]("2.0.0"))
    assert_true(base.target.current == Optional[String]("1.0.0"))
    for n in range(1, base.writes + 1):
        for k in range(2):
            var point = CrashPoint.before_write(UInt64(n)) if k == 0 else CrashPoint.after_write(UInt64(n))
            try:
                _crash_case(base, n, k, point)
            except e:
                raise Error(String(point) + ": " + String(e))


def _crash_case(base: _Baselines, n: Int, k: Int, point: CrashPoint) raises:
    """One crash of `activate --pin` at `point`, then the daemon's start, and what the host and the pin are after."""
    var rig = _two_kept("activate-crash-" + String(n) + "-" + String(k))
    var daemon = _local(rig).with_stores(StoreSeam.crashing(CrashGate.across(point)))
    var said = run_activate_on(daemon, _args(rig, WEB, "1.0.0", True))
    assert_equal(said.code, UInt8(1), msg=String(point))
    assert_equal(said.out, "", msg=String(point))
    assert_true(said.err.startswith("hostkeeper activate: refused: store_failed: "), msg=String(point) + ": " + said.err)
    _ = daemon^
    _ = rig.booted()
    if point == CrashPoint.before_write(1):
        assert_equal(host_state(rig), base.previous, msg=String(point))
    else:
        assert_equal(host_state(rig), base.target, msg=String(point))
    assert_equal(_pin_text(rig), "1.0.0\n", msg=String(point))


# Proves an activate that puts the release it left back, or says it succeeded, when the target's units do not start: it fails
# `start_failed`, says the host stays on 1.0.0 with nothing put back, `current` is 1.0.0 and `previous` 2.0.0, and the force
# record holds the failure. Catches an activate that puts the release it left back, or says it succeeded, when the target's
# units do not start.
def test_activate_whose_units_do_not_start_stays_on_the_target_and_reports_start_failed() raises:
    var rig = _two_kept("activate-start-failed")
    rig.units.fail_start(unit(WEB, "old"))
    var said = run_activate_on(_local(rig), _args(rig, WEB, "1.0.0", False))
    assert_equal(said.code, UInt8(1))
    assert_equal(said.out, "")
    assert_equal(said.err, "hostkeeper activate: failed: start_failed: web is on 1.0.0, and nothing is put back\n")
    assert_true(_is_link(rig, "current", "1.0.0"))
    assert_true(_is_link(rig, "previous", "2.0.0"))
    var force = rig.record(WEB).force.value().copy()
    assert_equal(force.verdict.value(), ForceVerdict.failed(ForceFailure.START_FAILED))


# Proves an `activate --pin` whose pin the daemon does not honour, or one that is not root's alone: the pin holds `1.0.0` and one
# newline, mode 0600 in a directory of mode 0700, and the daemon started after it defers the coordinator's force and update of
# 2.0.0 `pinned`, with `current` still 1.0.0. Catches an `activate --pin` whose pin the daemon does not honour, or one that is
# not root's alone.
def test_activate_with_pin_writes_the_pin_and_the_daemon_then_holds_the_coordinators_orders() raises:
    var rig = _two_kept("activate-pin")
    var said = run_activate_on(_local(rig), _args(rig, WEB, "1.0.0", True))
    assert_equal(said.code, UInt8(0))
    assert_equal(said.out, "web: 1.0.0 is current, 2.0.0 previous, pinned at 1.0.0\n")
    assert_equal(said.err, "")
    var pin = _pin_of(rig)
    assert_equal(read_text(pin), "1.0.0\n")
    assert_equal(lstat(pin).value().mode & 0o777, 0o600)
    assert_equal(lstat(_parent(pin)).value().mode & 0o777, 0o700)
    var booted = rig.booted()
    var daemon = booted[0].copy()
    assert_equal(daemon.order(rig.force(WEB, "2.0.0", 3, 0)), _deferred("pinned"))
    assert_equal(daemon.order(rig.update(WEB, "2.0.0", 4)), _deferred("pinned"))
    assert_true(_is_link(rig, "current", "1.0.0"))


# Proves an activate that switches what it must leave alone: hostkeeper itself is refused `self_service`; a step record that
# does not read is refused `record_unreadable` with no pin written; and a pin that cannot be written is refused `store_failed`
# with nothing switched. Catches an activate that switches hostkeeper itself, goes on past an unreadable record, or goes on
# when its pin cannot be written.
def test_activate_refuses_hostkeeper_an_unreadable_record_and_a_pin_it_cannot_write() raises:
    var rig = _two_kept("activate-refusals")
    var self_ = run_activate_on(_local(rig), _args(rig, "hostkeeper", "1.0.0", True))
    assert_equal(self_.code, UInt8(1))
    assert_equal(self_.out, "")
    assert_equal(
        self_.err,
        "hostkeeper activate: refused: self_service: hostkeeper updates itself by its own path, never by an activate\n",
    )

    var blocker = join(_parent(rig.rig.state), PINS_DIR)
    write_private(blocker, String("not a directory").as_bytes())
    var blocked = run_activate_on(_local(rig), _args(rig, WEB, "1.0.0", True))
    assert_equal(blocked.code, UInt8(1))
    assert_equal(blocked.out, "")
    assert_true(blocked.err.startswith("hostkeeper activate: refused: store_failed: the pin: "), msg=blocked.err)
    assert_true(_is_link(rig, "current", "2.0.0"))
    unlink(blocker)

    var record = join(join(rig.rig.state, WEB), RECORD_FILE)
    write_private(record, String("{ not json").as_bytes())
    var unreadable = run_activate_on(_local(rig), _args(rig, WEB, "1.0.0", True))
    assert_equal(unreadable.code, UInt8(1))
    assert_equal(unreadable.out, "")
    assert_true(unreadable.err.startswith("hostkeeper activate: refused: record_unreadable: "), msg=unreadable.err)
    assert_false(_exists(_pin_of(rig)))
    assert_true(_is_link(rig, "current", "2.0.0"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
