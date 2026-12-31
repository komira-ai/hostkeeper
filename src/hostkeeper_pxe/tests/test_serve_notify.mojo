# =============================================================================
# test_serve_notify.mojo -- the readiness notice: with `--notify-systemd`, `READY=1` is sent in one datagram to the socket
# systemd named once the start line is logged; without the flag nothing is sent; a start with the flag and no socket is refused
# before anything is bound; a socket that cannot be written refuses the run.
# =============================================================================
#
# The port of crates/hostkeeper-pxe/src/serve/tests/notify.rs (ready_is_sent_to_the_notify_socket_after_the_start,
# nothing_is_sent_without_the_flag, the_flag_without_a_socket_is_refused_before_anything_is_bound,
# a_notice_that_cannot_be_sent_refuses_the_run), and the Mojo-only checks of the notify address.
#
# Where this differs from the Rust: the notify socket is a datagram socket bound to an abstract name with komira's
# `unix_datagram_bind`, read with `recv_some` after a `poll` guard.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from async_rt.reactor.socket_setup import wait_readable
from libc.owned_fd import OwnedFd
from libc.unix_datagram import UnixAddress, unix_datagram_bind

from hostkeeper_steps._sys import join

from hostkeeper_pxe.serve_kit import GUARD_MS, Kit, Running, flag_at, refused
from hostkeeper_pxe.serve_kit import Client
from hostkeeper_pxe.serve_notify import READY, address
from hostkeeper_pxe.serve_sys import current_pid, recv_some


def router_args(kit: Kit, extra: List[String] = List[String]()) raises -> List[String]:
    """The flags of a router-mode run of `kit`, with `extra` after them."""
    var sink = Client()
    return kit.args("router", sink.local(), extra)


def flag(name: String) -> List[String]:
    var out = List[String]()
    out.append(name)
    return out^


def notify_socket(name: String) raises -> Tuple[OwnedFd, String]:
    """A datagram socket bound to an abstract name of this process and test (a socket path in the scratch directory could be
    longer than a socket address allows), and the name as systemd writes it: `@name`."""
    var full = String("pxe-test-", current_pid(), "-", name)
    return (unix_datagram_bind(UnixAddress.abstract_name(full)), String("@", full))


def test_ready_is_sent_to_the_notify_socket_after_the_start() raises:
    """Proves that with `--notify-systemd` the run sends `READY=1`, as one datagram, to the socket named, and serves on; the
    start line is logged first. Catches a `Type=notify` unit that never becomes ready, and one told it is ready before its
    sockets are bound and its seal is checked."""
    var kit = Kit("notify-sent")
    var socket = notify_socket("sent")
    var running = Running(router_args(kit, flag("--notify-systemd")), Optional[String](socket[1]))
    assert_true(wait_readable(socket[0].raw(), -1, GUARD_MS))
    var got = recv_some(socket[0].raw(), 64)
    assert_true(socket[0].is_valid(), "the socket lives until it was read")
    assert_equal(got[1], 0)
    assert_equal(String(unsafe_from_utf8=Span(got[0])), "READY=1")
    var seen = False
    for line in running.seen:
        if "started in router mode" in line:
            seen = True
    assert_true(seen)
    var end = running^.stop()
    assert_true(end.ok(), end.why())
    kit.alive()


def test_nothing_is_sent_without_the_flag() raises:
    """Proves that without `--notify-systemd` nothing is sent, even to a socket systemd named. Catches a service that tells
    systemd it is ready when it was not asked to."""
    var kit = Kit("notify-flag-off")
    var socket = notify_socket("flag-off")
    var running = Running(router_args(kit), Optional[String](socket[1]))
    var end = running^.stop()
    assert_true(end.ok(), end.why())
    var got = recv_some(socket[0].raw(), 64)
    assert_true(socket[0].is_valid(), "the socket lives until it was read")
    assert_equal(got[1], 11)
    assert_equal(len(got[0]), 0)
    kit.alive()


def test_the_flag_without_a_socket_is_refused_before_anything_is_bound() raises:
    """Proves that the flag without a notify socket refuses the start before any file is read or socket bound: one line,
    nothing logged. Catches a `Type=notify` unit started where systemd gave no socket, which would hang until systemd's start
    timeout."""
    var kit = Kit("notify-none")
    var args = router_args(kit, flag("--notify-systemd"))
    args[flag_at(args, "--daemon-config")] = "/nonexistent/daemon.toml"
    var end = refused(args, None)
    assert_equal(end.why(), "--notify-systemd was given, but systemd set no notify socket (NOTIFY_SOCKET)")
    assert_equal(len(end.lines), 0)
    kit.alive()


def test_a_notice_that_cannot_be_sent_refuses_the_run() raises:
    """Proves that a notify socket that cannot be written (no such path, an abstract name nobody listens on) refuses the run
    with a line that names the socket and the error. Catches a unit reported started that systemd was never told about."""
    var kit = Kit("notify-broken")
    var missing = join(kit.root, "nobody.sock")
    var end = refused(router_args(kit, flag("--notify-systemd")), Optional[String](missing))
    assert_false(end.ok())
    assert_true(
        end.why().startswith(String("cannot tell systemd the start is complete, on ", missing, ": ")), end.why()
    )
    var seen = False
    for line in end.lines:
        if "started in router mode" in line:
            seen = True
    assert_true(seen)
    var abstract = refused(router_args(kit, flag("--notify-systemd")), Optional[String]("@pxe-test-nobody-listens"))
    assert_true(
        abstract.why().startswith("cannot tell systemd the start is complete, on @pxe-test-nobody-listens: "),
        abstract.why(),
    )
    kit.alive()


def test_the_notify_address_is_a_path_or_an_abstract_name_after_an_at_sign() raises:
    """Proves that the notify socket named `@x` is the abstract name `x` and any other text a path. Catches a path read as an
    abstract name, which names another socket."""
    assert_true(address("@abc") == UnixAddress.abstract_name("abc"))
    assert_true(address("/run/systemd/notify") == UnixAddress.path("/run/systemd/notify"))
    assert_equal(READY, "READY=1")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
