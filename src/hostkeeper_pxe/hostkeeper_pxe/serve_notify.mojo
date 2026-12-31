# =============================================================================
# serve_notify.mojo -- the readiness notice of a `Type=notify` unit.
# =============================================================================
#
# The port of crates/hostkeeper-pxe/src/serve/notify.rs: `READY=1` in one datagram to the socket systemd names (a path, or an
# abstract name after `@`), sent once the start of `serve` is complete. The datagram is sent without waiting, so a socket
# whose queue is full is an error the run reports, never a start that hangs.
#
# Where this differs from the Rust: the error is the text komira's `SysError` writes (`unix_datagram_send(...): <NAME>
# (errno <n>)`), where Rust writes the operating system's message; both are what follows the socket's name in the run's
# refusal line.
# =============================================================================

from libc.sys_error import SysError
from libc.unix_datagram import UnixAddress, unix_datagram_send

comptime READY = "READY=1"
"""The message of the readiness notice."""


def address(socket: String) -> UnixAddress:
    """The address of the notify socket `socket`, as systemd gives it: a path, or an abstract name after `@`."""
    var bytes = socket.as_bytes()
    if len(bytes) > 0 and bytes[0] == 0x40:
        return UnixAddress.abstract_name(String(socket[byte=1 : socket.byte_length()]))
    return UnixAddress.path(socket)


def ready(socket: String) raises SysError:
    """Sends `READY` to `socket`.

    Raises `SysError` when the socket's address is not valid, or the datagram could not be sent."""
    var message = String(READY)
    _ = unix_datagram_send(address(socket), message.as_bytes())
