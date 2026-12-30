# =============================================================================
# test_kernel_journal.mojo -- the journal of the boot before, read through `journalctl`: its arguments, what each answer of the
# program comes to, and the errors' text.
# =============================================================================
#
# The port of the_journalctl_arguments_are_pinned of crates/hostkeeper-daemon/src/kernel_sources_tests.rs (of its 28 tests).
# The rest of this file is the part of the Rust's journal tests (the_journalctl_that_fails..., a_host_with_no_persistent_journal...)
# that is `Journalctl`'s own, asserted on `Journalctl.previous_boot` instead of on the keeper's states; the source-level halves are
# in test_kernel_sources_log.mojo.
#
# Added here (the Rust has no test of them): a_host_with_no_persistent_journal_runs_no_program,
# journalctl_that_ends_well_gives_its_lines_sorted, journalctl_that_ends_with_status_one_has_no_boot_before,
# journalctl_that_ends_otherwise_or_by_a_signal_is_an_error, journalctl_that_cannot_run_is_an_error_with_the_runners_words and
# the_errors_say_what_the_rust_ones_say.
# Not ported: the Rust's failing_journal cases that carry the first line of the program's standard error ("Failed to open journal
# files", "Something else went wrong", "killed"): the runner port keeps no standard error, so a status 1 is "no boot before" and
# the other failures read `journalctl ended with <how>: ` with nothing after the colon.
#
# Files read, staged by the BUCK `test_data` of this file: `fixtures/kernel/journal-previous-boot.json`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_observe.error import RunError

from hostkeeper_daemon_health.kernel_journal import (
    JOURNALCTL,
    JOURNAL_DEADLINE_MS,
    JournalError,
    Journalctl,
    PreviousBoot,
    journal_args,
)
from hostkeeper_daemon_health.testing_kernel import fixture
from hostkeeper_daemon_health.testing_kernel_host import Host, answer, make_dir, no_boot
from hostkeeper_observe.ports import CommandOutput


def _previous(host: Host) raises JournalError -> PreviousBoot:
    var journal = Journalctl(host.root.path, host.runner.copy())
    return journal.previous_boot()


# Proves the arguments `journalctl` is run with. Catches an argument added, dropped or reordered.
def test_the_journalctl_arguments_are_pinned() raises:
    var joined = String()
    var args = journal_args()
    for i in range(len(args)):
        if i > 0:
            joined += " "
        joined += args[i]
    assert_equal(
        joined,
        "--dmesg --boot=-1 --output=json --output-fields=MESSAGE,_SOURCE_MONOTONIC_TIMESTAMP --reverse --lines=100 --no-pager"
        " --quiet",
    )


# Proves a host with no `/var/log/journal` is `NO_JOURNAL` and no program is run. Catches a `journalctl` run on a host that keeps
# no journal.
def test_a_host_with_no_persistent_journal_runs_no_program() raises:
    var host = Host.quiet("kernel-journal-none")
    var got = _previous(host)
    assert_equal(got.kind, PreviousBoot.NO_JOURNAL)
    assert_equal(host.runs(), 0)


# Proves a successful run gives the lines of its output, oldest first, and is run with the pinned program, arguments and deadline.
# Catches lines left newest first, or a program run with other arguments.
def test_journalctl_that_ends_well_gives_its_lines_sorted() raises:
    var host = Host.quiet("kernel-journal-ok")
    host.make_journal()
    host.journal_answers(answer(0, fixture("journal-previous-boot.json")))
    var got = _previous(host)
    assert_equal(got.kind, PreviousBoot.LINES)
    assert_equal(len(got.lines), 6)
    assert_equal(got.lines[0].usec, UInt64(85_900_000_000))
    var calls = host.runner.calls()
    assert_equal(len(calls), 1)
    assert_equal(calls[0].argv[0], JOURNALCTL)
    assert_equal(len(calls[0].argv), len(journal_args()) + 1)
    assert_equal(calls[0].deadline_ms, JOURNAL_DEADLINE_MS)
    for i in range(len(journal_args())):
        assert_equal(calls[0].argv[i + 1], journal_args()[i])


# Proves status 1 is a journal with no boot before this one: lines, none of them. Catches a journal that has only this boot called
# a failure.
def test_journalctl_that_ends_with_status_one_has_no_boot_before() raises:
    var host = Host.quiet("kernel-journal-one")
    host.make_journal()
    host.journal_answers(no_boot())
    var got = _previous(host)
    assert_equal(got.kind, PreviousBoot.LINES)
    assert_equal(len(got.lines), 0)


# Proves another status, and no status (a signal), are errors, each with how it ended. Catches a failed `journalctl` read as an
# empty journal.
def test_journalctl_that_ends_otherwise_or_by_a_signal_is_an_error() raises:
    var host = Host.quiet("kernel-journal-fail")
    host.make_journal()
    host.journal_answers(answer(2, ""))
    host.journal_answers(CommandOutput(Optional[Int32](), List[UInt8](), False))
    var texts = List[String]()
    for _ in range(2):
        try:
            _ = _previous(host)
        except e:
            assert_equal(e.kind, JournalError.ENDED)
            texts.append(String(e))
    assert_equal(len(texts), 2)
    assert_equal(texts[0], "journalctl ended with status 2: ")
    assert_equal(texts[1], "journalctl ended with a signal: ")


# Proves a program that could not be run, or timed out, is an error with the runner's words. Catches a run that failed read as a
# journal with no boot before.
def test_journalctl_that_cannot_run_is_an_error_with_the_runners_words() raises:
    var host = Host.quiet("kernel-journal-run")
    host.make_journal()
    var error = RunError.timed_out(JOURNALCTL)
    var want = String(error)
    host.runner.then_error(error^)
    var raised = False
    try:
        _ = _previous(host)
    except e:
        raised = True
        assert_equal(e.kind, JournalError.RUN)
        assert_equal(String(e), want)
    assert_true(raised)
    var empty = False
    try:
        _ = _previous(host)
    except e:
        empty = True
        assert_equal(e.kind, JournalError.RUN)
    assert_true(empty)


# Proves the errors' text: the program's own words, or `journalctl ended with <how>: <first line>`. Catches a text changed from the
# Rust's, which the source's reason shows to the user.
def test_the_errors_say_what_the_rust_ones_say() raises:
    assert_equal(String(JournalError.run("cannot run it")), "cannot run it")
    assert_equal(
        String(JournalError.ended("status 2", "Failed to open journal files")),
        "journalctl ended with status 2: Failed to open journal files",
    )
    assert_equal(String(JournalError.ended("a signal", "killed")), "journalctl ended with a signal: killed")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
