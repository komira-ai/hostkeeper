# =============================================================================
# testing_kernel_host.mojo -- what the tests of the kernel's sources stand on: a scratch host root, a scripted `/dev/kmsg`, a
# reader of scripted chunks, a scripted `journalctl`, and the reading of a source with its mark carried from read to read.
# =============================================================================
#
# The helpers of crates/hostkeeper-daemon/src/kernel_sources_tests.rs (`Host`, `ScriptedKmsg`, `Chunks`, `put`, `put_at`, `r`,
# `journal_json`, `meminfo`, `mounts`). Production modules never import this one.
#
# Deviations from the Rust:
#   * There is no keeper: a test reads a source with `step`, which hands it the mark the last read gave and keeps the new one, and
#     reads the records of that read from the `SourceRead` (the Rust reads what the keeper held; the keeper's holding is the
#     lead's `health_state`, and a source's own part is its mark and its records).
#   * The time of a file (`put_at`) is set, and a file appended to (`append`), by running `touch -t` (the time written in UTC, which
#     GNU `touch` and a Mac's both read) and `sh` through the real `ProcessRunner`: the Mojo libraries have no call that sets a time,
#     and an append through `libc`'s `O_APPEND` open fails here. Both are standard tools of any host the tests run on.
# =============================================================================

from std.sys.info import CompilationTarget
from std.testing import assert_equal, assert_true

from hostkeeper_observe.command import MAX_STDOUT, ProcessRunner
from hostkeeper_observe.fake_io import FakeCommandRunner
from hostkeeper_observe.ports import CommandOutput

from hostkeeper_proto.host_health import HardwareEvent
from hostkeeper_steps._sys import IoError, mkdir_p, write_private

from hostkeeper_daemon_health.hardware_source import HardwareSource, SourceRead
from hostkeeper_daemon_health.kernel_journal import Journalctl
from hostkeeper_daemon_health.kernel_kmsg import ByteSource, Kmsg
from hostkeeper_daemon_health.kernel_log import KernelLine, KmsgRecord, line_id
from hostkeeper_daemon_health.kernel_sources import KernelBoot, KernelFiles, KernelLog
from hostkeeper_daemon_health.kernel_text import part, rfind_byte
from hostkeeper_daemon_health.sel import utc
from hostkeeper_daemon_health.testing_kernel import bytes_of
from hostkeeper_daemon_health.testing_scratch import Scratch

comptime BOOT_A = "6d3a1c0e-9b2f-4e57-a1c4-2f8e7d6b5a49"
comptime KEY_A = "6d3a1c0e9b2f4e57"
comptime BOOT_B = "b2c4d6e8-1a3b-4c5d-8e7f-0a1b2c3d4e5f"
comptime KEY_B = "b2c4d6e81a3b4c5d"
comptime BOOT_UNIX: UInt64 = 1_795_600_000
comptime NOW: UInt64 = 1_795_662_000
comptime T_PRE: UInt64 = 1_795_590_000
"""Before the boot began."""
comptime T_POST: UInt64 = 1_795_610_000
"""After it began."""

comptime QUIET: UInt64 = 10
comptime UE: UInt64 = 11
comptime IO: UInt64 = 12
comptime AER: UInt64 = 13

comptime EAGAIN: Int = 35 if CompilationTarget.is_macos() else 11
"""This platform's `EAGAIN`: what a read that would block fails with (11 on Linux, 35 on a Mac)."""
comptime EPIPE: Int = 32
comptime EINTR: Int = 4
comptime EACCES: Int = 13

def krec(seq: UInt64, usec: UInt64, text: String) -> KmsgRecord:
    """The `/dev/kmsg` record `seq` of stamp `usec`."""
    return KmsgRecord(seq, usec, text.copy())


def r(seq: UInt64) -> KmsgRecord:
    """The `/dev/kmsg` record `seq` of the tests: `QUIET` says nothing, `UE` is an uncorrectable memory error, `IO` an I/O error of
    `sdb`, anything else a fatal PCIe error."""
    var text = String("pcieport 0000:00:01.0: AER: Uncorrected (Fatal) error received: 0000:af:00.0")
    if seq == QUIET:
        text = "systemd[1]: Started Session 4 of User root."
    elif seq == UE:
        text = "EDAC MC1: 1 UE memory read error on CPU_SrcID#1_MC#1_Chan#2_DIMM#0 (x)"
    elif seq == IO:
        text = "I/O error, dev sdb, sector 123456 op 0x0:(READ) flags 0x0 phys_seg 1"
    return krec(seq, (seq - 9) * 1_000_000, text)


def records_of(seqs: List[UInt64]) -> List[KmsgRecord]:
    """The records `seqs` name (`r`)."""
    var out = List[KmsgRecord]()
    for i in range(len(seqs)):
        out.append(r(seqs[i]))
    return out^


def seqs(*items: UInt64) -> List[UInt64]:
    """The numbers, as a list."""
    var out = List[UInt64]()
    for i in range(len(items)):
        out.append(items[i])
    return out^


def kmsg_line(boot: String, seq: UInt64) -> KernelLine:
    """The line the record `r(seq)` of the boot `boot` becomes, the boot having begun at `BOOT_UNIX`."""
    var record = r(seq)
    return KernelLine(boot.copy(), record.usec, BOOT_UNIX + record.usec // 1_000_000, record.text.copy())


def id_of(boot: String, seq: UInt64) -> String:
    """The id of the record of `r(seq)` of the boot `boot`."""
    return line_id(kmsg_line(boot, seq))


def ids(events: List[HardwareEvent]) -> String:
    """The ids of `events`, one to a line."""
    var out = String()
    for i in range(len(events)):
        out += events[i].event_id + "\n"
    return out^


def code_lines(events: List[HardwareEvent]) -> String:
    """What each record says: its code, its subject and whether it is of the boot before, one to a line."""
    var out = String()
    for i in range(len(events)):
        out += events[i].code + " " + events[i].subject + " " + String(events[i].of_previous_boot).lower() + "\n"
    return out^


def meminfo(kib: UInt64) -> String:
    """A `/proc/meminfo` whose `HardwareCorrupted` is `kib`."""
    var padded = String(kib)
    while padded.byte_length() < 8:
        var widened = " " + padded
        padded = widened^
    return "MemTotal:  16384 kB\nHardwareCorrupted: " + padded + " kB\n"


def mounts(options: String) -> String:
    """A mount table whose root is mounted with `options`."""
    return "/dev/sda1 / ext4 " + options + " 0 0\nproc /proc proc rw 0 0\n"


def journal_json(lines: List[Tuple[String, UInt64, String]]) -> String:
    """`journalctl --output=json` lines of `(boot, kernel stamp, message)`."""
    var out = String()
    for i in range(len(lines)):
        var real = BOOT_UNIX * 1_000_000 + lines[i][1]
        var boot = String()
        for part in lines[i][0].split("-"):
            boot += String(part)
        out += (
            '{"_BOOT_ID":"' + boot + '","_SOURCE_MONOTONIC_TIMESTAMP":"' + String(lines[i][1])
            + '","__REALTIME_TIMESTAMP":"' + String(real) + '","MESSAGE":"' + lines[i][2] + '"}\n'
        )
    return out^


def _run(program: String, args: List[String]) raises:
    """Runs `program` with `args` and fails the test when it does not end with status 0."""
    var argv = List[String]()
    argv.append(program.copy())
    argv.extend(args.copy())
    var out = ProcessRunner(MAX_STDOUT).run(argv, 30_000)
    assert_true(out.exit_code and out.exit_code.value() == 0, program + " did not end with status 0")


def put(root: Scratch, rel: String, text: String) raises:
    """Writes the file `rel` under the root, with its directories."""
    var path = root.join(rel)
    mkdir_p(part(path, 0, rfind_byte(path, UInt8(ord("/")))))
    write_private(path, bytes_of(text))


def put_at(root: Scratch, rel: String, text: String, secs: UInt64) raises:
    """Writes the file `rel` under the root, last written at `secs`."""
    put(root, rel, text)
    var args = List[String]()
    args.append("-c")
    args.append('TZ=UTC /usr/bin/touch -t "$0" "$1"')
    args.append(touch_stamp(secs))
    args.append(root.join(rel))
    _run("/bin/sh", args)


def touch_stamp(secs: UInt64) -> String:
    """The time `secs` after the epoch, UTC, as the `[[CC]YY]MMDDhhmm[.SS]` of `touch -t` (which Linux and a Mac both read; the
    `-d @secs` of GNU `touch` is not on a Mac)."""
    var at = utc(secs)
    return String(at[byte=6:10], at[byte=0:2], at[byte=3:5], at[byte=13:15], at[byte=16:18], ".", at[byte=19:21])


def append(path: String, text: String) raises:
    """Appends `text` to the file at `path`, which stays the same file."""
    var args = List[String]()
    args.append("-c")
    args.append('printf "%s" "$0" >> "$1"')
    args.append(text.copy())
    args.append(path.copy())
    _run("/bin/sh", args)


def make_dir(root: Scratch, rel: String) raises:
    """Makes the directory `rel` under the root."""
    mkdir_p(root.join(rel))


def answer(code: Int32, stdout: String) -> CommandOutput:
    """What `journalctl` answers: the status `code` and `stdout`."""
    return CommandOutput(Optional[Int32](code), bytes_of(stdout), False)


def no_boot() -> CommandOutput:
    """The answer of `journalctl` for a journal with no boot before this one."""
    return answer(1, "")


struct ScriptedAnswer(Copyable, Movable):
    """What one read of a scripted `/dev/kmsg` gives: records, or an error."""

    var records: List[KmsgRecord]
    var errno: Int
    """0: the records are given; else the read fails with that errno."""

    def __init__(out self, var records: List[KmsgRecord], errno: Int):
        self.records = records^
        self.errno = errno


struct ScriptedKmsg(Kmsg, Movable):
    """A `/dev/kmsg` that hands out the answers a test scripted, one a read, then nothing."""

    var answers: List[ScriptedAnswer]
    var next: Int

    def __init__(out self):
        self.answers = List[ScriptedAnswer]()
        self.next = 0

    def gives(mut self, var seqs: List[UInt64]):
        """The next read gives the records `seqs` name."""
        self.answers.append(ScriptedAnswer(records_of(seqs), 0))

    def gives_records(mut self, var records: List[KmsgRecord]):
        """The next read gives `records`."""
        self.answers.append(ScriptedAnswer(records^, 0))

    def fails(mut self, errno: Int):
        """The next read fails with `errno`."""
        self.answers.append(ScriptedAnswer(List[KmsgRecord](), errno))

    def read(mut self, max: Int) raises IoError -> List[KmsgRecord]:
        if self.next >= len(self.answers):
            return List[KmsgRecord]()
        var at = self.next
        self.next += 1
        if self.answers[at].errno != 0:
            raise IoError.os(self.answers[at].errno)
        return self.answers[at].records.copy()


struct Chunk(Copyable, Movable):
    """One read of a `Chunks`: bytes, or an error."""

    var bytes: List[UInt8]
    var errno: Int

    def __init__(out self, var bytes: List[UInt8], errno: Int):
        self.bytes = bytes^
        self.errno = errno


struct Chunks(ByteSource, Movable):
    """A reader that gives the chunks a test scripted, one a read, then the end."""

    var items: List[Chunk]
    var next: Int

    def __init__(out self):
        self.items = List[Chunk]()
        self.next = 0

    def ok(mut self, text: String):
        """The next read gives `text`."""
        self.items.append(Chunk(bytes_of(text), 0))

    def fail(mut self, errno: Int):
        """The next read fails with `errno`."""
        self.items.append(Chunk(List[UInt8](), errno))

    def left(self) -> Int:
        """How many chunks are not read."""
        return len(self.items) - self.next

    def read_chunk(mut self, mut buffer: List[UInt8], cap: Int) raises IoError -> Int:
        if self.next >= len(self.items):
            buffer = List[UInt8]()
            return 0
        var at = self.next
        self.next += 1
        if self.items[at].errno != 0:
            raise IoError.os(self.items[at].errno)
        buffer = self.items[at].bytes.copy()
        return len(buffer)


comptime ScriptedLog = KernelLog[ScriptedKmsg, Journalctl[FakeCommandRunner]]


struct Host(Movable):
    """A scratch host: its root, and a scripted `journalctl`."""

    var root: Scratch
    var runner: FakeCommandRunner

    def __init__(out self, name: String) raises:
        self.root = Scratch.new(name)
        self.runner = FakeCommandRunner()

    @staticmethod
    def quiet(name: String) raises -> Self:
        """A host whose kernel files are all quiet."""
        var host = Self(name)
        put(host.root, "proc/sys/kernel/tainted", "0\n")
        put(host.root, "proc/meminfo", meminfo(0))
        put(host.root, "proc/self/mounts", mounts("rw,relatime"))
        return host^

    def make_journal(self) raises:
        """Makes the persistent journal's directory."""
        make_dir(self.root, "var/log/journal")

    def journal_answers(self, var output: CommandOutput):
        """The next run of `journalctl` answers `output`."""
        self.runner.then(output^)

    def make_dir_at(self, rel: String) raises:
        """Makes the directory `rel` under the root."""
        make_dir(self.root, rel)

    def alive(self):
        """Does nothing: a test ends with it, to keep the root until then (a value is destroyed after its last use)."""
        pass

    def runs(self) -> Int:
        """How many times `journalctl` ran."""
        return len(self.runner.calls())

    def log(self, var kmsg: ScriptedKmsg, boot: String, boot_unix: UInt64) -> ScriptedLog:
        """The log over `kmsg` and the scripted `journalctl`, in the boot `boot`."""
        return ScriptedLog(kmsg^, Journalctl(self.root.path, self.runner.copy()), KernelBoot(boot, boot_unix))

    def files(self, boot: String, boot_unix: UInt64) -> KernelFiles:
        """The files under the root, in the boot `boot`."""
        return KernelFiles(self.root.path, KernelBoot(boot, boot_unix))


struct Marks(Movable):
    """The two marks a keeper holds for the sources, carried from read to read."""

    var log: Optional[String]
    var files: Optional[String]

    def __init__(out self):
        self.log = Optional[String]()
        self.files = Optional[String]()


def step[S: HardwareSource](mut source: S, mut mark: Optional[String], now: UInt64) -> SourceRead:
    """One read of `source` at `now` with `mark`; the mark it gives is kept in `mark`."""
    var got = source.read(mark.copy(), now)
    if got.mark:
        mark = got.mark.copy()
    return got^


def assert_state(got: SourceRead, status: Int, reason: String) raises:
    """Asserts a read came to `status` with `reason`."""
    assert_equal(got.status.value, status)
    assert_equal(got.reason, reason)
