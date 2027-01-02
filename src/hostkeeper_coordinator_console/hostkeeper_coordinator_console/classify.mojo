# =============================================================================
# classify.mojo -- what a probe recognizes in a serial console's bytes (`Console/Probe`): no clock, no socket, the bytes in the
# order they came, in pieces of any size.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/console/classify.rs. The bytes are cut into lines at each carriage return or
# line feed. A line's text is what is left once its escape sequences (`ESC [` up to the sequence's final byte, or `ESC` and one
# more byte) and other control characters are taken out (a tab is a space), read as UTF-8 with replacement, and trimmed; a line
# with no text is passed over, and only a line's first `MAX_LINE` bytes are kept. The last line counts without its line feed: a
# login prompt has none. Each line is, in this order:
#
# - a kernel line: `[`, spaces, digits, `.`, digits and `]` at its start, the kernel's log with its seconds since boot. The
#   first one whose seconds are all zeros is the kernel's first line, and the read then began before the kernel started
#   (`from_boot`): the first line of text since the last line of the running system (a kernel line, a login prompt or a line of
#   systemd's status, below), or since the start, is the firmware's or GRUB's;
# - a login prompt: its text ends with `login:`;
# - a line of systemd's status (`[  OK  ]`, `[FAILED]`, `[ INFO ]`, `[DEPEND]`, `[ WARN ]` at its start), which a system shutting
#   down for a reboot writes: no firmware's, and none of the classes;
# - other text: it may become the firmware's, as above.
#
# Each class is found once, with the first line that showed it, in the order found: a firmware line is found when the kernel's
# first line confirms it, just before that line's kernel finding. With none found, bytes that came are `other_output` (with the
# first line of text, or none), and no byte at all is `silent`.
#
# Differences from the Rust: `Reading.finish` takes its reading by `mut` (a value is not consumed by a method that answers a
# part of it); `text.trim()` trims ASCII whitespace (the bytes kept are never other than what a serial line carries).
# =============================================================================

from hostkeeper_proto.console import ConsoleProbeClass, ConsoleProbeFinding
from hostkeeper_steps._text import utf8_lossy

comptime MAX_LINE: Int = 1024
"""The most bytes of one line kept to be looked at."""

comptime MAX_EVIDENCE: Int = 160
"""The most bytes of a finding's evidence."""

comptime _ESC: UInt8 = 0x1B

comptime _ESCAPE_NONE: Int = 0
comptime _ESCAPE_STARTED: Int = 1
comptime _ESCAPE_CSI: Int = 2


def _systemd_status() -> List[String]:
    """The starts of systemd's status lines on a console."""
    var out = List[String]()
    out.append(String("[  OK  ]"))
    out.append(String("[FAILED]"))
    out.append(String("[ INFO ]"))
    out.append(String("[DEPEND]"))
    out.append(String("[ WARN ]"))
    return out^


def _is_digits(bytes: Span[UInt8, _]) -> Bool:
    if len(bytes) == 0:
        return False
    for i in range(len(bytes)):
        if bytes[i] < 48 or bytes[i] > 57:
            return False
    return True


def kernel_seconds_zero(text: String) -> Optional[Bool]:
    """For a kernel line (`[`, spaces, digits, `.`, digits and `]` at the start of `text`), whether its seconds are all zeros;
    none for any other line."""
    var b = text.as_bytes()
    if len(b) == 0 or b[0] != 91:
        return Optional[Bool]()
    var at = 1
    while at < len(b) and b[at] == 32:
        at += 1
    var close = -1
    for i in range(at, len(b)):
        if b[i] == 93:
            close = i
            break
    if close < 0:
        return Optional[Bool]()
    var dot = -1
    for i in range(at, close):
        if b[i] == 46:
            dot = i
            break
    if dot < 0:
        return Optional[Bool]()
    var whole = b[at:dot]
    var fraction = b[dot + 1 : close]
    if not _is_digits(whole) or not _is_digits(fraction):
        return Optional[Bool]()
    var zeros = True
    for i in range(len(whole)):
        if whole[i] != 48:
            zeros = False
    for i in range(len(fraction)):
        if fraction[i] != 48:
            zeros = False
    return Optional[Bool](zeros)


def _trim_ascii(text: String) -> String:
    return String(text.strip())


def finding(class_value: Int, evidence: String) -> ConsoleProbeFinding:
    """The finding of the class `class_value` with `evidence`, cut to `MAX_EVIDENCE` bytes on a character's boundary."""
    var b = evidence.as_bytes()
    var end = min(len(b), MAX_EVIDENCE)
    # A byte that is not the first of a character (10xxxxxx) cannot end the cut.
    while end > 0 and end < len(b) and (Int(b[end]) & 0xC0) == 0x80:
        end -= 1
    return ConsoleProbeFinding(ConsoleProbeClass(class_value), String(evidence[byte=0:end]))


struct Seen(Copyable, Movable):
    """What a probe saw: each class with its evidence, and whether it read from the boot on."""

    var findings: List[ConsoleProbeFinding]
    var from_boot: Bool
    var bytes: UInt64

    def __init__(out self, var findings: List[ConsoleProbeFinding], from_boot: Bool, bytes: UInt64):
        self.findings = findings^
        self.from_boot = from_boot
        self.bytes = bytes


struct Reading(Movable):
    """The reading of a probe: what came so far, and what it showed."""

    var _bytes: UInt64
    var _line: List[UInt8]
    var _escape: Int
    var _found: List[ConsoleProbeFinding]
    var _since_kernel: Optional[String]
    """The first line of text since the last kernel line (or the start): the firmware's, should the kernel's first line follow."""
    var _other: Optional[String]
    """The first line of text that is none of the classes."""
    var _from_boot: Bool

    def __init__(out self):
        """A reading of no byte yet."""
        self._bytes = 0
        self._line = List[UInt8]()
        self._escape = _ESCAPE_NONE
        self._found = List[ConsoleProbeFinding]()
        self._since_kernel = Optional[String]()
        self._other = Optional[String]()
        self._from_boot = False

    def bytes(self) -> UInt64:
        """The bytes read so far."""
        return self._bytes

    def take(mut self, bytes: Span[UInt8, _]):
        """Reads `bytes`, the next that came."""
        var more = UInt64(len(bytes))
        if self._bytes > UInt64(18446744073709551615) - more:
            self._bytes = UInt64(18446744073709551615)
        else:
            self._bytes += more
        for i in range(len(bytes)):
            var byte = bytes[i]
            if byte == _ESC:
                self._escape = _ESCAPE_STARTED
            elif self._escape == _ESCAPE_STARTED:
                self._escape = _ESCAPE_CSI if byte == 91 else _ESCAPE_NONE
            elif self._escape == _ESCAPE_CSI:
                if byte >= 0x40 and byte <= 0x7E:
                    self._escape = _ESCAPE_NONE
            elif byte == 13 or byte == 10:
                self._end_line()
            elif byte == 9:
                self._keep(32)
            elif byte <= 0x1F or byte == 0x7F:
                pass
            else:
                self._keep(byte)

    def finish(mut self) -> Seen:
        """What the reading saw, its last line counted."""
        self._end_line()
        var findings = self._found.copy()
        if len(findings) == 0:
            if self._bytes == 0:
                findings.append(finding(ConsoleProbeClass.CONSOLE_PROBE_CLASS_SILENT, String()))
            else:
                var evidence = String()
                if self._other:
                    evidence = self._other.value()
                findings.append(finding(ConsoleProbeClass.CONSOLE_PROBE_CLASS_OTHER_OUTPUT, evidence))
        return Seen(findings^, self._from_boot, self._bytes)

    def _keep(mut self, byte: UInt8):
        if len(self._line) < MAX_LINE:
            self._line.append(byte)

    def _end_line(mut self):
        var line = self._line.copy()
        self._line = List[UInt8]()
        var text = _trim_ascii(utf8_lossy(Span(line)))
        if len(text.as_bytes()) == 0:
            return
        var zero = kernel_seconds_zero(text)
        if zero:
            if zero.value() and not self._from_boot:
                self._from_boot = True
                if self._since_kernel:
                    var firmware = self._since_kernel.take()
                    self._find(ConsoleProbeClass.CONSOLE_PROBE_CLASS_FIRMWARE_OUTPUT, firmware)
            self._since_kernel = Optional[String]()
            self._find(ConsoleProbeClass.CONSOLE_PROBE_CLASS_KERNEL_OUTPUT, text)
            return
        if text.endswith("login:"):
            self._since_kernel = Optional[String]()
            self._find(ConsoleProbeClass.CONSOLE_PROBE_CLASS_LOGIN_PROMPT, text)
            return
        var statuses = _systemd_status()
        for i in range(len(statuses)):
            if text.startswith(statuses[i]):
                self._since_kernel = Optional[String]()
                if not self._other:
                    self._other = Optional[String](text)
                return
        if not self._since_kernel:
            self._since_kernel = Optional[String](text)
        if not self._other:
            self._other = Optional[String](text)

    def _find(mut self, class_value: Int, evidence: String):
        """Finds the class with `evidence`, unless it was found already."""
        for i in range(len(self._found)):
            if self._found[i].class_.value == class_value:
                return
        self._found.append(finding(class_value, evidence))
