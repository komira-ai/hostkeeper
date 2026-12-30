# =============================================================================
# test_boot_types_values.mojo -- the value types of the start pass: their Debug text, their equality, a service's verdict, the
# report's lookup of a service and the results of the readiness notice, the self-update and the adoption.
# =============================================================================
#
# Ports nothing whole: the Rust derives `Debug` and `PartialEq` for `Stage`, `Outcome`, `BootStep` and `ServiceBoot` and tests
# them only through the boot tests (tests/boot.rs, tests/assemble.rs), which compare values and read stages. These tests assert
# what the hand-written Mojo does: the text each value prints (as Rust's `Debug` prints it, which the boot tests print on
# failure), when two values are equal, and the lookups of the report.
#
# Deviations from the Rust: `services["web"]` is `ServiceBoots.of()`, which raises where Rust panics. Not ported: nothing.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_hook import Verdict
from hostkeeper_steps.layout import Settled
from hostkeeper_steps.record import Finished
from hostkeeper_steps.resume import ResumeAction

from hostkeeper_daemon.boot_types import (
    BootStep,
    Outcome,
    SelfUpdateResult,
    ServiceBoot,
    ServiceBoots,
    Stage,
    journal_unavailable,
)
from hostkeeper_daemon.refusal import Refusal


def _finished(reason: String) -> Finished:
    return Finished(Verdict.succeeded(False), Optional[String](reason))


comptime _FINISHED_TEXT = 'Finished { verdict: Succeeded { promotion_pending: false }, reason: Some("done") }'


# Proves each of the eleven stages prints the name Rust's `Debug` gives its variant, in the order the start runs them. Catches a
# stage printed under another stage's name, which makes a failing boot test name the wrong stage.
def test_each_stage_prints_its_variant_name() raises:
    var names = List[String]()
    names.append("UnlinkRegistrationSocket")
    names.append("ClearPolicyRcD")
    names.append("BeforeRecords")
    names.append("ReadRecords")
    names.append("WriteBootId")
    names.append("ResumeUninstalls")
    names.append("RunUpdates")
    names.append("RestartWatchers")
    names.append("StartRunUnits")
    names.append("BootSteps")
    names.append("Ready")
    for i in range(len(names)):
        assert_equal(String(Stage(i)), names[i])
    assert_true(Stage.READY == Stage(10))
    assert_true(Stage.READY != Stage.BOOT_STEPS)


# Proves each outcome prints as Rust's `Debug` prints it: the unit variants by name, the text variants with the text quoted,
# the schema in parentheses, a verdict inside `Finished(...)` or `Uninstall(...)`, and an interruption with its refusal and
# quoted detail. Catches a variant printed under another's name, or a text printed unquoted.
def test_each_outcome_prints_as_rusts_debug_does() raises:
    assert_equal(String(Outcome.idle()), "Idle")
    assert_equal(String(Outcome.corrupt('bad "x"')), 'Corrupt("bad \\"x\\"")')
    assert_equal(String(Outcome.record_newer(UInt64(5))), "RecordNewer(5)")
    assert_equal(String(Outcome.unreadable("no read")), 'Unreadable("no read")')
    assert_equal(String(Outcome.unresumable("no tree")), 'Unresumable("no tree")')
    assert_equal(String(Outcome.journal_unavailable("full")), 'JournalUnavailable("full")')
    assert_equal(String(Outcome.finished_with(_finished("done"))), "Finished(" + _FINISHED_TEXT + ")")
    assert_equal(String(Outcome.uninstall(_finished("done"))), "Uninstall(" + _FINISHED_TEXT + ")")
    assert_equal(String(Outcome.watching()), "Watching")
    assert_equal(
        String(Outcome.interrupted(Refusal.BUSY, "stopped\n")),
        'Interrupted { refusal: Busy, detail: "stopped\\n" }',
    )


# Proves two outcomes of different kinds are never equal, and that two of one kind are equal when what the kind holds is: the
# schema of a newer record, the verdict of a finished update or an uninstall (a kind that holds none equals only another that
# holds none), the refusal and detail of an interruption, and the text of each text kind. Catches an equality that ignores what a
# kind holds, which makes a boot test pass on a wrong verdict, schema or text.
def test_outcomes_are_equal_when_their_kind_and_what_it_holds_are() raises:
    assert_false(Outcome.idle() == Outcome.watching())
    assert_true(Outcome.idle() != Outcome.watching())
    assert_true(Outcome.idle() == Outcome.idle())
    assert_true(Outcome.watching() == Outcome.watching())

    assert_true(Outcome.record_newer(UInt64(5)) == Outcome.record_newer(UInt64(5)))
    assert_false(Outcome.record_newer(UInt64(5)) == Outcome.record_newer(UInt64(6)))

    assert_true(Outcome.finished_with(_finished("done")) == Outcome.finished_with(_finished("done")))
    assert_false(Outcome.finished_with(_finished("done")) == Outcome.finished_with(_finished("other")))
    assert_true(Outcome.uninstall(_finished("done")) == Outcome.uninstall(_finished("done")))
    assert_false(Outcome.uninstall(_finished("done")) == Outcome.uninstall(_finished("other")))
    assert_false(Outcome.finished_with(_finished("done")) == Outcome.uninstall(_finished("done")))
    var none_finished = Outcome(
        Outcome.FINISHED, String(), UInt64(0), Optional[Finished](), Refusal.INVALID_ORDER, String()
    )
    var none_again = none_finished.copy()
    assert_true(none_finished == none_again)
    assert_false(none_finished == Outcome.finished_with(_finished("done")))
    assert_false(Outcome.finished_with(_finished("done")) == none_finished)

    assert_true(Outcome.interrupted(Refusal.BUSY, "a") == Outcome.interrupted(Refusal.BUSY, "a"))
    assert_false(Outcome.interrupted(Refusal.BUSY, "a") == Outcome.interrupted(Refusal.HALTED, "a"))
    assert_false(Outcome.interrupted(Refusal.BUSY, "a") == Outcome.interrupted(Refusal.BUSY, "b"))

    assert_true(Outcome.corrupt("a") == Outcome.corrupt("a"))
    assert_false(Outcome.corrupt("a") == Outcome.corrupt("b"))
    assert_true(Outcome.unreadable("a") == Outcome.unreadable("a"))
    assert_false(Outcome.unreadable("a") == Outcome.unreadable("b"))
    assert_true(Outcome.unresumable("a") == Outcome.unresumable("a"))
    assert_false(Outcome.unresumable("a") == Outcome.unresumable("b"))
    assert_true(Outcome.journal_unavailable("a") == Outcome.journal_unavailable("a"))
    assert_false(Outcome.journal_unavailable("a") == Outcome.journal_unavailable("b"))
    assert_false(Outcome.corrupt("a") == Outcome.unreadable("a"))


# Proves each state of a `boot` step prints as Rust's `Debug` prints it: `NotRun`, `Held`, `Succeeded`, `Failed("why")` with the
# reason quoted. Catches a step printed under another's name.
def test_each_boot_step_prints_as_rusts_debug_does() raises:
    assert_equal(String(BootStep.not_run()), "NotRun")
    assert_equal(String(BootStep.held()), "Held")
    assert_equal(String(BootStep.succeeded()), "Succeeded")
    assert_equal(String(BootStep.failed("it failed")), 'Failed("it failed")')
    assert_true(BootStep.failed("a") == BootStep.failed("a"))
    assert_true(BootStep.failed("a") != BootStep.failed("b"))
    assert_true(BootStep.held() == BootStep.held())
    assert_true(BootStep.held() != BootStep.succeeded())


# Proves the verdict the start reached for a service: the one a finished update or a resumed uninstall ended with, the
# `journal_unavailable` deferral for an update whose record could not be written, and none for every other outcome (a service
# with nothing to resume, one held, one still watching). Catches a held service that reports a verdict it never reached.
def test_a_services_verdict_is_the_one_its_update_reached_and_none_otherwise() raises:
    var done = ServiceBoot.of(Optional[ResumeAction](), Outcome.finished_with(_finished("done")))
    var done_verdict = done.verdict()
    assert_true(done_verdict.value() == _finished("done"))
    var uninstalled = ServiceBoot.of(Optional[ResumeAction](), Outcome.uninstall(_finished("gone")))
    var uninstalled_verdict = uninstalled.verdict()
    assert_true(uninstalled_verdict.value() == _finished("gone"))
    var unwritten = ServiceBoot.of(Optional[ResumeAction](), Outcome.journal_unavailable("full"))
    var unwritten_verdict = unwritten.verdict()
    assert_true(unwritten_verdict.value() == journal_unavailable())

    assert_false(Bool(ServiceBoot.idle().verdict()))
    assert_false(Bool(ServiceBoot.of(Optional[ResumeAction](), Outcome.watching()).verdict()))
    assert_false(Bool(ServiceBoot.of(Optional[ResumeAction](), Outcome.corrupt("x")).verdict()))
    assert_false(Bool(ServiceBoot.of(Optional[ResumeAction](), Outcome.interrupted(Refusal.BUSY, "x")).verdict()))


# Proves the report's `of` returns the entry of a service it holds, and for a service it holds none of raises naming it. Catches a
# lookup that gives an idle entry for a service the start never saw, which makes a test of a missing service pass.
def test_the_report_of_a_service_it_has_none_of_raises_naming_it() raises:
    var boots = ServiceBoots()
    boots.set("api", ServiceBoot.of(Optional[ResumeAction](), Outcome.watching()))
    assert_true(boots.of("api").outcome == Outcome.watching())
    var raised = String()
    try:
        _ = boots.of("web")
    except e:
        raised = String(e)
    assert_equal(raised, "no service web in the report")
    assert_false(Bool(boots.get("web")))
    assert_equal(len(boots), 1)


# Proves two results of the self-update are equal only when both hold the same settled value (or both none) and the same error:
# a result that settled and one that did not differ, two that settled differently differ, and one error text apart differ. Catches
# an equality that ignores the settled value, which makes a test of an update that fell back pass on one that confirmed.
def test_self_update_results_are_equal_when_settled_and_error_are() raises:
    var confirmed = SelfUpdateResult(Optional[Settled](Settled.CONFIRMED), String())
    assert_true(confirmed == SelfUpdateResult(Optional[Settled](Settled.CONFIRMED), String()))
    assert_false(confirmed == SelfUpdateResult(Optional[Settled](Settled.FELL_BACK), String()))
    assert_false(confirmed == SelfUpdateResult(Optional[Settled](), String()))
    assert_false(SelfUpdateResult(Optional[Settled](), String()) == confirmed)
    assert_false(confirmed == SelfUpdateResult(Optional[Settled](Settled.CONFIRMED), "why"))
    var failed = SelfUpdateResult(Optional[Settled](), "why")
    assert_true(failed == SelfUpdateResult(Optional[Settled](), "why"))
    assert_true(failed != SelfUpdateResult(Optional[Settled](), "other"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
