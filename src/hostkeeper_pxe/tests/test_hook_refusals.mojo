# =============================================================================
# test_hook_refusals.mojo -- what every step refuses before it acts: a params file that is not right, and a boot directory
# another step holds.
# =============================================================================
#
# The port of crates/hostkeeper-pxe/src/hook/tests/refusals.rs, with the same names, cases and expected values:
# each_param_that_is_not_right_is_bad_params, only_the_steps_that_name_a_boot_set_need_a_target_version,
# a_boot_directory_held_by_another_step_is_locked, a_boot_directory_that_cannot_be_made_is_io_failed and
# drain_and_resume_are_refused_and_change_nothing.
#
# Where this differs from the Rust test: `only_the_steps_that_name_a_boot_set_need_a_target_version` writes the params file
# of each of its three bad cases and runs `verify` on it in turn (the Rust builds the list of the three paths first, and the
# second write replaces the first, so the case `not toml =` is never read there); the lock is taken by `flock_try` on an open
# descriptor of the boot directory, which `drop(held)` is closing (`_ = held^`).
# =============================================================================

from libc.at_calls import OpenFlags
from libc.fd_calls import FlockAnswer, FlockMode, flock_try
from libc.owned_fd import OwnedFd
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_hook import Class, Outcome, Step
from hostkeeper_steps._sys import _open, join

from hostkeeper_pxe._sys import write_bytes
from hostkeeper_pxe.hook_kit import (
    FakeSystemctl,
    Setup,
    Unreached,
    exists,
    expect_list,
    none,
    plain,
    some,
    step,
    strings,
)


def _good(boot: String, settings: String, without: String, line: String) -> String:
    """A params file's text of the right shape, without the lines that start `without`, then `line`."""
    var lines = List[String]()
    lines.append('release = "https://releases.example/v1.2.3"')
    lines.append('settings = "' + settings + '"')
    lines.append('boot_dir = "' + boot + '"')
    lines.append('unit = "pxe.service"')
    lines.append('"updater.target_version" = "1.2.3"')
    var kept = List[String]()
    for one in lines:
        if not one.startswith(without):
            kept.append(one.copy())
    kept.append(line)
    return String("\n").join(kept)


def test_each_param_that_is_not_right_is_bad_params() raises:
    """Proves a params file that is missing or not TOML, and each param that is missing or wrong, fail the step as `bad_params`
    of class `environment`, naming the param, before anything is done: no `systemctl` call and no boot directory made, for
    prepare, cutover, rollback and cleanup alike; a version of 256 bytes is refused and one of letters, digits and `. _ + -` is
    taken. Catches a hook that acts on a release URL that is not https, a relative directory, or a version that names a path
    outside the boot directory."""
    var setup = Setup.new("params")
    var boot = setup.boot.copy()
    var settings = setup.settings.copy()
    var target = '"updater.target_version"'
    var texts = List[String]()
    var details = List[String]()
    texts.append(_good(boot, settings, "release", ""))
    details.append("param release is missing")
    texts.append(_good(boot, settings, "release", "release = 4"))
    details.append("param release must be text")
    texts.append(_good(boot, settings, "release", 'release = "http://releases.example"'))
    details.append("param release: not an https:// URL without a query or fragment")
    texts.append(_good(boot, settings, "settings", 'settings = "pxe.toml"'))
    details.append("param settings must be an absolute path")
    texts.append(_good(boot, settings, "boot_dir", 'boot_dir = "var/pxe"'))
    details.append("param boot_dir must be an absolute path")
    texts.append(_good(boot, settings, "unit", 'unit = "pxe"'))
    details.append("param unit must be a plain unit name ending .service")
    texts.append(_good(boot, settings, "unit", 'unit = "../x.service"'))
    details.append("param unit must be a plain unit name ending .service")
    texts.append(_good(boot, settings, "unit", 'unit = "-x.service"'))
    details.append("param unit must be a plain unit name ending .service")
    texts.append(_good(boot, settings, target, ""))
    details.append("updater.target_version is missing")
    var bad_versions = strings("../1", "..", ".", "")
    for version in bad_versions:
        texts.append(_good(boot, settings, target, target + ' = "' + version + '"'))
        details.append("updater.target_version must be one path component of letters, digits and . _ + -")
    texts.append(
        _good(boot, settings, "zzz", '"updater.previous_version" = "a/b"\n"updater.previous_release" = "/x"')
    )
    details.append("updater.previous_version must be one path component of letters, digits and . _ + -")
    var steps = List[Step]()
    steps.append(Step.PREPARE)
    steps.append(Step.CUTOVER)
    steps.append(Step.ROLLBACK)
    steps.append(Step.CLEANUP)
    for i in range(len(texts)):
        var params = setup.params_text(texts[i])
        var systemctl = FakeSystemctl()
        for which in steps:
            var ended = step(setup, which, params, systemctl, Unreached())
            assert_equal(ended.refused(Outcome.FAILURE, Class.ENVIRONMENT, "bad_params"), details[i], texts[i])
        assert_equal(len(systemctl.called()), 0)
        assert_false(exists(setup.boot))
    var long = String("a") * 256
    var params = setup.params(some(long), none(), "")
    var ended = plain(setup, Step.CUTOVER, params, FakeSystemctl())
    _ = ended.refused(Outcome.FAILURE, Class.ENVIRONMENT, "bad_params")
    params = setup.params(some("1.2.3+build_4-rc.1"), none(), "")
    setup.versions(strings("1.2.3+build_4-rc.1"))
    plain(setup, Step.CUTOVER, params, FakeSystemctl()).succeeded()


def test_only_the_steps_that_name_a_boot_set_need_a_target_version() raises:
    """Proves `verify` and `uninstall` need no target version, and a params file that is missing, is not TOML, or holds a
    table is `bad_params` with the file named. Catches a verify that fails for a missing version it never uses, and a params
    file read leniently."""
    var setup = Setup.new("params-file")
    var params = setup.params(none(), none(), "")
    plain(setup, Step.VERIFY, params, FakeSystemctl()).succeeded()
    plain(setup, Step.UNINSTALL, params, FakeSystemctl()).succeeded()
    for i in range(3):
        var file: String
        if i == 0:
            file = setup.path("none.toml")
        elif i == 1:
            file = setup.params_text("not toml =")
        else:
            file = setup.params_text("[a]\nb = 1\n")
        var ended = plain(setup, Step.VERIFY, file, FakeSystemctl())
        var detail = ended.refused(Outcome.FAILURE, Class.ENVIRONMENT, "bad_params")
        assert_true(detail.startswith(file + ": "), detail)


def test_a_boot_directory_held_by_another_step_is_locked() raises:
    """Proves every step but `verify` that finds the boot directory locked fails with the reason `locked` of class `release`,
    changes nothing and calls no `systemctl`, `verify` succeeds while it is locked, and a step runs once the lock is let go.
    Catches two steps working in the boot directory at once."""
    var setup = Setup.new("locked")
    setup.versions(strings("1.2.3"))
    var params = setup.params(some("1.2.3"), none(), "")
    var held = _open(setup.boot, OpenFlags.READ_ONLY)
    assert_true(flock_try(held.raw(), FlockMode.EXCLUSIVE) == FlockAnswer.TAKEN)
    var steps = List[Step]()
    steps.append(Step.PREPARE)
    steps.append(Step.CUTOVER)
    steps.append(Step.ROLLBACK)
    steps.append(Step.CLEANUP)
    steps.append(Step.UNINSTALL)
    for which in steps:
        var systemctl = FakeSystemctl()
        var ended = step(setup, which, params, systemctl, Unreached())
        var detail = ended.refused(Outcome.FAILURE, Class.RELEASE, "locked")
        assert_true(detail.startswith(setup.boot + " is locked by another step: "), detail)
        assert_equal(len(systemctl.called()), 0)
    expect_list(setup.listing(), strings("1.2.3"))
    plain(setup, Step.VERIFY, params, FakeSystemctl()).succeeded()
    _ = held^
    plain(setup, Step.CLEANUP, params, FakeSystemctl()).succeeded()


def test_a_boot_directory_that_cannot_be_made_is_io_failed() raises:
    """Proves a boot directory that cannot be made (its path is a file) fails with `io_failed`, and that `uninstall` of it is
    done. Catches a step that carries on without its directory."""
    var setup = Setup.new("no-boot")
    write_bytes(setup.boot, String("a file").as_bytes())
    var params = setup.params(some("1.2.3"), none(), "")
    var ended = plain(setup, Step.CLEANUP, params, FakeSystemctl())
    var detail = ended.refused(Outcome.FAILURE, Class.ENVIRONMENT, "io_failed")
    assert_true(detail.startswith(setup.boot + ": "), detail)
    ended = plain(setup, Step.UNINSTALL, params, FakeSystemctl())
    ended.succeeded()


def test_drain_and_resume_are_refused_and_change_nothing() raises:
    """Proves `drain` and `resume` are refused as `unsupported_step` of class `environment` (exit 1), with no `systemctl` call
    and the boot directory as it was: pxe names neither in its manifest, so the updater never runs them, and one that arrives
    is not taken for a step it can do. Catches a hook that answers `drain` or `resume` as it answers `uninstall` or `cleanup`,
    and removes or changes the boot sets."""
    var setup = Setup.new("maintenance")
    setup.versions(strings("1.0.0", "1.2.3"))
    var params = setup.params(some("1.2.3"), none(), "")
    var steps = List[Step]()
    steps.append(Step.DRAIN)
    steps.append(Step.RESUME)
    for which in steps:
        var systemctl = FakeSystemctl()
        var ended = plain(setup, which, params, systemctl)
        var detail = ended.refused(Outcome.FAILURE, Class.ENVIRONMENT, "unsupported_step")
        assert_equal(detail, "the pxe hook has no such step", String(which))
        assert_equal(len(systemctl.called()), 0, String(which))
        expect_list(setup.listing(), strings("1.0.0", "1.2.3"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
