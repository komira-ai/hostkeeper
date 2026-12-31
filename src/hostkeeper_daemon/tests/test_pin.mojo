# =============================================================================
# test_pin.mojo -- the pin of a service: root's file that holds the coordinator's orders for the service, what is and is not a
# pin, `hostkeeper pin` and `hostkeeper unpin`, and the coordinator's force that hands the service back.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/pin.rs, all nine tests:
# pin_blocks_the_agents_orders_for_that_service_until_unpin, unpin_restores_following_desired,
# a_forced_order_naming_the_pinned_release_clears_the_pin,
# a_force_of_the_pinned_release_under_an_automatic_order_id_runs_and_keeps_the_pin,
# only_force_and_a_generation_is_an_operators_force_id,
# a_pin_that_is_a_link_or_owned_by_another_account_or_writable_is_not_a_pin_and_is_reported,
# an_unreadable_pin_holds_the_service, a_pin_of_hostkeeper_holds_nothing and
# pin_and_unpin_refuse_what_they_cannot_do_and_say_why.
#
# Not ported: none. The shared fixture tests/fixtures/shared/pins/web (a pin of `2.0.0\n`, API_core 2.10) is not read here: the
# Rust pin.rs does not read it either; the file that checks it against both writers is the pin module's own.
#
# The two permission cases (a pins directory made read-only, a pin file of mode 0) hold as they do in the Rust tests: for a
# test that does not run as root.
# =============================================================================

from hostkeeper_config.names import Version
from hostkeeper_daemon.alerts import alert_line
from hostkeeper_daemon.local_args import PinArgs, UnpinArgs
from hostkeeper_daemon.pin import ALERT_NOT_A_PIN, Look, PINNED_RETRY_SECS, PINS_DIR, is_operator_force, look, look_as, path as pin_path
from hostkeeper_daemon.refusal import Refusal
from hostkeeper_daemon.reply import Reply
from hostkeeper_daemon.testing_assert import alerting, lines, name, succeeded
from hostkeeper_daemon.testing_cli import LocalRun, run_pin, run_unpin
from hostkeeper_daemon.testing_force import UNIT, WEB, link_of
from hostkeeper_daemon.testing_host import NativeHost, StdHost, runs, unit
from hostkeeper_daemon.testing_orders import BASE, d, force_order, uninstall_order, with_order_id
from hostkeeper_daemon.verb import Verb
from hostkeeper_hook import Verdict
from hostkeeper_proto.agent import Order
from hostkeeper_steps._sys import chmod, lstat, mkdir, mkdir_p, read_text, remove_tree, symlink, unlink, unlink_if_there, write_private
from libc.path_calls import FileKind
from std.testing import TestSuite, assert_equal, assert_false, assert_true


# `web` forced to 1.0.0 and then to 2.0.0, both kept: 2.0.0 is `current`, 1.0.0 `previous`.
def _two_kept(label: String) raises -> StdHost:
    var host = StdHost.new(label)
    host.manifest(WEB, "1.0.0", runs(WEB, "1.0.0", [UNIT]))
    host.manifest(WEB, "2.0.0", runs(WEB, "2.0.0", [UNIT, unit(WEB, "new")]))
    var daemon = host.daemon()
    host.forced(daemon, "1.0.0", 1)
    host.forced(daemon, "2.0.0", 2)
    return host^


# The path of the pin of `web`.
def _pin_of(host: StdHost) -> String:
    return pin_path(host.state, name(WEB))


# `path` without its last component `leaf`: the directory the pin sits in.
def _dir_of(path: String, leaf: String) -> String:
    return String(path.removesuffix("/" + leaf))


# The pins directory of the host: the pin of `web` is `<it>/web`.
def _pins_of(host: StdHost) -> String:
    return _dir_of(_pin_of(host), WEB)


# The reply of an order the pin holds, for `reason`.
def _deferred(reason: String) -> Reply:
    return Reply.finished(Verdict.deferred(Optional[UInt64](PINNED_RETRY_SECS)), Optional[String](reason), False)


# A `force` of `web` to `version` under the order id of an operator's force of the generation `generation`, `force-<generation>`.
def _operator_force(host: StdHost, version: String, order_try: UInt64, generation: UInt64) -> Order:
    return with_order_id(host.force(WEB, version, order_try, 0), "force-" + String(generation))


# `text` written as the file `path` with the mode `mode`, whatever was there.
def _put(path: String, text: String, mode: Int) raises:
    _ = unlink_if_there(path)
    var bytes = List[UInt8](text.as_bytes())
    write_private(path, Span(bytes))
    chmod(path, mode)


# `hostkeeper pin --service <service> --version <version>` on the host: its exit status, standard output and standard error.
def _pin_cli(host: StdHost, service: String, version: String) raises -> LocalRun:
    return run_pin(PinArgs(host.state, host.rig.packages_dir, name(service), Version.parse(version)))


# `hostkeeper unpin --service web` on the host.
def _unpin_cli(host: StdHost) raises -> LocalRun:
    return run_unpin(UnpinArgs(host.state, name(WEB)))


# The output of a verb that did what it says: exit 0, `line` on standard output, nothing on standard error.
def _said(run: LocalRun, line: String) raises:
    assert_equal(Int(run.code), 0)
    assert_equal(run.out, line)
    assert_equal(run.err, "")


# Whether some line of `all` contains `needle`.
def _any_contains(all: List[String], needle: String) -> Bool:
    for line in all:
        if needle in line:
            return True
    return False


# How many lines of `all` are exactly `wanted`.
def _count_of(all: List[String], wanted: String) -> Int:
    var n = 0
    for line in all:
        if line == wanted:
            n += 1
    return n


# `found` is the pin of `version`.
def _assert_pinned(found: Look, version: String) raises:
    assert_equal(found.kind, Look.PINNED, String(found))
    assert_equal(found.version.value(), Version.parse(version))


# Proves a pin makes the daemon hold what it should: with `web` pinned at 2.0.0, the coordinator's force of 1.0.0, its
# `force_rollback`, its update to 2.1.0 and its uninstall are each deferred `pinned`, and nothing is fetched or switched; a
# `clear_record` is not held (it changes no version); once `unpin` runs, the force of 1.0.0 runs to `Succeeded`. Catches a pin the
# daemon does not honour, or one that holds what it should not.
def test_pin_blocks_the_agents_orders_for_that_service_until_unpin() raises:
    var host = _two_kept("pin-holds")
    _said(_pin_cli(host, WEB, "2.0.0"), "web: pinned at 2.0.0\n")
    var daemon = host.daemon()
    var downloads = host.downloads()
    assert_equal(daemon.order(host.force(WEB, "1.0.0", 3, 0)), _deferred("pinned"))
    assert_equal(daemon.order(host.force_rollback(WEB, "1.0.0", 4)), _deferred("pinned"))
    assert_equal(daemon.order(host.update(WEB, "2.1.0", 5)), _deferred("pinned"))
    assert_equal(daemon.order(uninstall_order(WEB, 6)), _deferred("pinned"))
    assert_equal(host.downloads(), downloads)
    assert_equal(link_of(host, WEB, "current").value(), "2.0.0")
    var cleared = daemon.execute(Verb.clear_record(name(WEB)))
    assert_true(cleared.refusal() == Optional(Refusal.RECORD_READS), String(cleared))

    _said(_unpin_cli(host), "web: unpinned\n")
    assert_false(Bool(lstat(_pin_of(host))))
    assert_equal(daemon.order(host.force(WEB, "1.0.0", 7, 0)), succeeded())
    assert_equal(link_of(host, WEB, "current").value(), "1.0.0")


# Proves an unpin lets the service follow desired again: a service pinned at the version it runs has its update deferred; after
# `unpin` the next update runs to `Succeeded`, and a second `unpin` says the service was not pinned and exits 0. Catches an unpin
# that leaves the service held, or that fails on a service with no pin.
def test_unpin_restores_following_desired() raises:
    var host = StdHost.new("pin-unpin")
    host.add(WEB, "0.9.0")
    var booted = host.booted()
    var daemon = booted[0].copy()
    _said(_pin_cli(host, WEB, BASE), "web: pinned at 0.0.0\n")
    assert_equal(daemon.order(host.update(WEB, "0.9.0", 1)), _deferred("pinned"))
    assert_equal(link_of(host, WEB, "current").value(), BASE)
    _said(_unpin_cli(host), "web: unpinned\n")
    assert_equal(daemon.order(host.update(WEB, "0.9.0", 2)), succeeded())
    assert_equal(link_of(host, WEB, "current").value(), "0.9.0")
    _said(_unpin_cli(host), "web: not pinned\n")


# Proves a force that names the pinned version clears the pin only when it ran: with `web` pinned at 2.0.0, the coordinator's resend
# of the finished force of 2.0.0 is answered from the record and the pin stays; pinned at 1.0.0 (kept, not running), a force of
# 1.0.0 with a stale try is refused and the pin stays; the force of 1.0.0 with a new try runs to `Succeeded` and removes the pin,
# and the next force, of 2.0.0, is not held. A pin that cannot be removed after its force ran stays, and is the alert
# `pin_not_cleared`. Catches a force that the pin holds when it names the pinned version, a pin dropped by a force that did not
# run, or one left behind by a force that did.
def test_a_forced_order_naming_the_pinned_release_clears_the_pin() raises:
    var host = _two_kept("pin-forced")
    var armed = alerting(host.daemon())
    var daemon = armed[0].copy()
    var log = armed[1].copy()
    _said(_pin_cli(host, WEB, "2.0.0"), "web: pinned at 2.0.0\n")
    var resent = daemon.order(host.force(WEB, "2.0.0", 2, 0))
    assert_true(resent.kind == Reply.FINISHED and resent.resent, String(resent))
    assert_true(Bool(lstat(_pin_of(host))))

    _said(_pin_cli(host, WEB, "1.0.0"), "web: pinned at 1.0.0\n")
    var stale = daemon.order(host.force(WEB, "1.0.0", 1, 0))
    assert_true(stale.refusal() == Optional(Refusal.STALE_TRY), String(stale))
    assert_true(Bool(lstat(_pin_of(host))))
    assert_equal(daemon.order(_operator_force(host, "1.0.0", 3, 3)), succeeded())
    assert_false(Bool(lstat(_pin_of(host))))
    assert_equal(link_of(host, WEB, "current").value(), "1.0.0")
    assert_equal(daemon.order(_operator_force(host, "2.0.0", 4, 4)), succeeded())

    _said(_pin_cli(host, WEB, "1.0.0"), "web: pinned at 1.0.0\n")
    var pins = _pins_of(host)
    chmod(pins, 0o500)
    assert_equal(daemon.order(_operator_force(host, "1.0.0", 5, 5)), succeeded())
    chmod(pins, 0o700)
    assert_true(Bool(lstat(_pin_of(host))))
    assert_true(_any_contains(lines(log), "alert=pin_not_cleared service=web: "), String(len(lines(log))))
    assert_true(host.rig.dir.path.byte_length() > 0, "the host outlives the daemon: its scratch directory goes with its last use")


# Proves the coordinator's own forces neither remove the pin nor are held by it: with `web` running 2.0.0 pinned at 2.0.0, a `force`
# of 2.0.0 under the order id `readiness-restart-1` and one under `repair-2` each run to `Succeeded` and the pin stays; a `force` of
# 1.0.0 under `repair-3`, a version the pin does not name, is deferred `pinned`; and an operator's `force-<n>` of 2.0.0 runs and
# removes the pin. Catches a pin that the coordinator's own forces remove, or that holds them.
def test_a_force_of_the_pinned_release_under_an_automatic_order_id_runs_and_keeps_the_pin() raises:
    var host = _two_kept("pin-automatic-force")
    var daemon = host.daemon()
    _said(_pin_cli(host, WEB, "2.0.0"), "web: pinned at 2.0.0\n")
    var ids = List[String]()
    ids.append("readiness-restart-1")
    ids.append("repair-2")
    for n in range(len(ids)):
        var order = with_order_id(host.force(WEB, "2.0.0", UInt64(3 + n), 0), ids[n])
        assert_equal(daemon.order(order), succeeded(), ids[n])
        assert_equal(read_text(_pin_of(host)), "2.0.0\n")
    var other = with_order_id(host.force(WEB, "1.0.0", 5, 0), "repair-3")
    assert_equal(daemon.order(other), _deferred("pinned"))
    assert_equal(link_of(host, WEB, "current").value(), "2.0.0")
    assert_true(Bool(lstat(_pin_of(host))))

    assert_equal(daemon.order(_operator_force(host, "2.0.0", 6, 6)), succeeded())
    assert_false(Bool(lstat(_pin_of(host))))


# Proves only `force-` followed by digits alone is an operator's force id, and an absent id, `force-`, `force-web-2.0.0`, `force-7a`,
# `repair-7` and `readiness-restart-7` are not. Catches an order id taken for an operator's force that is not one.
def test_only_force_and_a_generation_is_an_operators_force_id() raises:
    assert_true(is_operator_force(Optional[String]("force-7")))
    assert_true(is_operator_force(Optional[String]("force-0")))
    assert_false(is_operator_force(Optional[String]()), "no id")
    var ids = List[String]()
    ids.append("")
    ids.append("force-")
    ids.append("force-web-2.0.0")
    ids.append("force-7a")
    ids.append("repair-7")
    ids.append("readiness-restart-7")
    for id in ids:
        assert_false(is_operator_force(Optional[String](id)), id)


# The alert line of the pin at `path` being no pin for `why`: `look` says `NotAPin` with the whole text, and the daemon's alert is
# `not_a_pin` naming the service and that text.
def _reported(path: String, why: String) raises -> String:
    var text = "the file " + path + " is not a pin: " + why
    var found = look(path)
    assert_equal(found.kind, Look.NOT_A_PIN, String(found))
    assert_equal(found.text, text)
    return alert_line(ALERT_NOT_A_PIN, "service=" + WEB + ": " + text)


# Proves a file at a pin's path that anyone but root could have put there is not taken as a pin, and not ignored without a word: a
# link to a file that names a version, a file its group and others may write, a directory, and a file owned by another account are
# each not a pin, said with its reason; the first three hold nothing, and the daemon says so in the alert `not_a_pin` naming the
# service and the reason. Catches a file at a pin's path taken for a pin that is not one, or one that is ignored without a word.
def test_a_pin_that_is_a_link_or_owned_by_another_account_or_writable_is_not_a_pin_and_is_reported() raises:
    var host = _two_kept("pin-not-a-pin")
    var path = _pin_of(host)
    mkdir_p(_pins_of(host))
    var elsewhere = host.rig.dir.join("elsewhere")
    _put(elsewhere, "2.0.0\n", 0o600)
    var armed = alerting(host.daemon())
    var daemon = armed[0].copy()
    var log = armed[1].copy()
    var not_regular = "it is not a regular file (a link, a directory or a device)"

    symlink(elsewhere, path)
    var link = _reported(path, not_regular)
    assert_equal(daemon.order(host.force(WEB, "1.0.0", 3, 0)), succeeded())
    assert_true(_count_of(lines(log), link) >= 1, link)
    unlink(path)

    _put(path, "1.0.0\n", 0o666)
    var writable = _reported(path, "its group or others may write it")
    assert_equal(daemon.order(host.force(WEB, "2.0.0", 4, 0)), succeeded())
    assert_true(_count_of(lines(log), writable) >= 1, writable)
    unlink(path)

    mkdir(path)
    var directory = _reported(path, not_regular)
    assert_equal(daemon.order(host.force(WEB, "1.0.0", 5, 0)), succeeded())
    assert_equal(_count_of(lines(log), directory), 2)
    remove_tree(path)

    _put(path, "1.0.0\n", 0o600)
    var owner = lstat(path).value().uid
    var trusted = List[UInt32]()
    trusted.append(owner + 1)
    var foreign = look_as(path, trusted)
    assert_equal(foreign.kind, Look.NOT_A_PIN, String(foreign))
    assert_equal(
        foreign.text,
        "the file " + path + " is not a pin: it is owned by the account " + String(owner) + ", not root",
    )
    _assert_pinned(look(path), "1.0.0")
    assert_true(host.rig.dir.path.byte_length() > 0, "the host outlives the daemon: its scratch directory goes with its last use")


# Proves a pin that cannot be read lets no order through: root's file that holds no version, an empty one, and one this account may
# not open, are unreadable, and the coordinator's force and update are deferred `pin_unreadable` with nothing switched; a service
# with no file is not pinned. Catches a pin that cannot be read letting an order through.
def test_an_unreadable_pin_holds_the_service() raises:
    var host = _two_kept("pin-unreadable")
    var path = _pin_of(host)
    assert_equal(look(path).kind, Look.ABSENT)
    mkdir_p(_pins_of(host))
    var daemon = host.daemon()
    var contents = List[String]()
    contents.append("not a version\n")
    contents.append("")
    for n in range(len(contents)):
        _put(path, contents[n], 0o600)
        var found = look(path)
        assert_equal(found.kind, Look.UNREADABLE, String(found))
        assert_equal(found.text, "the pin " + path + " does not hold a version")
        var tries = UInt64(3 + 2 * n)
        assert_equal(daemon.order(host.force(WEB, "1.0.0", tries, 0)), _deferred("pin_unreadable"))
        assert_equal(daemon.order(host.update(WEB, "2.1.0", tries + 1)), _deferred("pin_unreadable"))
        assert_equal(link_of(host, WEB, "current").value(), "2.0.0")
    _put(path, "1.0.0\n", 0o000)
    var denied = look(path)
    var prefix = "the pin " + path + " cannot be read: "
    assert_equal(denied.kind, Look.UNREADABLE, String(denied))
    assert_true(denied.text.startswith(prefix), String(denied))
    assert_equal(daemon.order(host.force(WEB, "1.0.0", 7, 0)), _deferred("pin_unreadable"))
    chmod(path, 0o600)
    assert_true(host.rig.dir.path.byte_length() > 0, "the host outlives the daemon: its scratch directory goes with its last use")


# Proves a pin of hostkeeper itself holds nothing: a pin file of the service `hostkeeper` leaves its force to the force's own
# refusal, `self_service`, not a deferral. Catches a pin of hostkeeper that holds its own path.
def test_a_pin_of_hostkeeper_holds_nothing() raises:
    var host = _two_kept("pin-hostkeeper")
    var path = pin_path(host.state, name("hostkeeper"))
    mkdir_p(_dir_of(path, "hostkeeper"))
    _put(path, "1.0.0\n", 0o600)
    var reply = host.daemon().order(force_order("hostkeeper", "1.0.0", d(), 1, 0))
    assert_true(reply.refusal() == Optional(Refusal.SELF_SERVICE), String(reply))


# Proves `pin` writes only what the daemon would honour, and says why when it cannot: it refuses hostkeeper itself (`self_service`)
# and a version the host does not keep (`not_kept`, naming what it keeps), writing nothing; a pins directory it cannot make is
# `store_failed`; an `unpin` that cannot remove what is at the path is `store_failed` too; and a pin it writes is root's file of the
# version and one newline, mode 0600 in a directory of mode 0700. Catches a `pin` that writes what the daemon would not honour, or
# that fails silently.
def test_pin_and_unpin_refuse_what_they_cannot_do_and_say_why() raises:
    var host = _two_kept("pin-cli")
    var refused_self = _pin_cli(host, "hostkeeper", "1.0.0")
    assert_equal(Int(refused_self.code), 1)
    assert_equal(refused_self.out, "")
    assert_equal(
        refused_self.err,
        "hostkeeper pin: refused: self_service: hostkeeper updates itself by its own path, which no pin holds\n",
    )
    var refused_version = _pin_cli(host, WEB, "3.0.0")
    assert_equal(Int(refused_version.code), 1)
    assert_equal(refused_version.out, "")
    assert_equal(
        refused_version.err,
        "hostkeeper pin: refused: not_kept: web 3.0.0 is not kept on this host, which keeps 2.0.0 (current), 1.0.0\n",
    )
    var pins = _pins_of(host)
    assert_true(pins.endswith("/" + PINS_DIR), pins)
    assert_false(Bool(lstat(pins)))

    _put(pins, "not a directory", 0o600)
    var blocked = _pin_cli(host, WEB, "1.0.0")
    assert_equal(Int(blocked.code), 1)
    assert_equal(blocked.out, "")
    assert_true(blocked.err.startswith("hostkeeper pin: refused: store_failed: the pin: "), blocked.err)
    unlink(pins)

    _said(_pin_cli(host, WEB, "1.0.0"), "web: pinned at 1.0.0\n")
    var path = _pin_of(host)
    assert_equal(read_text(path), "1.0.0\n")
    assert_equal(lstat(path).value().mode & 0o777, 0o600)
    assert_equal(lstat(pins).value().mode & 0o777, 0o700)
    _assert_pinned(look(path), "1.0.0")

    unlink(path)
    mkdir(path)
    var stuck = _unpin_cli(host)
    assert_equal(Int(stuck.code), 1)
    assert_equal(stuck.out, "")
    assert_true(stuck.err.startswith("hostkeeper unpin: refused: store_failed: the pin: "), stuck.err)
    var left = lstat(path)
    assert_true(Bool(left), path)
    assert_true(left.value().kind == FileKind.DIRECTORY)
    # The host owns the scratch directory the pin sits in: keep it alive until the directory has been looked at.
    assert_true(host.state.byte_length() > 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
