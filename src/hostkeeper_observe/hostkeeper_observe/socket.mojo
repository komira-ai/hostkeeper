# =============================================================================
# socket.mojo -- the registration socket of the agent hostkeeper replaced, and its removal at the start.
# =============================================================================
#
# The port of crates/hostkeeper-observe/src/socket.rs. The previous agent served a registration socket in the run directory,
# on which a service said it was alive. hostkeeper does not carry it: the daemon observes each service itself. A daemon that
# starts on a host moved from that agent removes a socket file left there, before it touches any unit (design sections 5.8 and
# 6.5), so no client connects to a dead socket and takes the silence for an answer. The socket is never made again.
#
# Deviations from the Rust: `UnlinkError` holds the path as a `String` and the cause as an `IoError`; it is raised as a typed
# error where the Rust returns a `Result`.
# =============================================================================

from hostkeeper_steps._sys import IoError, join, unlink_if_there

comptime REGISTER_SOCKET: String = "register.sock"
"""The socket's file name in the run directory."""


struct UnlinkError(Copyable, Movable, Writable):
    """The stale socket is there and could not be removed."""

    var path: String
    """The path of the socket."""
    var source: IoError
    """Why it could not be removed."""

    def __init__(out self, path: String, source: IoError):
        self.path = path.copy()
        self.source = source.copy()

    def write_to(self, mut writer: Some[Writer]):
        writer.write("cannot remove the stale registration socket ", self.path, ": ", self.source)


def unlink_stale_registration_socket(run_dir: String) raises UnlinkError -> Bool:
    """Removes `REGISTER_SOCKET` from `run_dir` (the daemon's run directory, from its config): a socket, or any other file kind
    that can be unlinked. True when one was removed, False when there was none; any other failure is an error, and the daemon
    refuses to start on it."""
    var path = join(run_dir, REGISTER_SOCKET)
    try:
        return unlink_if_there(path)
    except e:
        raise UnlinkError(path, e)
