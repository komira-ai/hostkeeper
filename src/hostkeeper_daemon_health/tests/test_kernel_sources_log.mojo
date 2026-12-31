# =============================================================================
# test_kernel_sources_log.mojo -- the source `journal`: the kernel's log read every poll, its mark, the journal of the boot before
# read once a boot, and its state after each read.
# =============================================================================
#
# The port of the log tests of crates/hostkeeper-daemon/src/kernel_sources_tests.rs (of its 28 tests):
# a_poll_with_no_dev_kmsg_says_the_journal_source_is_unreadable, a_first_poll_holds_this_boots_log_and_the_boot_befores,
# a_second_poll_in_the_boot_reads_no_journal_and_only_new_records, a_restarted_daemon_holds_only_records_after_its_mark,
# a_new_boot_reads_the_journal_lines_after_the_last_one_read,
# a_host_with_no_persistent_journal_is_unsupported_and_reads_one_made_later,
# a_journalctl_that_fails_makes_the_source_unreadable_and_is_run_again (statuses 2 and a signal),
# a_journalctl_that_cannot_start_or_times_out_is_unreadable_and_run_again, kmsg_records_of_a_boot_with_no_known_start_have_no_time,
# the_state_of_the_log_follows_each_read and (its log half) a_mark_that_does_not_parse_is_read_as_none.
#
# Added here (the Rust has no test of them): a_log_mark_is_the_json_of_its_fields, a_kmsg_record_below_the_mark_is_passed_over,
# next_seq_stops_at_the_most_of_a_u64 and the_log_is_named_journal_and_read_every_poll_secs.
# Not ported: the Rust test's second case of a_journalctl_that_fails_makes... (status 1 with a message of its own, which the
# runner port cannot tell from no boot before: see test_kernel_journal.mojo). Its `held` and `state_of` come from the keeper
# (`health_state`, the lead's): a test here reads the records and the state off the `SourceRead` and carries the mark from one
# read to the next (`testing_kernel_host.step`).
#
# Files read, staged by the BUCK `test_data` of this file: `fixtures/kernel/journal-previous-boot.json`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_observe.error import RunError
from hostkeeper_proto.host_health import SourceStatus
from hostkeeper_steps._sys import IoError

from hostkeeper_daemon_health.kernel_journal import JOURNALCTL, Journalctl
from hostkeeper_daemon_health.kernel_kmsg import DevKmsg
from hostkeeper_daemon_health.kernel_log import KmsgRecord, digest8, parse_journal
from hostkeeper_daemon_health.kernel_marks import LogMark
from hostkeeper_daemon_health.kernel_sources import KernelBoot, KernelLog, POLL_SECS
from hostkeeper_daemon_health.testing_kernel import CPU, CRITICAL, assert_events, events_of, fixture_bytes, previous, rec
from hostkeeper_daemon_health.testing_kernel_host import (
    AER,
    BOOT_A,
    BOOT_B,
    BOOT_UNIX,
    EACCES,
    IO,
    NOW,
    QUIET,
    ScriptedKmsg,
    UE,
    Host,
    answer,
    assert_state,
    code_lines,
    id_of,
    krec,
    ids,
    journal_json,
    no_boot,
    seqs,
    step,
)

comptime _OK: Int = SourceStatus.SOURCE_STATUS_OK
comptime _UNREADABLE: Int = SourceStatus.SOURCE_STATUS_UNREADABLE
comptime _UNSUPPORTED: Int = SourceStatus.SOURCE_STATUS_UNSUPPORTED


def _mark_of(text: Optional[String]) -> LogMark:
    return LogMark.read(text)


# Proves a poll whose `/dev/kmsg` cannot be opened says the journal source is unreadable, with the device's own error. Catches a
# missing device that is read as a quiet one.
def test_a_poll_with_no_dev_kmsg_says_the_journal_source_is_unreadable() raises:
    var host = Host.quiet("kernel-nokmsg")
    var log = KernelLog(
        DevKmsg.at(host.root.join("kmsg")), Journalctl(host.root.path, host.runner.copy()), KernelBoot(BOOT_A, BOOT_UNIX)
    )
    var mark = Optional[String]()
    var got = step(log, mark, NOW)
    assert_equal(got.status.value, _UNREADABLE)
    assert_true(got.reason.startswith("/dev/kmsg cannot be read: "), got.reason)
    host.alive()


# Proves a first poll gives the journal's boot before, then `/dev/kmsg`'s lines, and the mark; the machine check of the boot before
# is whole. Catches a first poll that reads no boot before, or a mark that is not the last record's.
def test_a_first_poll_holds_this_boots_log_and_the_boot_befores() raises:
    var host = Host.quiet("kernel-first")
    host.make_journal()
    var journal = fixture_bytes("journal-previous-boot.json")
    host.journal_answers(answer(0, String(unsafe_from_utf8=Span(journal))))
    var kmsg = ScriptedKmsg()
    kmsg.gives(seqs(QUIET, UE, IO))
    var log = host.log(kmsg^, BOOT_A, BOOT_UNIX)
    var mark = Optional[String]()
    var got = step(log, mark, NOW)
    assert_equal(
        code_lines(got.events),
        "pcie_corrected 0000:3b:00.0 true\n"
        "memory_corrected DIMM_D1 true\n"
        "io_error nvme1n1 true\n"
        "cpu_machine_check CPU 0 true\n"
        "memory_uncorrectable DIMM_D1 true\n"
        "memory_uncorrectable CPU_SrcID#1_MC#1_Chan#2_DIMM#0 false\n"
        "io_error sdb false\n",
    )
    var lines = parse_journal(Span(journal))
    var want = previous(
        rec(
            lines[4],
            lines[4].text,
            CPU,
            CRITICAL,
            "CPU 0",
            "cpu_machine_check",
            "Uncorrected machine check on CPU 0, bank 13",
        )
    )
    assert_equal(want.event_id, "journal:0f1e2d3c4b5a6978:86398000000:" + digest8(lines[4].text))
    assert_equal(want.time_unix, UInt64(1_795_661_998))
    var third = List[type_of(want)]()
    third.append(got.events[3].copy())
    assert_events(third, events_of(want^))
    assert_equal(
        mark.value(),
        '{"boot":"' + BOOT_A + '","next_seq":13,"usec":3000000,"previous":"","previous_usec":0,"journal_read_in":"' + BOOT_A + '"}',
    )
    assert_state(got, _OK, "")
    assert_equal(host.runs(), 1)
    host.alive()


# Proves a second poll in a boot runs no `journalctl` and gives only the records after the mark. Catches a record given twice,
# or a journal read at every poll.
def test_a_second_poll_in_the_boot_reads_no_journal_and_only_new_records() raises:
    var host = Host.quiet("kernel-second")
    host.make_journal()
    host.journal_answers(no_boot())
    var kmsg = ScriptedKmsg()
    kmsg.gives(seqs(QUIET, UE, IO))
    kmsg.gives(seqs(IO, AER))
    var log = host.log(kmsg^, BOOT_A, BOOT_UNIX)
    var mark = Optional[String]()
    _ = step(log, mark, NOW)
    var got = step(log, mark, NOW + 60)
    assert_equal(ids(got.events), id_of(BOOT_A, AER) + "\n")
    assert_equal(host.runs(), 1)
    assert_equal(_mark_of(mark).next_seq, UInt64(14))
    host.alive()


# Proves a restarted daemon, whose `/dev/kmsg` gives the old records and a new one, gives the new. Catches records read again
# after a restart.
def test_a_restarted_daemon_holds_only_records_after_its_mark() raises:
    var host = Host.quiet("kernel-restart")
    var first = ScriptedKmsg()
    first.gives(seqs(QUIET, UE, IO))
    var log = host.log(first^, BOOT_A, BOOT_UNIX)
    var mark = Optional[String]()
    _ = step(log, mark, NOW)
    var again = ScriptedKmsg()
    again.gives(seqs(QUIET, UE, IO, AER))
    var restarted = host.log(again^, BOOT_A, BOOT_UNIX)
    var got = step(restarted, mark, NOW + 60)
    assert_equal(ids(got.events), id_of(BOOT_A, AER) + "\n")
    assert_equal(_mark_of(mark).next_seq, UInt64(14))
    host.alive()


# Proves a new boot passes over journal lines up to the last stamp read in the boot before, gives those after (not the new boot's),
# and keeps the boot before in the mark. Catches the lines of the last minute read again, or lost.
def test_a_new_boot_reads_the_journal_lines_after_the_last_one_read() raises:
    var host = Host.quiet("kernel-newboot")
    host.make_journal()
    host.journal_answers(no_boot())
    var first = ScriptedKmsg()
    first.gives(seqs(QUIET, UE, IO))
    var log = host.log(first^, BOOT_A, BOOT_UNIX)
    var mark = Optional[String]()
    _ = step(log, mark, NOW)
    var lines = List[Tuple[String, UInt64, String]]()
    lines.append((String(BOOT_A), UInt64(1_000_000), String("I/O error, dev sdz, sector 9")))
    lines.append((String(BOOT_A), UInt64(3_000_000), String("I/O error, dev sdy, sector 8")))
    lines.append((String(BOOT_A), UInt64(3_500_000), String("I/O error, dev sdc, sector 5")))
    lines.append(
        (String(BOOT_A), UInt64(4_000_000), String("AER: Uncorrected (Non-Fatal) error received: 0000:af:00.1"))
    )
    lines.append((String(BOOT_B), UInt64(9_000_000), String("I/O error, dev sdw, sector 7")))
    host.journal_answers(answer(0, journal_json(lines)))
    var restarted = host.log(ScriptedKmsg(), BOOT_B, BOOT_UNIX)
    var got = step(restarted, mark, NOW + 3600)
    assert_equal(code_lines(got.events), "io_error sdc true\npcie_uncorrected 0000:af:00.1 true\n")
    assert_equal(got.events[0].time_unix, BOOT_UNIX + 3)
    var held = _mark_of(mark)
    assert_equal(held.previous, BOOT_A)
    assert_equal(held.previous_usec, UInt64(3_000_000))
    assert_equal(held.journal_read_in, BOOT_B)
    assert_equal(host.runs(), 2)
    host.alive()


# Proves no persistent journal is unsupported, runs no program, `/dev/kmsg` is still followed, and a journal made later is got.
# Catches a missing journal that stops the log, or one that is never looked for again.
def test_a_host_with_no_persistent_journal_is_unsupported_and_reads_one_made_later() raises:
    var host = Host.quiet("kernel-nojournal")
    var kmsg = ScriptedKmsg()
    kmsg.gives(seqs(UE))
    kmsg.gives(List[UInt64]())
    var log = host.log(kmsg^, BOOT_A, BOOT_UNIX)
    var mark = Optional[String]()
    var got = step(log, mark, NOW)
    assert_state(got, _UNSUPPORTED, "no persistent journal: /var/log/journal is absent")
    assert_equal(host.runs(), 0)
    assert_equal(ids(got.events), id_of(BOOT_A, UE) + "\n")
    assert_equal(_mark_of(mark).journal_read_in, "")
    host.make_journal()
    host.journal_answers(no_boot())
    var later = step(log, mark, NOW + 60)
    assert_state(later, _OK, "")
    assert_equal(host.runs(), 1)
    assert_equal(_mark_of(mark).journal_read_in, BOOT_A)
    host.alive()


def _fails_twice(mut host: Host) raises -> String:
    """The reason of the journal source over two polls it fails in, with `journalctl` run at each."""
    host.make_journal()
    var log = host.log(ScriptedKmsg(), BOOT_A, BOOT_UNIX)
    var mark = Optional[String]()
    _ = step(log, mark, NOW)
    var got = step(log, mark, NOW + 60)
    assert_equal(got.status.value, _UNREADABLE)
    assert_equal(_mark_of(mark).journal_read_in, "")
    assert_equal(host.runs(), 2)
    return got.reason.copy()


# Proves another exit status, or a signal, makes the source unreadable with how the program ended, and is run again at the next
# poll. Catches a failure that is remembered as a journal got.
def test_a_journalctl_that_fails_makes_the_source_unreadable_and_is_run_again() raises:
    var failed = Host.quiet("kernel-jfail-status")
    failed.journal_answers(answer(2, ""))
    failed.journal_answers(answer(2, ""))
    assert_equal(_fails_twice(failed), "journalctl ended with status 2: ")
    var killed = Host.quiet("kernel-jfail-signal")
    var gone = answer(0, "")
    gone.exit_code = Optional[Int32]()
    killed.journal_answers(gone.copy())
    killed.journal_answers(gone^)
    assert_equal(_fails_twice(killed), "journalctl ended with a signal: ")


# Proves a `journalctl` that cannot start or timed out makes the source unreadable with the runner's words, and is run again.
# Catches a run that failed read as a journal with no boot before.
def test_a_journalctl_that_cannot_start_or_times_out_is_unreadable_and_run_again() raises:
    var empty = Host.quiet("kernel-jfail-start")
    assert_equal(_fails_twice(empty), String(RunError.empty()))
    var slow = Host.quiet("kernel-jfail-slow")
    slow.runner.then_error(RunError.timed_out(JOURNALCTL))
    slow.runner.then_error(RunError.timed_out(JOURNALCTL))
    assert_equal(_fails_twice(slow), String(RunError.timed_out(JOURNALCTL)))


# Proves a boot whose start is not known gives its `/dev/kmsg` records no time. Catches a time made from a boot start of 0.
def test_kmsg_records_of_a_boot_with_no_known_start_have_no_time() raises:
    var host = Host.quiet("kernel-nostart")
    var kmsg = ScriptedKmsg()
    kmsg.gives(seqs(UE))
    var log = host.log(kmsg^, BOOT_A, 0)
    var mark = Optional[String]()
    var got = step(log, mark, NOW)
    assert_equal(ids(got.events), id_of(BOOT_A, UE) + "\n")
    assert_equal(got.events[0].time_unix, UInt64(0))
    host.alive()


# Proves a mark that does not parse is read as none and replaced. Catches a bad mark that stops the log, or that is kept.
def test_a_mark_that_does_not_parse_is_read_as_none() raises:
    var host = Host.quiet("kernel-badmark")
    var kmsg = ScriptedKmsg()
    kmsg.gives(seqs(UE))
    var log = host.log(kmsg^, BOOT_A, BOOT_UNIX)
    var mark = Optional[String]("not json")
    var got = step(log, mark, NOW)
    assert_equal(ids(got.events), id_of(BOOT_A, UE) + "\n")
    assert_equal(_mark_of(mark).next_seq, UInt64(12))
    var wrong = Optional[String]('{"next_seq": "many"}')
    var again = host.log(ScriptedKmsg(), BOOT_A, BOOT_UNIX)
    _ = step(again, wrong, NOW)
    assert_equal(_mark_of(wrong).next_seq, UInt64(0))
    host.alive()


# Proves the state follows each read: read, unreadable while `/dev/kmsg` fails, read again once it reads; and a `journalctl` that
# ends 1 about the boot is read once. Catches a state left unreadable, or a journal run again at each poll.
def test_the_state_of_the_log_follows_each_read() raises:
    var host = Host.quiet("kernel-states")
    host.make_journal()
    host.journal_answers(no_boot())
    var kmsg = ScriptedKmsg()
    kmsg.gives(List[UInt64]())
    kmsg.fails(EACCES)
    kmsg.gives(List[UInt64]())
    var log = host.log(kmsg^, BOOT_A, BOOT_UNIX)
    var mark = Optional[String]()
    assert_state(step(log, mark, NOW), _OK, "")
    var closed = step(log, mark, NOW + 60)
    assert_state(closed, _UNREADABLE, "/dev/kmsg cannot be read: " + String(IoError.os(EACCES)))
    assert_state(step(log, mark, NOW + 120), _OK, "")
    assert_equal(host.runs(), 1)
    assert_equal(_mark_of(mark).journal_read_in, BOOT_A)
    host.alive()


# Proves the mark is the JSON of its fields in order, and reads back as it was written. Catches a field renamed or reordered,
# which an older daemon could not got.
def test_a_log_mark_is_the_json_of_its_fields() raises:
    var mark = LogMark()
    mark.boot = String(BOOT_A)
    mark.next_seq = 13
    mark.usec = 3_000_000
    mark.previous = String(BOOT_B)
    mark.previous_usec = 7
    mark.journal_read_in = String(BOOT_A)
    var text = mark.render()
    assert_equal(
        text,
        '{"boot":"' + BOOT_A + '","next_seq":13,"usec":3000000,"previous":"' + BOOT_B
        + '","previous_usec":7,"journal_read_in":"' + BOOT_A + '"}',
    )
    var back = LogMark.read(Optional[String](text))
    assert_equal(back.render(), text)
    assert_equal(LogMark.read(Optional[String]("{}")).render(), LogMark().render())
    assert_equal(LogMark.read(Optional[String]('{"boot":3}')).boot, "")


# Proves a record below the mark's sequence number is passed over and one at it is got. Catches a record read twice.
def test_a_kmsg_record_below_the_mark_is_passed_over() raises:
    var host = Host.quiet("kernel-below")
    var kmsg = ScriptedKmsg()
    kmsg.gives(seqs(UE, IO))
    var log = host.log(kmsg^, BOOT_A, BOOT_UNIX)
    var mark = Optional[String]('{"boot":"' + BOOT_A + '","next_seq":12,"usec":0,"previous":"","previous_usec":0,"journal_read_in":"' + BOOT_A + '"}')
    var got = step(log, mark, NOW)
    assert_equal(ids(got.events), id_of(BOOT_A, IO) + "\n")
    assert_equal(_mark_of(mark).next_seq, UInt64(13))
    host.alive()


# Proves the sequence number after the largest one stays the largest. Catches a wrap to 0 that would read the whole buffer again.
def test_next_seq_stops_at_the_most_of_a_u64() raises:
    var host = Host.quiet("kernel-maxseq")
    var kmsg = ScriptedKmsg()
    var last = List[KmsgRecord]()
    last.append(krec(UInt64.max, 5, "systemd[1]: Started Session 4 of User root."))
    kmsg.gives_records(last^)
    var log = host.log(kmsg^, BOOT_A, BOOT_UNIX)
    var mark = Optional[String]()
    _ = step(log, mark, NOW)
    assert_equal(_mark_of(mark).next_seq, UInt64.max)
    assert_equal(_mark_of(mark).usec, UInt64(5))
    host.alive()


# Proves the log is the source `journal`, read every `POLL_SECS`. Catches a source that is named or timed otherwise.
def test_the_log_is_named_journal_and_read_every_poll_secs() raises:
    var host = Host.quiet("kernel-name")
    var log = host.log(ScriptedKmsg(), BOOT_A, BOOT_UNIX)
    assert_equal(log.name(), "journal")
    assert_equal(log.every_secs(), POLL_SECS)
    assert_equal(POLL_SECS, UInt64(60))
    host.alive()


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
