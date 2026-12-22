# =============================================================================
# hello tests: each step of the update hook, its report line and what it does
# to the units and the record.
# =============================================================================
#
# Ported from examples/hello/tests/hook_contract.rs and the unit tests of
# hook/steps.rs: the hook runs in this process on the fakes of
# hello/fakes.mojo (units as files in a world directory, a server answering
# from it), with a record directory under the test's scratch directory. Each
# test asserts the exit status, the whole report line, and the units and
# record keys the step leaves.
# =============================================================================

from runtime_paths import test_tmpdir
from std.os import makedirs
from std.os.path import exists
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_hook import Outcome, StepReport

from hello.fakes import (
    FAULTS_VAR,
    WORLD_VAR,
    AsRoot,
    running,
    run_in_process,
    write_text,
)
from hello.record import Record

comptime _RELEASE_OK = '{"class":"release","promotion_pending":false,"reversible":true}'


struct _Box(Movable):
    """A record, a world, a staged release and a params file."""

    var dir: String
    var launchd: Bool

    def __init__(out self, name: String, units: String = "systemd") raises:
        self.dir = test_tmpdir() + "/" + name
        self.launchd = units == "launchd"
        makedirs(self.dir + "/world/units", exist_ok=True)
        makedirs(self.dir + "/faults", exist_ok=True)
        makedirs(self.dir + "/artifact/bin", exist_ok=True)
        write_text(self.dir + "/artifact/bin/hello", "the program\n")
        write_text(
            self.params(),
            'units = "' + units + '"\nport = 9310\nrecord_dir = "' + self.record()
            + '"\n"updater.target_version" = "2.0.0"\n',
        )

    def record(self) -> String:
        return self.dir + "/record"

    def params(self) -> String:
        return self.dir + "/params.toml"

    def env(self) -> List[String]:
        return [
            String(WORLD_VAR) + "=" + self.dir + "/world",
            String(FAULTS_VAR) + "=" + self.dir + "/faults",
        ]

    def serving(self, slot: String) raises:
        """Slot `slot` serves, as after an install."""
        var unit = "hello@" + slot + ".service"
        if self.launchd:
            unit = "hello." + slot
        write_text(self.dir + "/world/units/" + unit, "running")
        makedirs(self.record() + "/slots", exist_ok=True)
        write_text(self.record() + "/slots/" + slot, "")
        write_text(self.record() + "/active", slot)

    def fault(self, step: String, word: String) raises:
        write_text(self.dir + "/faults/" + step, word)

    def step(self, name: String) raises -> _End:
        var args: List[String] = ["update-hook", name]
        if name == "prepare":
            args.append(self.dir + "/artifact")
        args.append("--params")
        args.append(self.params())
        return self.args(args)

    def args(self, args: List[String]) raises -> _End:
        var run = run_in_process(args, self.env())
        assert_false(run.parked)
        return _End(run.code.value(), run.stdout, run.stderr)

    def units(self) raises -> String:
        var names = running(self.dir + "/world")
        var out = String()
        for i in range(len(names)):
            if i > 0:
                out += ","
            out += names[i]
        return out^

    def key(self, name: String) raises -> String:
        var path = self.record() + "/" + name
        if not exists(path):
            return "<absent>"
        with open(path, "r") as f:
            return f.read()


@fieldwise_init
struct _End(Movable):
    var code: Int
    var stdout: String
    var stderr: String


def _line(var detail: String, cls: String = "release") -> String:
    return (
        '{"class":"' + cls + '","detail":"' + detail
        + '","promotion_pending":false,"reversible":true}\n'
    )


# --- the success path ---------------------------------------------------------


def test_an_update_starts_the_idle_slot_and_makes_it_serve() raises:
    var box = _Box("update")
    box.serving("a")
    var end = box.step("prepare")
    assert_equal(end.code, 0)
    assert_equal(end.stdout, _line("prepared slot b"))
    assert_equal(end.stderr, "hello update-hook: prepared slot b\n")
    assert_equal(box.key("next"), "b")
    assert_equal(box.key("prepared"), "")
    end = box.step("cutover")
    assert_equal(end.code, 0)
    assert_equal(end.stdout, _line("started slot b"))
    assert_equal(box.units(), "hello@b.service")
    assert_false(exists(box.record() + "/slots/a"))
    assert_true(exists(box.record() + "/slots/b"))
    end = box.step("verify")
    assert_equal(end.code, 0)
    assert_equal(end.stdout, _RELEASE_OK + "\n")
    assert_equal(box.key("verified"), "")
    end = box.step("cleanup")
    assert_equal(end.code, 0)
    assert_equal(end.stdout, _RELEASE_OK + "\n")
    assert_equal(box.key("active"), "b")
    assert_equal(box.key("next"), "<absent>")
    assert_equal(box.key("prepared"), "<absent>")
    assert_equal(box.key("cutover"), "<absent>")
    # A second cleanup is a success that changes nothing.
    assert_equal(box.step("cleanup").code, 0)
    assert_equal(box.key("active"), "b")


def test_a_first_install_starts_slot_a() raises:
    var box = _Box("first-install")
    assert_equal(box.step("prepare").stdout, _line("prepared slot a"))
    assert_equal(box.step("cutover").stdout, _line("started slot a"))
    assert_equal(box.units(), "hello@a.service")


def test_the_report_line_reads_as_the_contract_says() raises:
    var box = _Box("reads")
    var end = box.step("prepare")
    var report = StepReport.from_stdout(end.stdout)
    assert_equal(Outcome.from_code(end.code).value(), Outcome.SUCCESS)
    assert_equal(report.detail.value(), "prepared slot a")
    assert_true(report.reversible)


def test_the_launchd_units_are_kickstarted() raises:
    var box = _Box("launchd", "launchd")
    _ = box.step("prepare")
    assert_equal(box.step("cutover").code, 0)
    assert_equal(box.units(), "hello.a")


# --- prepare --------------------------------------------------------------------


def test_prepare_refuses_a_release_without_its_program() raises:
    var box = _Box("no-program")
    var end = box.args(
        ["update-hook", "prepare", box.dir + "/elsewhere", "--params", box.params()]
    )
    assert_equal(end.code, 1)
    assert_equal(
        end.stdout,
        '{"class":"release","detail":"' + box.dir
        + '/elsewhere/bin/hello is not a file: the staged release has no program",'
        + '"promotion_pending":false,"reason":"bad_artifact","reversible":true}\n',
    )
    assert_equal(box.key("next"), "<absent>")


def test_prepare_takes_the_program_of_a_package_tree() raises:
    var box = _Box("tree")
    makedirs(box.dir + "/pkg/tree/usr/lib/hello", exist_ok=True)
    var end = box.args(
        ["update-hook", "prepare", box.dir + "/pkg", "--params", box.params()]
    )
    # A tree without the program is refused, naming where the .deb puts it.
    assert_equal(end.code, 1)
    assert_true(end.stdout.startswith(
        '{"class":"release","detail":"' + box.dir + '/pkg/tree/usr/lib/hello/hello is not a file'
    ))
    write_text(box.dir + "/pkg/tree/usr/lib/hello/hello", "the program\n")
    end = box.args(["update-hook", "prepare", box.dir + "/pkg", "--params", box.params()])
    assert_equal(end.code, 0)


def test_prepare_on_launchd_looks_where_the_pkg_puts_the_program() raises:
    var box = _Box("tree-launchd", "launchd")
    makedirs(box.dir + "/pkg/tree", exist_ok=True)
    var end = box.args(["update-hook", "prepare", box.dir + "/pkg", "--params", box.params()])
    assert_true(end.stdout.startswith(
        '{"class":"release","detail":"' + box.dir
        + '/pkg/tree/Library/Application Support/hello/bin/hello is not a file'
    ))


def test_prepare_forgets_an_earlier_verify_and_cutover() raises:
    var box = _Box("re-prepare")
    _ = box.step("prepare")
    _ = box.step("cutover")
    _ = box.step("verify")
    assert_equal(box.step("prepare").code, 0)
    assert_equal(box.key("verified"), "<absent>")
    assert_equal(box.key("cutover"), "<absent>")


# --- cutover ------------------------------------------------------------------


def test_cutover_before_prepare_is_refused() raises:
    var box = _Box("cutover-first")
    var end = box.step("cutover")
    assert_equal(end.code, 1)
    assert_equal(end.stdout, _line("prepare has not run"))
    assert_equal(box.units(), "")


def test_cutover_without_a_next_slot_is_an_environment_failure() raises:
    var box = _Box("no-next")
    makedirs(box.record(), exist_ok=True)
    write_text(box.record() + "/prepared", "")
    var end = box.step("cutover")
    assert_equal(end.stdout, _line("the record has prepared but no next slot", "environment"))


def test_a_start_that_fails_fails_cutover_and_rollback_restarts_the_old_slot() raises:
    var box = _Box("start-fails")
    box.serving("a")
    _ = box.step("prepare")
    box.fault("cutover", "fail")
    var end = box.step("cutover")
    assert_equal(end.code, 1)
    assert_equal(
        end.stdout, _line("`/usr/bin/systemctl start hello@b.service` exited with 1")
    )
    assert_equal(box.units(), "")
    end = box.step("rollback")
    assert_equal(end.code, 0)
    assert_equal(end.stdout, _RELEASE_OK + "\n")
    assert_equal(box.units(), "hello@a.service")
    assert_equal(box.key("next"), "<absent>")
    assert_equal(box.key("cutover"), "<absent>")


def test_a_unit_command_that_cannot_run_is_an_environment_failure() raises:
    var box = _Box("unrunnable")
    _ = box.step("prepare")
    box.fault("cutover", "unrunnable")
    var end = box.step("cutover")
    assert_equal(
        end.stdout,
        _line(
            "cannot run `/usr/bin/systemctl start hello@a.service`: "
            + "No such file or directory (os error 2)",
            "environment",
        ),
    )


def test_a_stop_of_a_unit_that_is_not_loaded_is_logged_not_failed() raises:
    var box = _Box("not-loaded")
    box.serving("a")
    _ = box.step("prepare")
    box.fault("cutover", "stop=5")
    var end = box.step("cutover")
    assert_equal(end.code, 0)
    assert_equal(
        end.stderr,
        "hello update-hook: `/usr/bin/systemctl stop hello@a.service` exited with 5: ignored\n"
        + "hello update-hook: started slot b\n",
    )


def test_any_other_stop_failure_fails_the_step() raises:
    var box = _Box("stop-fails")
    box.serving("a")
    _ = box.step("prepare")
    box.fault("cutover", "stop=1")
    var end = box.step("cutover")
    assert_equal(end.code, 1)
    assert_equal(end.stdout, _line("`/usr/bin/systemctl stop hello@a.service` exited with 1"))


def test_launchd_takes_any_exit_of_its_stop() raises:
    var box = _Box("launchd-stop", "launchd")
    box.serving("a")
    _ = box.step("prepare")
    box.fault("cutover", "stop=3")
    var end = box.step("cutover")
    assert_equal(end.code, 0)
    assert_true(end.stderr.startswith(
        "hello update-hook: `/bin/launchctl kill SIGTERM system/hello.a` exited with 3: ignored\n"
    ))


# --- verify -------------------------------------------------------------------


def _cut_over(name: String) raises -> _Box:
    var box = _Box(name)
    box.serving("a")
    _ = box.step("prepare")
    _ = box.step("cutover")
    return box^


def test_verify_before_cutover_is_refused() raises:
    var box = _Box("verify-first")
    assert_equal(box.step("verify").stdout, _line("cutover has not run"))


def test_a_server_that_is_not_ready_fails_verify() raises:
    var box = _cut_over("not-ready")
    box.fault("verify", "fail")
    var end = box.step("verify")
    assert_equal(end.code, 1)
    assert_equal(
        end.stdout,
        '{"class":"release","detail":"GET /readyz answered 503","promotion_pending":false,'
        + '"reason":"not_ready","reversible":true}\n',
    )
    assert_equal(box.key("verified"), "<absent>")


def test_a_status_the_server_never_answers_fails_verify() raises:
    var box = _cut_over("bad-status")
    box.fault("verify", "status=500")
    assert_equal(
        box.step("verify").stdout,
        '{"class":"release","detail":"GET /readyz answered 500","promotion_pending":false,'
        + '"reason":"bad_status","reversible":true}\n',
    )
    box.fault("verify", "version-status=404")
    assert_equal(
        box.step("verify").stdout,
        '{"class":"release","detail":"GET /version answered 404","promotion_pending":false,'
        + '"reason":"bad_status","reversible":true}\n',
    )


def test_a_server_of_another_version_fails_verify() raises:
    var box = _cut_over("wrong-version")
    box.fault("verify", "runs=0.1.0-fail-ready")
    assert_equal(
        box.step("verify").stdout,
        '{"class":"release","detail":"the server runs \\"0.1.0-fail-ready\\", the update is '
        + '\\"2.0.0\\"","promotion_pending":false,"reason":"wrong_version","reversible":true}\n',
    )


def test_a_server_that_does_not_answer_defers_verify() raises:
    var box = _cut_over("defer")
    box.fault("verify", "defer")
    var end = box.step("verify")
    assert_equal(end.code, 75)
    assert_equal(
        end.stdout,
        '{"class":"release","detail":"cannot connect to 127.0.0.1:9310: Connection refused '
        + '(os error 111)","promotion_pending":false,"reason":"not_listening",'
        + '"retry_after_secs":2,"reversible":true}\n',
    )


def test_verify_without_a_target_version_is_an_environment_failure() raises:
    var box = _cut_over("no-target")
    write_text(
        box.params(),
        'units = "systemd"\nport = 9310\nrecord_dir = "' + box.record() + '"\n',
    )
    assert_equal(
        box.step("verify").stdout,
        _line('params key \\"updater.target_version\\" is missing', "environment"),
    )


# --- rollback, cleanup, uninstall ---------------------------------------------


def test_rollback_after_verify_restarts_the_old_slot_and_forgets_the_update() raises:
    var box = _cut_over("rollback")
    _ = box.step("verify")
    var end = box.step("rollback")
    assert_equal(end.code, 0)
    assert_equal(box.units(), "hello@a.service")
    assert_equal(box.key("active"), "a")
    assert_equal(box.key("verified"), "<absent>")
    assert_equal(box.key("prepared"), "<absent>")


def test_rollback_of_a_first_install_stops_the_new_slot() raises:
    var box = _Box("rollback-first")
    _ = box.step("prepare")
    _ = box.step("cutover")
    assert_equal(box.step("rollback").code, 0)
    assert_equal(box.units(), "")


def test_rollback_before_cutover_only_forgets() raises:
    var box = _Box("rollback-early")
    box.serving("a")
    _ = box.step("prepare")
    assert_equal(box.step("rollback").code, 0)
    assert_equal(box.units(), "hello@a.service")
    assert_equal(box.key("next"), "<absent>")


def test_cleanup_before_verify_is_refused_and_may_be_rolled_back() raises:
    var box = _cut_over("cleanup-early")
    var end = box.step("cleanup")
    assert_equal(end.code, 1)
    assert_equal(end.stdout, _line("verify has not succeeded"))
    var report = StepReport.from_stdout(end.stdout)
    assert_true(report.reversible)


def test_a_cleanup_that_fails_otherwise_is_not_reversible() raises:
    var box = _cut_over("cleanup-broken")
    _ = box.step("verify")
    write_text(box.record() + "/next", "c")
    var end = box.step("cleanup")
    assert_equal(end.code, 1)
    assert_equal(
        end.stdout,
        '{"class":"environment","detail":"the record key next holds \\"c\\", not a slot",'
        + '"promotion_pending":false,"reversible":false}\n',
    )


def test_uninstall_stops_both_slots_and_removes_the_record() raises:
    var box = _cut_over("uninstall")
    var end = box.step("uninstall")
    assert_equal(end.code, 0)
    assert_equal(box.units(), "")
    assert_equal(box.key("active"), "<absent>")
    assert_equal(box.key("next"), "<absent>")
    assert_false(exists(box.record() + "/slots"))


# --- the record ---------------------------------------------------------------


def test_a_record_another_step_holds_is_refused() raises:
    var box = _Box("held")
    var stat = AsRoot()
    var held = Record.open(box.record(), stat)
    var end = box.step("prepare")
    assert_equal(end.code, 1)
    assert_equal(end.stdout, _line("another step holds the record", "environment"))
    _ = held^
    assert_equal(box.step("prepare").code, 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
