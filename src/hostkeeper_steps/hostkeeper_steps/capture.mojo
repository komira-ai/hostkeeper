# =============================================================================
# capture.mojo -- what is kept of a hook's output: the last bytes of each
# stream, and from the kept standard output the last line, which is the hook's
# report.
# =============================================================================
#
# The port of crates/hostkeeper-steps/src/capture.rs. A hook may print without
# limit; the launcher reads both of its streams to their end, so neither pipe
# fills and blocks the hook, and keeps a bounded tail of each
# (docs/design/hostkeeper-design.md, section 11, item 11): the last `RING_BYTES`
# of each stream, and from the kept standard output the last line, which is the
# hook's report, when it is at most `LAST_LINE_MAX` bytes long.
#
# Deviations from the Rust: the ring is a fixed array written round (Rust's
# `VecDeque`); `Ring` takes `write` and `flush` for the `io::Write` of Rust; a
# line that is not text is read as `String::from_utf8_lossy` reads it, which
# `_text.utf8_lossy` writes out.
# =============================================================================

from hostkeeper_steps._text import is_ascii_blank, trim, trim_end, utf8_lossy

comptime RING_BYTES: Int = 1024 * 1024
"""How much of each stream is kept: its last 1 MiB."""
comptime LAST_LINE_MAX: Int = 64 * 1024
"""The longest last line that is read as the report: 64 KiB, its line feed (and a carriage return before it) not counted. A
longer one is not read, and the step's report is `{}`."""
comptime STDERR_TAIL_BYTES: Int = 2048
"""How much of a step's standard error its tail is read from (`Ring.tail_lines`): the last 2 KiB."""
comptime STDERR_TAIL_LINES: Int = 20
"""The most lines of a step's standard error kept as its tail."""
comptime STDERR_TAIL_LINE: Int = 200
"""The most bytes of one line of a step's standard error kept in its tail, the mark of a cut (`CUT_MARK`) included."""
comptime CUT_MARK = "…"
"""The mark a line of a tail cut to `STDERR_TAIL_LINE` ends with: one character, three bytes."""

comptime _LINE_FEED = UInt8(0x0A)
comptime _CARRIAGE_RETURN = UInt8(0x0D)


struct Ring(Copyable, Equatable, Movable):
    """The last bytes written to it, at most its capacity."""

    var _data: List[UInt8]
    """The storage, written round: the oldest kept byte is at `_start`."""
    var _start: Int
    var _len: Int
    var _capacity: Int
    var _cut: Bool
    """Bytes were dropped from the front: the first kept line may be the end of a longer one."""

    def __init__(out self, capacity: Int = RING_BYTES):
        """A ring that keeps the last `capacity` bytes, `RING_BYTES` unless told."""
        self._data = List[UInt8]()
        self._start = 0
        self._len = 0
        self._capacity = capacity
        self._cut = False

    def push(mut self, bytes: Span[UInt8, _]):
        """Adds `bytes` at the end, dropping from the front what no longer fits."""
        var skip = len(bytes) - self._capacity if len(bytes) > self._capacity else 0
        var tail = len(bytes) - skip
        var over = self._len + tail - self._capacity if self._len + tail > self._capacity else 0
        self._cut = self._cut or over > 0 or tail < len(bytes)
        if over > 0:
            self._start = (self._start + over) % self._capacity
            self._len -= over
        for i in range(tail):
            var at = (self._start + self._len) % self._capacity
            if at < len(self._data):
                self._data[at] = bytes[skip + i]
            else:
                self._data.append(bytes[skip + i])
            self._len += 1

    def write(mut self, bytes: Span[UInt8, _]) -> Int:
        """A ring is a sink for a copy of a pipe to its end (`io::Write::write`): adds `bytes` and says how many."""
        self.push(bytes)
        return len(bytes)

    def flush(self):
        """Does nothing: the ring holds what it was given (`io::Write::flush`)."""
        pass

    def bytes(self) -> List[UInt8]:
        """The kept bytes, oldest first."""
        var out = List[UInt8](capacity=self._len)
        for i in range(self._len):
            out.append(self._data[(self._start + i) % self._capacity])
        return out^

    def cut(self) -> Bool:
        """Whether bytes were dropped from the front."""
        return self._cut

    def capacity(self) -> Int:
        """How many bytes the ring keeps at most."""
        return self._capacity

    def __eq__(self, other: Self) -> Bool:
        if self._capacity != other._capacity or self._cut != other._cut or self._len != other._len:
            return False
        var mine = self.bytes()
        var theirs = other.bytes()
        for i in range(len(mine)):
            if mine[i] != theirs[i]:
                return False
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def last_line(self) -> Optional[String]:
        """The last line that is not blank, as `hostkeeper_hook::StepReport.read()` picks it from the whole output (lines end at
        a line feed, a carriage return before it is dropped, a line is blank when it is only white space, bytes that are
        not UTF-8 are replaced). `None` when there is none, when it is longer than `LAST_LINE_MAX` bytes, or when it is the
        first kept line of a ring that dropped bytes, so that its beginning is lost."""
        var bytes = self.bytes()
        var end = len(bytes)
        while True:
            var begin = 0
            var first = True
            var at = end
            while at > 0:
                at -= 1
                if bytes[at] == _LINE_FEED:
                    begin = at + 1
                    first = False
                    break
            # As `str::lines`: a carriage return is dropped only before a line feed.
            var ended = end < len(bytes)
            var stop = end
            if ended and stop > begin and bytes[stop - 1] == _CARRIAGE_RETURN:
                stop -= 1
            var text = utf8_lossy(Span(bytes)[begin:stop])
            if trim(text).byte_length() > 0:
                var whole = not (first and self._cut)
                if whole and stop - begin <= LAST_LINE_MAX:
                    return Optional[String](text^)
                return None
            if first:
                return None
            end = begin - 1

    def tail_lines(self) -> List[String]:
        """The end of what was written, as the lines a person reads to see why a step failed: of the last `STDERR_TAIL_BYTES`
        kept, the last `STDERR_TAIL_LINES` lines that are not blank, each without its line end and the white space before
        it, and cut to `STDERR_TAIL_LINE` bytes at a character boundary, ending in `CUT_MARK`, when longer. When bytes before
        those were dropped, the first line read is the end of a longer one and is left out, unless it is the only one. Bytes
        that are not UTF-8 are replaced. Empty when nothing but white space was written."""
        var bytes = self.bytes()
        var from_ = len(bytes) - STDERR_TAIL_BYTES if len(bytes) > STDERR_TAIL_BYTES else 0
        var kept_from = from_
        if from_ > 0 or self._cut:
            var first_feed = -1
            for i in range(from_, len(bytes)):
                if bytes[i] == _LINE_FEED:
                    first_feed = i
                    break
            if first_feed >= 0 and not is_ascii_blank(Span(bytes)[first_feed + 1 :]):
                kept_from = first_feed + 1
        var text = utf8_lossy(Span(bytes)[kept_from:])
        var lines = List[String]()
        var line_start = 0
        var raw = text.as_bytes()
        for i in range(len(raw) + 1):
            if i == len(raw) or raw[i] == _LINE_FEED:
                var line = trim_end(String(text[byte=line_start:i]))
                if line.byte_length() > 0:
                    lines.append(line^)
                line_start = i + 1
        var skip = len(lines) - STDERR_TAIL_LINES if len(lines) > STDERR_TAIL_LINES else 0
        var out = List[String]()
        for i in range(skip, len(lines)):
            out.append(_cut_line(lines[i]))
        return out^


def _cut_line(line: String) -> String:
    """`line` when it is at most `STDERR_TAIL_LINE` bytes; else cut at a character boundary to leave room for `CUT_MARK`,
    which it then ends with."""
    if line.byte_length() <= STDERR_TAIL_LINE:
        return line.copy()
    var bytes = line.as_bytes()
    var end = STDERR_TAIL_LINE - CUT_MARK.byte_length()
    while (Int(bytes[end]) & 0xC0) == 0x80:
        end -= 1
    return String(line[byte=:end]) + CUT_MARK
