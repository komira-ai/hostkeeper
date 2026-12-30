# =============================================================================
# test_hardware_sources_kernel.mojo -- the kernel's log through the daemon's keeper and worker: the boot the keeper gives it, a boot
# with no id followed by its start time, and the log read every `POLL_SECS` by its worker.
# =============================================================================
#
# The port of the keeper and worker halves the kernel group left to this step: the_log_is_read_every_poll_secs_by_its_worker and
# a_kernel_boot_is_the_keepers_and_a_boot_with_no_id_is_named_by_its_start of crates/hostkeeper-daemon/src/kernel_sources_worker_
# tests.rs, and a_boot_with_no_id_is_followed_by_its_start_time of crates/hostkeeper-daemon/tests/host_health.rs. The Rust tests of
# kernel_sources_tests.rs that read the sources through the keeper (`state_of`, `keeper.health().sources`) are ported as direct reads
# in test_kernel_sources_log.mojo and test_kernel_sources_files.mojo; the keeper's holding of what they read is the core group's
# (test_host_health_states.mojo), and a_boot_with_no_id_is_followed_by_its_start_time here holds the one end to end.
#
# Where the Mojo differs from the Rust: the log's journal is a `Journalctl` over a host with no persistent journal (the Rust test's
# `NoJournal`); the log's `/dev/kmsg` gives the same record to two reads, as the Rust `SameRecords` does.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_steps.fakes import Notes

from hostkeeper_daemon_health.host_health import BootFacts
from hostkeeper_daemon_health.kernel_log import KmsgRecord
from hostkeeper_daemon_health.kernel_marks import LogMark
from hostkeeper_daemon_health.kernel_sources import KernelBoot, POLL_SECS
from hostkeeper_daemon_health.hardware_sources import poll, run
from hostkeeper_daemon_health.shutdown_probe import GoingDown
from hostkeeper_daemon_health.testing_core import start
from hostkeeper_daemon_health.testing_hardware_sources import ScriptedSleeper
from hostkeeper_daemon_health.testing_ipmi import TestUnixClock
from hostkeeper_daemon_health.testing_kernel_host import (
    AER,
    BOOT_A,
    BOOT_UNIX,
    IO,
    NOW,
    UE,
    Host,
    ScriptedKmsg,
    id_of,
    ids,
    seqs,
)
from hostkeeper_daemon_health.testing_scratch import Scratch


def _facts(id: Optional[String], boot_unix: UInt64) -> BootFacts:
    return BootFacts(id.copy(), boot_unix, "m-1")


# Proves the kernel sources' boot is the keeper's: its id and the start it read at the daemon's start; and a keeper that could not read
# its boot id names the boot by when it began, as 16 hex digits. Catches a boot named by another id than the keeper's, or one whose
# unread id is not padded, which could not follow its reads.
def test_a_kernel_boot_is_the_keepers_and_a_boot_with_no_id_is_named_by_its_start() raises:
    var dir = Scratch.new("kernel_boot_of")
    var keeper = start(dir.join("read"), _facts(Optional[String](BOOT_A), BOOT_UNIX), GoingDown.no("a test"), Notes())
    var boot = KernelBoot.of(keeper)
    assert_equal(boot.id, BOOT_A)
    assert_equal(boot.unix, BOOT_UNIX)
    var unread = start(dir.join("unread"), _facts(Optional[String](), 0x1234), GoingDown.no("a test"), Notes())
    assert_equal(KernelBoot.of(unread).id, "0000000000001234")
    assert_equal(KernelBoot.of(unread).unix, UInt64(0x1234))
    _ = dir^


# Proves the log's worker reads at once and after each wait of `POLL_SECS` until the sleeper stops it, the keeper holding what each
# read found (in the heartbeat's order, which is the keeper's, not the order read), in the boot the keeper gave. Catches a worker that reads the kernel's log once, or waits another time than the source's.
def test_the_log_is_read_every_poll_secs_by_its_worker() raises:
    var host = Host.quiet("kernel_worker")
    var state = Scratch.new("kernel_worker_state")
    var keeper = start(state.path, _facts(Optional[String](BOOT_A), BOOT_UNIX), GoingDown.no("a test"), Notes())
    var kmsg = ScriptedKmsg()
    kmsg.gives(seqs(UE))
    kmsg.gives(seqs(IO))
    kmsg.gives(seqs(AER))
    var log = host.log(kmsg^, BOOT_A, BOOT_UNIX)
    assert_equal(log.name(), "journal")
    assert_equal(log.every_secs(), POLL_SECS)
    var kept = KernelBoot.of(keeper)
    assert_equal(log.boot.id, kept.id)
    var sleeper = ScriptedSleeper(2)
    run(log, keeper, TestUnixClock(NOW), sleeper)
    var waits = sleeper.waits()
    assert_equal(len(waits), 3)
    for i in range(3):
        assert_equal(waits[i], UInt64(60))
    var held = keeper.health().events.copy()
    assert_equal(len(held), 3)
    var text = ids(held)
    assert_true(id_of(BOOT_A, UE) + "\n" in text, text)
    assert_true(id_of(BOOT_A, IO) + "\n" in text, text)
    assert_true(id_of(BOOT_A, AER) + "\n" in text, text)
    host.alive()
    _ = state^


# Proves that with no boot id the kernel's log names the boot by when it began, so a second read in the same boot passes over the
# records the first held and the coordinator wrote, instead of reading every poll as a new boot and holding them again; the mark it
# keeps names the boot by those digits. Catches a boot named anew at each poll.
def test_a_boot_with_no_id_is_followed_by_its_start_time() raises:
    var host = Host.quiet("kernel_no_boot_id")
    var state = Scratch.new("kernel_no_boot_id_state")
    var keeper = start(state.path, _facts(Optional[String](), 1795000000), GoingDown.no("a test"), Notes())
    var boot = KernelBoot.of(keeper)
    assert_equal(boot.id, "000000006afd86c0")
    var mce = KmsgRecord(
        0, 9_000_000, "mce: [Hardware Error]: CPU 1: Machine Check Exception: 5 Bank 4: be00000000800400"
    )
    var kmsg = ScriptedKmsg()
    var first_records = List[KmsgRecord]()
    first_records.append(mce.copy())
    kmsg.gives_records(first_records^)
    var second_records = List[KmsgRecord]()
    second_records.append(mce.copy())
    kmsg.gives_records(second_records^)
    var log = host.log(kmsg^, boot.id, boot.unix)
    var clock = TestUnixClock(NOW)
    _ = poll(log, keeper, clock)
    var first = keeper.health()
    assert_equal(len(first.events), 1)
    assert_equal(first.events[0].code, "cpu_machine_check")
    var written = List[String]()
    written.append(first.events[0].event_id.copy())
    keeper.written(written)
    clock.set(NOW + 60)
    _ = poll(log, keeper, clock)
    assert_equal(len(keeper.health().events), 0, "the second read of the same boot holds nothing again")
    var mark = LogMark.read(keeper.mark("journal"))
    assert_equal(mark.boot, boot.id)
    assert_equal(mark.next_seq, UInt64(1))
    host.alive()
    _ = state^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
