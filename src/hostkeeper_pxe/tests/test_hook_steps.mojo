# =============================================================================
# test_hook_steps.mojo -- `cutover`, `verify`, `rollback`, `cleanup` and `uninstall`, and the boot step `reconcile`: what each
# does to the boot directory and asks of `systemctl`, run again, and at its boundaries.
# =============================================================================
#
# The port of crates/hostkeeper-pxe/src/hook/tests/steps.rs, with the same names, cases and expected values:
# cutover_points_current_at_the_target_and_restarts_the_unit, cutover_refuses_what_was_not_prepared_and_a_restart_that_fails,
# cutover_names_a_current_it_cannot_replace, verify_passes_an_active_unit_and_defers_otherwise,
# rollback_restores_the_previous_boot_set, rollback_restarts_only_when_current_is_not_the_previous,
# rollback_keeps_a_target_that_is_the_previous, a_first_install_rolls_back_by_stopping_the_unit,
# rollback_refuses_a_stop_or_restart_that_fails, cleanup_keeps_only_current_and_the_target,
# cleanup_of_an_absent_boot_directory_leaves_it_empty, uninstall_removes_the_boot_directory_whole,
# reconcile_fetches_the_targets_boot_sets_and_points_current_at_them,
# reconcile_makes_current_on_a_first_install_and_keeps_a_sealed_set and
# reconcile_refuses_what_it_cannot_fetch_or_restart. The kit is hook_kit.mojo.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_hook import Class, Outcome, Step
from hostkeeper_steps._sys import join, mkdir_p, symlink, unlink

from hostkeeper_pxe._sys import write_bytes
from hostkeeper_pxe.platform import BootPlatform
from hostkeeper_pxe.hook_kit import (
    Fetches,
    FakeSystemctl,
    Refusing,
    Sealing,
    Setup,
    Unreached,
    VERSION,
    exists,
    expect_list,
    none,
    plain,
    reconcile,
    some,
    strings,
)


def _current(setup: Setup) -> String:
    """What `current` points at, or `<none>`."""
    var found = setup.current()
    if found:
        return found.value().copy()
    return "<none>"


def test_cutover_points_current_at_the_target_and_restarts_the_unit() raises:
    """Proves cutover points `current` at the target with a relative link, restarts the unit, and run again does the same, and
    that a later version replaces the link. Catches a link to an absolute path, which the sealed `--dir` of the unit would not
    survive a move of the directory by, and a cutover that restarts nothing."""
    var setup = Setup.new("cutover")
    setup.versions(strings("1.0.0", "1.2.3"))
    var systemctl = FakeSystemctl()
    var params = setup.params(some("1.2.3"), some("1.0.0"), "")
    for _ in range(2):
        plain(setup, Step.CUTOVER, params, systemctl).succeeded()
        assert_equal(_current(setup), "1.2.3")
    expect_list(systemctl.called(), strings("restart pxe.service", "restart pxe.service"))
    params = setup.params(some("1.0.0"), none(), "")
    plain(setup, Step.CUTOVER, params, systemctl).succeeded()
    assert_equal(_current(setup), "1.0.0")
    expect_list(setup.listing(), strings("1.0.0", "1.2.3", "current"))


def test_cutover_refuses_what_was_not_prepared_and_a_restart_that_fails() raises:
    """Proves a version that was not prepared is refused (`not_prepared`) with nothing changed or restarted, and a restart
    that fails or cannot run is `not_started`. Catches a cutover that points the served directory at a boot set that is not
    there."""
    var setup = Setup.new("cutover-refused")
    setup.versions(strings("1.0.0"))
    var systemctl = FakeSystemctl()
    var params = setup.params(some("1.2.3"), none(), "")
    var ended = plain(setup, Step.CUTOVER, params, systemctl)
    var detail = ended.refused(Outcome.FAILURE, Class.RELEASE, "not_prepared")
    assert_equal(detail, join(setup.boot, "1.2.3") + " is not a directory: the version was not prepared")
    assert_equal(len(systemctl.called()), 0)
    assert_equal(_current(setup), "<none>")

    setup.versions(strings("1.2.3"))
    var failing = FakeSystemctl.answering_one(1)
    ended = plain(setup, Step.CUTOVER, params, failing)
    detail = ended.refused(Outcome.FAILURE, Class.RELEASE, "not_started")
    assert_equal(detail, "systemctl restart pxe.service exited 1")
    ended = plain(setup, Step.CUTOVER, params, FakeSystemctl.missing())
    detail = ended.refused(Outcome.FAILURE, Class.RELEASE, "not_started")
    assert_equal(detail, "systemctl restart pxe.service could not run: no systemctl")


def test_cutover_names_a_current_it_cannot_replace() raises:
    """Proves a `current` that is a directory cannot be replaced by the link: the step fails with `io_failed` and names the
    path, and nothing is restarted. Catches an `io_failed` that is swallowed, so the unit would be restarted on the old set."""
    var setup = Setup.new("cutover-io")
    setup.versions(strings("1.2.3"))
    mkdir_p(join(setup.boot, "current/inside"))
    var systemctl = FakeSystemctl()
    var params = setup.params(some("1.2.3"), none(), "")
    var ended = plain(setup, Step.CUTOVER, params, systemctl)
    var detail = ended.refused(Outcome.FAILURE, Class.ENVIRONMENT, "io_failed")
    assert_true(detail.startswith(join(setup.boot, "current") + ": "), detail)
    assert_equal(len(systemctl.called()), 0)


def test_verify_passes_an_active_unit_and_defers_otherwise() raises:
    """Proves verify succeeds when the unit is active, and otherwise is deferred (exit 75) with the retry wait 2 and the
    reason `not_active`, whether the unit is inactive or `systemctl` cannot run. Catches a verify that fails the update for a
    unit still starting, and one that passes for a unit that is down."""
    var setup = Setup.new("verify")
    var params = setup.params(none(), none(), "")
    var systemctl = FakeSystemctl()
    plain(setup, Step.VERIFY, params, systemctl).succeeded()
    expect_list(systemctl.called(), strings("is-active --quiet pxe.service"))
    var downs = List[FakeSystemctl]()
    downs.append(FakeSystemctl.answering_one(3))
    downs.append(FakeSystemctl.missing())
    for down in downs:
        var ended = plain(setup, Step.VERIFY, params, down)
        var detail = ended.refused(Outcome.DEFERRED, Class.ENVIRONMENT, "not_active")
        assert_equal(detail, "pxe.service is not active")
        assert_equal(Int(ended.report().retry_after_secs.value()), 2)
        assert_equal(ended.code, 75)


def test_rollback_restores_the_previous_boot_set() raises:
    """Proves that with a previous boot set, rollback points `current` back at it, restarts the unit, removes the target's
    directory, and does the same again (the second run leaves the unit alone). Catches a rollback that leaves the unit serving
    the failed version."""
    var setup = Setup.new("rollback")
    setup.versions(strings("1.0.0", "1.2.3"))
    var systemctl = FakeSystemctl()
    var params = setup.params(some("1.2.3"), some("1.0.0"), "")
    for _ in range(2):
        plain(setup, Step.ROLLBACK, params, systemctl).succeeded()
        assert_equal(_current(setup), "1.0.0")
        expect_list(setup.listing(), strings("1.0.0", "current"))
    # The second run finds `current` already back and leaves the unit alone.
    expect_list(systemctl.called(), strings("restart pxe.service"))


def test_rollback_restarts_only_when_current_is_not_the_previous() raises:
    """Proves a rollback after a `prepare` that failed (`current` still at the previous version) removes the target's
    directory and makes no `systemctl` call, and one whose `current` points at the target repoints it and restarts the unit.
    Catches a rollback that restarts the live server for a version it never served, and one that leaves a cut-over target
    serving."""
    var setup = Setup.new("rollback-live")
    setup.versions(strings("1.0.0", "1.2.3"))
    symlink("1.0.0", join(setup.boot, "current"))
    var params = setup.params(some("1.2.3"), some("1.0.0"), "")
    var quiet = FakeSystemctl()
    plain(setup, Step.ROLLBACK, params, quiet).succeeded()
    assert_equal(len(quiet.called()), 0)
    assert_equal(_current(setup), "1.0.0")
    expect_list(setup.listing(), strings("1.0.0", "current"))

    setup.versions(strings("1.2.3"))
    unlink(join(setup.boot, "current"))
    symlink("1.2.3", join(setup.boot, "current"))
    var restarting = FakeSystemctl()
    plain(setup, Step.ROLLBACK, params, restarting).succeeded()
    expect_list(restarting.called(), strings("restart pxe.service"))
    assert_equal(_current(setup), "1.0.0")
    expect_list(setup.listing(), strings("1.0.0", "current"))


def test_rollback_keeps_a_target_that_is_the_previous() raises:
    """Proves a rollback to the version that is also the target keeps its directory. Catches a rollback that deletes the boot
    set it has just put back."""
    var setup = Setup.new("rollback-same")
    setup.versions(strings("1.2.3"))
    var params = setup.params(some("1.2.3"), some("1.2.3"), "")
    plain(setup, Step.ROLLBACK, params, FakeSystemctl()).succeeded()
    expect_list(setup.listing(), strings("1.2.3", "current"))


def test_a_first_install_rolls_back_by_stopping_the_unit() raises:
    """Proves a first install's rollback (no previous version, or none whose directory is there) stops the unit, accepting
    exit 5 (not loaded), removes `current` and the target, and may be run again. Catches a first-install rollback that fails
    because the daemon unlinked the unit first."""
    var setup = Setup.new("rollback-first")
    setup.versions(strings("1.2.3"))
    symlink("1.2.3", join(setup.boot, "current"))
    var previous = List[Optional[String]]()
    previous.append(none())
    previous.append(some("0.9.0"))
    previous.append(none())
    var answers = List[Int]()
    answers.append(5)
    answers.append(0)
    answers.append(5)
    for i in range(3):
        var systemctl = FakeSystemctl.answering_one(answers[i])
        var params = setup.params(some("1.2.3"), previous[i], "")
        plain(setup, Step.ROLLBACK, params, systemctl).succeeded()
        expect_list(systemctl.called(), strings("stop pxe.service"))
        assert_equal(len(setup.listing()), 0)


def test_rollback_refuses_a_stop_or_restart_that_fails() raises:
    """Proves a stop that fails with another code, one that cannot run, a restart that fails, and a `current` that cannot be
    removed each fail the rollback with the reason that names it. Catches a rollback reported done while the unit still
    serves."""
    var setup = Setup.new("rollback-refused")
    setup.versions(strings("1.0.0", "1.2.3"))
    var first = setup.params(some("1.2.3"), none(), "")
    var ended = plain(setup, Step.ROLLBACK, first, FakeSystemctl.answering_one(1))
    var detail = ended.refused(Outcome.FAILURE, Class.RELEASE, "not_stopped")
    assert_equal(detail, "systemctl stop pxe.service exited 1")
    ended = plain(setup, Step.ROLLBACK, first, FakeSystemctl.missing())
    detail = ended.refused(Outcome.FAILURE, Class.RELEASE, "not_stopped")
    assert_equal(detail, "systemctl stop pxe.service could not run: no systemctl")
    var update = setup.params(some("1.2.3"), some("1.0.0"), "")
    ended = plain(setup, Step.ROLLBACK, update, FakeSystemctl.answering_one(4))
    detail = ended.refused(Outcome.FAILURE, Class.RELEASE, "not_restarted")
    assert_equal(detail, "systemctl restart pxe.service exited 4")
    expect_list(setup.listing(), strings("1.0.0", "1.2.3", "current"))

    unlink(join(setup.boot, "current"))
    mkdir_p(join(setup.boot, "current/inside"))
    ended = plain(setup, Step.ROLLBACK, first, FakeSystemctl())
    _ = ended.refused(Outcome.FAILURE, Class.ENVIRONMENT, "io_failed")
    assert_true(exists(join(setup.boot, "1.2.3")))


def test_cleanup_keeps_only_current_and_the_target() raises:
    """Proves cleanup keeps `current` and the target and removes every other entry, directories with what they hold and plain
    files alike, and run again changes nothing. Catches a cleanup that removes the set being served, or leaves old boot sets
    (several GiB each) to fill the disk."""
    var setup = Setup.new("cleanup")
    setup.versions(strings("0.9.0", "1.0.0", "1.2.3"))
    var stray = join(setup.boot, "stray")
    write_bytes(stray, String("x").as_bytes())
    symlink("1.0.0", join(setup.boot, "current"))
    symlink("1.0.0", join(setup.boot, "other"))
    var params = setup.params(some("1.2.3"), some("1.0.0"), "")
    var systemctl = FakeSystemctl()
    for _ in range(2):
        plain(setup, Step.CLEANUP, params, systemctl).succeeded()
        expect_list(setup.listing(), strings("1.2.3", "current"))
    assert_equal(len(systemctl.called()), 0)
    assert_equal(_current(setup), "1.0.0")


def test_cleanup_of_an_absent_boot_directory_leaves_it_empty() raises:
    """Proves cleanup of a boot directory that is not there makes it empty. Catches a cleanup that fails on a directory the
    update never filled."""
    var setup = Setup.new("cleanup-absent")
    var params = setup.params(some("1.2.3"), none(), "")
    plain(setup, Step.CLEANUP, params, FakeSystemctl()).succeeded()
    assert_equal(len(setup.listing()), 0)


def test_uninstall_removes_the_boot_directory_whole() raises:
    """Proves uninstall removes the boot directory whole, with its links and boot sets, calls nothing of the service manager,
    and that an absent directory is done, while the settings file stays. Catches an uninstall that leaves gigabytes behind,
    and one that fails the second time."""
    var setup = Setup.new("uninstall")
    setup.versions(strings("1.2.3"))
    symlink("1.2.3", join(setup.boot, "current"))
    var systemctl = FakeSystemctl()
    var params = setup.params(none(), none(), "")
    for _ in range(2):
        plain(setup, Step.UNINSTALL, params, systemctl).succeeded()
        assert_false(exists(setup.boot))
    assert_equal(len(systemctl.called()), 0)
    assert_true(exists(setup.settings))


def test_reconcile_fetches_the_targets_boot_sets_and_points_current_at_them() raises:
    """Proves the boot step after a force to a version whose boot sets were never fetched (no `prepare` ran) fetches and seals
    them, points `current` at them, and asks `systemctl try-restart`, which restarts a running server and starts none; the
    params of a force's run (`updater.after_force`) change nothing; run again, it finds `current` there and does nothing.
    Catches a forced pxe that starts on a missing `current`, or serves the boot sets of the version before it, because
    nothing but `prepare` and `cutover` fetch and point them."""
    var setup = Setup.new("reconcile-fetch")
    setup.versions(strings("1.0.0"))
    symlink("1.0.0", join(setup.boot, "current"))
    var fetches = Fetches()
    var systemctl = FakeSystemctl()
    var params = setup.params(some(VERSION), none(), '"updater.after_force" = true\n')
    var ended = reconcile(setup, params, systemctl, Sealing(fetches, VERSION))
    assert_equal(ended.code, 0, String(ended))
    assert_equal(ended.stdout, "", String(ended))
    assert_equal(_current(setup), VERSION)
    assert_equal(fetches.count(), 1)
    assert_equal(fetches.at(0).dir, join(setup.boot, VERSION))
    expect_list(systemctl.called(), strings("try-restart pxe.service"))
    expect_list(setup.listing(), strings("1.0.0", VERSION, "current"))

    var again = reconcile(setup, params, systemctl, Unreached())
    assert_equal(again.code, 0)
    assert_equal(again.stdout, "")
    assert_equal(again.err, "")
    expect_list(systemctl.called(), strings("try-restart pxe.service"))


def test_reconcile_makes_current_on_a_first_install_and_keeps_a_sealed_set() raises:
    """Proves that on a host where no version was ever served (a first install by force) the step makes the boot directory,
    fetches, and points the new `current`; a boot set already sealed for the target is kept and not fetched again; a unit that
    is not loaded (`try-restart` exit 5) is no error. Catches a first forced install that refuses for want of `current`, and a
    fetch of several GiB run again over a sealed set."""
    var setup = Setup.new("reconcile-first")
    var fetches = Fetches()
    var params = setup.params(some(VERSION), none(), "")
    var systemctl = FakeSystemctl.answering_one(5)
    var ended = reconcile(setup, params, systemctl, Sealing(fetches, VERSION))
    assert_equal(ended.code, 0, String(ended))
    assert_equal(ended.stdout, "", String(ended))
    assert_equal(_current(setup), VERSION)
    assert_equal(fetches.count(), 1)

    var sealed = Setup.new("reconcile-sealed")
    _ = sealed.seal(VERSION, BootPlatform.all())
    var kept = FakeSystemctl()
    params = sealed.params(some(VERSION), none(), "")
    ended = reconcile(sealed, params, kept, Unreached())
    assert_equal(ended.code, 0, String(ended))
    assert_equal(ended.stdout, "", String(ended))
    assert_equal(ended.err, "pxe prepare: " + join(sealed.boot, VERSION) + " is already sealed\n")
    assert_equal(_current(sealed), VERSION)
    expect_list(kept.called(), strings("try-restart pxe.service"))


def test_reconcile_refuses_what_it_cannot_fetch_or_restart() raises:
    """Proves a boot set the fetch refuses fails the step as `prepare` fails (`boot_set_refused`, release) with `current`
    still naming the version served before and nothing restarted, so the force that ran it fails and starts no unit; that a
    restart that fails is `not_restarted`; and that params with no target are `bad_params` and change nothing. Catches a
    reconcile that points `current` at a directory that is not there, or reports a refused fetch as a success."""
    var setup = Setup.new("reconcile-refused")
    setup.versions(strings("1.0.0"))
    symlink("1.0.0", join(setup.boot, "current"))
    var systemctl = FakeSystemctl()
    var params = setup.params(some(VERSION), none(), "")
    var ended = reconcile(setup, params, systemctl, Refusing("the attestation is refused"))
    var detail = ended.refused(Outcome.FAILURE, Class.RELEASE, "boot_set_refused")
    assert_equal(detail, "the attestation is refused")
    assert_true(ended.err.startswith("pxe reconcile: "), String(ended))
    assert_equal(_current(setup), "1.0.0")
    assert_equal(len(systemctl.called()), 0)

    var fetches = Fetches()
    var failing = FakeSystemctl.answering_one(1)
    ended = reconcile(setup, params, failing, Sealing(fetches, VERSION))
    var report = ended.report()
    assert_equal(ended.code, Outcome.FAILURE.code(), String(ended))
    assert_true(report.class_ == Class.RELEASE)
    assert_equal(report.reason.value(), "not_restarted")
    assert_equal(report.detail.value(), "systemctl try-restart pxe.service exited 1")
    assert_true(ended.err.endswith("pxe reconcile: systemctl try-restart pxe.service exited 1\n"), String(ended))

    var no_target = setup.params(none(), none(), "")
    ended = reconcile(setup, no_target, systemctl, Unreached())
    detail = ended.refused(Outcome.FAILURE, Class.ENVIRONMENT, "bad_params")
    assert_equal(detail, "updater.target_version is missing")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
