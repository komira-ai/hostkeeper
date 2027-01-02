# =============================================================================
# test_selfupdate.mojo -- the updater's own update: stage beside, switch, restart.
# =============================================================================
#
# The port of crates/hostkeeper-steps/tests/selfupdate.rs: the binary directory's staging
# and links, and the follow-on that hands over (the settlement is test_selfupdate_settle.mojo; a version that is a runnable
# directory is test_runnable_layout.mojo, test_runnable_follow.mojo and test_runnable_versions.mojo).
#
# Where the Rust test looks for a system binary to name a path outside the release
# (`system_binary("true")`), this port names `/usr/bin/true` without looking for it: the
# check refuses any absolute path before it looks at the disk.
#
# A test that stages a release (`Staged.check`) passes only where the scratch directory and every
# directory above it are closed to group and others and owned by this user or root (the check
# refuses any other place, as it should); where that is not so the test says why and stops
# (`_place_is_open`).
#
# New in the Mojo port: the texts of `SelfUpdateError`, `FollowOn` and `Settled`.
#
# No fixture file is read.
# =============================================================================

from libc.path_calls import FileKind
from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_hook import Class, Phase, Step, Verdict

from hostkeeper_steps._sys import (
    IoError,
    chmod,
    geteuid,
    join,
    lstat,
    mkdir,
    mkdir_p,
    read_text,
    real_path,
    remove_tree,
    symlink,
    unlink,
)
from hostkeeper_steps.artifact import ArtifactError, Staged
from hostkeeper_steps.bad import BadVersionsError
from hostkeeper_steps.fakes import scratch
from hostkeeper_steps.layout import Layout, SelfUpdateError, Settled
from hostkeeper_steps.record import (
    SCHEMA,
    Finished,
    HookSel,
    Loaded,
    Progress,
    Record,
    State,
)
from hostkeeper_steps.record_store import RecordError, RecordStore
from hostkeeper_steps.selfupdate import FollowOn, follow_on, settle

comptime UPDATER = "bin/updater"
"""The updater binary of a release, in its own staged tree."""


def _dir(name: String) raises -> String:
    """A new empty directory of the test, at its real path and at 0755."""
    var dir = real_path(scratch(test_tmpdir(), "su_" + name))
    chmod(dir, 0o755)
    return dir^


def _put(path: String, text: String) raises:
    """Writes the file `path` with `text`."""
    with open(path, "w") as f:
        f.write(text)


def _binary(dir: String, name: String, text: String) raises -> String:
    """A file `name` of `dir` holding `text`; its path."""
    var path = join(dir, name)
    _put(path, text)
    return path^


def _release(dir: String, name: String, text: String) raises -> Staged:
    """A release tree under `dir` whose updater binary holds `text`, sealed."""
    var tree = join(dir, "release-" + name)
    mkdir_p(join(tree, "bin"))
    chmod(tree, 0o755)
    chmod(join(tree, "bin"), 0o755)
    _put(join(tree, UPDATER), text)
    chmod(join(tree, UPDATER), 0o644)
    return Staged.seal(tree)


def _place_is_open(dir: String) raises -> Bool:
    """Whether `dir`, or a directory above it, is not a directory closed to group and others and owned by this user or
    root: the tests that pass `check` cannot pass there. Says why, as a skip does."""
    var me = geteuid()
    var parts = List[String]()
    for piece in dir.split("/"):
        var part = String(piece)
        if part.byte_length() > 0:
            parts.append(part^)
    var at = String("/")
    var i = 0
    while True:
        var found = lstat(at)
        var closed = False
        if found:
            var st = found.value()
            closed = st.kind == FileKind.DIRECTORY and (st.mode & 0o022) == 0 and (st.uid == me or st.uid == 0)
        if not closed:
            print("skipped: " + at + " is not a directory closed to group and others and owned by this user or root")
            return True
        if i == len(parts):
            return False
        at = join(at, parts[i])
        i += 1


def _rep(text: String, n: Int) -> String:
    """`text` `n` times."""
    var out = String()
    for _ in range(n):
        out += text
    return out^


def _ok() -> Finished:
    return Finished(Verdict.succeeded(False), None)


def _done(var verdict: Verdict) -> Finished:
    return Finished(verdict^, None)


def _steps_ran(version: String) -> Record:
    """The step record of the updater's own update to `version` whose steps ran, as the runner leaves it when it holds the
    success back: `done` at `cleanup`, unfinished."""
    var progress = Progress()
    progress.committed = True
    var rec = Record(
        SCHEMA,
        "hostkeeper",
        version,
        _rep("ab", 32),
        _rep("cd", 32),
        Optional[String](_rep("ef", 32)),
        1,
        "/state/hostkeeper/params.toml",
        Step.CLEANUP,
        1,
        State.done(Optional[Int32](Int32(0)), None),
        HookSel.NEW,
        progress^,
    )
    rec.order_try = Optional[UInt64](UInt64(1))
    return rec^


def _updating(dir: String, version: String) raises -> RecordStore:
    """The step record store of `<dir>/state`, holding the updater's own update to `version` whose steps ran."""
    var state = join(dir, "state")
    mkdir_p(state)
    var store = RecordStore(state)
    store.save(_steps_ran(version))
    return store^


def _links(layout: Layout) raises -> String:
    """`current` and `previous` as one text: `<current>,<previous>`, `-` for none."""
    var current = layout.current()
    var previous = layout.previous()
    var out = String("-")
    if current:
        out = current.value()
    out += ","
    if previous:
        out += previous.value()
    else:
        out += "-"
    return out^


def _next(layout: Layout) raises -> String:
    """`next`, `-` for none."""
    var next = layout.next()
    if next:
        return next.value()
    return "-"


def _version_text(layout: Layout, version: String) raises -> String:
    """The text of the file of a version."""
    return read_text(join(join(layout.dir(), "versions"), version))


def _record(store: RecordStore) raises -> Record:
    """The record the store holds, which is a current one."""
    var loaded = store.load()
    assert_equal(loaded.kind, Loaded.CURRENT)
    return loaded.record.take()


def _gone(path: String) raises -> Bool:
    """Whether nothing is at `path`."""
    return not Bool(lstat(path))


def _stage_err(layout: Layout, version: String, binary: String) -> Optional[IoError]:
    """The error `stage` fails with; none when it stages."""
    try:
        layout.stage(version, binary)
    except e:
        return Optional[IoError](e.copy())
    return None


def _set_next_err(layout: Layout, version: String) -> Optional[IoError]:
    """The error `set_next` fails with; none when it links."""
    try:
        layout.set_next(version)
    except e:
        return Optional[IoError](e.copy())
    return None


def _switch_err(layout: Layout, version: String) -> Optional[IoError]:
    """The error `switch` fails with; none when it switches."""
    try:
        layout.switch(version)
    except e:
        return Optional[IoError](e.copy())
    return None


def _expect(err: Optional[IoError], kind: Int, what: String) raises:
    """`err` is an error of `kind`."""
    assert_true(Bool(err), what)
    assert_equal(err.value().kind, kind, what)


def _follow_err(
    finished: Finished,
    store: RecordStore,
    layout: Layout,
    running: String,
    version: String,
    release: Staged,
    binary: String,
) -> Optional[SelfUpdateError]:
    """The error `follow_on` fails with; none when it does not."""
    try:
        _ = follow_on(finished, store, layout, running, version, release, binary, Optional[String]())
    except e:
        return Optional[SelfUpdateError](e.copy())
    return None


def _follow(
    finished: Finished, store: RecordStore, layout: Layout, running: String, version: String, release: Staged
) raises -> FollowOn:
    """`follow_on` of the updater binary of the release, with no order id."""
    return follow_on(finished, store, layout, running, version, release, String(UPDATER), Optional[String]())


# Proves staging puts the file in `versions/` with mode 0755 and changes neither `current` nor `previous`, leaves no copy under
# the temporary name, and refuses a version that is not a plain file name and a source that is not there. Catches a staged
# binary that is not whole, not executable, or that moves a link.
def test_staging_adds_a_version_and_moves_no_link() raises:
    var s = _dir("stage")
    var layout = Layout.new(join(s, "bin"))
    var src = _binary(s, "new", "#!new\n")
    layout.stage("1.2.3", src)
    var staged = join(layout.dir(), "versions/1.2.3")
    assert_equal(read_text(staged), "#!new\n")
    assert_equal(lstat(staged).value().mode & 0o777, 0o755)
    assert_equal(_links(layout), "-,-")
    assert_true(_gone(join(layout.dir(), "versions/.1.2.3.stage")))
    var bad = List[String]()
    bad.append("")
    bad.append(".hidden")
    bad.append("a/b")
    bad.append("a b")
    bad.append("../x")
    bad.append("é")
    for i in range(len(bad)):
        _expect(_stage_err(layout, bad[i], src), IoError.INVALID_INPUT, bad[i])
    assert_true(Bool(_stage_err(layout, "1.2.4", join(s, "absent"))))


# Proves `next` points only at a staged executable binary of the binary directory, a repeat changes nothing, and `current` and
# `previous` stay as they were. Catches a `next` that points at what no hand-over can start, or that moves another link.
def test_next_points_only_at_a_staged_binary_of_the_binary_directory() raises:
    var s = _dir("next")
    var layout = Layout.new(join(s, "bin"))
    layout.stage("1.0.0", _binary(s, "a", "a"))
    assert_equal(_next(layout), "-")
    _expect(_set_next_err(layout, "1.1.0"), IoError.NOT_FOUND, "an unstaged version")
    _expect(_set_next_err(layout, "a/b"), IoError.INVALID_INPUT, "a/b")
    assert_equal(_next(layout), "-")
    layout.set_next("1.0.0")
    layout.set_next("1.0.0")
    assert_equal(_next(layout), "1.0.0")
    assert_equal(_links(layout), "-,-")
    layout.remove_next()
    assert_equal(_next(layout), "-")
    layout.remove_next()
    var packages = Layout.package(join(s, "packages"))
    _expect(_set_next_err(packages, "1.0.0"), IoError.INVALID_INPUT, "a package directory")


# Proves `previous` becomes what `current` was, a switch to the version already current changes nothing (so a repeat after a
# crash keeps the real previous one), the links lead to the files, and a version never staged or not a name is refused. Catches
# a switch that loses the way back.
def test_a_switch_remembers_the_previous_binary_and_is_idempotent() raises:
    var s = _dir("switch")
    var layout = Layout.new(join(s, "bin"))
    layout.stage("v1", _binary(s, "a", "a"))
    layout.stage("v2", _binary(s, "b", "b"))
    layout.switch("v1")
    assert_equal(_links(layout), "v1,-")
    layout.switch("v2")
    layout.switch("v2")
    assert_equal(_links(layout), "v2,v1")
    assert_equal(read_text(layout.current_path()), "b")
    assert_equal(read_text(layout.previous_path()), "a")
    assert_true(Bool(_switch_err(layout, "v3")))
    _expect(_switch_err(layout, "../v1"), IoError.INVALID_INPUT, "../v1")


# Proves a temporary link from an earlier attempt is replaced, one that cannot be removed is an error rather than a silent skip,
# and a `current` that is not a link is an error. Catches a link move that trips on what a crash left.
def test_leftovers_of_a_crash_are_replaced_and_odd_files_refused() raises:
    var s = _dir("leftover")
    var layout = Layout.new(join(s, "bin"))
    layout.stage("v1", _binary(s, "a", "a"))
    _put(join(layout.dir(), "current.tmp"), "stale")
    layout.switch("v1")
    assert_equal(_links(layout), "v1,-")

    layout.stage("v2", _binary(s, "b", "b"))
    mkdir(join(layout.dir(), "previous.tmp"))
    assert_true(Bool(_switch_err(layout, "v2")))

    var other = Layout.new(join(s, "odd"))
    mkdir_p(other.dir())
    _put(other.current_path(), "not a link")
    var failed = False
    try:
        _ = other.current()
    except e:
        failed = True
    assert_true(failed)


# Proves a follow-on restarts only after a success of an update to another version: a failed, deferred or halted update, and the
# new binary started, do nothing; the restart stages, points `next`, moves no `current`, and a repeat after a crash gives the same
# state; a binary path the release does not hold is an error. Catches a follow-on that restarts when it should not or not when it
# should.
def test_the_follow_on_restarts_only_after_a_success_that_changes_the_binary() raises:
    var s = _dir("follow")
    if _place_is_open(s):
        return
    var layout = Layout.new(join(s, "bin"))
    layout.stage("v1", _binary(s, "a", "a"))
    layout.switch("v1")
    var v2 = _release(s, "v2", "b")

    var verdicts = List[Verdict]()
    verdicts.append(Verdict.failed(Phase.GATE_RELEASE, Class.RELEASE))
    verdicts.append(Verdict.deferred(None))
    verdicts.append(Verdict.halt())
    for i in range(len(verdicts)):
        assert_true(_follow(_done(verdicts[i].copy()), _updating(s, "v2"), layout, "v1", "v2", v2) == FollowOn.NOT_NEEDED)
        assert_equal(_links(layout), "v1,-")
    assert_true(_follow(_ok(), _updating(s, "v2"), layout, "v2", "v2", v2) == FollowOn.NOT_NEEDED)
    assert_true(_gone(join(layout.dir(), "versions/v2")))

    assert_true(_follow(_ok(), _updating(s, "v2"), layout, "v1", "v2", v2) == FollowOn.RESTART)
    assert_true(_follow(_ok(), _updating(s, "v2"), layout, "v1", "v2", v2) == FollowOn.RESTART)
    assert_equal(_links(layout), "v1,-")
    assert_equal(_next(layout), "v2")
    var pending = _done(Verdict.succeeded(True))
    assert_true(_follow(pending, _updating(s, "v2"), layout, "v2", "v2", v2) == FollowOn.NOT_NEEDED)
    var err = _follow_err(_ok(), _updating(s, "v3"), layout, "v2", "v3", v2, "bin/absent")
    assert_true(Bool(err))
    assert_equal(err.value().kind, SelfUpdateError.ARTIFACT)
    assert_equal(err.value().artifact.kind, ArtifactError.HOOK_MISSING)


# Proves staging the version `current` or `previous` points at is refused with its file left as it was, and a version neither
# names may be staged again. Catches a version the unit runs, or falls back to, being staged over.
def test_the_versions_current_and_previous_point_at_are_not_staged_over() raises:
    var s = _dir("live")
    var layout = Layout.new(join(s, "bin"))
    layout.stage("v1", _binary(s, "a", "a"))
    layout.stage("v2", _binary(s, "b", "b"))
    layout.switch("v1")
    layout.switch("v2")
    var other = _binary(s, "c", "c")
    var lives = List[String]()
    lives.append("v1")
    lives.append("v2")
    for i in range(len(lives)):
        var err = _stage_err(layout, lives[i], other)
        _expect(err, IoError.ALREADY_EXISTS, lives[i])
        assert_true("current" in String(err.value()))
        assert_true(_gone(join(layout.dir(), "versions/." + lives[i] + ".stage")))
    assert_equal(_version_text(layout, "v1"), "a")
    assert_equal(_version_text(layout, "v2"), "b")
    assert_equal(_links(layout), "v2,v1")
    layout.stage("v3", other)
    layout.stage("v3", _binary(s, "d", "d"))
    assert_equal(_version_text(layout, "v3"), "d")


# Proves the binary is taken from the release only through `Staged.check`: a release changed since it was sealed, and a binary
# path that leaves the tree, stage nothing and move no link. Catches a follow-on that stages a file nothing verified.
def test_the_follow_on_stages_only_a_binary_of_the_verified_release() raises:
    var s = _dir("follow_verified")
    if _place_is_open(s):
        return
    var layout = Layout.new(join(s, "bin"))
    layout.stage("v1", _binary(s, "a", "a"))
    layout.switch("v1")

    var changed = _release(s, "v2", "b")
    _put(join(changed.dir(), UPDATER), "swapped")
    var err = _follow_err(_ok(), _updating(s, "v2"), layout, "v1", "v2", changed, UPDATER)
    assert_true(Bool(err))
    assert_equal(err.value().kind, SelfUpdateError.ARTIFACT)
    assert_equal(err.value().artifact.kind, ArtifactError.CHANGED)

    var sound = _release(s, "v3", "c")
    var paths = List[String]()
    paths.append("../release-v2/bin/updater")
    paths.append("/usr/bin/true")
    for i in range(len(paths)):
        var bad = _follow_err(_ok(), _updating(s, "v3"), layout, "v1", "v3", sound, paths[i])
        assert_true(Bool(bad), paths[i])
        assert_equal(bad.value().kind, SelfUpdateError.ARTIFACT, paths[i])
        assert_equal(bad.value().artifact.kind, ArtifactError.BAD_HOOK_PATH, paths[i])
    assert_true(_gone(join(layout.dir(), "versions/v2")))
    assert_true(_gone(join(layout.dir(), "versions/v3")))
    assert_equal(_links(layout), "v1,-")
    assert_equal(_next(layout), "-")


# Proves a follow-on to a version `current` or `previous` already names points `next` at it without staging it again when its
# file holds the verified binary's bytes, and is refused with nothing changed when it does not. Catches a follow-on that copies
# over a version in place, or never gets back to it.
def test_the_follow_on_to_a_version_in_place_stages_nothing() raises:
    var s = _dir("follow_in_place")
    if _place_is_open(s):
        return
    var layout = Layout.new(join(s, "bin"))
    layout.stage("v1", _binary(s, "a", "a"))
    layout.switch("v1")
    var v2 = _release(s, "v2", "b")
    assert_true(_follow(_ok(), _updating(s, "v2"), layout, "v1", "v2", v2) == FollowOn.RESTART)
    # The start of v2 finishes the switch, as its settlement does.
    layout.switch("v2")
    # Back to the binary before, which `previous` names.
    var v1 = _release(s, "v1", "a")
    assert_true(_follow(_ok(), _updating(s, "v1"), layout, "v2", "v1", v1) == FollowOn.RESTART)
    assert_equal(_links(layout), "v2,v1")
    assert_equal(_next(layout), "v1")
    assert_equal(_version_text(layout, "v1"), "a")
    # A release that calls itself v2 with other bytes than the v2 in place.
    var not_v2 = _release(s, "not-v2", "z")
    var err = _follow_err(_ok(), _updating(s, "v2"), layout, "v1", "v2", not_v2, UPDATER)
    assert_true(Bool(err))
    assert_equal(err.value().kind, SelfUpdateError.IO)
    assert_equal(err.value().io.kind, IoError.ALREADY_EXISTS)
    assert_equal(
        String(err.value()),
        "cannot use the binary directory: the version in place holds another binary than the verified release",
    )
    assert_equal(_version_text(layout, "v2"), "b")
    assert_equal(_links(layout), "v2,v1")
    assert_equal(_next(layout), "v1")


# Proves the staging copy is made under a name no version has, so staging `v1` leaves the live `v1.tmp` and both links as they
# were, a copy a crash left is replaced, a file or the directory a runnable directory's staging left. Catches a staging copy written
# over the file of another version, which left the link dangling.
def test_staging_one_version_never_writes_over_another() raises:
    var lives = List[String]()
    lives.append("current")
    lives.append("previous")
    for i in range(len(lives)):
        var live = lives[i]
        var s = _dir("stage_name_" + live)
        var layout = Layout.new(join(s, "bin"))
        layout.stage("v1.tmp", _binary(s, "a", "a"))
        layout.stage("v0", _binary(s, "z", "z"))
        layout.switch("v1.tmp")
        if live == "previous":
            layout.switch("v0")
        var inode = lstat(join(layout.dir(), "versions/v1.tmp")).value().inode
        var links = _links(layout)
        layout.stage("v1", _binary(s, "b", "b"))
        assert_equal(_links(layout), links, live)
        assert_equal(lstat(join(layout.dir(), "versions/v1.tmp")).value().inode, inode, live)
        assert_equal(_version_text(layout, "v1.tmp"), "a", live)
        assert_equal(_version_text(layout, "v1"), "b")
        assert_equal(read_text(join(layout.dir(), live)), "a", live)

    var s = _dir("stage_leftover")
    var layout = Layout.new(join(s, "bin"))
    mkdir_p(join(layout.dir(), "versions"))
    var leftover = join(layout.dir(), "versions/.v2.stage")
    _put(leftover, "half a binary")
    layout.stage("v2", _binary(s, "b", "b"))
    assert_equal(_version_text(layout, "v2"), "b")
    assert_true(_gone(leftover))
    # A directory there is what a staging of a runnable directory left: it goes too.
    mkdir_p(join(layout.dir(), "versions/.v3.stage/lib"))
    layout.stage("v3", _binary(s, "c", "c"))
    assert_equal(_version_text(layout, "v3"), "c")
    assert_true(_gone(join(layout.dir(), "versions/.v3.stage")))


def _clear(path: String) raises:
    """Removes the file, link or directory at `path`."""
    var found = lstat(path)
    if found and found.value().kind == FileKind.DIRECTORY:
        remove_tree(path)
    else:
        unlink(path)


# Proves a version that is a dangling link, a link to a binary, a directory or a file without an execute bit is refused by
# `switch` as `InvalidData` with no link changed, and a missing version is `NotFound` even when `current` already points at it.
# Catches a version that is not a binary being taken for one, and a switch that reports as nothing to do a link the unit cannot
# run.
def test_a_version_that_is_not_an_executable_file_is_refused() raises:
    var s = _dir("switch_odd")
    var layout = Layout.new(join(s, "bin"))
    var a = _binary(s, "a", "a")
    layout.stage("v1", a)
    layout.stage("v2", _binary(s, "b", "b"))
    layout.switch("v1")
    layout.switch("v2")
    var v1 = join(layout.dir(), "versions/v1")
    for what in range(4):
        _clear(v1)
        if what == 0:
            symlink("nowhere", v1)
        elif what == 1:
            symlink(a, v1)
        elif what == 2:
            mkdir(v1)
        else:
            _put(v1, "p")
            chmod(v1, 0o644)
        _expect(_switch_err(layout, "v1"), IoError.INVALID_DATA, String(what))
        assert_equal(_links(layout), "v2,v1", String(what))
    var err = _switch_err(layout, "v1")
    assert_equal(String(err.value()), "versions/v1 is not an executable file")

    # `current` and `previous` both name v3, whose file is gone.
    var t = _dir("switch_same_missing")
    var other = Layout.new(join(t, "bin"))
    other.stage("v3", _binary(t, "c", "c"))
    other.switch("v3")
    symlink("versions/v3", join(other.dir(), "previous"))
    assert_equal(_links(other), "v3,v3")
    unlink(join(other.dir(), "versions/v3"))
    _expect(_switch_err(other, "v3"), IoError.NOT_FOUND, "a missing version")
    assert_equal(_links(other), "v3,v3")


# Proves the follow-on of an order with an id keeps it in the wait (`order_id`), one with none writes the wait without the key,
# byte for byte as before, and a wait written without it loads with no id. Catches the wait for the restart losing the order it
# ran for.
def test_the_wait_for_the_restart_keeps_the_order_id_it_was_given() raises:
    var s = _dir("follow_order_id")
    if _place_is_open(s):
        return
    var layout = Layout.new(join(s, "bin"))
    layout.stage("v1", _binary(s, "a", "a"))
    layout.switch("v1")
    var v2 = _release(s, "v2", "b")
    var store = _updating(s, "v2")
    var followed = follow_on(
        _ok(), store, layout, "v1", "v2", v2, String(UPDATER), Optional[String]("update-0123abcd")
    )
    assert_true(followed == FollowOn.RESTART)
    var awaiting = _record(store).progress.awaiting_restart.value().copy()
    assert_equal(awaiting.version, "v2")
    assert_equal(awaiting.order_id.value(), "update-0123abcd")

    var t = _dir("follow_no_order_id")
    var other = Layout.new(join(t, "bin"))
    other.stage("v1", _binary(t, "a", "a"))
    other.switch("v1")
    var w2 = _release(t, "v2", "b")
    var kept = _updating(t, "v2")
    assert_true(_follow(_ok(), kept, other, "v1", "v2", w2) == FollowOn.RESTART)
    var text = read_text(kept.record_path())
    assert_true('"awaiting_restart"' in text, text)
    assert_false("order_id" in text, text)
    assert_false(Bool(_record(kept).progress.awaiting_restart.value().order_id))


# Proves a confirmed and a fallen-back settlement each keep the wait's order id as the one to report; an acknowledgement of
# another id or another try leaves it, the right one clears it (and writes the record without the key), and a second one writes
# nothing; a wait with no id settles with none to report, and a directory with no record has nothing to acknowledge. Catches a
# settlement that drops the order the update ran for, and an acknowledgement that clears another order's verdict.
def test_a_settlement_keeps_the_order_to_report_until_its_verdict_is_acknowledged() raises:
    var runnings = List[String]()
    runnings.append("v2")
    runnings.append("v1")
    var outcomes = List[Settled]()
    outcomes.append(Settled.CONFIRMED)
    outcomes.append(Settled.FELL_BACK)
    for i in range(len(runnings)):
        var s = _dir("report_" + runnings[i])
        if _place_is_open(s):
            return
        var layout = Layout.new(join(s, "bin"))
        layout.stage("v1", _binary(s, "a", "a"))
        layout.switch("v1")
        var v2 = _release(s, "v2", "b")
        var store = _updating(s, "v2")
        var id = String("update-0123abcd")
        _ = follow_on(_ok(), store, layout, "v1", "v2", v2, String(UPDATER), Optional[String](id))
        assert_true(settle(layout, store, runnings[i]) == outcomes[i])
        assert_equal(_record(store).progress.report_order_id.value(), id, runnings[i])

        assert_false(store.verdict_acknowledged("update-other", 1))
        assert_false(store.verdict_acknowledged(id, 2))
        assert_equal(_record(store).progress.report_order_id.value(), id, runnings[i])
        assert_true(store.verdict_acknowledged(id, 1))
        assert_false(Bool(_record(store).progress.report_order_id), runnings[i])
        assert_false("report_order_id" in read_text(store.record_path()))
        assert_false(store.verdict_acknowledged(id, 1))

    var s = _dir("report_none")
    if _place_is_open(s):
        return
    var layout = Layout.new(join(s, "bin"))
    layout.stage("v1", _binary(s, "a", "a"))
    layout.switch("v1")
    var v2 = _release(s, "v2", "b")
    var store = _updating(s, "v2")
    assert_true(_follow(_ok(), store, layout, "v1", "v2", v2) == FollowOn.RESTART)
    assert_true(settle(layout, store, "v2") == Settled.CONFIRMED)
    assert_false(Bool(_record(store).progress.report_order_id))
    assert_false(store.verdict_acknowledged("update-0123abcd", 1))
    # No record at all: nothing to acknowledge.
    var empty = join(s, "empty")
    mkdir_p(empty)
    assert_false(RecordStore(empty).verdict_acknowledged("x", 1))


# Proves the texts of the errors of an updater's own update: the three that wrap another are the other's text, a binary
# directory that cannot be used says so, and a missing update names its version; equality is by kind and text, and `FollowOn` and
# `Settled` write as Rust's `Debug` does. Catches a Display that drifts from the Rust.
def test_the_texts_of_the_errors_and_the_outcomes() raises:
    var artifact = ArtifactError.changed("a", "b")
    assert_equal(String(SelfUpdateError.from_artifact(artifact)), String(artifact))
    var record = RecordError.corrupt("why")
    assert_equal(String(SelfUpdateError.from_record(record)), "the step record is not readable: why")
    var bad = BadVersionsError.garbage("/x/bad-versions", "no")
    assert_equal(String(SelfUpdateError.from_bad(bad)), "/x/bad-versions is not a list of bad versions: no")
    var io = IoError.own(IoError.OTHER, "stopped")
    assert_equal(String(SelfUpdateError.from_io(io)), "cannot use the binary directory: stopped")
    assert_equal(String(SelfUpdateError.no_update("v2")), "the step record holds no unfinished update to v2")
    assert_true(SelfUpdateError.no_update("v2") == SelfUpdateError.no_update("v2"))
    assert_true(SelfUpdateError.no_update("v2") != SelfUpdateError.no_update("v3"))
    assert_true(SelfUpdateError.no_update("v2") != SelfUpdateError.from_io(io))
    assert_equal(String(FollowOn.RESTART), "Restart")
    assert_equal(String(FollowOn.NOT_NEEDED), "NotNeeded")
    assert_true(FollowOn.RESTART != FollowOn.NOT_NEEDED)
    assert_equal(String(Settled.CONFIRMED), "Confirmed")
    assert_equal(String(Settled.FELL_BACK), "FellBack")
    assert_equal(String(Settled.NOT_PENDING), "NotPending")
    assert_true(Settled.CONFIRMED != Settled.FELL_BACK)


# Proves a link whose target ends in slashes names the last part of the target, as the file name of a path does. Catches a version
# read as nothing from a link made with a trailing slash.
def test_a_link_target_with_trailing_slashes_names_its_last_part() raises:
    var s = _dir("slashes")
    var layout = Layout.new(join(s, "bin"))
    mkdir_p(layout.dir())
    symlink("versions/v1/", layout.current_path())
    symlink("versions/v2//", layout.previous_path())
    assert_equal(_links(layout), "v1,v2")


# Proves a follow-on whose binary directory cannot say which versions are in place (`current` is a file, not a link) is an I/O
# error with nothing staged, no `next` and the record as it was. Catches a follow-on that goes on without knowing what is in place.
def test_the_follow_on_stops_when_the_links_cannot_be_read() raises:
    var s = _dir("follow_links")
    if _place_is_open(s):
        return
    var layout = Layout.new(join(s, "bin"))
    layout.stage("v1", _binary(s, "a", "a"))
    layout.switch("v1")
    unlink(layout.current_path())
    _put(layout.current_path(), "not a link")
    var store = _updating(s, "v2")
    var err = _follow_err(_ok(), store, layout, "v1", "v2", _release(s, "v2", "b"), UPDATER)
    assert_true(Bool(err))
    assert_equal(err.value().kind, SelfUpdateError.IO)
    assert_true(_gone(join(layout.dir(), "versions/v2")))
    assert_true(_gone(layout.next_path()))
    assert_true(_record(store) == _steps_ran("v2"))


# Proves a follow-on to a version a link names whose file is not there is an I/O error (not found), with no `next` made and the
# record as it was. Catches a follow-on that points `next` at a version it could not compare with the verified binary.
def test_the_follow_on_to_a_dangling_version_in_place_fails() raises:
    var s = _dir("follow_dangling")
    if _place_is_open(s):
        return
    var layout = Layout.new(join(s, "bin"))
    layout.stage("v1", _binary(s, "a", "a"))
    layout.switch("v1")
    unlink(layout.current_path())
    symlink("versions/v9", layout.current_path())
    var store = _updating(s, "v9")
    var err = _follow_err(_ok(), store, layout, "v1", "v9", _release(s, "v9", "b"), UPDATER)
    assert_true(Bool(err))
    assert_equal(err.value().kind, SelfUpdateError.IO)
    assert_equal(err.value().io.kind, IoError.NOT_FOUND)
    assert_true(_gone(layout.next_path()))
    assert_true(_record(store) == _steps_ran("v9"))


# Proves a follow-on whose staging fails (`versions` is a file, so nothing can be staged into it) is an I/O error with no `next`
# made and the record as it was. Catches a staging failure that still points `next` or writes the wait. (The Rust crate has no
# such test: here the failure was a directory at the staging copy's name, which a staging now replaces.)
def test_the_follow_on_stops_when_the_staging_fails() raises:
    var s = _dir("follow_stage")
    if _place_is_open(s):
        return
    var layout = Layout.new(join(s, "bin"))
    mkdir_p(layout.dir())
    _put(join(layout.dir(), "versions"), "not a directory")
    var store = _updating(s, "v2")
    var err = _follow_err(_ok(), store, layout, "v1", "v2", _release(s, "v2", "b"), UPDATER)
    assert_true(Bool(err))
    assert_equal(err.value().kind, SelfUpdateError.IO)
    assert_equal(read_text(join(layout.dir(), "versions")), "not a directory")
    assert_true(_gone(layout.next_path()))
    assert_true(_record(store) == _steps_ran("v2"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
