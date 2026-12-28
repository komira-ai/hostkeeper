# =============================================================================
# test_clock.mojo -- the clock: a stamp from another boot, or from an unknown
# one, measures nothing; the boot id is read through its port and is never
# empty; and the host's clock answers.
# =============================================================================
#
# The port of crates/hostkeeper-steps/tests/clock.rs. The Rust `Script` boot-id
# port, which pops one answer a read from a queue behind a mutex, is `Script`
# here, its queue behind an `ArcPointer`. The Rust tests are all ported; the
# stamp's JSON is read and written through `Stamp.to_json` and `from_json` where
# Rust has serde.
# =============================================================================

from runtime_paths import test_tmpdir
from std.memory import ArcPointer
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_steps._sys import IoError, join, unlink, write_atomic
from hostkeeper_steps.clock import (
    BootId,
    BootIdError,
    BootIdSource,
    PROC_BOOT_ID,
    ProcBootId,
    Stamp,
    SystemClock,
)
from hostkeeper_steps.fakes import FakeClock, scratch

comptime A = "0e1c6a3f-5b7d-4c11-9a2e-6f0d3b8c4a71"
comptime B = "7d2f9b04-1e6a-4f3c-8b5d-2a9c0e7f1b36"


struct _Answers(Movable):
    var items: List[String]
    var next: Int

    def __init__(out self, var items: List[String]):
        self.items = items^
        self.next = 0


struct Script(BootIdSource, Copyable, Movable):
    """A boot-id port that answers from a script, one answer per read: an id, or (empty) an error."""

    var _answers: ArcPointer[_Answers]

    def __init__(out self, var answers: List[String]):
        self._answers = ArcPointer[_Answers](_Answers(answers^))

    def read(self) raises BootIdError -> BootId:
        var at = self._answers[].next
        self._answers[].next += 1
        if at >= len(self._answers[].items):
            raise BootIdError.read("the script", IoError.other("the script is exhausted"))
        var answer = self._answers[].items[at].copy()
        if answer.byte_length() == 0:
            raise BootIdError.read("the script", IoError.other("no boot id"))
        return BootId.uuid("the script", answer)


def _clock(var answers: List[String]) -> SystemClock[Script]:
    return SystemClock(Script(answers^))


def _id(text: String) raises -> BootId:
    return BootId.new("a test", text)


def _unknown_boot_stamp(mono: UInt64) -> Stamp:
    return Stamp(None, mono)


def _error_of_uuid(text: String) raises -> BootIdError:
    """The error `BootId.uuid` refuses `text` with; raises when it is a UUID."""
    try:
        _ = BootId.uuid("x", text)
    except e:
        return e.copy()
    raise Error("taken: read as a UUID: " + text)


# Proves elapsed time is not carried across a reboot: the monotonic clock
# restarts, so a stamp of another boot measures no time rather than a difference
# of unrelated counters. Catches elapsed time carried across a reboot.
def test_a_stamp_of_another_boot_has_no_elapsed_time() raises:
    var clock = FakeClock()
    var stamp = Stamp.now(clock)
    clock.advance(40)
    assert_equal(stamp.elapsed_secs(clock).value(), UInt64(40))
    clock.reboot("boot-b")
    clock.advance(1000)
    assert_false(Bool(stamp.elapsed_secs(clock)))


# Proves a power cut is read as a reboot: the port names boot A when the stamp is
# taken and boot B at the next read, and the host's clock then reports no elapsed
# time at all, whatever its monotonic counter says; under the same boot it does
# report one. Catches a power cut read as no reboot.
def test_a_stamp_read_under_another_boot_id_of_the_port_reports_no_elapsed_time() raises:
    var clock = _clock([String(A), String(B)])
    var stamp = Stamp.now(clock)
    assert_equal(stamp.boot_id.value(), _id(A))
    assert_false(Bool(stamp.elapsed_secs(clock)))

    var same = _clock([String(A), String(A)])
    var stamp_same = Stamp.now(same)
    assert_true(Bool(stamp_same.elapsed_secs(same)))


# Proves an unreadable boot id is never the same boot: a stamp taken while the
# port fails is of an unknown boot, and a stamp whose boot cannot be read now, or
# was not readable when it was taken, reports no elapsed time; two stamps of
# unknown boots are not of the same boot. Catches an unreadable boot id taken as
# the same boot.
def test_a_boot_id_the_port_cannot_read_is_never_the_same_boot() raises:
    var clock = _clock([String(), String(), String(A)])
    var unknown = Stamp.now(clock)
    assert_false(Bool(unknown.boot_id))
    assert_false(Bool(unknown.elapsed_secs(clock)))
    assert_false(Bool(unknown.elapsed_secs(clock)))

    var second = _clock([String(A), String()])
    var known = Stamp.now(second)
    assert_equal(known.boot_id.value(), _id(A))
    assert_false(Bool(known.elapsed_secs(second)))

    assert_false(unknown.same_boot(unknown.copy()))
    assert_false(unknown.same_boot(known))
    assert_false(known.same_boot(unknown))
    assert_true(known.same_boot(known.copy()))


# Proves the Linux reader gives the UUID of its file and refuses anything else:
# the kernel's file with its trailing newline gives the UUID; a missing file, an
# empty one and one that is not a UUID are each refused with what was read.
# Catches an empty or malformed boot id slipping through the Linux reader.
def test_the_linux_reader_gives_the_uuid_of_its_file_and_refuses_anything_else() raises:
    var dir = scratch(test_tmpdir(), "clock_proc_boot_id")
    var path = join(dir, "boot_id")
    var source = ProcBootId.at(path)

    var line = String(A) + "\n"
    write_atomic(dir, "boot_id", line.as_bytes())
    assert_equal(source.read().as_str(), String(A))

    write_atomic(dir, "boot_id", " \n".as_bytes())
    var empty = String()
    try:
        _ = source.read()
    except e:
        empty = String(e)
    assert_equal(empty, "the boot id read from the kernel's boot_id file is empty")

    write_atomic(dir, "boot_id", "boot-1\n".as_bytes())
    var not_uuid = String()
    try:
        _ = source.read()
    except e:
        not_uuid = String(e)
    assert_equal(not_uuid, 'the boot id read from the kernel\'s boot_id file is not a UUID: "boot-1"')

    unlink(path)
    var missing = BootIdError.empty("not taken")
    var failed = False
    try:
        _ = source.read()
    except e:
        failed = True
        missing = e.copy()
    assert_true(failed)
    assert_equal(missing.kind, BootIdError.READ)
    assert_equal(missing.io.kind, IoError.NOT_FOUND)
    assert_true(
        String(missing).startswith("the boot id cannot be read from the kernel's boot_id file: "),
        String(missing),
    )


# Proves a UUID is five groups of hexadecimal digits: either case is a UUID, the
# text is trimmed; a group too short or too long, a missing or an extra group, a
# digit that is not hexadecimal, and white space inside are not, and empty is the
# empty error. Catches a UUID check that takes the wrong shape.
def test_a_uuid_is_five_groups_of_hexadecimal_digits() raises:
    var upper = String("0E1C6A3F-5B7D-4C11-9A2E-6F0D3B8C4A71")
    assert_equal(BootId.uuid("x", upper).as_str(), upper)
    assert_equal(String(BootId.uuid("x", "\t" + String(A) + " \n")), String(A))
    var bad: List[String] = [
        "0e1c6a3-5b7d-4c11-9a2e-6f0d3b8c4a71",
        "0e1c6a3f0-5b7d-4c11-9a2e-6f0d3b8c4a71",
        "0e1c6a3f-5b7d-4c11-9a2e",
        "0e1c6a3f-5b7d-4c11-9a2e-6f0d3b8c4a71-00",
        "0e1c6a3f5b7d4c119a2e6f0d3b8c4a71",
        "0e1c6a3g-5b7d-4c11-9a2e-6f0d3b8c4a71",
        "0e1c6a3f-5b7d-4c11-9a2e-6f0d3b8c4a7z",
        "0e1c6a3f-5b7d-4c11 9a2e-6f0d3b8c4a71",
        "0e1c6a3f-5b7d-4c11-9a2e-6f0d3b8c4aé",
    ]
    for text in bad:
        var error = _error_of_uuid(text)
        assert_equal(error.kind, BootIdError.NOT_UUID, text)
        assert_equal(error.source, "x")
        assert_equal(error.text, text, text)
    var empty = BootIdError.read("not taken", IoError.other(""))
    var failed = False
    try:
        _ = BootId.uuid("x", "")
    except e:
        failed = True
        empty = e.copy()
    assert_true(failed)
    assert_equal(empty, BootIdError.empty("x"))
    assert_true(empty != BootIdError.empty("y"))


# Proves the three boot-id errors write the Rust texts: unreadable with the cause,
# empty, and not a UUID with the text quoted as `{:?}`. Catches a changed message.
def test_the_boot_id_errors_write_the_rust_texts() raises:
    assert_equal(
        String(BootIdError.read("a file", IoError.os(2))),
        "the boot id cannot be read from a file: No such file or directory (os error 2)",
    )
    assert_equal(String(BootIdError.empty("a file")), "the boot id read from a file is empty")
    assert_equal(
        String(BootIdError.not_uuid("a file", 'a "b"\n')),
        'the boot id read from a file is not a UUID: "a \\"b\\"\\n"',
    )


# Proves a stamp format is unchanged with the unknown boot: a stamp of an unknown
# boot is written with the empty `boot_id` older releases wrote, a stamp with an
# empty or blank `boot_id` (one such a release wrote) reads as of an unknown boot,
# and a known boot id is written and read back as it is; a `boot_id` that is not a
# string is refused. Catches a stamp format that changed with the unknown boot.
def test_an_unknown_boot_is_the_empty_boot_id_on_disk() raises:
    var unknown = _unknown_boot_stamp(7)
    var text = unknown.to_json()
    assert_equal(text, '{"boot_id":"","mono_secs":7}')
    assert_equal(Stamp.from_json(text), unknown)
    var blank = Stamp.from_json('{"boot_id":"  ","mono_secs":7}')
    assert_equal(blank, unknown)

    var known = Stamp(Optional[BootId](_id("b")), 9)
    var known_text = known.to_json()
    assert_equal(known_text, '{"boot_id":"b","mono_secs":9}')
    assert_equal(Stamp.from_json(known_text), known)

    var refused = String()
    try:
        _ = Stamp.from_json('{"boot_id":3,"mono_secs":9}')
    except e:
        refused = String(e)
    assert_equal(refused, "invalid type: integer `3`, expected a string")
    var missing = String()
    try:
        _ = Stamp.from_json('{"boot_id":"b"}')
    except e:
        missing = String(e)
    assert_equal(missing, "missing field `mono_secs`")
    var not_a_stamp = String()
    try:
        _ = Stamp.from_json("[]")
    except e:
        not_a_stamp = String(e)
    assert_equal(not_a_stamp, "invalid type: sequence, expected struct Stamp")


# Proves stamps compare by boot and by seconds, and write as Rust's `Debug` writes
# them. Catches a comparison that ignores the boot or the seconds.
def test_stamps_compare_and_write() raises:
    var a = Stamp(Optional[BootId](_id("b")), 9)
    assert_true(a == Stamp(Optional[BootId](_id("b")), 9))
    assert_true(a != Stamp(Optional[BootId](_id("b")), 10))
    assert_true(a != Stamp(Optional[BootId](_id("c")), 9))
    assert_true(a != Stamp(None, 9))
    assert_true(Stamp(None, 9) != a)
    assert_equal(String(a), 'Stamp { boot_id: Some("b"), mono_secs: 9 }')
    assert_equal(String(Stamp(None, 3)), "Stamp { boot_id: None, mono_secs: 3 }")
    assert_true(_id("b") != _id("c"))


# Proves the system clock answers and names the boot: the system clock is read and
# slept on without comparing real time, and its boot id is the port's answer, the
# same on two reads. Catches a host clock that answers nothing or gives the boot id
# of its port wrongly.
def test_the_system_clock_answers_and_names_the_boot() raises:
    var clock = _clock([String(A), String(A)])
    var first_read = clock.mono_secs()
    assert_true(clock.mono_secs() >= first_read)
    clock.sleep_secs(0)
    var first = clock.boot_id()
    assert_equal(first.as_str(), String(A))
    assert_equal(clock.boot_id(), first)


# Proves a Linux host's boot id is read from the kernel's UUID file: the host's
# source names `/proc/sys/kernel/random/boot_id` (the reads themselves are proved on
# scratch files through `ProcBootId.at()`, as a unit test reads no file of the host).
# Catches a host source that reads another file, which would give every boot one id.
def test_the_linux_host_names_its_boot_by_the_kernels_uuid() raises:
    assert_equal(ProcBootId.host().path(), "/proc/sys/kernel/random/boot_id")
    assert_equal(PROC_BOOT_ID, "/proc/sys/kernel/random/boot_id")
    assert_equal(ProcBootId.at("x/boot_id").path(), "x/boot_id")


# Proves stamps order and measure on an injected clock: the elapsed time is the
# advance, a later stamp is not below an earlier one, and a sleep advances the clock
# by exactly its argument and is recorded. Catches stamps that do not order or measure.
def test_the_injected_clock_orders_stamps_and_measures_elapsed_time() raises:
    var clock = FakeClock()
    var first = Stamp.now(clock)
    clock.advance(25)
    var second = Stamp.now(clock)
    assert_equal(first.elapsed_secs(clock).value(), UInt64(25))
    assert_equal(second.elapsed_secs(clock).value(), UInt64(0))
    assert_true(second.same_boot(first))
    assert_true(second.mono_secs >= first.mono_secs)
    assert_equal(second.mono_secs - first.mono_secs, UInt64(25))

    assert_equal(len(clock.slept()), 0)
    clock.sleep_secs(7)
    assert_equal(len(clock.slept()), 1)
    assert_equal(clock.slept()[0], UInt64(7))
    assert_equal(first.elapsed_secs(clock).value(), UInt64(32))
    assert_equal(second.elapsed_secs(clock).value(), UInt64(7))


# Proves a stamp from the future of the clock (the counter below the stamp, under
# one boot) measures no time rather than wrapping. Catches an elapsed time that
# subtracts below zero.
def test_a_stamp_ahead_of_the_clock_measures_zero() raises:
    var clock = FakeClock()
    var ahead = Stamp(Optional[BootId](_id("boot-a")), 5000)
    assert_equal(ahead.elapsed_secs(clock).value(), UInt64(0))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
