# =============================================================================
# test_run_texts.mojo -- the words of a step's end (`ended`) and of a launcher's failure (`launch_failed`), as a halt, a deferral
# and a log line say them.
# =============================================================================
#
# The port of the text rows of crates/hostkeeper-daemon/tests/maintain_edges.rs
# (the_reason_of_a_stage_says_the_exit_and_what_the_last_line_reports) and of maintain_failures.rs (the stage that fails with a
# report), and of the launcher texts of maintain_edges.rs and maintain_failures.rs, without the rig: the exit and the failure are given
# to the two builders directly.
#
# Tests:
#   * test_an_exit_with_a_strict_report_says_reason_and_detail -- `exit 1` with the last line a report naming a reason and a detail
#     says `exit 1, disk_full: no space left`; so does exit 75 with a retry. Catches a detail dropped, or the reason and detail
#     joined with another separator.
#   * test_an_exit_with_a_report_without_detail_says_the_reason -- a report with a reason and no detail says `exit 1, disk_full`.
#     Catches a trailing `: ` where there is no detail.
#   * test_an_exit_whose_last_line_is_not_a_report_says_the_code -- a report with no reason, a detail with no reason, a line of prose,
#     a JSON array, a line that is not JSON and a reason that is not a token all say the exit alone, and a hook that wrote no line says
#     it too. Catches a lenient reading of the last line, or a refusal of the line that fails the step.
#   * test_an_exit_with_no_code_says_it -- no exit code is `ended with no exit code`, with or without a report line. Catches a step the
#     launcher killed reported as exit 0 or as exit -1.
#   * test_a_failed_launch_whose_unit_stopped_says_the_failure -- `the launcher failed: <error>` and nothing about the unit. Catches
#     a stop reported when it worked.
#   * test_a_failed_launch_whose_unit_did_not_stop_says_both -- the failure, then `; its unit <unit> was not stopped: <why>`. Catches
#     a unit left running with no word of it in the halt.
# =============================================================================

from std.testing import TestSuite, assert_equal

from hostkeeper_steps.launcher import StepExit

from hostkeeper_daemon_maintenance.run_texts import ended, launch_failed


def _exit(code: Int, line: String) -> StepExit:
    return StepExit(Optional[Int](code), Optional[String](line), List[String]())


def _silent(code: Int) -> StepExit:
    return StepExit(Optional[Int](code), Optional[String](), List[String]())


def _killed(line: Optional[String]) -> StepExit:
    return StepExit(Optional[Int](), line.copy(), List[String]())


def test_an_exit_with_a_strict_report_says_reason_and_detail() raises:
    assert_equal(
        ended(_exit(1, '{"class":"release","reason":"disk_full","detail":"no space left"}')),
        "exit 1, disk_full: no space left",
    )
    assert_equal(
        ended(_exit(75, '{"class":"release","reason":"disk_full","detail":"no room","retry_after_secs":60}')),
        "exit 75, disk_full: no room",
    )
    assert_equal(
        ended(_exit(76, '{"class":"environment","reason":"unit_failed","detail":"x"}')),
        "exit 76, unit_failed: x",
    )


def test_an_exit_with_a_report_without_detail_says_the_reason() raises:
    assert_equal(ended(_exit(1, '{"class":"release","reason":"disk_full"}')), "exit 1, disk_full")
    assert_equal(ended(_exit(75, '{"class":"release","reason":"later"}')), "exit 75, later")


def test_an_exit_whose_last_line_is_not_a_report_says_the_code() raises:
    assert_equal(ended(_exit(1, '{"class":"release"}')), "exit 1")
    assert_equal(ended(_exit(1, '{"class":"release","detail":"only a detail"}')), "exit 1")
    assert_equal(ended(_exit(1, "the disk is full")), "exit 1")
    assert_equal(ended(_exit(1, '["release","disk_full"]')), "exit 1")
    assert_equal(ended(_exit(1, "{")), "exit 1")
    assert_equal(ended(_exit(1, '{"class":"release","reason":"Disk Full","detail":"x"}')), "exit 1")
    assert_equal(ended(_silent(1)), "exit 1")
    assert_equal(ended(_silent(0)), "exit 0")
    assert_equal(ended(_silent(137)), "exit 137")


def test_an_exit_with_no_code_says_it() raises:
    assert_equal(ended(_killed(Optional[String]())), "ended with no exit code")
    assert_equal(
        ended(_killed(Optional[String]('{"class":"release","reason":"disk_full","detail":"x"}'))),
        "ended with no exit code, disk_full: x",
    )
    assert_equal(ended(_killed(Optional[String]("not a report"))), "ended with no exit code")


def test_a_failed_launch_whose_unit_stopped_says_the_failure() raises:
    assert_equal(
        launch_failed("the hook did not start: no such file", "updater-hostkeeper-prepare-1", Optional[String]()),
        "the launcher failed: the hook did not start: no such file",
    )
    assert_equal(
        launch_failed("updater-alpha-drain-1 was lost", "updater-alpha-drain-1", Optional[String]()),
        "the launcher failed: updater-alpha-drain-1 was lost",
    )


def test_a_failed_launch_whose_unit_did_not_stop_says_both() raises:
    assert_equal(
        launch_failed(
            "the launcher failed: updater-hostkeeper-prepare-1 was lost",
            "updater-hostkeeper-prepare-1",
            Optional[String]("the launcher failed: updater-hostkeeper-prepare-1 could not be stopped"),
        ),
        (
            "the launcher failed: the launcher failed: updater-hostkeeper-prepare-1 was lost; its unit"
            " updater-hostkeeper-prepare-1 was not stopped: the launcher failed: updater-hostkeeper-prepare-1 could"
            " not be stopped"
        ),
    )
    assert_equal(
        launch_failed("lost", "updater-alpha-drain-1", Optional[String]("busy")),
        "the launcher failed: lost; its unit updater-alpha-drain-1 was not stopped: busy",
    )


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
