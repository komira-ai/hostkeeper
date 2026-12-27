# =============================================================================
# test_selfupdate_activate.mojo -- the update of hostkeeper itself through its native
# package (docs/design/packages-native.md, section 10.4, step 5): the new binary's
# confirmation leaves the `activate` of its own package pending in the step record, the
# `activate` ends it with its verdict, and the field stays additive.
# =============================================================================
#
# The port of crates/hostkeeper-steps/tests/selfupdate_activate.rs, every test. The record-only
# ones (`settle_activate`, `pend_activate`, the boot pass) need no binary directory. The Rust
# test of the previous release's shape (`PreviousRecord`, a second serde type) is read here by
# what it asserts: the fixture loads unfinished, with no wait for a restart and no verdict to
# report, the field is written back as the fixture has it, and a record without the field is
# written without it and loads as it was.
#
# Files read, staged from //crates/hostkeeper-steps:tests/fixtures/activate-pending under
# golden/activate-pending: record.json.
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_hook import Class, Phase, Step, Verdict

from hostkeeper_steps._sys import chmod, join, mkdir_p, read_file, read_text, real_path
from hostkeeper_steps.bad import BadVersions
from hostkeeper_steps.fakes import scratch
from hostkeeper_steps.layout import Layout, Settled
from hostkeeper_steps.record import (
    REASON_SELF_UPDATE_FALLBACK,
    RECORD_FILE,
    SCHEMA,
    Activated,
    AwaitingRestart,
    HookSel,
    Loaded,
    PendingActivate,
    Progress,
    Record,
    State,
)
from hostkeeper_steps.record_store import CrashGate, RecordStore
from hostkeeper_steps.resume import ResumeAction, resume_action
from hostkeeper_steps.selfupdate import NoBeforeConfirm, settle_activating


def _put(path: String, text: String) raises:
    """Writes the file `path` with `text`."""
    with open(path, "w") as f:
        f.write(text)


def _rep(text: String, n: Int) -> String:
    """`text` `n` times."""
    var out = String()
    for _ in range(n):
        out += text
    return out^


def _steps_ran(version: String) -> Record:
    """The step record of hostkeeper's own update to `version` whose steps ran: `done` at `cleanup`."""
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
    rec.order_try = Optional[UInt64](UInt64(3))
    return rec^


def _waiting(var rec: Record, version: String, next: Bool, promotion: Bool) -> Record:
    """`rec` waiting for the restart into `version`, by a hand-over when `next` is set, for the order `order-7` with the
    promotion `promotion`."""
    var named = Optional[String]()
    var starts = Optional[UInt32]()
    if next:
        named = Optional[String](version.copy())
        starts = Optional[UInt32](UInt32(1))
    rec.progress.awaiting_restart = Optional[AwaitingRestart](
        AwaitingRestart(version.copy(), promotion, Optional[String]("order-7"), named^, starts)
    )
    return rec^


def _pending(version: String, promotion: Bool) -> PendingActivate:
    """The `activate` the record waits for after `version` confirmed."""
    return PendingActivate(version.copy(), promotion, Optional[String]("order-7"))


struct _Host(Movable):
    """A host whose binary directory holds `v1` (`current`) and `v2`, and a state directory."""

    var dir: String
    var layout: Layout
    var state: String

    def __init__(out self, name: String) raises:
        var dir = real_path(scratch(test_tmpdir(), "sa_" + name))
        chmod(dir, 0o755)
        var layout = Layout.new(join(dir, "bin"))
        var versions = List[String]()
        versions.append("v1")
        versions.append("v2")
        for i in range(len(versions)):
            var file = join(dir, "binary-" + versions[i])
            _put(file, versions[i])
            layout.stage(versions[i], file)
        layout.switch("v1")
        var state = join(dir, "state")
        mkdir_p(state)
        self.dir = dir^
        self.layout = layout^
        self.state = state^

    def store(self) -> RecordStore:
        return RecordStore(self.state)

    def counted(self, gate: CrashGate) -> RecordStore:
        """The store, every write counted by `gate`."""
        return RecordStore(self.state).with_crash_gate(gate)

    def record(self) raises -> Record:
        var loaded = self.store().load()
        assert_equal(loaded.kind, Loaded.CURRENT)
        return loaded.record.take()

    def record_bytes(self) raises -> List[UInt8]:
        return read_file(join(self.state, String(RECORD_FILE)))

    def settle(self, store: RecordStore, running: String, activate: Bool) raises -> Settled:
        var nothing = NoBeforeConfirm()
        return settle_activating(self.layout, store, running, nothing, activate)

    def current(self) raises -> String:
        var current = self.layout.current()
        if current:
            return current.value()
        return "-"

    def next(self) raises -> String:
        var next = self.layout.next()
        if next:
            return next.value()
        return "-"


# Proves the new binary of a hand-over and of a wait written the old way (`current` already naming it) confirms itself with its
# package still to be installed: in one write, the wait is replaced by the pending `activate` (version, promotion and order id
# carried over), the record stays `done` at `cleanup` with no verdict and nothing to report yet, the hand-over's switch is
# finished and `next` removed; a second start writes nothing more. Catches a confirmation that ends the record before the
# package is installed, or writes twice.
def test_a_confirmation_with_a_package_to_install_leaves_the_activate_pending_and_no_verdict() raises:
    var nexts = List[Bool]()
    var promotions = List[Bool]()
    nexts.append(True)
    promotions.append(False)
    nexts.append(True)
    promotions.append(True)
    nexts.append(False)
    promotions.append(False)
    for i in range(len(nexts)):
        var next = nexts[i]
        var promotion = promotions[i]
        var host = _Host("confirm_" + String(next) + "_" + String(promotion))
        host.store().save(_waiting(_steps_ran("v2"), "v2", next, promotion))
        if not next:
            host.layout.switch("v2")
        else:
            host.layout.set_next("v2")
        var gate = CrashGate.never()
        var store = host.counted(gate)
        assert_true(host.settle(store, "v2", True) == Settled.CONFIRMED)
        var want = _steps_ran("v2")
        want.progress.activate = Optional[PendingActivate](_pending("v2", promotion))
        assert_true(host.record() == want, String(next))
        assert_equal(host.current(), "v2")
        assert_equal(host.next(), "-")
        assert_equal(gate.before_writes(), 1)
        assert_true(host.settle(store, "v2", True) == Settled.NOT_PENDING)
        assert_equal(gate.before_writes(), 1)
        assert_equal(len(BadVersions.load(host.state).versions()), 0)


# Proves a start of another binary than the one waited for falls back whether or not the new one would have had a package to
# install: `Failed` after the commit, `self_update_fallback`, the version bad, and no `activate` pending. Catches a fallback that
# leaves an `activate` to do for a binary that never ran.
def test_a_fallback_has_no_activate_to_do() raises:
    var host = _Host("fallback")
    host.store().save(_waiting(_steps_ran("v2"), "v2", True, False))
    host.layout.set_next("v2")
    assert_true(host.settle(host.store(), "v1", True) == Settled.FELL_BACK)
    var rec = host.record()
    assert_false(Bool(rec.progress.activate))
    assert_true(
        rec.state
        == State.finished(
            Verdict.failed(Phase.AFTER_COMMIT, Class.RELEASE),
            Optional[String](String(REASON_SELF_UPDATE_FALLBACK)),
        )
    )
    assert_equal(rec.progress.report_order_id.value(), "order-7")
    var bad = BadVersions.load(host.state).versions()
    assert_equal(len(bad), 1)
    assert_equal(bad[0], "v2")


# Proves the `activate` ends the record in one write: `Succeeded` with the promotion it kept and its reason, or `Failed` after the
# commit with the installer's class and reason; either way the order id becomes the one to report the verdict under, and the field
# is gone, so a second end writes nothing. Catches an end that loses the order id, the promotion or the class.
def test_the_activate_ends_the_record_with_its_verdict_under_the_order_id() raises:
    var ended = List[Activated]()
    var promotions = List[Bool]()
    var verdicts = List[Verdict]()
    var reasons = List[Optional[String]]()
    ended.append(Activated.succeeded(None))
    promotions.append(True)
    verdicts.append(Verdict.succeeded(True))
    reasons.append(None)
    ended.append(Activated.succeeded(Optional[String]("drift_repaired")))
    promotions.append(False)
    verdicts.append(Verdict.succeeded(False))
    reasons.append(Optional[String]("drift_repaired"))
    ended.append(Activated.failed(Class.RELEASE, "dpkg_error"))
    promotions.append(False)
    verdicts.append(Verdict.failed(Phase.AFTER_COMMIT, Class.RELEASE))
    reasons.append(Optional[String]("dpkg_error"))
    ended.append(Activated.failed(Class.ENVIRONMENT, "dpkg_interrupted"))
    promotions.append(False)
    verdicts.append(Verdict.failed(Phase.AFTER_COMMIT, Class.ENVIRONMENT))
    reasons.append(Optional[String]("dpkg_interrupted"))
    for n in range(len(ended)):
        var host = _Host("end_" + String(n))
        var rec = _steps_ran("v2")
        rec.progress.activate = Optional[PendingActivate](_pending("v2", promotions[n]))
        host.store().save(rec)
        var gate = CrashGate.never()
        var store = host.counted(gate)
        assert_true(store.settle_activate(ended[n].copy()), String(n))
        rec.progress.activate = None
        rec.progress.report_order_id = Optional[String]("order-7")
        rec.state = State.finished(verdicts[n].copy(), reasons[n].copy())
        assert_true(host.record() == rec, String(n))
        assert_false(store.settle_activate(ended[n].copy()), String(n))
        assert_equal(gate.before_writes(), 1)


# Proves an end of an `activate` no record waits for writes nothing: no record, a record that waits for the restart, a finished
# one, and one a newer binary wrote. Catches an end that writes into a record that waits for nothing.
def test_an_activate_end_without_a_pending_activate_writes_nothing() raises:
    var host = _Host("none")
    assert_false(host.store().settle_activate(Activated.succeeded(None)))
    assert_equal(host.store().load().kind, Loaded.ABSENT)

    var waits = _waiting(_steps_ran("v2"), "v2", True, False)
    var finished = _steps_ran("v2")
    finished.state = State.finished(Verdict.succeeded(False), None)
    var recs = List[Record]()
    recs.append(waits^)
    recs.append(finished^)
    for i in range(len(recs)):
        host.store().save(recs[i])
        var before = host.record_bytes()
        assert_false(host.store().settle_activate(Activated.succeeded(None)))
        assert_true(host.record_bytes() == before)

    var newer = '{"schema": 99, "anything": true}'
    _put(join(host.state, String(RECORD_FILE)), newer)
    assert_false(host.store().settle_activate(Activated.succeeded(None)))
    assert_false(host.store().pend_activate("v2", False, None))
    assert_equal(read_text(join(host.state, String(RECORD_FILE))), newer)


# Proves an update or an install of the version that runs, which needs no restart, waits for its package's `activate` in one
# write (the order id kept, a stale wait for the restart cleared), a second call writes nothing, and a record of another
# version, a finished one, or none is left as it is. Catches a pend that writes twice or touches another update.
def test_the_version_that_runs_pends_its_activate_once() raises:
    var host = _Host("pend")
    assert_false(host.store().pend_activate("v2", False, Optional[String]("o")))

    var rec = _waiting(_steps_ran("v2"), "v2", False, False)
    host.store().save(rec)
    var gate = CrashGate.never()
    var store = host.counted(gate)
    assert_true(store.pend_activate("v2", True, Optional[String]("order-7")))
    assert_true(store.pend_activate("v2", True, Optional[String]("order-7")))
    assert_equal(gate.before_writes(), 1)
    rec.progress.awaiting_restart = None
    rec.progress.activate = Optional[PendingActivate](_pending("v2", True))
    assert_true(host.record() == rec)

    var other = _steps_ran("v3")
    host.store().save(other)
    assert_false(host.store().pend_activate("v2", False, None))
    assert_true(host.record() == other)

    var finished = _steps_ran("v2")
    finished.state = State.finished(Verdict.halt(), None)
    host.store().save(finished)
    assert_false(host.store().pend_activate("v2", False, None))
    assert_true(host.record() == finished)

    host.store().save(_steps_ran("v2"))
    assert_true(host.store().pend_activate("v2", False, None))
    assert_true(host.record().progress.activate.value() == PendingActivate("v2", False, None))


# Proves the boot pass never resumes an update whose `activate` waits: it has run every step, and the start settles it, whatever
# the boot. Catches a resume that runs the steps of such an update again.
def test_the_boot_pass_resumes_no_update_whose_activate_waits() raises:
    var rec = _steps_ran("v2")
    rec.progress.activate = Optional[PendingActivate](_pending("v2", False))
    assert_equal(resume_action(rec, False).kind, ResumeAction.NOTHING_FINISHED)
    assert_equal(resume_action(rec, True).kind, ResumeAction.NOTHING_FINISHED)


# Proves the committed record of an update whose `activate` waits loads unfinished (`done`), with no wait for a restart and no
# verdict to report (so a binary of the release before the field reports nothing of it), loads with the field and is written back
# as the fixture has it, and a record without the field is written without it and loads as it was. Catches `activate` made a field
# an older binary cannot read, or one it reads as a finished update.
def test_a_record_whose_activate_waits_loads_in_the_previous_release_shape() raises:
    var text = read_text("golden/activate-pending/record.json")
    var host = _Host("previous_shape")
    _put(join(host.state, String(RECORD_FILE)), text)
    var rec = host.record()
    assert_true(rec.state == State.done(Optional[Int32](Int32(0)), None))
    assert_equal(rec.target_version, "1.6.0")
    assert_false(Bool(rec.progress.awaiting_restart))
    assert_false(Bool(rec.progress.report_order_id))
    assert_true(rec.progress.activate.value() == _pending("1.6.0", False))

    var written = _Host("previous_shape_written")
    written.store().save(rec)
    var back = read_text(join(written.state, String(RECORD_FILE)))
    assert_true(back == text or back + "\n" == text)

    rec.progress.activate = None
    written.store().save(rec)
    var older = read_text(join(written.state, String(RECORD_FILE)))
    assert_false("activate" in older)
    assert_true(written.record() == rec)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
