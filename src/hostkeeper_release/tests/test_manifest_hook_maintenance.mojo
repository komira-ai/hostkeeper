# =============================================================================
# test_manifest_hook_maintenance.mojo -- the hook's drain and resume steps, and
# their names against boot's.
# =============================================================================
#
# The port of the second half of crates/hostkeeper-release/tests/manifest/hook.rs
# (the program, boot and bounds tests are in test_manifest_hook.mojo).
# =============================================================================

from std.testing import TestSuite, assert_equal

from hostkeeper_proto.release import Hook, Manifest, StepBounds
from hostkeeper_release import (
    Installer,
    ManifestError,
    check_hook_of,
    check_manifest,
    check_manifest_for,
)
from hostkeeper_testkit import LINUX, hook, manifest, placed_manifest, web

comptime STEP_WORDS = "prepare, cutover, verify, rollback, cleanup, uninstall, drain, resume"


def _q(value: String) -> String:
    return String('"') + value + '"'


def _with_hook(h: Hook) -> Manifest:
    var m = placed_manifest()
    m.hook = Optional[Hook](h.copy())
    return m^


def _some(value: String) -> Optional[String]:
    return Optional[String](value)


def _none() -> Optional[String]:
    return Optional[String]()


def _pair(drain: Optional[String], resume: Optional[String]) -> Hook:
    var h = hook()
    h.drain = drain.copy()
    h.resume = resume.copy()
    return h^


def _refusal(h: Hook) raises -> ManifestError:
    """The error the rules every manifest keep refuse `h` with; raises when it is taken."""
    var caught = Optional[ManifestError]()
    try:
        check_manifest(web(), LINUX(), _with_hook(h))
    except e:
        caught = Optional[ManifestError](e)
    if not caught:
        raise Error("the hook was taken")
    return caught.take()


def _assert_refused(h: Hook, kind: Int, said: String, label: String = "") raises:
    var e = _refusal(h)
    assert_equal(e.kind, kind, msg=label)
    assert_equal(String(e), said, msg=label)


def _assert_passes(h: Hook, label: String = "") raises:
    try:
        check_manifest(web(), LINUX(), _with_hook(h))
    except e:
        raise Error(String("refused: ") + String(e) + " " + label)


def _without_command(h: Hook) -> Manifest:
    var no_command = h.copy()
    no_command.command = List[String]()
    return _with_hook(no_command)


def _without_refusal(h: Hook) raises -> ManifestError:
    """The error `check_hook_of` gives `h` with its command emptied; raises when taken."""
    var caught = Optional[ManifestError]()
    try:
        check_hook_of(False, _without_command(h))
    except e:
        caught = Optional[ManifestError](e)
    if not caught:
        raise Error("the hook was taken")
    return caught.take()


def _no_boot(h: Hook) -> Hook:
    var out = h.copy()
    out.boot = Optional[String]()
    return out^


# Proves a drain and resume pair passes under their own words or under free names, by
# the rules every manifest keeps, by `check_hook_of`, and by the apt installer's rules
# once set on its native hook.
# Catches a hook naming `drain` and `resume` (their own words, or free names of the
# additive grammar) refused by the rules every manifest keeps or by the rules of the
# installer.
def test_a_drain_and_resume_pair_passes_under_their_own_words_or_free_names() raises:
    var drains = List[String]("drain", "quiesce")
    var resumes = List[String]("resume", "unquiesce")
    for i in range(len(drains)):
        var label = drains[i] + " " + resumes[i]
        var given = _pair(_some(drains[i]), _some(resumes[i]))
        _assert_passes(given, label)
        try:
            check_hook_of(False, _with_hook(given))
        except e:
            raise Error(String("check_hook_of refused: ") + String(e) + " " + label)
        var apt = manifest("apt")
        var native = apt.hook.take()
        native.drain = given.drain.copy()
        native.resume = given.resume.copy()
        apt.hook = Optional[Hook](native^)
        try:
            check_manifest_for(web(), LINUX(), Installer.APT, apt)
        except e:
            raise Error(String("check_for refused: ") + String(e) + " " + label)


# Proves `drain` and `resume` are refused as the name of the boot step, with the boot
# rule in the text.
# Catches `drain` or `resume` accepted as the name of the boot step, which would run the
# maintenance step at every daemon start.
def test_a_boot_step_cannot_be_named_drain_or_resume() raises:
    var bads = List[String]("drain", "resume")
    for i in range(len(bads)):
        var h = hook()
        h.boot = _some(bads[i])
        _assert_refused(
            h,
            ManifestError.BOOT,
            String("hook.boot ")
            + _q(bads[i])
            + " is not the name of an additive step: 1 to 64 of a-z, 0-9 and `_`, and none of "
            + STEP_WORDS,
            bads[i],
        )
    assert_equal(
        String(ManifestError.boot("drain")),
        'hook.boot "drain" is not the name of an additive step: 1 to 64 of a-z, 0-9 and `_`, and none of prepare, cutover, verify, rollback, cleanup, uninstall, drain, resume',
    )


# Proves one of drain and resume without the other is refused naming the field given, the
# field missing and the name; both absent passes.
# Catches one of `drain` and `resume` passing without the other, which would take a service
# out of service with no hook to put it back.
def test_drain_and_resume_come_together() raises:
    _assert_refused(
        _pair(_some("drain"), _none()),
        ManifestError.MAINTENANCE_PAIR,
        'hook.drain "drain" needs a hook.resume; drain and resume go together',
    )
    _assert_refused(
        _pair(_none(), _some("quiesce")),
        ManifestError.MAINTENANCE_PAIR,
        'hook.resume "quiesce" needs a hook.drain; drain and resume go together',
    )
    _assert_passes(_pair(_none(), _none()))


# Proves a drain or resume name outside its grammar (another step's word, the other
# maintenance step's word, a capital, an empty name) is refused naming the field and the
# name.
# Catches a name outside the drain or resume grammar passing: another step's word, the other
# maintenance step's word, a capital, or an empty name.
def test_a_drain_or_resume_name_is_its_own_word_or_a_free_name() raises:
    var fields = List[String]("drain", "drain", "drain", "resume", "resume")
    var names = List[String]("resume", "cleanup", "Drain", "drain", "")
    var hooks = List[Hook]()
    hooks.append(_pair(_some("resume"), _some("resume")))
    hooks.append(_pair(_some("cleanup"), _some("resume")))
    hooks.append(_pair(_some("Drain"), _some("resume")))
    hooks.append(_pair(_some("drain"), _some("drain")))
    hooks.append(_pair(_some("drain"), _some("")))
    for i in range(len(hooks)):
        _assert_refused(
            hooks[i],
            ManifestError.MAINTENANCE_STEP,
            String("hook.")
            + fields[i]
            + " "
            + _q(names[i])
            + " is not the name of the "
            + fields[i]
            + " step: "
            + fields[i]
            + " itself, or 1 to 64 of a-z, 0-9 and `_` and none of "
            + STEP_WORDS,
            fields[i] + " " + _q(names[i]),
        )
    assert_equal(
        String(ManifestError.maintenance_step("drain", "cleanup")),
        'hook.drain "cleanup" is not the name of the drain step: drain itself, or 1 to 64 of a-z, 0-9 and `_` and none of prepare, cutover, verify, rollback, cleanup, uninstall, drain, resume',
    )


# Proves two of boot, drain and resume naming one step are refused, naming the two fields
# in the order boot, drain, resume and the shared name.
# Catches two of `boot`, `drain` and `resume` naming one step passing, which would run it
# for both.
def test_no_step_is_named_by_two_of_boot_drain_and_resume() raises:
    var first = hook()
    first.boot = _some("quiesce")
    first.drain = _some("quiesce")
    first.resume = _some("resume")
    var second = hook()
    second.boot = _some("unquiesce")
    second.drain = _some("drain")
    second.resume = _some("unquiesce")
    var third = hook()
    third.boot = _some("restore")
    third.drain = _some("x")
    third.resume = _some("x")
    var hooks = List[Hook]()
    hooks.append(first^)
    hooks.append(second^)
    hooks.append(third^)
    var firsts = List[String]("boot", "boot", "drain")
    var seconds = List[String]("drain", "resume", "resume")
    var names = List[String]("quiesce", "unquiesce", "x")
    for i in range(len(hooks)):
        _assert_refused(
            hooks[i],
            ManifestError.STEP_NAMED_TWICE,
            String("hook.")
            + firsts[i]
            + " and hook."
            + seconds[i]
            + " both name the step "
            + _q(names[i]),
            firsts[i] + " " + seconds[i],
        )
    assert_equal(
        String(ManifestError.step_named_twice("boot", "drain", "quiesce")),
        'hook.boot and hook.drain both name the step "quiesce"',
    )


# Proves drain or resume with an empty command is refused by `check_hook_of` naming the
# field and name, that a boot step with no command is refused first, and that no drain
# and no resume with an empty command passes.
# Catches `drain` or `resume` with no program passing for the installer's rule (the
# built-in steps have neither), the boot step's refusal not coming first, or the field and
# name lost from the message.
def test_drain_and_resume_need_a_command() raises:
    var drain_resume = _no_boot(_pair(_some("drain"), _some("resume")))
    var e1 = _without_refusal(drain_resume)
    assert_equal(e1.kind, ManifestError.MAINTENANCE_WITHOUT_COMMAND)
    assert_equal(
        String(e1),
        'hook.drain "drain" needs a hook.command; the built-in steps have no drain step',
    )
    var resume_only = _no_boot(_pair(_none(), _some("resume")))
    var e2 = _without_refusal(resume_only)
    assert_equal(e2.kind, ManifestError.MAINTENANCE_WITHOUT_COMMAND)
    assert_equal(
        String(e2),
        'hook.resume "resume" needs a hook.command; the built-in steps have no resume step',
    )
    var e3 = _without_refusal(_pair(_some("drain"), _some("resume")))
    assert_equal(e3.kind, ManifestError.BOOT_WITHOUT_COMMAND)
    assert_equal(
        String(e3),
        'hook.boot "restore" needs a hook.command; the built-in steps have no boot step',
    )
    try:
        check_hook_of(False, _without_command(_no_boot(_pair(_none(), _none()))))
    except e:
        raise Error(String("refused: ") + String(e))


# Proves a manifest with both a bad drain name and no step bounds reports the name.
# Catches the step bounds judged before the drain and resume names, so a manifest with
# both a bad name and no bounds reports the bounds.
def test_a_bad_drain_name_is_reported_before_the_step_bounds() raises:
    var bad_name = _pair(_some("cleanup"), _some("resume"))
    bad_name.timeout_secs = Optional[StepBounds]()
    _assert_refused(
        bad_name,
        ManifestError.MAINTENANCE_STEP,
        'hook.drain "cleanup" is not the name of the drain step: drain itself, or 1 to 64 of a-z, 0-9 and `_` and none of prepare, cutover, verify, rollback, cleanup, uninstall, drain, resume',
    )
    var no_bounds = _pair(_some("drain"), _some("resume"))
    no_bounds.timeout_secs = Optional[StepBounds]()
    _assert_refused(no_bounds, ManifestError.NO_STEP_BOUNDS, "hook.timeout_secs is missing")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
