# =============================================================================
# _posix.mojo -- rename(2), chmod(2), usleep(3), socketpair(2) and close(2):
# the calls Mojo's standard library and komira's packages do not offer as
# functions this package can use.
# =============================================================================
#
# The updater moves a finished download and a finished dump into place with
# rename(2), as the Rust code does with `std::fs::rename`, and makes a request
# body and a dump owner-only with chmod(2), where Rust opens them with mode
# 0600. komira's `fs` renames only inside `write_file_atomic`, which takes the
# whole content in memory; an image tarball and a database dump are too large
# for that. komira's `log` package declares rename(2) the same way, in its own
# module (`log/engine/fs_ops.mojo`). The pause between two readiness checks
# sleeps with usleep(3), not std's `time.sleep`: komira's `async_rt`, which
# `http_client` brings in, declares its own `nanosleep`, and a second
# declaration with another signature fails to link (komira's `job_supervisor`
# sleeps with usleep(3) for the same reason, `loop_clock.mojo`). The tests of
# the client's TLS roots handshake over a socketpair(2), as komira's own TLS
# tests do; no komira function makes one.
#
# FFI-BOUNDARY: this module (below, and at each call).
#
# This module is the one owner of the `rename`, `chmod`, `usleep`,
# `socketpair` and `close` external calls of this package (one declaration per
# symbol). All five are
# fixed-arity libc calls, so no C shim is needed. The public functions take
# and return `String` and integers only: no pointer crosses; `usleep` takes no
# pointer at all. Each call passes a pointer to the NUL-ended
# bytes of a local `String` that the caller owns and that outlives the call;
# the kernel copies the path and keeps nothing, so nothing is freed or owned
# past the call.
# =============================================================================

from std.ffi import external_call, get_errno


def rename_path(src: String, dst: String) raises:
    """Moves `src` to `dst` on one filesystem, replacing `dst` (rename(2)).
    Raises `rename <src> to <dst>: errno <n>` when the call fails."""
    var s = src.copy()
    var d = dst.copy()
    # SAFETY: `s` and `d` own their NUL-ended bytes and live until the end of
    # this function, past the synchronous call; the kernel copies the paths.
    # FFI-BOUNDARY: rename(2) borrows two NUL-ended paths owned by `s` and
    # `d` for the call only; nothing is allocated, owned or freed across it.
    var rc = external_call["rename", Int32](
        s.as_c_string_slice().unsafe_ptr(),
        d.as_c_string_slice().unsafe_ptr(),
    )
    if Int(rc) != 0:
        raise Error("rename " + src + " to " + dst + ": errno " + String(Int(get_errno().value)))


def chmod_path(path: String, mode: Int) raises:
    """Sets the permission bits of `path` to `mode` (chmod(2)). Raises
    `chmod <path>: errno <n>` when the call fails."""
    var p = path.copy()
    # SAFETY: `p` owns its NUL-ended bytes and lives past the synchronous
    # call; the kernel copies the path.
    # FFI-BOUNDARY: chmod(2) borrows the NUL-ended path owned by `p` for the
    # call only, and takes the mode by value; nothing is owned or freed.
    var rc = external_call["chmod", Int32](p.as_c_string_slice().unsafe_ptr(), UInt32(mode))
    if Int(rc) != 0:
        raise Error("chmod " + path + ": errno " + String(Int(get_errno().value)))


def usleep_micros(micros: UInt32):
    """Sleeps `micros` microseconds (usleep(3)); a signal ends it early."""
    # FFI-BOUNDARY: usleep(3) takes a count by value; no pointer crosses.
    _ = external_call["usleep", Int32](micros)


comptime _AF_UNIX: Int32 = 1
comptime _SOCK_STREAM: Int32 = 1
comptime _SOCK_NONBLOCK: Int32 = 0o4000


def socket_pair() raises -> Tuple[Int32, Int32]:
    """Two connected, non-blocking Unix stream sockets (socketpair(2)), each
    the caller's to close with `close_fd`. Raises `socketpair: errno <n>`."""
    var fds = List[Int32](length=2, fill=Int32(-1))
    # FFI-BOUNDARY: socketpair(2) writes two ints into `fds`, which this
    # function owns; the kernel keeps no pointer. The two descriptors it makes
    # are returned to the caller, who owns and closes them.
    # SAFETY: `fds` holds two `Int32`s and lives past the synchronous call.
    var rc = external_call["socketpair", Int32](
        _AF_UNIX, _SOCK_STREAM | _SOCK_NONBLOCK, Int32(0), fds.unsafe_ptr()
    )
    if Int(rc) != 0:
        raise Error("socketpair: errno " + String(Int(get_errno().value)))
    return (fds[0], fds[1])


def close_fd(fd: Int32):
    """Closes `fd` (close(2)); a negative one is left alone."""
    if fd < 0:
        return
    # FFI-BOUNDARY: close(2) takes the descriptor by value and ends the
    # caller's ownership of it; no pointer crosses.
    _ = external_call["close", Int32](fd)
