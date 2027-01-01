# =============================================================================
# test_notify.mojo -- systemd's readiness notifier: the datagram `READY=1` to a notify socket given as a path, as an abstract name,
# and to a socket whose queue is full.
# =============================================================================
#
# The port of the three notifier tests of crates/hostkeeper-daemon/tests/boot_steps.rs that test_boot_steps.mojo leaves:
# `the_systemd_notifier_writes_ready_to_the_given_socket`, `the_systemd_notifier_writes_ready_to_an_abstract_socket` and
# `a_full_notify_queue_fails_the_notice_without_waiting`.
#
# Not ported: none. (The Rust test of the full queue asserts `EAGAIN` on Linux and `ENOBUFS` on macOS; so does this one, each on its own
# platform.)
#
# How the Rust seams read here:
#
#   * `UnixDatagram::bind` and `recv` are `DatagramReceiver.bind_path` / `bind_abstract` and `recv` (testing_start); the abstract
#     address is `@name`, which is `target()` of an abstract receiver.
#   * `NativeHost::new` is `StdHost.new()`; `rig.scratch.path().file_name()` is the last component of `rig.rig.dir.path`.
#   * `error.kind() == WouldBlock` (Linux) is `error.errno == EAGAIN` (11), and `error.raw_os_error() == Some(ENOBUFS)` (macOS) is
#     `error.errno == ENOBUFS` (55): the error of a full queue is the operating system's, as the Rust `io::Error`, which has no kind
#     of its own for it here.
# =============================================================================

from std.sys.info import CompilationTarget
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_daemon.notify import NoNotifier, SystemdNotifier
from hostkeeper_daemon.testing_host import StdHost
from hostkeeper_steps.fakes import linux_only_here
from hostkeeper_daemon.testing_start import DatagramReceiver, bind_refused_here

comptime _FULL_QUEUE: Int = 55 if CompilationTarget.is_macos() else 11
"""The error number of a datagram socket whose queue is full: `ENOBUFS` on macOS, `EAGAIN` on Linux, as the Rust asserts."""


def _fails(notifier: SystemdNotifier) -> Bool:
    """Whether the notice is an error."""
    try:
        notifier.ready()
    except:
        return True
    return False


# Proves the notifier sends exactly `READY=1` to a datagram socket at the path it is given; a path where no socket listens is an
# error; the notifier of a daemon without the flag does nothing. Catches a notice that does not reach systemd, or reaches it as
# anything but `READY=1`.
def test_the_systemd_notifier_writes_ready_to_the_given_socket() raises:
    var rig = StdHost.new("steps-notify")
    if bind_refused_here("the systemd notifier writes ready to the given socket", rig.rig.dir.join("n.sock")):
        return
    var socket = DatagramReceiver.bind_path(rig.rig.dir.join("n.sock"))
    SystemdNotifier(socket.target()).ready()
    assert_equal(socket.recv(), "READY=1")

    var nobody = SystemdNotifier(rig.rig.dir.join("nobody.sock"))
    assert_true(_fails(nobody))
    NoNotifier().ready()


# Proves the notice reaches the abstract socket of the name given as `@name`, as systemd may set it on Linux. Catches an abstract
# notify socket taken for a path.
def test_the_systemd_notifier_writes_ready_to_an_abstract_socket() raises:
    if linux_only_here("the systemd notifier writes ready to an abstract socket", "an abstract notify socket exists on Linux only"):
        return
    var rig = StdHost.new("steps-notify-abstract")
    var parts = rig.rig.dir.path.split("/")
    var unique = String(parts[len(parts) - 1])
    var name = "hostkeeper-test-" + unique
    var socket = DatagramReceiver.bind_abstract(name)
    assert_equal(socket.target(), "@" + name)
    SystemdNotifier("@" + name).ready()
    assert_equal(socket.recv(), "READY=1")


# Proves the notify socket's queue is filled by notices, and the notice then fails at once with the error of a full datagram queue
# (EAGAIN on Linux, ENOBUFS on macOS), not by waiting for the receiver. Catches a readiness notice that hangs the start on a full queue.
def test_a_full_notify_queue_fails_the_notice_without_waiting() raises:
    var rig = StdHost.new("steps-full-queue")
    if bind_refused_here("a full notify queue fails the notice without waiting", rig.rig.dir.join("q.sock")):
        return
    var receiver = DatagramReceiver.bind_path(rig.rig.dir.join("q.sock"))
    # Each notice is a socket of its own, so only the receiver's queue stops the fill.
    var notifier = SystemdNotifier(receiver.target())
    while not _fails(notifier):
        pass
    var failed = False
    var errno = 0
    try:
        notifier.ready()
    except error:
        failed = True
        errno = error.errno
    assert_true(failed, "a full queue")
    assert_equal(errno, _FULL_QUEUE)
    _ = receiver^
    _ = rig^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
