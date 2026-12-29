# =============================================================================
# test_observer.mojo -- the observer against the fakes, part 1: the states, the failure rule, the aggregation of a run
# set, the version check and the discarded rounds. The port of the first half of crates/hostkeeper-observe/tests/observer.rs
# (the second half is test_observer_probes.mojo).
# =============================================================================
#
# Ported here: state_covers_absent_stopped_transitioning_unobserved_unmonitored_and_live,
# the_unit_set_is_read_before_and_after_and_not_at_all_when_there_is_nothing_to_read,
# an_observation_failure_is_never_read_as_absent_or_stopped, a_process_with_no_executable_to_read_is_unobserved,
# a_standby_instance_that_is_inactive_is_not_a_stop, a_oneshot_remain_after_exit_unit_is_live_with_version_unknown,
# version_comes_from_the_record_and_the_hash_only_confirms_it, a_wrapper_process_reads_as_version_mismatch,
# pid_reuse_or_restart_between_the_two_reads_discards_the_round, a_unit_set_that_changes_between_reads_is_unobserved,
# an_unchanged_process_is_not_rehashed, the_exe_hash_check_can_be_switched_off.
# Not ported: none. New in the Mojo port: views_of_different_kinds_differ_and_states_print_as_rust_prints_them.
#
# Changes from the Rust: the Rust Result-scripting of the fakes is split in two (`then` and `then_error`, `then_identity`
# and `then_identity_error`, `set_stat_error`, `set_digest_error`); durations are milliseconds; the table of broken ports is
# a case number the helper `_break` reads, where Rust holds boxed closures.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_observe.error import ObserveError
from hostkeeper_observe.fake import FakeExpectedExe, FakeHealthClient, FakeProcessProbe, FakeServiceManager
from hostkeeper_observe.limits import Digest, digest_of, hex_digest
from hostkeeper_observe.observe import (
    Current,
    HealthView,
    RunUnitRestarts,
    Observation,
    ObserveOptions,
    ServiceInput,
    ServiceState,
    UnhealthyReason,
    UnobservedReason,
    VersionView,
)
from hostkeeper_observe.observer import Observer
from hostkeeper_observe.ports import (
    ActiveState,
    Deadline,
    ExeStat,
    HealthReply,
    ProcessIdentity,
    UnitRestarts,
    UnitState,
)

comptime A = "tierstore@9301.service"
"""The first instance of the run set."""
comptime B = "tierstore@9302.service"
"""The second instance of the run set."""
comptime URL_A = "http://127.0.0.1:9301/healthz"
"""The health URL of the first instance."""
comptime URL_B = "http://127.0.0.1:9302/healthz"
"""The health URL of the second instance."""
comptime PID: UInt32 = 101
"""The main process of the serving instance."""

comptime _Obs = Observer[FakeServiceManager, FakeProcessProbe, FakeHealthClient, FakeExpectedExe]
"""The observer over the four fakes."""


def _deadline() -> Deadline:
    """The deadline of every round: 2 seconds to connect, 3 to read."""
    return Deadline(UInt64(2000), UInt64(3000))


def _exe() -> Digest:
    """The sealed executable's digest."""
    return digest_of(UInt8(7))


def _wrapper() -> Digest:
    """The digest of a wrapper binary."""
    return digest_of(UInt8(9))


def _stat() -> ExeStat:
    """The stat of the sealed executable."""
    return ExeStat(UInt64(50000000), Int64(1000), Int64(5))


def _some(text: String) -> Optional[String]:
    """A present optional text."""
    return Optional[String](text)


def _pid(n: UInt32) -> Optional[UInt32]:
    """A present main process id."""
    return Optional[UInt32](n)


def _joined(items: List[String]) -> String:
    """The items as one text, each ended by a bar."""
    var out = String()
    for i in range(len(items)):
        out += items[i] + "|"
    return out^


def _one(a: String) -> List[String]:
    """A list of one text."""
    var out = List[String]()
    out.append(a)
    return out^


def _two(a: String, b: String) -> List[String]:
    """A list of two texts."""
    var out = List[String]()
    out.append(a)
    out.append(b)
    return out^


def _four(a: String, b: String, c: String, d: String) -> List[String]:
    """A list of four texts."""
    var out = List[String]()
    out.append(a)
    out.append(b)
    out.append(c)
    out.append(d)
    return out^


struct _Rig(Movable):
    """An observer over fakes, and a handle of each fake to script and read."""

    var manager: FakeServiceManager
    var process: FakeProcessProbe
    var health: FakeHealthClient
    var expected: FakeExpectedExe
    var observer: _Obs

    def __init__(out self, options: ObserveOptions):
        var manager = FakeServiceManager()
        var process = FakeProcessProbe()
        var health = FakeHealthClient()
        var expected = FakeExpectedExe()
        self.observer = _Obs(manager.copy(), process.copy(), health.copy(), expected.copy(), options)
        self.manager = manager^
        self.process = process^
        self.health = health^
        self.expected = expected^

    def serving(self):
        """Tierstore 1.5.0 as on a host mid-life: the first instance serving as pid 101 with the sealed executable and a
        healthy URL, the second a standby that is inactive."""
        self.manager.set(A, ActiveState.ACTIVE, _pid(PID))
        self.manager.set(B, ActiveState.INACTIVE, None)
        self.process.set(PID, UInt64(5000), _stat(), _exe())
        self.expected.seal("tierstore", "1.5.0", _exe())
        self.health.answer(URL_A, UInt16(200))

    def observe(self, svc: ServiceInput) -> Observation:
        """One round over the rig's fakes."""
        return self.observer.observe(svc, _deadline())


def _rig() -> _Rig:
    """A rig with the default options."""
    return _Rig(ObserveOptions())


def _with_current(run: List[String], url: Optional[String], recorded: Optional[String]) -> ServiceInput:
    """Tierstore whose current runs `run` and probes `url`, recorded at `recorded`."""
    return ServiceInput("tierstore", Optional[Current](Current(run.copy(), url.copy())), recorded.copy())


def _tierstore(recorded: Optional[String]) -> ServiceInput:
    """Tierstore with the run set and health URL of the design's example, at `recorded`."""
    return _with_current(_two(A, B), _some("http://127.0.0.1:{port}/healthz"), recorded)


def _unit(active: ActiveState, main_pid: Optional[UInt32]) -> UnitState:
    """A unit in `active` with `main_pid` and no restart counter."""
    return UnitState(active, "running", main_pid.copy(), None)


def _confirmed(version: String) -> VersionView:
    """The recorded version, confirmed by the hash."""
    return VersionView.recorded(version, True)


def _unconfirmed(version: String) -> VersionView:
    """The recorded version, not confirmed."""
    return VersionView.recorded(version, False)


def _unobserved(reason: UnobservedReason, detail: String) -> ServiceState:
    """A discarded round."""
    return ServiceState.unobserved(reason, detail)


def _process_error(pid: UInt32, why: String) -> ObserveError:
    """A process that cannot be read."""
    return ObserveError.process(pid, why)


def _token_is(seen: Observation, want: String) raises:
    """The observation's reason token is `want`."""
    var token = seen.reason_token()
    assert_true(Bool(token), "no reason token, wanted " + want)
    assert_equal(token.value(), want)


def _no_token(seen: Observation) raises:
    """The observation is plainly live, healthy and confirmed: it has no reason token."""
    var token = seen.reason_token()
    assert_false(Bool(token), "unexpected reason token")


def _unhealthy(reason: UnhealthyReason) -> HealthView:
    """An unhealthy view."""
    return HealthView.unhealthy(reason)


def _check_state(name: String, r: _Rig, svc: ServiceInput, want: ServiceState) raises:
    """The round's state is `want`."""
    var seen = r.observe(svc)
    assert_true(seen.state == want, name)


# Catches a state read as another: one case each, with the token the daemon's status shows.
def test_state_covers_absent_stopped_transitioning_unobserved_unmonitored_and_live() raises:
    var no_current = _tierstore(_some("1.5.0"))
    no_current.current = None
    _check_state("no current", _rig(), no_current, ServiceState.absent())
    _check_state("no unit known to the manager", _rig(), _tierstore(_some("1.5.0")), ServiceState.absent())
    _check_state(
        "no run units",
        _rig(),
        _with_current(List[String](), _some(URL_A), _some("1.5.0")),
        ServiceState.unmonitored(),
    )
    var one_active = _rig()
    one_active.serving()
    _check_state("one unit active", one_active, _tierstore(_some("1.5.0")), ServiceState.live())

    var stopped = _rig()
    stopped.manager.set(A, ActiveState.INACTIVE, None)
    stopped.manager.set(B, ActiveState.FAILED, None)
    assert_true(stopped.observe(_tierstore(_some("1.5.0"))).state == ServiceState.stopped())

    # One unit gone from the manager and one stopped is stopped, not absent.
    var half = _rig()
    half.manager.set(B, ActiveState.INACTIVE, None)
    assert_true(half.observe(_tierstore(None)).state == ServiceState.stopped())

    var firsts = List[ActiveState]()
    var seconds = List[ActiveState]()
    firsts.append(ActiveState.ACTIVATING)
    seconds.append(ActiveState.INACTIVE)
    firsts.append(ActiveState.ACTIVE)
    seconds.append(ActiveState.DEACTIVATING)
    for i in range(len(firsts)):
        var moving = _rig()
        moving.manager.set(A, firsts[i], _pid(PID))
        moving.manager.set(B, seconds[i], None)
        var seen = moving.observe(_tierstore(_some("1.5.0")))
        assert_true(seen.state == ServiceState.transitioning(), String(firsts[i]) + " " + String(seconds[i]))
        assert_true(seen.health == HealthView.not_probed())
        assert_equal(len(moving.health.requests()), 0)

    var blind = _rig()
    blind.manager.fail(A)
    assert_true(
        blind.observe(_tierstore(_some("1.5.0"))).state
        == _unobserved(
            UnobservedReason.MANAGER_ERROR,
            "the service manager cannot tell the state of tierstore@9301.service: failed on command",
        )
    )

    assert_equal(ServiceState.absent().token(), "absent")
    assert_equal(ServiceState.stopped().token(), "stopped")
    assert_equal(ServiceState.transitioning().token(), "transitioning")
    assert_equal(_unobserved(UnobservedReason.PROC_ERROR, "x").token(), "unobserved")
    assert_equal(ServiceState.unmonitored().token(), "unmonitored")
    assert_equal(ServiceState.live().token(), "live")


# Catches nothing being asked of a service with no current and of one with no run units, and a whole round being one read
# before and one after.
def test_the_unit_set_is_read_before_and_after_and_not_at_all_when_there_is_nothing_to_read() raises:
    var r = _rig()
    var no_current = _tierstore(None)
    no_current.current = None
    _ = r.observe(no_current)
    _ = r.observe(_with_current(List[String](), None, None))
    assert_equal(len(r.manager.calls()), 0)
    _ = r.observe(_tierstore(None))
    assert_equal(_joined(r.manager.calls()), _joined(_four(A, B, A, B)))


def _break(r: _Rig, n: Int):
    """Breaks one port of a serving rig, the way case `n` of the failure test says."""
    if n == 0:
        # The manager fails on the second instance, always.
        r.manager.fail(B)
    elif n == 1:
        # The manager answers the first read of the first instance and times out on the second.
        r.manager.then(A, _unit(ActiveState.ACTIVE, _pid(PID)))
        r.manager.then_error(A, ObserveError.manager(A, "timed out"))
    elif n == 2:
        r.process.then_identity_error(PID, _process_error(PID, "gone"))
    elif n == 3:
        # The process is identified once and is gone when it is identified again after the hash.
        r.process.then_identity(PID, ProcessIdentity(PID, UInt64(5000)))
        r.process.then_identity_error(PID, _process_error(PID, "gone"))
    elif n == 4:
        r.process.set_stat_error(PID, _process_error(PID, "no exe"))
    elif n == 5:
        r.process.set_digest_error(PID, _process_error(PID, "unreadable"))
    elif n == 6:
        r.health.then_error(URL_A, ObserveError.probe(URL_A, "too many open files"))
    else:
        # The unit stops while its URL is asked: the URL does not answer, but the unit is no longer active, so the round
        # cannot tell a stop from a failed probe.
        r.manager.then(A, _unit(ActiveState.ACTIVE, _pid(PID)))
        r.manager.set(A, ActiveState.INACTIVE, None)
        r.health.then_error(URL_A, ObserveError.unreachable(URL_A, "refused"))


def _broken_wants(n: Int) -> ServiceState:
    """The state case `n` of the failure test must give."""
    if n == 0:
        return _unobserved(
            UnobservedReason.MANAGER_ERROR,
            "the service manager cannot tell the state of tierstore@9302.service: failed on command",
        )
    if n == 1:
        return _unobserved(
            UnobservedReason.MANAGER_ERROR,
            "the service manager cannot tell the state of tierstore@9301.service: timed out",
        )
    if n == 2 or n == 3:
        return _unobserved(UnobservedReason.PROC_ERROR, "process 101 cannot be read: gone")
    if n == 4:
        return _unobserved(UnobservedReason.PROC_ERROR, "process 101 cannot be read: no exe")
    if n == 5:
        return _unobserved(UnobservedReason.PROC_ERROR, "process 101 cannot be read: unreadable")
    if n == 6:
        return _unobserved(
            UnobservedReason.HEALTH_ERROR,
            "tierstore: the probe of http://127.0.0.1:9301/healthz could not be made: too many open files",
        )
    return _unobserved(
        UnobservedReason.CHANGED_DURING_ROUND,
        "tierstore@9301.service changed while it was observed: Active pid Some(101), then Inactive pid None",
    )


# Catches a failure of any port read as absent, stopped or unhealthy: each fails in turn, and every round is `unobserved`
# with the reason of the port that failed.
def test_an_observation_failure_is_never_read_as_absent_or_stopped() raises:
    var svc = _tierstore(_some("1.5.0"))
    for n in range(8):
        var r = _rig()
        r.serving()
        _break(r, n)
        var seen = r.observe(svc)
        assert_true(seen.state == _broken_wants(n), "case " + String(n) + ": " + String(seen.state))
        assert_true(seen.version == VersionView.not_live(), "case " + String(n))
        assert_true(seen.health == HealthView.not_probed(), "case " + String(n))
        _token_is(seen, "unobserved")


# Catches a process the fake was never told of being read as anything but an error, for the stat and the digest alike: an
# unknown pid is a failure of the probe, so `unobserved`.
def test_a_process_with_no_executable_to_read_is_unobserved() raises:
    var no_stat = _rig()
    no_stat.serving()
    no_stat.manager.set(A, ActiveState.ACTIVE, _pid(UInt32(202)))
    no_stat.process.then_identity(UInt32(202), ProcessIdentity(UInt32(202), UInt64(1)))
    assert_true(
        no_stat.observe(_tierstore(_some("1.5.0"))).state
        == _unobserved(UnobservedReason.PROC_ERROR, "process 202 cannot be read: no such process")
    )

    var no_digest = _rig()
    no_digest.serving()
    no_digest.manager.set(A, ActiveState.ACTIVE, _pid(UInt32(202)))
    no_digest.process.then_identity(UInt32(202), ProcessIdentity(UInt32(202), UInt64(1)))
    no_digest.process.set_stat(UInt32(202), _stat())
    assert_true(
        no_digest.observe(_tierstore(_some("1.5.0"))).state
        == _unobserved(UnobservedReason.PROC_ERROR, "process 202 cannot be read: no such process")
    )
    assert_equal(no_digest.process.digest_calls(), 1)

    var no_identity = _rig()
    no_identity.serving()
    no_identity.manager.set(A, ActiveState.ACTIVE, _pid(UInt32(303)))
    assert_true(
        no_identity.observe(_tierstore(_some("1.5.0"))).state
        == _unobserved(UnobservedReason.PROC_ERROR, "process 303 cannot be read: no such process")
    )


# Catches an aggregation that needs every unit active: tierstore keeps one instance as a standby during a hand-over,
# inactive by design.
def test_a_standby_instance_that_is_inactive_is_not_a_stop() raises:
    var r = _rig()
    r.serving()
    var seen = r.observe(_tierstore(_some("1.5.0")))
    var want = Observation(
        "tierstore",
        ServiceState.live(),
        _confirmed("1.5.0"),
        HealthView.healthy(),
        _some("1.5.0"),
        None,
        List[RunUnitRestarts](),
    )
    assert_true(seen == want, String(seen))
    _no_token(seen)
    # The standby is not probed.
    assert_equal(_joined(r.health.requests()), _joined(_one(URL_A)))


# Catches a unit with no main process being hashed or guessed: its version is unknown.
def test_a_oneshot_remain_after_exit_unit_is_live_with_version_unknown() raises:
    var r = _rig()
    r.serving()
    r.manager.set("tierstore-setup.service", ActiveState.ACTIVE, None)
    var svc = _with_current(_one("tierstore-setup.service"), None, _some("1.5.0"))
    var seen = r.observe(svc)
    assert_true(seen.state == ServiceState.live())
    assert_true(seen.version == VersionView.unknown())
    assert_true(seen.health == HealthView.not_probed())
    _token_is(seen, "version_unknown")
    assert_equal(r.process.digest_calls(), 0)


# Catches a version taken from whichever seal the digest matches: two staged versions sealed with the same executable
# still report the recorded one, and a digest that matches another version's seal and not the recorded one's is a mismatch
# of the recorded version.
def test_version_comes_from_the_record_and_the_hash_only_confirms_it() raises:
    var r = _rig()
    r.serving()
    r.expected.seal("tierstore", "1.4.2", _exe())
    assert_true(r.observe(_tierstore(_some("1.5.0"))).version == _confirmed("1.5.0"))
    assert_true(r.observe(_tierstore(_some("1.4.2"))).version == _confirmed("1.4.2"))

    var other = _rig()
    other.serving()
    other.expected.seal("tierstore", "1.4.2", _exe())
    other.expected.seal("tierstore", "1.5.0", _wrapper())
    var seen = other.observe(_tierstore(_some("1.5.0")))
    assert_true(seen.version.kind == VersionView.MISMATCH, String(seen))
    assert_equal(seen.version.version, "1.5.0")

    # No version in the step record: live, version unknown, nothing hashed.
    var none = _rig()
    none.serving()
    assert_true(none.observe(_tierstore(None)).version == VersionView.unknown())
    # No seal for the recorded version: the recorded version, unconfirmed, nothing hashed.
    assert_true(none.observe(_tierstore(_some("1.6.0"))).version == _unconfirmed("1.6.0"))
    assert_equal(none.process.digest_calls(), 0)


# Catches a wrapper binary (one that is not the release's executable) passing for the release.
def test_a_wrapper_process_reads_as_version_mismatch() raises:
    var r = _rig()
    r.serving()
    r.process.set_digest(PID, _wrapper())
    var seen = r.observe(_tierstore(_some("1.5.0")))
    assert_true(seen.state == ServiceState.live())
    var note = (
        "the running executable's SHA-256 is "
        + String("09") * 32
        + ", not the sealed "
        + String("07") * 32
    )
    assert_true(seen.version == VersionView.mismatch("1.5.0", note), String(seen.version))
    assert_equal(hex_digest(_wrapper()), String("09") * 32)
    _token_is(seen, "version_mismatch")


# Catches a digest taken across a restart (or of a reused pid) being believed: the version part of the round is dropped,
# not reported as a mismatch, and nothing is cached from it.
def test_pid_reuse_or_restart_between_the_two_reads_discards_the_round() raises:
    var r = _rig()
    r.serving()
    r.process.set_digest(PID, _wrapper())
    r.process.then_identity(PID, ProcessIdentity(PID, UInt64(5000)))
    r.process.then_identity(PID, ProcessIdentity(PID, UInt64(6000)))
    var seen = r.observe(_tierstore(_some("1.5.0")))
    assert_true(seen.state == ServiceState.live())
    assert_true(seen.version == VersionView.unknown())
    assert_true(seen.health == HealthView.healthy())
    assert_equal(r.process.digest_calls(), 1)
    # The process is identified on both sides of the hash, not twice before it.
    assert_equal(
        _joined(r.process.calls()), _joined(_four("identity", "exe_stat", "exe_digest", "identity"))
    )
    # The next round hashes again: the discarded digest was not cached.
    r.process.set_digest(PID, _exe())
    assert_true(r.observe(_tierstore(_some("1.5.0"))).version == _confirmed("1.5.0"))
    assert_equal(r.process.digest_calls(), 2)


# Catches a round believed across a change of the unit set: a unit that starts, or whose main pid changes, between the two
# reads.
def test_a_unit_set_that_changes_between_reads_is_unobserved() raises:
    var starts = _rig()
    starts.serving()
    starts.manager.then(B, _unit(ActiveState.INACTIVE, None))
    starts.manager.set(B, ActiveState.ACTIVE, _pid(UInt32(102)))
    assert_true(
        starts.observe(_tierstore(_some("1.5.0"))).state
        == _unobserved(
            UnobservedReason.CHANGED_DURING_ROUND,
            "tierstore@9302.service changed while it was observed: Inactive pid None, then Active pid Some(102)",
        )
    )

    var restarts = _rig()
    restarts.serving()
    restarts.manager.then(A, _unit(ActiveState.ACTIVE, _pid(PID)))
    restarts.manager.set(A, ActiveState.ACTIVE, _pid(UInt32(103)))
    assert_true(
        restarts.observe(_tierstore(_some("1.5.0"))).state
        == _unobserved(
            UnobservedReason.CHANGED_DURING_ROUND,
            "tierstore@9301.service changed while it was observed: Active pid Some(101), then Active pid Some(103)",
        )
    )

    # A stopped service that starts between the reads is not reported stopped either.
    var stopped = _rig()
    stopped.manager.then(A, _unit(ActiveState.INACTIVE, None))
    stopped.manager.set(A, ActiveState.ACTIVATING, _pid(PID))
    stopped.manager.set(B, ActiveState.INACTIVE, None)
    var seen = stopped.observe(_tierstore(None))
    assert_true(seen.state.kind == ServiceState.UNOBSERVED, String(seen.state))
    assert_true(seen.state.reason == UnobservedReason.CHANGED_DURING_ROUND)


# Catches the executable being hashed every round: a process whose pid, start time, size and modification time are
# unchanged is not hashed again; a changed modification time is.
def test_an_unchanged_process_is_not_rehashed() raises:
    var r = _rig()
    r.serving()
    var svc = _tierstore(_some("1.5.0"))
    assert_true(r.observe(svc).version == _confirmed("1.5.0"))
    assert_true(r.observe(svc).version == _confirmed("1.5.0"))
    assert_equal(r.process.digest_calls(), 1)
    # Each part of the key on its own: a new start time (a restart under the same pid), size, or modification time in
    # seconds or nanoseconds hashes again.
    var start_times = List[UInt64]()
    var sizes = List[UInt64]()
    var nanos = List[Int64]()
    start_times.append(UInt64(6000))
    sizes.append(_stat().size)
    nanos.append(_stat().mtime_nanos)
    start_times.append(UInt64(6000))
    sizes.append(_stat().size + 1)
    nanos.append(_stat().mtime_nanos)
    start_times.append(UInt64(6000))
    sizes.append(_stat().size + 1)
    nanos.append(_stat().mtime_nanos + 1)
    for n in range(len(start_times)):
        var stat = ExeStat(sizes[n], _stat().mtime_secs, nanos[n])
        r.process.set(PID, start_times[n], stat, _exe())
        assert_true(r.observe(svc).version == _confirmed("1.5.0"), "change " + String(n))
        assert_equal(r.process.digest_calls(), n + 2, "change " + String(n))
    r.process.set_stat(PID, ExeStat(_stat().size + 1, Int64(2000), _stat().mtime_nanos + 1))
    r.process.set_digest(PID, _wrapper())
    assert_true(r.observe(svc).version.kind == VersionView.MISMATCH)
    assert_equal(r.process.digest_calls(), 5)
    # Another service's entry is its own: tierstore's cached digest is not used for it.
    var other = svc.copy()
    other.service = "tiercache"
    r.expected.seal("tiercache", "1.5.0", _wrapper())
    assert_true(r.observe(other).version == _confirmed("1.5.0"))
    assert_equal(r.process.digest_calls(), 6)


# Catches the switch doing nothing: with the check off nothing is hashed, and the recorded version is reported
# unconfirmed.
def test_the_exe_hash_check_can_be_switched_off() raises:
    assert_true(ObserveOptions().confirm_exe_hash)
    var r = _Rig(ObserveOptions(False))
    r.serving()
    var seen = r.observe(_tierstore(_some("1.5.0")))
    assert_true(seen.version == _unconfirmed("1.5.0"))
    _token_is(seen, "version_unconfirmed")
    assert_equal(r.process.digest_calls(), 0)


# Proves the views of an observation are equal only to a view of their own kind (a recorded version is not an unknown one, a
# healthy answer is not an unhealthy one), a run unit's restarts differ from another unit's or another count, and every state
# of a unit prints as the name Rust's `Debug` gives it, `NotFound` among them. Catches two views of different kinds read as
# equal, and a state that prints under another name.
def test_views_of_different_kinds_differ_and_states_print_as_rust_prints_them() raises:
    assert_false(VersionView.recorded("1", True) == VersionView.unknown())
    assert_false(VersionView.unknown() == VersionView.not_live())
    assert_false(VersionView.recorded("1", True) == VersionView.recorded("1", False))
    assert_false(VersionView.mismatch("1", "x") == VersionView.mismatch("1", "y"))
    assert_true(VersionView.unknown() == VersionView.unknown())
    assert_false(HealthView.healthy() == HealthView.not_probed())
    assert_false(HealthView.healthy() == HealthView.unhealthy(UnhealthyReason.UNREACHABLE))
    assert_false(
        HealthView.unhealthy(UnhealthyReason.UNREACHABLE) == HealthView.unhealthy(UnhealthyReason.STATUS_NON_2XX)
    )
    assert_true(HealthView.not_probed() == HealthView.not_probed())
    var one = RunUnitRestarts(A, UnitRestarts(UInt32(1), "success", None))
    assert_true(one != RunUnitRestarts(B, UnitRestarts(UInt32(1), "success", None)))
    assert_true(one != RunUnitRestarts(A, UnitRestarts(UInt32(2), "success", None)))
    assert_false(one != RunUnitRestarts(A, UnitRestarts(UInt32(1), "success", None)))
    assert_equal(String(ActiveState.ACTIVE), "Active")
    assert_equal(String(ActiveState.INACTIVE), "Inactive")
    assert_equal(String(ActiveState.FAILED), "Failed")
    assert_equal(String(ActiveState.ACTIVATING), "Activating")
    assert_equal(String(ActiveState.DEACTIVATING), "Deactivating")
    assert_equal(String(ActiveState.NOT_FOUND), "NotFound")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
