# =============================================================================
# test_boot_rebuild_order.mojo -- the order the start pass rebuilds from a step record, its params file and its sealed release.
# =============================================================================
#
# The port of the rebuild of an update in crates/hostkeeper-daemon/src/boot.rs (lines 287-466), which the Rust tests run only through
# the start pass (crates/hostkeeper-daemon/tests/boot.rs: a_release_changed_under_an_unfinished_update_halts_it and
# an_update_that_cannot_be_rebuilt_is_held). Here the rebuild is called on the record of a lost update, so that each way the
# record, the params file or the releases can be wrong is asserted by its exact text and kind.
#
# Deviations from the Rust: the Rust `Params::read` is `_read_params` of boot_rebuild (komira's `Params` has no reader); the tests
# of its checks have no Rust counterpart and assert the texts `Params::parse` gives.
# Not ported: the start pass itself (test_boot_a.mojo and test_boot_b.mojo).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_hook import (
    AFTER_FORCE_KEY,
    ARTIFACT_DIGEST_KEY,
    DRAIN_DEADLINE_KEY,
    PREVIOUS_RELEASE_KEY,
    PREVIOUS_VERSION_KEY,
    PROMOTION_CEILING_KEY,
    RUN_ID_KEY,
    SERVICE_KEY,
    STAGED_RELEASE_KEY,
    TARGET_VERSION_KEY,
    Params,
    Scalar,
    Step,
)
from hostkeeper_proto.release import Target
from hostkeeper_steps._sys import join, unlink
from hostkeeper_steps.artifact import Staged
from hostkeeper_steps.record import Record

from hostkeeper_daemon.boot_rebuild import NotRebuilt, Rebuilt, _read_params, rebuild
from hostkeeper_daemon.target import MANIFEST_HOOK_FILE, TARGET_FILE, read as read_target, write as write_target
from hostkeeper_daemon.testing_assert import name
from hostkeeper_daemon.testing_boot import lost_in, put
from hostkeeper_daemon.testing_host import StdHost, TestDaemon


def _lost(rig_name: String) raises -> StdHost:
    """A host whose `web` update to 2.0.0 was lost in `prepare`: its record is `running`, its params file is there."""
    var rig = StdHost.new(rig_name)
    lost_in(rig, Step.PREPARE)
    return rig^


def _hook_takes_an_argument(rig: StdHost) raises:
    """The sealed entry of `web` 2.0.0 names the hook command `[program, "update-hook"]` (the entry the fixture stages names the
    program alone); the record is sealed again afterwards by `_reseal`."""
    var dir = rig.version_dir("web", "2.0.0")
    var found: Optional[Target]
    try:
        found = read_target(dir)
    except why:
        raise Error(why)
    var entry = found.take()
    var manifest = entry.manifest.take()
    var hook = manifest.hook.take()
    hook.command.append("update-hook")
    manifest.hook = Optional(hook^)
    entry.manifest = Optional(manifest^)
    try:
        unlink(join(dir, TARGET_FILE))
        unlink(join(dir, MANIFEST_HOOK_FILE))
    except why:
        raise Error(why)
    try:
        write_target(dir, entry)
    except why:
        raise Error(why)


def _reseal(rig: StdHost, mut rec: Record) raises:
    """The step record of `web` 2.0.0 verified the version directory as it is now (the entry file is in the tree the seal covers,
    as the Rust fixture seals the directory with the entry in it)."""
    try:
        rec.artifact_digest = Staged.seal(rig.version_dir("web", "2.0.0")).digest()
    except why:
        raise Error(why)


def _attempt(daemon: TestDaemon, rec: Record) -> Optional[NotRebuilt]:
    """Why `rec` is not rebuilt, none when it is."""
    try:
        _ = rebuild(daemon.ctx, name("web"), rec)
    except bad:
        return Optional[NotRebuilt](bad.copy())
    return Optional[NotRebuilt]()


def _rebuilt(daemon: TestDaemon, rec: Record) raises -> Rebuilt:
    """The rebuild of `rec`; the test stops when it is refused."""
    try:
        return rebuild(daemon.ctx, name("web"), rec)
    except bad:
        raise Error("not rebuilt: " + String(bad))


def _refused(daemon: TestDaemon, rec: Record) raises -> NotRebuilt:
    """The refusal of `rec`; the test stops when it is rebuilt."""
    var why = _attempt(daemon, rec)
    if not why:
        raise Error("rebuilt, want a refusal")
    return why.value().copy()


def _reserved() -> List[String]:
    """Every reserved key of the params file."""
    return [
        String(AFTER_FORCE_KEY),
        String(ARTIFACT_DIGEST_KEY),
        String(DRAIN_DEADLINE_KEY),
        String(PREVIOUS_RELEASE_KEY),
        String(PREVIOUS_VERSION_KEY),
        String(PROMOTION_CEILING_KEY),
        String(RUN_ID_KEY),
        String(SERVICE_KEY),
        String(STAGED_RELEASE_KEY),
        String(TARGET_VERSION_KEY),
    ]


def _params_of(path: String) raises -> Params:
    """The params file at `path`, read back."""
    try:
        return _read_params(path)
    except why:
        raise Error(why)


def _drop(path: String, dropped: List[String]) raises:
    """The params file at `path` rewritten without the keys `dropped`."""
    var before = _params_of(path)
    var after = Params()
    var keys = _reserved()
    for i in range(len(keys)):
        var skip = False
        for j in range(len(dropped)):
            if dropped[j] == keys[i]:
                skip = True
        var value = before.get(keys[i])
        if value and not skip:
            after.insert(keys[i], value.value())
    put(path, after.to_toml())


def _add(path: String, key: String, value: Scalar) raises:
    """The params file at `path` rewritten with `key` set to `value`."""
    var params = _params_of(path)
    params.insert(key, value)
    put(path, params.to_toml())


def _says(rig: StdHost, rec: Record, params: String, text: String) raises:
    """With the params file holding `params`, the update is held as unresumable with exactly `text`."""
    put(rec.params, params)
    var daemon = rig.daemon()
    var why = _refused(daemon, rec)
    assert_equal(why.kind, NotRebuilt.UNRESUMABLE)
    assert_equal(why.text, text)


# Proves an update the record holds is rebuilt whole: the order names the service and the target, the hook program is the first
# word of the manifest's command and its arguments are the rest. Catches a rebuild that drops the arguments of the hook command.
def test_a_lost_update_is_rebuilt_with_its_hook_command() raises:
    var rig = _lost("rebuild-whole")
    _hook_takes_an_argument(rig)
    var rec = rig.record("web")
    _reseal(rig, rec)
    var daemon = rig.daemon()
    var rebuilt = _rebuilt(daemon, rec)
    assert_equal(rebuilt.order.service, "web")
    assert_equal(rebuilt.order.target_version, "2.0.0")
    assert_equal(rebuilt.order.hook_binary, "tree/usr/lib/web/hostkeeper-hook")
    assert_equal(len(rebuilt.order.hook_args), 1)
    assert_equal(rebuilt.order.hook_args[0], "update-hook")
    assert_true(Bool(rebuilt.order.previous))
    assert_true(Bool(rebuilt.order.previous_version))
    _ = rig.state  # the host's directory goes with its last use: keep it until here


# Proves a params file with boolean and float values is read: the keys are scalars of every kind, and the update is rebuilt as it
# is without them. Catches a reader of the params file that refuses a boolean or a float.
def test_a_params_file_with_boolean_and_float_scalars_is_read() raises:
    var rig = _lost("rebuild-scalars")
    var rec = rig.record("web")
    _add(rec.params, "extra_flag", Scalar.boolean(True))
    _add(rec.params, "extra_ratio", Scalar.float(1.5))
    _add(rec.params, "extra_count", Scalar.integer(7))
    var daemon = rig.daemon()
    var rebuilt = _rebuilt(daemon, rec)
    assert_equal(rebuilt.order.target_version, "2.0.0")
    _ = rig.state


# Proves a record whose target is no version cannot be rebuilt and is held, with the text of the version parser. Catches a rebuild
# that goes on with a target that is not a version.
def test_a_record_whose_target_is_no_version_is_held() raises:
    var rig = _lost("rebuild-bad-target")
    var rec = rig.record("web")
    rec.target_version = "two"
    var daemon = rig.daemon()
    var why = _refused(daemon, rec)
    assert_equal(why.kind, NotRebuilt.UNRESUMABLE)
    assert_true(why.text.byte_length() > 0, "the parser's text is kept")
    _ = rig.state


# Proves a record whose package digest is not 64 lower-case hex digits cannot be rebuilt and is held. Catches a rebuild that locks
# the service for a package it cannot name.
def test_a_record_with_a_bad_package_digest_is_held() raises:
    var rig = _lost("rebuild-bad-digest")
    var rec = rig.record("web")
    rec.tarball_digest = "ABC"
    var daemon = rig.daemon()
    var why = _refused(daemon, rec)
    assert_equal(why.kind, NotRebuilt.UNRESUMABLE)
    assert_equal(why.text, "the step record's package digest is not 64 lower-case hex digits")
    _ = rig.state


# Proves a replaced release that cannot be sealed any more holds the update: the params file names a previous release directory
# that is not there. Catches a rebuild that runs an update without the release it would roll back to.
def test_a_previous_release_that_cannot_be_read_holds_the_update() raises:
    var rig = _lost("rebuild-no-previous")
    var rec = rig.record("web")
    _add(rec.params, String(PREVIOUS_RELEASE_KEY), Scalar.text(rig.state + "/absent-release"))
    var daemon = rig.daemon()
    var why = _refused(daemon, rec)
    assert_equal(why.kind, NotRebuilt.UNRESUMABLE)
    assert_true(why.text.byte_length() > 0, "the seal's text is kept")
    _ = rig.state


# Proves a record that verified a replaced release, with a params file that names none, is a release changed: the update halts
# instead of running without its previous release. Catches a presence mismatch of the previous digest read as equal.
def test_a_params_file_without_the_previous_release_is_a_changed_release() raises:
    var rig = _lost("rebuild-previous-dropped")
    var rec = rig.record("web")
    assert_true(Bool(rec.previous_digest))
    var dropped: List[String] = [String(PREVIOUS_RELEASE_KEY), String(PREVIOUS_VERSION_KEY)]
    _drop(rec.params, dropped)
    var daemon = rig.daemon()
    var why = _refused(daemon, rec)
    assert_equal(why.kind, NotRebuilt.CHANGED)
    assert_equal(why.text, "the release of web 2.0.0 on the host is not the one its step record verified")
    _ = rig.state


# Proves a params file that is not there, or is not a TOML table, holds the update with the reader's text. Catches a rebuild that
# runs on a params file it cannot read.
def test_a_params_file_that_cannot_be_read_holds_the_update() raises:
    var rig = _lost("rebuild-params-unreadable")
    var rec = rig.record("web")
    put(rec.params, "= = =\n")
    var daemon = rig.daemon()
    var syntax = _refused(daemon, rec)
    assert_equal(syntax.kind, NotRebuilt.UNRESUMABLE)
    assert_true(syntax.text.startswith("the params file is not a TOML table: "), syntax.text)

    rec.params = rig.state + "/absent-params.toml"
    var absent = _refused(daemon, rec)
    assert_equal(absent.kind, NotRebuilt.UNRESUMABLE)
    assert_true(absent.text.startswith("cannot read the params file: "), absent.text)
    _ = rig.state


# Proves a value that is not a scalar is refused, and that the first fault in byte order is the one named when there are two:
# `aa` is named though `zz` comes first in the file. Catches a reader that names a later key, or takes an array for a scalar.
def test_a_key_that_is_not_a_scalar_is_named_first_in_byte_order() raises:
    var rig = _lost("rebuild-not-scalar")
    var rec = rig.record("web")
    _says(
        rig,
        rec,
        'zz = [1]\naa = [2]\n',
        'params key "aa" is not a scalar (a dotted key must be quoted)',
    )
    _says(
        rig,
        rec,
        'updater.run_id = "x"\n',
        'params key "updater" is not a scalar (a dotted key must be quoted)',
    )
    _ = rig.state


# Proves the reserved numbers and flag are checked as the Rust reader checks them: the ceiling and the drain deadline are whole
# numbers that are not negative, the after-force flag is a boolean, and a reserved text key is text. Catches a reader that takes a
# negative ceiling, a text deadline, a non-boolean flag or a number for a name.
def test_the_reserved_keys_have_their_types() raises:
    var rig = _lost("rebuild-reserved-types")
    var rec = rig.record("web")
    _says(
        rig,
        rec,
        '"updater.promotion_ceiling_secs" = -1\n',
        "updater.promotion_ceiling_secs must be a whole number of seconds, not negative",
    )
    _says(
        rig,
        rec,
        '"updater.drain_deadline_unix" = -5\n',
        "updater.drain_deadline_unix must be a whole number of seconds since the Unix epoch, not negative",
    )
    _says(rig, rec, '"updater.after_force" = "yes"\n', "updater.after_force must be a boolean")
    _says(rig, rec, '"updater.run_id" = 5\n', 'reserved key "updater.run_id" must be text')
    _ = rig.state


# Proves the checks of the updater's own params table run on the file read back: a previous release with no previous version is
# refused with the text of that check. Catches a reader that skips them.
def test_a_params_file_the_updater_would_not_write_is_held() raises:
    var rig = _lost("rebuild-params-invalid")
    var rec = rig.record("web")
    _says(
        rig,
        rec,
        '"updater.previous_release" = "/x"\n',
        "updater.previous_release and updater.previous_version go together: a first install has neither, an update both",
    )
    _ = rig.state


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
