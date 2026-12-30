# =============================================================================
# kernel_kmsg.mojo -- `/dev/kmsg`: the records the kernel logged, read without blocking.
# =============================================================================
#
# The port of `Kmsg`, `DevKmsg` and `read_records` of crates/hostkeeper-daemon/src/kernel_sources.rs (docs/design/host-health-
# alerts.md sections 3.1, 4.2 and 4.5). This boot's lines are followed on `/dev/kmsg`: opened once, without blocking, each read
# taking the records logged since the last, at most `KMSG_MAX_RECORDS` a read.
#
# `read_records` reads from a `ByteSource` until it holds `max` records or more, it has nothing more (`WouldBlock`, or the end
# of a file), or `max` reads. `/dev/kmsg` gives one record a read and `BrokenPipe` when the kernel overwrote the record it was
# at, after which it goes on from the oldest it holds: that read is passed over, as is an `Interrupted` one. A record cut at the
# end of what was read is kept in `partial` for the next call.
#
# Deviations from the Rust:
#   * `Read` is the trait `ByteSource` (one read into a buffer of a given size); `FdSource` is the one over an open descriptor.
#   * `io::ErrorKind::WouldBlock`, `BrokenPipe` and `Interrupted` are read from the error's errno (`EAGAIN`, `EPIPE`, `EINTR`).
#   * The device is opened without following a link at its end (`/dev/kmsg` is a device node, never a link).
#   * `DevKmsg.read()` keeps the descriptor and the bytes of a cut record in its own fields, taking them out for the call and
#     putting them back, so a read that fails keeps both, as the Rust does.
# =============================================================================

from libc.sys_error import Errno, SysError
from libc.owned_fd import OwnedFd

from hostkeeper_steps._sys import IoError, open_nofollow, read_some

from hostkeeper_daemon_health.kernel_log import KmsgRecord, parse_kmsg

comptime KMSG = "/dev/kmsg"
"""The kernel's log device."""

comptime KMSG_UNDER_ROOT = "dev/kmsg"
"""The kernel's log device, under the host's root."""

comptime KMSG_MAX_RECORDS: Int = 4096
"""The most records one read of `/dev/kmsg` takes; the rest wait for the next."""

comptime _READ_BYTES: Int = 8192
"""The most bytes one read takes: far above a record (the kernel refuses a record over 1 KiB of text)."""

comptime _EINTR: Int = 4
comptime _EPIPE: Int = 32


trait Kmsg(Movable, Deinitable):
    """`/dev/kmsg`: the records the kernel logged."""

    def read(mut self, max: Int) raises IoError -> List[KmsgRecord]:
        """The records logged since the last call (at the first, every record the kernel still holds), oldest first; it stops
        reading once it holds `max` or more. Raises when the device could not be opened or read."""
        ...


trait ByteSource(Movable, Deinitable):
    """Where bytes are read from: Rust's `Read`."""

    def read_chunk(mut self, mut buffer: List[UInt8], cap: Int) raises IoError -> Int:
        """Reads at most `cap` bytes into `buffer`, replacing what it held: how many it read (0 at the end)."""
        ...


struct FdSource(ByteSource, Movable):
    """A `ByteSource` over an open file."""

    var fd: OwnedFd
    """The file."""

    def __init__(out self, var fd: OwnedFd):
        self.fd = fd^

    def read_chunk(mut self, mut buffer: List[UInt8], cap: Int) raises IoError -> Int:
        return read_some(self.fd, buffer, cap)


def _is_would_block(e: IoError) -> Bool:
    """Whether `e` is `EAGAIN`: nothing to read yet."""
    return SysError(String(), Int32(e.errno)).errno == Errno.EAGAIN


def read_records[R: ByteSource](mut reader: R, mut partial: List[UInt8], max: Int) raises IoError -> List[KmsgRecord]:
    """The records `reader` gives, with `partial`, the bytes of a record an earlier read cut, before them: read until it holds
    `max` records or more, it has nothing more, or `max` reads. Raises for any other error of a read."""
    var records = List[KmsgRecord]()
    var buffer = List[UInt8]()
    for _ in range(max):
        if len(records) >= max:
            break
        var n = 0
        try:
            n = reader.read_chunk(buffer, _READ_BYTES)
        except e:
            if _is_would_block(e):
                break
            if e.errno == _EPIPE or e.errno == _EINTR:
                continue
            raise e.copy()
        if n == 0:
            break
        partial.extend(Span(buffer))
        var whole = len(partial)
        while whole > 0 and partial[whole - 1] != UInt8(ord("\n")):
            whole -= 1
        records.extend(parse_kmsg(Span(partial)[0:whole]))
        var rest = List[UInt8]()
        rest.extend(Span(partial)[whole : len(partial)])
        partial = rest^
    return records^


struct DevKmsg(Kmsg, Movable):
    """`Kmsg` over a file: `/dev/kmsg` on the host, opened without blocking at the first read and kept open, so each read goes on
    from the last."""

    var path: String
    var source: Optional[FdSource]
    var partial: List[UInt8]

    def __init__(out self, path: String):
        """The device at `path`, not yet opened."""
        self.path = path.copy()
        self.source = Optional[FdSource]()
        self.partial = List[UInt8]()

    @staticmethod
    def at(path: String) -> Self:
        """The device at `path`, not yet opened."""
        return Self(path)

    def read(mut self, max: Int) raises IoError -> List[KmsgRecord]:
        if not self.source:
            self.source = Optional[FdSource](FdSource(open_nofollow(self.path, True)))
        var reader = self.source.take()
        var partial = self.partial.copy()
        var records = List[KmsgRecord]()
        var failure = Optional[IoError]()
        try:
            records = read_records(reader, partial, max)
        except e:
            failure = Optional[IoError](e^)
        self.source = Optional[FdSource](reader^)
        self.partial = partial^
        if failure:
            raise failure.take()
        return records^
