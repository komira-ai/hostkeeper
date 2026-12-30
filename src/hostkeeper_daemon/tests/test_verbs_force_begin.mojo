# =============================================================================
# test_verbs_force_begin.mojo -- what a force does before its switch, in the cases the force tests of the Rust do not reach: the
# version directory a seal does not name, a force that meets another force's lock, a record that is not running, a stop that works
# the second time, and a force whose own files cannot be written.
# =============================================================================
#
# Not a port of a whole Rust test file: the Rust functions these cases run (`on_disk`, `locked`, `stop_running`, `begin` of
# crates/hostkeeper-daemon/src/verbs/force/mod.rs) are tested there through the force tests of tests/force.rs and
# tests/force_resume.rs, which test_force_a.mojo, test_force_b.mojo and test_force_resume.mojo port. The cases here are the arms
# those tests leave unrun: `on_disk` of a version directory under another package digest than the order's (the Rust returns
# `None` there too), `locked` met by a lock a force holds, `stop_running` of a record that is pending (the Rust returns `Ok(())`
# for any record that is not `Running`), a first stop that fails and a second that works, and the two `store_failed` returns of
# `begin` (a params file that cannot be removed, a state directory that is a link).
# Not ported: nothing; each case asserts what the Rust code does.
#
# Deviations from the Rust: the Rust asserts the three returns of `on_disk` through `Option` equality; here the version
# directory and the tree digest are compared field by field (`OnDisk` has no `__eq__`).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config.names import Version
from hostkeeper_hook import Step
from hostkeeper_steps._sys import join, lstat, mkdir, mkdir_p, symlink, unlink_if_there
from hostkeeper_steps.layout import Layout
from hostkeeper_steps.record import State
from hostkeeper_steps.record_store import RecordStore
from hostkeeper_steps.seal import Seal, read_seal

from hostkeeper_daemon.locks import Holder, Package, ServiceGuard
from hostkeeper_daemon.order_types import HookedVerb, PackageDigest
from hostkeeper_daemon.refusal import Refusal
from hostkeeper_daemon.reply import Reply
from hostkeeper_daemon.testing_assert import name, succeeded
from hostkeeper_daemon.testing_force import WEB
from hostkeeper_daemon.testing_host import StdHost, TestDaemon
from hostkeeper_daemon.testing_orders import d
from hostkeeper_daemon.verbs_force_begin import locked, on_disk


def _hex(pair: String) -> String:
    """`pair` 32 times: 64 hexadecimal digits."""
    var out = String()
    for _ in range(32):
        out += pair
    return out^


def _list(*items: String) -> List[String]:
    """The given strings as one list."""
    var out = List[String]()
    for item in items:
        out.append(item.copy())
    return out^


def _refused_with(reply: Reply, refusal: Refusal) -> Bool:
    """Whether `reply` is a refusal (or an interruption) of the kind `refusal`."""
    var got = reply.refusal()
    return Bool(got) and got.value() == refusal


def _cut_off(host: StdHost, daemon: TestDaemon) raises:
    """`web` at 1.0.0 runs an update whose `prepare` the launcher loses: its record is `running`, and its lock stays held."""
    host.launcher.lose(WEB, Step.PREPARE)
    var lost = daemon.order(host.update(WEB, "1.0.0", 1))
    assert_true(_refused_with(lost, Refusal.LAUNCHER_FAILED), String(lost))


def _keep(host: StdHost) raises:
    """Uses the host's scratch directory last: Mojo drops a value after its last use, and the directory goes with it, so a test
    that runs an order on the host ends with this call."""
    assert_true(Bool(lstat(host.rig.dir.path)), "the host's scratch directory is still there")


def _locked_reply(daemon: TestDaemon, package: Package) -> Optional[Reply]:
    """What `locked` of `web` for `package` raises, none when it returns the lock."""
    try:
        var guard = locked(daemon.ctx, name(WEB), package, Optional[ServiceGuard]())
        guard^.release()
    except reply:
        return Optional[Reply](reply^)
    return None


# Proves a version directory is held only under the package digest its seal names: a version `web` 2.0.0 that a force installed is
# found, with its directory and the tree digest its seal holds, under the package digest of the seal; under another package digest
# it is not found, and neither is a version the host does not hold.
# Catches a force that switches to a directory staged from another package than the order names.
def test_a_version_directory_is_held_only_under_the_package_digest_of_its_seal() raises:
    var host = StdHost.new("force-begin-on-disk")
    _ = host.pin(WEB, "2.0.0")
    var daemon = host.daemon()
    assert_equal(daemon.order(host.force(WEB, "2.0.0", 1, 0)), succeeded())
    var layout = Layout.package(join(daemon.ctx.dirs.packages, WEB))
    var bytes = read_seal(layout.seal_path("2.0.0"))
    var seal = Seal.parse(Span(bytes))
    var own = PackageDigest.new(seal.package_digest())
    assert_true(Bool(own), "the seal names a package digest")
    var other = _hex("ef")
    assert_true(other != seal.package_digest(), "the digest tried is not the seal's")
    var version = Version.parse("2.0.0")

    var found = on_disk(daemon.ctx, name(WEB), version, own.value().copy())
    assert_true(Bool(found), "found under the seal's package digest")
    assert_equal(found.value().dir, layout.version_path("2.0.0"))
    assert_equal(found.value().tree_digest, seal.tree_digest())

    var wrong = PackageDigest.new(other)
    assert_false(Bool(on_disk(daemon.ctx, name(WEB), version, wrong.value().copy())), "not found under another digest")
    assert_false(
        Bool(on_disk(daemon.ctx, name(WEB), Version.parse("3.0.0"), own.value().copy())), "not found: no such version"
    )
    _keep(host)


# Proves a force that finds the lock held by another force raises that force's answer, and does not wait for it: a force of another
# version is refused `busy` naming the holder (`web is locked by <the holder>`), and the very force that holds the lock (the same
# verb, version and digest) is answered `Running`, which runs nothing; the lock is still the holder's afterwards.
# Catches a force that waits for another force's lock, or takes it over.
def test_a_force_meeting_another_forces_lock_is_busy_or_running() raises:
    var host = StdHost.new("force-begin-held")
    var daemon = host.daemon()
    var service = name(WEB)
    var holder = Package(HookedVerb.FORCE, Version.parse("9.0.0"), PackageDigest.new(d()).value().copy())
    var held: ServiceGuard
    try:
        held = daemon.ctx.locks.take(service, holder.copy())
    except taken:
        raise Error("the lock of web is held by " + String(taken))

    var mine = Package(HookedVerb.FORCE, Version.parse("2.0.0"), PackageDigest.new(d()).value().copy())
    var busy = _locked_reply(daemon, mine)
    assert_true(Bool(busy), "a force of another version is answered")
    assert_equal(busy.value(), Reply.refused(Refusal.BUSY, "web is locked by " + String(Holder.of_package(holder))))

    var same = _locked_reply(daemon, holder)
    assert_true(Bool(same), "the force that holds the lock is answered")
    assert_equal(same.value(), Reply.running())

    assert_true(Bool(daemon.ctx.locks.holder(service)), "the lock is still held")
    held^.release()
    assert_false(Bool(daemon.ctx.locks.holder(service)), "and free once its holder lets go")


# Proves a force asks for no stop of a unit when the update the record holds has no step running: a record that is pending (chosen,
# not started) is flagged forced and its force goes on, no unit is stopped, and the force ends `Succeeded`.
# Catches a force that stops the unit of a step that is not running, or refuses a record that is not running.
def test_a_force_over_a_pending_record_stops_no_unit() raises:
    var host = StdHost.new("force-begin-pending")
    host.add(WEB, "1.0.0")
    _ = host.pin(WEB, "2.0.0")
    var booted = host.booted()
    var daemon = booted[0].copy()
    assert_equal(daemon.order(host.update(WEB, "1.0.0", 1)), succeeded())
    var rec = host.record(WEB)
    rec.state = State.pending()
    RecordStore(join(host.rig.state, WEB)).save(rec)

    assert_equal(daemon.order(host.force(WEB, "2.0.0", 2, 0)), succeeded())
    assert_equal(len(host.launcher.stops()), 0)
    assert_true(Bool(host.record(WEB).force), "the record is the force's journal")


# Proves a stop that fails once is tried again by name and the force goes on when the second works: the update of `web` is cut off in
# `prepare` (its unit stays), the first stop of that unit fails, the second works, and the force takes the lock over and ends
# `Succeeded`, having asked to stop the unit twice.
# Catches a force that gives up at the first failed stop.
def test_a_force_whose_first_stop_fails_and_second_works_goes_on() raises:
    var host = StdHost.new("force-begin-stop-twice")
    host.add(WEB, "1.0.0")
    _ = host.pin(WEB, "2.0.0")
    var booted = host.booted()
    var daemon = booted[0].copy()
    _cut_off(host, daemon)
    host.launcher.fail_stops_times(WEB, 1)
    assert_equal(daemon.order(host.force(WEB, "2.0.0", 2, 0)), succeeded())
    assert_equal(host.launcher.stops(), _list("updater-web-prepare-1", "updater-web-prepare-1"))
    assert_false(Bool(daemon.ctx.locks.holder(name(WEB))), "the force let the lock go")


# Proves a force whose params file of the update it closes cannot be removed ends refused `store_failed` with the error of the state
# directory, after the update was closed: the params file is a directory, the cut-off update's record is closed (it is finished),
# and the answer says the state directory could not be used.
# Catches a force that goes on to switch with a record whose params file it could not remove.
def test_a_force_that_cannot_remove_the_params_file_is_refused() raises:
    var host = StdHost.new("force-begin-params")
    host.add(WEB, "1.0.0")
    _ = host.pin(WEB, "2.0.0")
    var booted = host.booted()
    var daemon = booted[0].copy()
    _cut_off(host, daemon)
    var params = RecordStore(join(host.rig.state, WEB)).params_path()
    _ = unlink_if_there(params)
    mkdir(params)

    var reply = daemon.order(host.force(WEB, "2.0.0", 2, 0))
    assert_true(_refused_with(reply, Refusal.STORE_FAILED), String(reply))
    assert_true(reply.detail.startswith("cannot use the state directory: "), reply.detail)
    assert_equal(host.record(WEB).state.kind, State.FINISHED)


# Proves a force whose service has a link for a state directory is refused `store_failed` naming the directory: the link is not made
# a directory of, and nothing is switched.
# Catches a force that writes its journal through a link.
def test_a_force_whose_state_directory_is_a_link_is_refused() raises:
    var host = StdHost.new("force-begin-link")
    host.add(WEB, "1.0.0")
    _ = host.pin(WEB, "2.0.0")
    var booted = host.booted()
    var daemon = booted[0].copy()
    var dir = daemon.ctx.service_dir(name(WEB))
    var aside = join(host.rig.state, "aside")
    mkdir_p(aside)
    symlink(aside, dir)

    var reply = daemon.order(host.force(WEB, "2.0.0", 2, 0))
    assert_equal(reply, Reply.refused(Refusal.STORE_FAILED, dir + " is not a directory"))
    _keep(host)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
