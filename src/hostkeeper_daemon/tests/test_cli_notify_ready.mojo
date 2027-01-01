# =============================================================================
# test_cli_notify_ready.mojo -- the readiness notice of the notifier the flags ask for (`cli_notify.notifier`): systemd's sends
# `READY=1` in one datagram to the notify socket, none sends nothing.
# =============================================================================
#
# The port of the notifiers of crates/hostkeeper-daemon/src/cli.rs (`notifier`: `SystemdNotifier`, `NoNotifier`) over the host
# notifier sum type (`HostNotifier`) that stands for the Rust `Box<dyn ReadyNotifier>`. The Rust tests of the readiness notice are
# tests/ready_file.rs (the file notifier, ported in test_ready_file.mojo) and the start tests, which build the daemon with a fake
# notifier; none sends the notice through the notifier `cli::notifier` builds, so these do.
#
# How the Rust seams read here: `UnixDatagram::bind` and the non-blocking `recv` are `DatagramReceiver.bind_path` and `try_recv`
# (testing_start), as in test_watchdog.mojo.
#
# Not ported: nothing.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_daemon.cli_notify import notifier
from hostkeeper_daemon.testing_cli import daemon_flags
from hostkeeper_daemon.testing_host import StdHost
from hostkeeper_daemon.testing_start import DatagramReceiver, bind_refused_here


def _args(*items: String) -> List[String]:
    """The items as a list."""
    var out = List[String]()
    for item in items:
        out.append(String(item))
    return out^


# Proves the notifier `--notify-systemd` asks for sends `READY=1` as one datagram to the notify socket it is given, and a notifier
# whose socket nobody listens on fails the notice. Catches a readiness notice that never reaches systemd, so a `Type=notify` unit
# stays `activating` until its start timeout, or one sent twice.
def test_the_systemd_notifier_sends_ready_to_the_notify_socket() raises:
    var rig = StdHost.new("cli-notify-systemd")
    if bind_refused_here("the systemd notifier sends ready to the notify socket", rig.rig.dir.join("n.sock")):
        return
    var socket = DatagramReceiver.bind_path(rig.rig.dir.join("n.sock"))
    var flags = daemon_flags(_args("--notify-systemd"))
    var made = notifier(flags, Optional[String](socket.target()))
    made.ready()
    var got = socket.try_recv()
    assert_true(Bool(got), "a datagram")
    assert_equal(got.value(), "READY=1")
    assert_false(Bool(socket.try_recv()), "one datagram")

    var nobody = notifier(flags, Optional[String](rig.rig.dir.join("nobody.sock")))
    var failed = False
    try:
        nobody.ready()
    except:
        failed = True
    assert_true(failed, "no one listens")


# Proves a daemon started with neither `--notify-systemd` nor `--ready-file` has a notifier that tells nobody and does not fail, even
# when a notify socket is set. Catches a notice sent to a socket the daemon was not asked to tell.
def test_the_notifier_without_flags_tells_nobody() raises:
    var rig = StdHost.new("cli-notify-none")
    if bind_refused_here("the notifier without flags tells nobody", rig.rig.dir.join("n.sock")):
        return
    var socket = DatagramReceiver.bind_path(rig.rig.dir.join("n.sock"))
    var made = notifier(daemon_flags(List[String]()), Optional[String](socket.target()))
    made.ready()
    assert_false(Bool(socket.try_recv()), "nothing is sent")
    _ = rig.rig.dir  # the host's directory goes with its last use: keep it until here


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
