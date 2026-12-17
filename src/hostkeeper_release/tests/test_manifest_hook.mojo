# =============================================================================
# test_manifest_hook.mojo -- the hook's program, boot step and bounds, and the
# installer's bounds: every bound at 0 and at its limit.
# =============================================================================
#
# The port of the first half of crates/hostkeeper-release/tests/manifest/hook.rs
# (the drain and resume tests are in test_manifest_hook_maintenance.mojo). A
# nested grammar error (a path rule) is part of the refusal's text.
# =============================================================================

from std.testing import TestSuite, assert_equal

from hostkeeper_proto.release import Hook, InstallerBounds, Manifest, StepBounds
from hostkeeper_release import (
    ManifestError,
    MAX_INSTALLER_SECS,
    check_hook_of,
    check_manifest,
)
from hostkeeper_testkit import LINUX, bounds, hook, manifest, placed_manifest, web

comptime DOT_COMPONENT = "has a `.` or `..` component"
comptime EMPTY_COMPONENT = "has an empty component (a doubled or a trailing slash)"
comptime EMPTY_PATH = "is empty"
comptime BOOT_RULE = ' is not the name of an additive step: 1 to 64 of a-z, 0-9 and `_`, and none of prepare, cutover, verify, rollback, cleanup, uninstall, drain, resume'


def _q(value: String) -> String:
    return String('"') + value + '"'


def _repeat(piece: String, count: Int) -> String:
    var out = String()
    for _ in range(count):
        out += piece
    return out^


def _u64_max() -> UInt64:
    return ~UInt64(0)


def _with_hook(h: Hook) -> Manifest:
    var m = placed_manifest()
    m.hook = Optional[Hook](h.copy())
    return m^


def _refusal(m: Manifest) raises -> ManifestError:
    """The error the rules every manifest keeps refuse `m` with; raises when it is taken."""
    var caught = Optional[ManifestError]()
    try:
        check_manifest(web(), LINUX(), m)
    except e:
        caught = Optional[ManifestError](e)
    if not caught:
        raise Error("the manifest was taken")
    return caught.take()


def _hook_of_refusal(native: Bool, m: Manifest) raises -> ManifestError:
    """The error `check_hook_of` refuses `m` with; raises when it is taken."""
    var caught = Optional[ManifestError]()
    try:
        check_hook_of(native, m)
    except e:
        caught = Optional[ManifestError](e)
    if not caught:
        raise Error("the hook was taken")
    return caught.take()


def _assert_refused(h: Hook, kind: Int, said: String, label: String = "") raises:
    var e = _refusal(_with_hook(h))
    assert_equal(e.kind, kind, msg=label)
    assert_equal(String(e), said, msg=label)


def _assert_passes(h: Hook, label: String = "") raises:
    try:
        check_manifest(web(), LINUX(), _with_hook(h))
    except e:
        raise Error(String("refused: ") + String(e) + " " + label)


def _assert_hook_of_passes(h: Hook, label: String = "") raises:
    try:
        check_hook_of(False, _with_hook(h))
    except e:
        raise Error(String("check_hook_of refused: ") + String(e) + " " + label)


def _step_bounds(
    prepare: UInt64,
    cutover: UInt64,
    verify: UInt64,
    rollback: UInt64,
    cleanup: UInt64,
    uninstall: Optional[UInt64],
) -> Hook:
    """The fixture hook with these step bounds."""
    var h = hook()
    h.timeout_secs = Optional[StepBounds](
        StepBounds(prepare, cutover, verify, rollback, cleanup, uninstall)
    )
    return h^


def _with_step(step: String, value: UInt64) -> Hook:
    """The fixture hook with the bound `step` set to `value`."""
    var h = hook()
    var b = h.timeout_secs.value().copy()
    if step == "prepare":
        b.prepare = value
    elif step == "cutover":
        b.cutover = value
    elif step == "verify":
        b.verify = value
    elif step == "rollback":
        b.rollback = value
    elif step == "cleanup":
        b.cleanup = value
    else:
        b.uninstall = Optional[UInt64](value)
    h.timeout_secs = Optional[StepBounds](b^)
    return h^


def _program(program: String) -> Hook:
    var h = hook()
    h.command = List[String](program, "update-hook")
    return h^


# Proves a hook program of an entry that is not native must be a relative path of plain
# names (dot segments, absolute paths, doubled slashes, an empty name and a space are
# refused with the path rule in the text), that only the program is a path and not its
# arguments, and that the rules every manifest keep do not apply it.
# Catches a hook program that leaves the tree, names an absolute path or a dot segment,
# passing for an entry that is not native; a plain relative program refused; or the rule
# applied by the rules every manifest keeps, which do not know the installer.
def test_a_hook_program_is_a_relative_path_of_plain_names() raises:
    var bads = List[String](
        "..", "bin/../../etc/shadow", ".", "./bin/web", "/bin/sh", "bin//web", "", "bin/web hook"
    )
    var whys = List[String](
        DOT_COMPONENT,
        DOT_COMPONENT,
        DOT_COMPONENT,
        DOT_COMPONENT,
        EMPTY_COMPONENT,
        EMPTY_COMPONENT,
        EMPTY_PATH,
        "holds ' ', which is outside the characters a path may use",
    )
    for i in range(len(bads)):
        var e = _hook_of_refusal(False, _with_hook(_program(bads[i])))
        assert_equal(e.kind, ManifestError.HOOK_PROGRAM, msg=bads[i])
        assert_equal(
            String(e),
            String("hook.command names the program ")
            + _q(bads[i])
            + ", which "
            + whys[i]
            + "; it is a path relative to the tree",
            msg=bads[i],
        )
    var dots = _hook_of_refusal(False, _with_hook(_program("..")))
    assert_equal(
        String(dots),
        'hook.command names the program "..", which has a `.` or `..` component; it is a path relative to the tree',
    )
    _assert_hook_of_passes(_program("usr/bin/web"))
    _assert_passes(_program("/bin/sh"))
    # The arguments are the hook's own; only the program is a path.
    var args = hook()
    args.command = List[String]("bin/web", "../anything", "/x")
    _assert_hook_of_passes(args)


# Proves an empty command (the built-in steps) passes with or without a boot step, a boot
# step must be named as an additive step (1 to 64 of a-z, 0-9, `_`, none of the contract's
# words), and the names at the edges of the grammar pass.
# Catches an empty command refused, or a boot step passing whose name is not an additive
# step's. Whether a boot step needs a command is the installer's rule: the rules every
# manifest keeps take one without.
def test_an_empty_command_passes_and_a_boot_step_is_named_as_an_additive_step() raises:
    var builtin = hook()
    builtin.command = List[String]()
    builtin.boot = Optional[String]()
    _assert_passes(builtin)
    var with_boot = builtin.copy()
    with_boot.boot = Optional[String]("restore")
    _assert_passes(with_boot)
    var bads = List[String](
        "prepare", "uninstall", "Restore", "re-store", "", _repeat("a", 65)
    )
    for i in range(len(bads)):
        var h = hook()
        h.boot = Optional[String](bads[i])
        _assert_refused(
            h,
            ManifestError.BOOT,
            String("hook.boot ") + _q(bads[i]) + BOOT_RULE,
            bads[i],
        )
    var goods = List[String]("restore", "warm_cache_2", _repeat("a", 64))
    for i in range(len(goods)):
        var h = hook()
        h.boot = Optional[String](goods[i])
        _assert_passes(h, goods[i])


# Proves every step bound but prepare is refused at 0 (naming the step), prepare at 0 and
# an absent uninstall pass, every bound at 1 passes with a deadline of 2, and absent
# bounds are refused.
# Catches a step bound of 0 passing for any step but `prepare`, `prepare` 0 refused, or an
# absent `uninstall` refused.
def test_every_step_bound_but_prepare_is_above_0() raises:
    _assert_passes(_with_step("prepare", 0))
    var no_uninstall = hook()
    var b = no_uninstall.timeout_secs.value().copy()
    b.uninstall = Optional[UInt64]()
    no_uninstall.timeout_secs = Optional[StepBounds](b^)
    _assert_passes(no_uninstall)
    var steps = List[String]("cutover", "verify", "rollback", "cleanup", "uninstall")
    for i in range(len(steps)):
        _assert_refused(
            _with_step(steps[i], 0),
            ManifestError.ZERO_BOUND,
            String("hook.timeout_secs.") + steps[i] + " is 0; only prepare may be unbounded",
            steps[i],
        )
    assert_equal(
        String(ManifestError.zero_bound("cutover")),
        "hook.timeout_secs.cutover is 0; only prepare may be unbounded",
    )
    # Each at 1, the least it may be, with the deadline still verify plus rollback.
    var least = _step_bounds(1, 1, 1, 1, 1, Optional[UInt64](1))
    least.verify_deadline_secs = 2
    _assert_passes(least)
    var missing = hook()
    missing.timeout_secs = Optional[StepBounds]()
    _assert_refused(missing, ManifestError.NO_STEP_BOUNDS, "hook.timeout_secs is missing")
    assert_equal(String(ManifestError.no_step_bounds()), "hook.timeout_secs is missing")


# Proves the verify deadline must be at least verify plus rollback: the fixture's exact
# sum passes, one second short is refused with all three numbers, a sum that overflows
# is refused, and the largest sum that does not overflow passes.
# Catches a verify deadline shorter than verify and rollback passing, the exact sum
# refused, or a sum that overflows passing.
def test_the_verify_deadline_is_at_least_verify_and_rollback_together() raises:
    # The fixture's deadline is exactly verify (20) plus rollback (30).
    _assert_passes(hook())
    var short = hook()
    short.verify_deadline_secs = 49
    _assert_refused(
        short,
        ManifestError.DEADLINE_TOO_SHORT,
        "hook.verify_deadline_secs 49 is less than the verify (20) and rollback (30) bounds together",
    )
    var overflow = _step_bounds(0, 10, _u64_max(), 1, 40, Optional[UInt64](5))
    overflow.verify_deadline_secs = _u64_max()
    _assert_refused(
        overflow,
        ManifestError.DEADLINE_TOO_SHORT,
        "hook.verify_deadline_secs 18446744073709551615 is less than the verify (18446744073709551615) and rollback (1) bounds together",
    )
    var largest = _step_bounds(0, 10, _u64_max() - 1, 1, 40, Optional[UInt64](5))
    largest.verify_deadline_secs = _u64_max()
    _assert_passes(largest)


# Proves a promotion ceiling of 0 is refused, and an absent one or one second passes.
# Catches a promotion ceiling of 0 passing, or an absent one refused.
def test_a_promotion_ceiling_is_absent_or_above_0() raises:
    var zero = hook()
    zero.promotion_ceiling_secs = Optional[UInt64](0)
    _assert_refused(
        zero,
        ManifestError.ZERO_PROMOTION_CEILING,
        "hook.promotion_ceiling_secs is 0; leave it out for no ceiling",
    )
    assert_equal(
        String(ManifestError.zero_promotion_ceiling()),
        "hook.promotion_ceiling_secs is 0; leave it out for no ceiling",
    )
    var none = hook()
    none.promotion_ceiling_secs = Optional[UInt64]()
    none.cleanup_retries = Optional[UInt32]()
    _assert_passes(none)
    var one = hook()
    one.promotion_ceiling_secs = Optional[UInt64](1)
    one.cleanup_retries = Optional[UInt32]()
    _assert_passes(one)


# Proves a rollback window of 0 is refused, and an absent one or one second passes.
# Catches a rollback window of 0 passing, which would give a deferred `rollback` up at
# once, or an absent or 1 s one refused.
def test_a_rollback_window_is_absent_or_above_0() raises:
    var zero = hook()
    zero.rollback_defer_secs = Optional[UInt64](0)
    _assert_refused(
        zero,
        ManifestError.ZERO_ROLLBACK_DEFER,
        "hook.rollback_defer_secs is 0; leave it out for the rollback bound",
    )
    assert_equal(
        String(ManifestError.zero_rollback_defer()),
        "hook.rollback_defer_secs is 0; leave it out for the rollback bound",
    )
    var none = hook()
    none.rollback_defer_secs = Optional[UInt64]()
    _assert_passes(none)
    var one = hook()
    one.rollback_defer_secs = Optional[UInt64](1)
    _assert_passes(one)


def _with_bound(field: String, secs: UInt64) -> Manifest:
    """The apt fixture with the installer bound `field` set to `secs`."""
    var b = bounds()
    if field == "stage_secs":
        b.stage_secs = secs
    elif field == "activate_secs":
        b.activate_secs = secs
    else:
        b.remove_secs = secs
    var m = manifest("apt")
    m.installer_bounds = Optional[InstallerBounds](b^)
    return m^


# Proves each of the three installer bounds takes 1 and 3600 and refuses 0 and 3601,
# naming the field and the value.
# Catches an installer bound of 0 or over 3600 passing, or 1 or 3600 refused, for any of
# the three.
def test_each_installer_bound_is_1_to_3600() raises:
    var fields = List[String]("stage_secs", "activate_secs", "remove_secs")
    var values = List[UInt64](0, 1, MAX_INSTALLER_SECS, MAX_INSTALLER_SECS + 1)
    var accepted = List[Bool](False, True, True, False)
    for f in range(len(fields)):
        for v in range(len(values)):
            var label = fields[f] + " " + String(values[v])
            var m = _with_bound(fields[f], values[v])
            if accepted[v]:
                try:
                    check_manifest(web(), LINUX(), m)
                except e:
                    raise Error(String("refused: ") + String(e) + " " + label)
            else:
                var e = _refusal(m)
                assert_equal(e.kind, ManifestError.INSTALLER_BOUND, msg=label)
                assert_equal(
                    String(e),
                    String("installer_bounds.")
                    + fields[f]
                    + " is "
                    + String(values[v])
                    + ", not 1 to 3600",
                    msg=label,
                )
    assert_equal(
        String(ManifestError.installer_bound("stage_secs", 3601)),
        "installer_bounds.stage_secs is 3601, not 1 to 3600",
    )


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
