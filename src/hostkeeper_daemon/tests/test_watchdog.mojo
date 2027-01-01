# =============================================================================
# test_watchdog.mojo -- the watchdog notice (`notify.SystemdWatchdog`): systemd's sends `WATCHDOG=1` to the notify socket only when
# systemd set `WATCHDOG_USEC`, and the daemon has it only with `--notify-systemd` and a notify socket.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/watchdog.rs, three of its five tests:
# `with_watchdog_usec_the_systemd_watchdog_writes_watchdog_to_the_notify_socket`,
# `without_watchdog_usec_the_systemd_watchdog_sends_nothing` and `the_daemon_watchdog_needs_the_flag_the_socket_and_watchdog_usec`.
#
# Not ported, each needs the heartbeat loop of the Links row (step H18), which the package does not have (`serve.NoLoops`):
#   * `each_heartbeat_is_followed_by_one_watchdog_notice_and_nothing_else_sends_one` (the heartbeat, enrollment and serve loops of
#     `Links`),
#   * `a_heartbeat_that_has_not_returned_sends_no_watchdog_notice` (a heartbeat loop that hangs),
#   * `a_watchdog_notice_that_fails_is_logged_and_the_loop_beats_on` (the loop's log of a failed notice, `NO_WATCHDOG_NOTICE`).
#
# How the Rust seams read here:
#
#   * `UnixDatagram::bind` and the non-blocking `recv` are `DatagramReceiver.bind_path` and `try_recv` (testing_start): `None` is
#     the answer when no datagram was sent.
#   * `Rig::new` is `StdHost.new()`; `rig.scratch.path().join(x)` is `rig.rig.dir.join(x)`; `OsString` is `String`.
#   * `cli::watchdog(&flags, &vars).alive()` is `cli_notify.watchdog(flags, vars).alive()`; `cli::notifier(&flagged, None).is_err()` is
#     a `StartError` raised by `cli_notify.notifier`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_daemon.cli_notify import SystemdVars, notifier, watchdog
from hostkeeper_daemon.notify import NoWatchdog, SystemdWatchdog, Watchdog
from hostkeeper_daemon.testing_cli import daemon_flags
from hostkeeper_daemon.testing_host import StdHost
from hostkeeper_daemon.testing_start import DatagramReceiver, bind_refused_here

comptime USEC = "60000000"
"""A value of `WATCHDOG_USEC` as systemd sets it: 60 seconds."""


def _args(*items: String) -> List[String]:
    """The items as a list."""
    var out = List[String]()
    for item in items:
        out.append(String(item))
    return out^


def _fails[W: Watchdog](dog: W) -> Bool:
    """Whether the notice `dog` sends is an error."""
    try:
        dog.alive()
    except:
        return True
    return False


def _nothing_waits(socket: DatagramReceiver) raises -> Bool:
    """Whether no datagram is waiting on `socket`."""
    return not Bool(socket.try_recv())


def _one_notice(socket: DatagramReceiver) raises:
    """The one datagram waiting on `socket` is `WATCHDOG=1`."""
    var got = socket.try_recv()
    assert_true(Bool(got), "a datagram")
    assert_equal(got.value(), "WATCHDOG=1")


# Proves that with `WATCHDOG_USEC` set, the notice is exactly `WATCHDOG=1`, in one datagram to the socket at the path it is given; a
# path where no socket listens is an error. Catches a notice that does not reach systemd, reaches it as anything but `WATCHDOG=1`, or
# is sent twice.
def test_with_watchdog_usec_the_systemd_watchdog_writes_watchdog_to_the_notify_socket() raises:
    var rig = StdHost.new("watchdog-notify")
    if bind_refused_here("with watchdog usec the systemd watchdog writes watchdog to the notify socket", rig.rig.dir.join("n.sock")):
        return
    var socket = DatagramReceiver.bind_path(rig.rig.dir.join("n.sock"))
    var dog = SystemdWatchdog(socket.target(), Optional[String](USEC))
    dog.alive()
    _one_notice(socket)
    assert_true(_nothing_waits(socket), "one datagram per notice")

    var nobody = SystemdWatchdog(rig.rig.dir.join("nobody.sock"), Optional[String](USEC))
    assert_true(_fails(nobody))


# Proves that without `WATCHDOG_USEC` the notice sends nothing and is `Ok`, to a socket that listens and to a path where none does;
# `NoWatchdog` is `Ok` too. Catches a notice sent when systemd runs no watchdog for the daemon, or such a notice taken for an error.
def test_without_watchdog_usec_the_systemd_watchdog_sends_nothing() raises:
    var rig = StdHost.new("watchdog-unset")
    if bind_refused_here("without watchdog usec the systemd watchdog sends nothing", rig.rig.dir.join("n.sock")):
        return
    var socket = DatagramReceiver.bind_path(rig.rig.dir.join("n.sock"))
    assert_false(_fails(SystemdWatchdog(socket.target(), Optional[String]())))
    assert_true(_nothing_waits(socket))
    var nobody = SystemdWatchdog(rig.rig.dir.join("nobody.sock"), Optional[String]())
    assert_false(_fails(nobody))
    assert_false(_fails(NoWatchdog()))


# Proves the daemon's watchdog is chosen from `--notify-systemd` and what systemd set: with the flag, the notify socket and
# `WATCHDOG_USEC`, the notice reaches the socket; without `WATCHDOG_USEC`, or without the flag, nothing is sent; without a notify
# socket the watchdog sends nowhere (the readiness notifier refuses that start). Catches the daemon's watchdog chosen from anything
# but the flag and what systemd set.
def test_the_daemon_watchdog_needs_the_flag_the_socket_and_watchdog_usec() raises:
    var rig = StdHost.new("watchdog-cli")
    if bind_refused_here("the daemon watchdog needs the flag the socket and watchdog usec", rig.rig.dir.join("n.sock")):
        return
    var socket = DatagramReceiver.bind_path(rig.rig.dir.join("n.sock"))
    var path = socket.target()
    var flagged = daemon_flags(_args("--notify-systemd"))
    var plain = daemon_flags(List[String]())
    var watched = SystemdVars(Optional[String](path), Optional[String](USEC))

    watchdog(flagged, watched).alive()
    _one_notice(socket)

    # No WATCHDOG_USEC.
    watchdog(flagged, SystemdVars(Optional[String](path), Optional[String]())).alive()
    assert_true(_nothing_waits(socket), "no WATCHDOG_USEC")
    # No --notify-systemd.
    watchdog(plain, watched).alive()
    assert_true(_nothing_waits(socket), "no --notify-systemd")
    # No notify socket.
    watchdog(flagged, SystemdVars(Optional[String](), Optional[String](USEC))).alive()
    assert_true(_nothing_waits(socket), "no notify socket")

    var refused = False
    try:
        _ = notifier(flagged, Optional[String]())
    except:
        refused = True
    assert_true(refused, "the readiness notifier refuses a start with no notify socket")
    _ = rig.rig.dir.copy()  # the directory goes with its last use: keep it until here


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
