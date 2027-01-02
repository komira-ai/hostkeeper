# =============================================================================
# test_shared_api.mojo -- one `Api` behind one lock: several threads routing through it, its ticks, its stops and the handler a connection is served with.
# =============================================================================
#
# The program's threads share one `Api` through `SharedApi`. What this file proves is that the lock is the whole of the sharing (threads routing at once are served
# one at a time and each gets its own right answer), that every operation of the contract reaches the call of the api package it stands for, and that the `Handler`
# built on it routes, and ends what an upgrade attached when it is handed a stream. The Api of the first test counts, in its enrollment, how many calls are inside
# `admit` at once; the other tests run on the api package's own rigs.
#
# Not tested here, and why: `start_console`, `start_terminal`, `console_step` and `terminal_step` are the api package's own calls under the lock, and their runs are
# the tests of test_stream_lane, which drives them through the lane the way the program does.
# =============================================================================

from std.memory import ArcPointer
from std.os import makedirs
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from atomic_alias import AtomicI64
from fork_join import ForkJoinBody, fork_join
from libc.at_calls import OpenFlags, at_cwd, openat
from libc.fd_write_all import write_all_fd
from runtime_paths import test_tmpdir

from hostkeeper_coordinator_console.testing import MAC
from hostkeeper_coordinator_enrollment.errors import RpcError
from hostkeeper_coordinator_enrollment.identity import Admission
from hostkeeper_coordinator_enrollment.rpc import Method
from hostkeeper_coordinator_fleet.clock import Time
from hostkeeper_coordinator_fleet.stream_port import DuplexConn
from hostkeeper_coordinator_groups.prerequisites import Reload
from hostkeeper_coordinator_groups.seams import EnrolledError, EnrolledHost
from hostkeeper_coordinator_groups.testing import UNIX
from hostkeeper_coordinator_store.fake import Fake
from hostkeeper_coordinator_store.inventory import InventoryRecord
from hostkeeper_coordinator_store.unix_clock import UnixClock
from hostkeeper_enrollment.store_running import RunningReport
from hostkeeper_oidc.testing import FakeKeys, SettableClock, SpentInMemory
from hostkeeper_testkit.tls_pki import ServerIdentity, TestPki
from hostkeeper_wire.names import HostId

from hostkeeper_coordinator_api.api import Api
from hostkeeper_coordinator_api.enrolling import Enrolling, NoEnrolling
from hostkeeper_coordinator_api.route import route
from hostkeeper_coordinator_api.testing import BareApi, FakeEnrolling, RigSetup, built_bare, built_with, make_request
from hostkeeper_coordinator_api.testing_upgrade import TOKEN, World, bearer_offer, stream_of
from hostkeeper_coordinator_api.tls_source import Outcome, TlsSource
from hostkeeper_coordinator_api.types import ApiRequest, ApiResponse, Peer, Surface, Upgrade

from hostkeeper_coordinator.shared_api import LockedHandler, SharedApi

comptime _VERSION_PREFIX = '{"version":"0.0.0-test"'
comptime _REPOSITORY_PATH = "/repositories/x/dists/y"

comptime _Bare = SharedApi[Fake, NoEnrolling, FakeKeys, SpentInMemory, SettableClock]
comptime _Worlds = SharedApi[Fake, FakeEnrolling, FakeKeys, SpentInMemory, SettableClock]


# ---- the Apis of the tests ---------------------------------------------------------------------------------------------------


def _bare_api() raises -> BareApi:
    """An `Api` with no enrollment, on a manual clock that reads 1000."""
    var time = Time.manual(UNIX)
    time.advance_secs(1000)
    var setup = RigSetup()
    return built_bare(Fake(), time, UnixClock.fixed(UNIX + 1000), SettableClock(setup.ci_now), setup)


def _version() -> ApiRequest:
    return make_request("GET", "/v1/version", Surface(Surface.CONTROL))


def _repository_read() -> ApiRequest:
    """A read of a repository on the heartbeat surface by a peer whose certificate is no host's: it reaches the enrollment's `admit` and is 403."""
    var der = List[UInt8]()
    der.append(1)
    der.append(2)
    der.append(3)
    var peer = Peer(Optional[List[UInt8]](der^), Optional[String]())
    return make_request(
        "GET", _REPOSITORY_PATH, Surface(Surface.HEARTBEAT), "", Optional[String](), "", peer^
    )


def _scratch(name: String) raises -> String:
    var dir = test_tmpdir() + "/shared_api_" + name
    makedirs(dir, exist_ok=True)
    return dir^


# ---- an enrollment that counts the calls inside `admit` ----------------------------------------------------------------------


struct _Probe(Movable):
    """What the counting enrollment notes: how many calls are inside `admit` now, how many entered while another was inside, and how many there were."""

    var inside: AtomicI64
    var overlaps: AtomicI64
    var calls: AtomicI64

    def __init__(out self):
        self.inside = AtomicI64(Int64(0))
        self.overlaps = AtomicI64(Int64(0))
        self.calls = AtomicI64(Int64(0))


struct CountingEnrolling(Enrolling, Copyable, Movable):
    """The api package's fake enrollment, whose `admit` notes how many callers are inside it at once and stays inside for a while, so that two callers that
    were not serialised by the lock would overlap."""

    var inner: FakeEnrolling
    var probe: ArcPointer[_Probe]

    def __init__(out self, probe: ArcPointer[_Probe]):
        self.inner = FakeEnrolling()
        self.probe = probe.copy()

    def has_enrollment(self) -> Bool:
        return self.inner.has_enrollment()

    def enrolled_hosts(self) raises EnrolledError -> List[EnrolledHost]:
        return self.inner.enrolled_hosts()

    def enrolled_host(self, node_id: String) raises EnrolledError -> Optional[EnrolledHost]:
        return self.inner.enrolled_host(node_id)

    def held(self, node_id: String) raises EnrolledError -> Int:
        return self.inner.held(node_id)

    def set_membership(
        mut self, node_id: String, group: String, var moving_from: Optional[String]
    ) raises EnrolledError -> EnrolledHost:
        return self.inner.set_membership(node_id, group, moving_from^)

    def forget_updating(mut self, node_id: String, service: String):
        self.inner.forget_updating(node_id, service)

    def deny_host(mut self, node_id: String) raises EnrolledError -> Bool:
        return self.inner.deny_host(node_id)

    def retire(mut self, node_id: String):
        self.inner.retire(node_id)

    def approve_matching(mut self, host_id: String, records: List[InventoryRecord]):
        self.inner.approve_matching(host_id, records)

    def call(mut self, method: Method, body: Span[UInt8, _], peer_der: Optional[List[UInt8]]) raises RpcError -> List[UInt8]:
        return self.inner.call(method, body, peer_der)

    def admit(mut self, der: Span[UInt8, _]) raises RpcError -> Admission:
        _ = self.probe[].calls.fetch_add(Int64(1))
        var before = self.probe[].inside.fetch_add(Int64(1))
        if before != Int64(0):
            _ = self.probe[].overlaps.fetch_add(Int64(1))
        for _ in range(4000):
            _ = self.probe[].inside.load()
        _ = self.probe[].inside.fetch_add(Int64(-1))
        return self.inner.admit(der)

    def admission(mut self, host: HostId) -> Admission:
        return self.inner.admission(host)

    def is_duplicate(mut self, host: HostId) -> Bool:
        return self.inner.is_duplicate(host)

    def report_live(mut self, host: HostId, machine_id: String):
        self.inner.report_live(host, machine_id)

    def note_heartbeat(mut self, host: HostId):
        self.inner.note_heartbeat(host)

    def note_serving(mut self, host: HostId):
        self.inner.note_serving(host)

    def note_running(mut self, host: HostId, running: RunningReport):
        self.inner.note_running(host, running)

    def retire_host(mut self, host: HostId):
        self.inner.retire_host(host)

    def note_bmc(mut self, host: HostId, ip: String, mac: String):
        self.inner.note_bmc(host, ip, mac)


comptime _Counted = SharedApi[Fake, CountingEnrolling, FakeKeys, SpentInMemory, SettableClock]


def _counting_api(probe: ArcPointer[_Probe]) raises -> Api[Fake, CountingEnrolling, FakeKeys, SpentInMemory, SettableClock]:
    var time = Time.manual(UNIX)
    time.advance_secs(1000)
    var setup = RigSetup()
    return built_with(
        Fake(), time, UnixClock.fixed(UNIX + 1000), CountingEnrolling(probe), SettableClock(setup.ci_now), setup
    )


struct _Hammer(ForkJoinBody):
    """Every thread routes `rounds` repository reads through the one `SharedApi` and checks each answer."""

    var shared: _Counted
    var rounds: Int

    def __init__(out self, var shared: _Counted, rounds: Int):
        self.shared = shared^
        self.rounds = rounds

    def run(self, tid: Int) raises:
        for _ in range(self.rounds):
            var answer = self.shared.route(_repository_read())
            assert_equal(answer.status, 403)
            assert_equal(answer.text(), '{"error":"forbidden"}')


# ---- the lock ----------------------------------------------------------------------------------------------------------------


def test_threads_routing_through_one_shared_api_are_served_one_at_a_time() raises:
    """Proves: four threads of twenty-five requests each, routed through one `SharedApi`, enter the enrollment one at a time (no call finds another inside), all one
    hundred reach it, and every answer is the route's own 403 `forbidden`."""
    var probe = ArcPointer[_Probe](_Probe())
    var body = _Hammer(_Counted(_counting_api(probe)), 25)
    fork_join(body, 4)
    assert_equal(Int(probe[].calls.load()), 100)
    assert_equal(Int(probe[].overlaps.load()), 0)
    assert_equal(Int(probe[].inside.load()), 0)


def test_the_answers_through_the_lock_are_the_answers_of_the_route() raises:
    """Proves: `SharedApi.route` answers the version request 200 with the version's JSON, exactly as `route` over the same api does, and an unknown path 404."""
    var shared = _Bare(_bare_api())
    var answer = shared.route(_version())
    assert_equal(answer.status, 200)
    assert_true(answer.text().startswith(_VERSION_PREFIX), answer.text())
    var direct = _bare_api()
    assert_equal(route(direct, _version()).text(), answer.text())
    var unknown = shared.route(make_request("GET", "/nothing/here", Surface(Surface.CONTROL)))
    assert_equal(unknown.status, 404)


def test_the_locked_handler_routes_as_the_shared_api_does() raises:
    """Proves: the handler a connection is served with answers a request as `SharedApi.route` does."""
    var shared = _Bare(_bare_api())
    var handler = LockedHandler[Fake, NoEnrolling, FakeKeys, SpentInMemory, SettableClock](shared.copy())
    var answer = handler.handle(_version())
    assert_equal(answer.status, 200)
    assert_equal(answer.text(), shared.route(_version()).text())


# ---- the state the copies share ------------------------------------------------------------------------------------------------


def test_a_copy_of_a_shared_api_is_the_same_api() raises:
    """Proves: the `Serving` of one handle is the `Serving` of its copy: a `set` through one is seen by the other, and a `drain` too."""
    var first = _Bare(_bare_api())
    var second = first.copy()
    assert_false(second.serving().is_set())
    first.serving().set()
    assert_true(second.serving().is_set())
    assert_false(second.serving().is_draining())
    first.serving().drain()
    assert_true(second.serving().is_draining())


def test_the_health_probes_are_answered_over_the_shared_api() raises:
    """Proves: `/healthz` and `/readyz` are 503 `starting` before the coordinator serves and 200 `ok` after, `/readyz` is 503 `draining` after the drain, and a path or
    a verb that is no probe is not answered."""
    var shared = _Bare(_bare_api())
    var starting = shared.health("GET", "/healthz")
    assert_equal(starting.value().status, 503)
    assert_equal(starting.value().text(), "starting")
    shared.serving().set()
    var live = shared.health("GET", "/healthz")
    assert_equal(live.value().status, 200)
    assert_equal(live.value().text(), "ok")
    assert_equal(shared.health("HEAD", "/readyz").value().status, 200)
    shared.serving().drain()
    var draining = shared.health("GET", "/readyz")
    assert_equal(draining.value().status, 503)
    assert_equal(draining.value().text(), "draining")
    assert_false(Bool(shared.health("GET", "/v1/version")))
    assert_false(Bool(shared.health("POST", "/healthz")))


def test_stopping_the_waits_reaches_the_waits_of_the_coordinator() raises:
    """Proves: `stop_waits` makes the coordinator's waits report that they are stopping, and they were not before."""
    var api = _bare_api()
    var waits = api.coordinator.core.waits.copy()
    var shared = _Bare(api^)
    assert_false(waits.is_stopping())
    shared.stop_waits()
    assert_true(waits.is_stopping())


# ---- the ticks --------------------------------------------------------------------------------------------------------------


def test_the_ticks_of_an_api_with_no_tunnels_no_streams_and_no_files_change_nothing() raises:
    """Proves: with no tunnels the tunnel tick moves nothing and its drain is over at once, with no console stream the console's drain is over, and the sweep, the
    prerequisites' look and the initial-admin look return and leave the clock as it was."""
    var api = _bare_api()
    var at = api.now()
    var shared = _Bare(api^)
    assert_equal(shared.ssh_tick(8), 0)
    shared.ssh_drain()
    assert_true(shared.ssh_drain_step())
    assert_true(shared.console_drain())
    shared.sweep_console()
    shared.reload_prerequisites()
    shared.look_at_initial_admin()
    assert_equal(shared.now(), at)
    assert_equal(shared.upgrades_pending(), 0)


def _write(path: String, text: String, mode: Int) raises:
    """Writes `text` to `path` (created with `mode`), replacing what is there."""
    var flags = OpenFlags.WRITE_ONLY | OpenFlags.CREATE | OpenFlags.TRUNCATE
    var fd = openat(at_cwd(), path, flags, mode)
    _ = write_all_fd(fd.raw(), text.as_bytes(), "the test file")
    _ = fd^


struct _Pair(Movable):
    """The two files of a TLS source."""

    var cert: String
    var key: String

    def __init__(out self, dir: String, name: String, leaf: ServerIdentity) raises:
        self.cert = dir + "/" + name + ".pem"
        self.key = dir + "/" + name + ".key"
        self.install(leaf)

    def install(self, leaf: ServerIdentity) raises:
        _write(self.cert, leaf.cert_pem, 0o644)
        _write(self.key, leaf.key_pem, 0o600)

    def source(self, name: String) raises -> TlsSource:
        return TlsSource.files(name, self.cert, self.key, Optional[String](), True)


def _localhost() -> List[String]:
    var out = List[String]()
    out.append("localhost")
    return out^


def test_a_reload_looks_at_every_source_and_a_second_look_finds_nothing_new() raises:
    """Proves: `SharedApi.reload` reports each TLS source in the order given, the tokens and the keys unchanged when they name no file, the files of a source that
    were renewed as applied, and a second look at the same files as unchanged."""
    var dir = _scratch("reload")
    var pki = TestPki()
    var one = _Pair(dir, "one", pki.server_identity(_localhost()))
    var two = _Pair(dir, "two", pki.server_identity(_localhost()))
    var sources = List[TlsSource]()
    sources.append(one.source("first"))
    sources.append(two.source("second"))
    two.install(pki.server_identity(_localhost()))
    var shared = _Bare(_bare_api())
    var first = shared.reload(sources)
    assert_equal(first.tokens, Reload.UNCHANGED)
    assert_equal(first.keys, Reload.UNCHANGED)
    assert_equal(len(first.tls), 2)
    assert_equal(first.tls[0].kind, Outcome.UNCHANGED)
    assert_equal(first.tls[1].kind, Outcome.APPLIED)
    var second = shared.reload(sources)
    assert_equal(second.tls[0].kind, Outcome.UNCHANGED)
    assert_equal(second.tls[1].kind, Outcome.UNCHANGED)


# ---- an upgrade that no stream will run -------------------------------------------------------------------------------------


def _lines(fake: Fake, action: String) -> List[String]:
    """The reasons of the audit lines of `action`."""
    var out = List[String]()
    var all = fake.audit()
    for i in range(len(all)):
        if all[i].action == action:
            out.append(all[i].detail.reason.value().copy() if all[i].detail.reason else String())
    return out^


def test_an_upgrade_that_no_stream_runs_ends_its_session_and_a_ticket_that_names_nothing_does_nothing() raises:
    """Proves: `finish_not_upgraded` takes the upgrade a route made ready (none is pending after it) and ends its console session with one `console_close` line
    naming `not_upgraded`; a console ticket and a terminal ticket that name nothing end nothing and write no line."""
    var w = World("sa-finish")
    var mac = w.rig.api.console.dial.expect_connection()
    var id = w.open("operator", String(MAC))
    var answer = route(w.rig.api, stream_of(id, bearer_offer(String(TOKEN))))
    assert_equal(answer.status, 101)
    var shared = _Worlds(w.rig.take_api())
    assert_equal(shared.upgrades_pending(), 1)
    shared.finish_not_upgraded(Upgrade(Upgrade.CONSOLE, 99))
    shared.finish_not_upgraded(Upgrade(Upgrade.TERMINAL, 99))
    assert_equal(shared.upgrades_pending(), 1)
    assert_equal(len(_lines(w.rig.fake, "console_close")), 0)
    shared.finish_not_upgraded(answer.upgrade.value())
    assert_equal(shared.upgrades_pending(), 0)
    var lines = _lines(w.rig.fake, "console_close")
    assert_equal(len(lines), 1)
    assert_true(lines[0].find("not_upgraded").__bool__(), lines[0])
    _ = mac^


def test_the_locked_handler_closes_the_stream_it_is_handed_and_ends_what_the_route_attached() raises:
    """Proves: `upgraded` on the locked handler closes the stream (its peer reads the end) and ends the console session the route attached, with one `console_close`
    line naming `not_upgraded`, whether or not the `101` was written."""
    var w = World("sa-handler")
    var mac = w.rig.api.console.dial.expect_connection()
    var id = w.open("operator", String(MAC))
    var answer = route(w.rig.api, stream_of(id, bearer_offer(String(TOKEN))))
    assert_equal(answer.status, 101)
    var shared = _Worlds(w.rig.take_api())
    var handler = LockedHandler[Fake, FakeEnrolling, FakeKeys, SpentInMemory, SettableClock](shared.copy())
    var server = DuplexConn(16)
    var peer = server.peer()
    handler.upgraded(server^, answer.upgrade.value(), List[UInt8](), True)
    var got = List[UInt8]()
    assert_equal(peer.try_read(got, 16), 0)
    assert_equal(shared.upgrades_pending(), 0)
    var lines = _lines(w.rig.fake, "console_close")
    assert_equal(len(lines), 1)
    assert_true(lines[0].find("not_upgraded").__bool__(), lines[0])
    _ = mac^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
