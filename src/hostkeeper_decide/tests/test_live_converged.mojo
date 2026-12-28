# =============================================================================
# test_live_converged.mojo -- a converged service holds no other service's rollout.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/live_converged_tests.rs: a bake counts only for a host of the plan that
# the coordinator saw update, so a host the release picks no package for, an excluded or silent host, and a host first
# heard after a restart already at the version never make a service live; an order to a host that goes silent frees the
# slot when it ages out; and the status of a plan names why each service that holds another is live, and the host. The
# fleets are built beat by beat, every time explicit.
#
# Every Rust test of the file is ported. The plan `Releases.Status` answers is the Rust `plan_proto` (rollouts.rs),
# which is proto mapping and is not in this package: `_plan` below is its pure half, the order of its checks and the
# facts it reads (`stages.current`, `live.is_live`, `queue.orderable`, `queue.live_elsewhere`, `View.wait`), with the
# wait spelled as `Wait.as_str` (`none` for no wait, `nothing_to_order` for a plan that yields with nothing to order).
# A live service is written `service:reason@host` (no host after the `@` when it names none).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire import Health, Heartbeat, Platform

from hostkeeper_decide.consts import HEARTBEAT_V2, INSTALL_FEATURE, ORDER_AGE, QUIET_START, TARGET_FEATURE
from hostkeeper_decide.decide import decide_why
from hostkeeper_decide.decide_types import Decision, Gate, Skip
from hostkeeper_decide.desired import Desired, RoleLimits
from hostkeeper_decide.fleet import Fleet
from hostkeeper_decide.host import Node
from hostkeeper_decide.live import Live, LiveWhy, is_live, why_live
from hostkeeper_decide.marks import Marks
from hostkeeper_decide.ordered import SMap, pair_key
from hostkeeper_decide.picks import skip
from hostkeeper_decide.picks_state import Heard
from hostkeeper_decide.queue import NamedLive, live_elsewhere
from hostkeeper_decide.queue import orderable as queue_orderable
from hostkeeper_decide.services import Services
from hostkeeper_decide.stage_types import Wait
from hostkeeper_decide.stages import current
from hostkeeper_decide.testing import beat, id, native_release, role, secs, unhealthy, updating, version

comptime SERVICES: StaticString = """[[service]]
name = "hello"
bake_beats = 2
roles = ["daemon", "mac-daemon"]
[[service]]
name = "hostkeeper"
roles = ["daemon"]
"""
"""`hello` runs on the daemons and the Macs and bakes for two beats, as its example entry does; `hostkeeper` runs on the
daemons."""


def _linux_hosts() -> List[String]:
    return ["linux-1", "linux-2", "linux-3", "linux-4", "linux-5", "linux-6"]


def _services() raises -> Services:
    return Services.parse(String(SERVICES))


def _want(target: String) raises -> Desired:
    var limit = RoleLimits()
    limit.set("daemon", 2)
    limit.set("mac-daemon", 2)
    var min_up = RoleLimits()
    min_up.set("daemon", 0)
    min_up.set("mac-daemon", 0)
    return Desired(version(target), limit^, min_up^)


def _all() raises -> SMap[Desired]:
    """`hello` wants 0.1.92 and `hostkeeper` 0.1.245."""
    var out = SMap[Desired]()
    out.put("hello", _want("0.1.92"))
    out.put("hostkeeper", _want("0.1.245"))
    return out^


def _keep_release(mut f: Fleet, service: String) raises:
    """Keeps a release of `service` at its desired version that lists one `apt` entry per platform: a service with no
    release kept picks every host nothing (`no_build_for_host`)."""
    var wants = _all()
    f.picks.keep_one(service, wants.get(service).value().version.copy(), native_release(1))


def _hear(
    mut f: Fleet,
    host: String,
    role_name: String,
    platform: Platform,
    services: List[String],
    installers: List[String],
    at: Int,
) raises:
    """Notes the node `host` of `role_name` on `platform` as its heartbeat at `at` says it: it lists `services`,
    healthy, runs each with `apt`, and its daemon lists the installers `installers` and takes typed orders and
    installs."""
    var node = Node(role_name, platform, secs(at))
    node.features.append(String(TARGET_FEATURE))
    node.features.append(String(HEARTBEAT_V2))
    node.features.append(String(INSTALL_FEATURE))
    var running = SMap[String]()
    for i in range(len(services)):
        node.announced.put(services[i], Health.HEALTHY)
        running.put(services[i], String("apt"))
    var heard = Heard.of(installers.copy(), running^)
    if not heard:
        raise Error("not a good list")
    f.picks.hear(host, heard.take())
    f.note_node(id(host), node^)


def _linux(mut f: Fleet, host: String, var hello: Heartbeat, at: Int) raises:
    """A Linux daemon `host` beats `hello` as `hello` says and `hostkeeper` at 0.1.244 at `at`."""
    _hear(
        f,
        host,
        "daemon",
        Platform.LINUX_X86_64,
        ["hello", "hostkeeper"],
        ["apt"],
        at,
    )
    f.record_in("hello", id(host), role("daemon"), hello^, secs(at))
    f.record_in("hostkeeper", id(host), role("daemon"), beat("0.1.244"), secs(at))


def _why(f: Fleet, service: String, at: Int) raises -> Optional[Live]:
    var s = _services()
    var def_ = s.get(service).value().copy()
    var wants = _all()
    return why_live(def_, wants.get(service), f, secs(at))


def _decide(f: Fleet, service: String, host: String, at: Int) raises -> Decision:
    return decide_why(_services(), _all(), service, f, id(host), secs(at))


def _live_host(live: Optional[Live]) -> String:
    """The host a live rollout names, empty for none."""
    if live and live.value().host:
        return live.value().host.value().as_str()
    return String()


def _live_text(live: Optional[Live]) -> String:
    """`none`, or `reason@host`."""
    if not live:
        return String("none")
    return String(live.value().why.as_str()) + "@" + _live_host(live)


def _lives_text(lives: List[NamedLive]) -> String:
    """The live services as `service:reason@host`, joined by `;`."""
    var out = String()
    for i in range(len(lives)):
        if i > 0:
            out += ";"
        out += lives[i].name + ":" + _live_text(Optional[Live](lives[i].live.copy()))
    return out^


def _baking(host: String) -> String:
    return String("baking@") + host


def _names_text(names: List[String]) -> String:
    var out = String()
    for i in range(len(names)):
        if i > 0:
            out += ","
        out += names[i]
    return out^


struct _Plan(Copyable, Movable):
    """What the plan `Releases.Status` answers says that these tests read."""

    var waiting: String
    """`none`, `nothing_to_order` or the word of the wait."""
    var waiting_on: List[String]
    """The services the plan waits on, in order."""
    var waiting_on_why: List[NamedLive]
    """Why each is live."""
    var eligible: Int
    """How many hosts the plan counts."""
    var stages: Int
    """How many stages it has over them."""

    def __init__(out self):
        self.waiting = String("none")
        self.waiting_on = List[String]()
        self.waiting_on_why = List[NamedLive]()
        self.eligible = 0
        self.stages = 0


def _plan(f: Fleet, service: String, at: Int) raises -> _Plan:
    """The plan `Releases.Status` answers for `service`, not halted (`plan_proto` of rollouts.rs)."""
    var file = _services()
    var wants = _all()
    var def_ = file.get(service).value().copy()
    var want = wants.get(service).value().copy()
    var view = current(def_, want, f, secs(at))
    var some = Optional[Desired](want.copy())
    var yields = (
        len(view.members) > 0
        and not is_live(def_, some, f, secs(at))
        and not queue_orderable(def_, some, f, secs(at))
    )
    var waiting = Optional[Wait]()
    var live_on = List[NamedLive]()
    if view.finished():
        pass
    elif view.paused:
        waiting = Optional[Wait](Wait.PAUSED)
    elif f.is_quiet(secs(at)):
        waiting = Optional[Wait](Wait.QUIET)
    elif yields:
        waiting = view.wait(def_, want, f, secs(at))
    else:
        var held = live_elsewhere(file, wants, def_.name, f, secs(at))
        if held:
            live_on = held.take()
            waiting = Optional[Wait](Wait.ROLLOUT_ELSEWHERE)
        else:
            waiting = view.wait(def_, want, f, secs(at))
    var out = _Plan()
    if yields and not waiting and not view.finished():
        out.waiting = String("nothing_to_order")
    elif waiting:
        out.waiting = String(waiting.value().as_str())
    out.eligible = len(view.members)
    out.stages = len(view.stages)
    for i in range(len(live_on)):
        out.waiting_on.append(live_on[i].name)
    out.waiting_on_why = live_on^
    return out^


def _hello_at_92(host: String) raises -> Heartbeat:
    """`hello` at 0.1.92, healthy, but for `linux-6`, which is unhealthy at it."""
    if host == "linux-6":
        return unhealthy(beat("0.1.92"))
    return beat("0.1.92")


def test_a_service_up_to_date_on_every_live_host_holds_no_slot() raises:
    """Proves, the shape of the incident: every Linux daemon was seen updating `hello` to 0.1.92 and has run it since,
    one of them unhealthy at it for an hour (so its bake never counts); the version has no release kept, so the release
    picks every host nothing and `hello`'s plan has no stage and no eligible host; both Macs are excluded from `hello`
    and went silent after one beat. `hello` is not live, `hostkeeper`'s plan waits on nothing and its hosts are
    ordered. Catches a host outside the plan (picked no package), an excluded host and a silent host whose bake makes a
    converged service hold the farm's one live rollout."""
    var f = Fleet(0, QUIET_START)
    _keep_release(f, "hostkeeper")
    var marks = Marks()
    _ = marks.excluded.add(pair_key("hello", "mac-1"))
    _ = marks.excluded.add(pair_key("hello", "mac-2"))
    f.set_marks(marks^)
    var macs: List[String] = ["mac-1", "mac-2"]
    for i in range(len(macs)):
        _hear(
            f,
            macs[i],
            "mac-daemon",
            Platform.DARWIN_ARM64,
            ["hello"],
            ["pkg"],
            100,
        )
        f.record_outside_in("hello", id(macs[i]), "mac-daemon", beat("0.1.91"), secs(100))
    var linux = _linux_hosts()
    for i in range(len(linux)):
        _linux(f, linux[i], updating(beat("0.1.91"), "0.1.92"), 100)
    var at = 115
    while at <= 3_700:
        for i in range(len(linux)):
            _linux(f, linux[i], _hello_at_92(linux[i]), at)
        at += 15
    var now = 3_700
    var skipped = skip(f, "hello", version("0.1.92"), id("linux-6"))
    assert_true(Bool(skipped))
    assert_equal(skipped.value(), Skip.NO_BUILD_FOR_HOST)
    assert_equal(_decide(f, "hello", "linux-6", now), Decision.skip(Skip.UP_TO_DATE))
    var hello = _plan(f, "hello", now)
    assert_equal(hello.stages, 0, "no stage")
    assert_equal(hello.eligible, 0, "no stage")
    assert_equal(_live_text(_why(f, "hello", now)), "none")
    var hostkeeper = _plan(f, "hostkeeper", now)
    assert_equal(len(hostkeeper.waiting_on), 0)
    assert_equal(len(hostkeeper.waiting_on_why), 0)
    assert_true(hostkeeper.waiting != "rollout_elsewhere")
    assert_equal(_decide(f, "hostkeeper", "linux-1", now), Decision.update(version("0.1.245")))


def test_a_host_the_release_picks_no_package_for_holds_no_slot() raises:
    """Proves: `hello` has a release and three hosts that updated to 0.1.92 and baked; `linux-5` reports a staged copy
    of 0.1.92 (`absent`: installed, never registered), and its daemon lists no installer of the release, so the release
    picks it nothing (`no_build_for_host`). Its beats never count a bake, and it does not make `hello` live:
    `hostkeeper` is ordered. While the same host is one the release picks and the plan counts, healthy and seen
    updating, its bake holds `hostkeeper` with the reason and the host named. Catches a host with no package for the
    service keeping the service's rollout live for as long as it stays so."""
    var f = Fleet(0, QUIET_START)
    _keep_release(f, "hello")
    _keep_release(f, "hostkeeper")
    var settled: List[String] = ["linux-1", "linux-2", "linux-3"]
    var rounds: List[Int] = [115, 130, 145]
    for i in range(len(settled)):
        _linux(f, settled[i], updating(beat("0.1.91"), "0.1.92"), 100)
        for j in range(len(rounds)):
            _linux(f, settled[i], beat("0.1.92"), rounds[j])
    var staged = beat("0.1.92")
    staged.health = Health.ABSENT
    var heard_at: List[Int] = [100, 115, 130, 145]
    for i in range(len(heard_at)):
        _hear(
            f,
            "linux-5",
            "daemon",
            Platform.LINUX_X86_64,
            ["hello", "hostkeeper"],
            ["rpm"],
            heard_at[i],
        )
        f.record_in("hello", id("linux-5"), role("daemon"), staged.copy(), secs(heard_at[i]))
        f.record_in("hostkeeper", id("linux-5"), role("daemon"), beat("0.1.244"), secs(heard_at[i]))
    var skipped = skip(f, "hello", version("0.1.92"), id("linux-5"))
    assert_true(Bool(skipped))
    assert_equal(skipped.value(), Skip.NO_BUILD_FOR_HOST)
    assert_equal(f.bake_beats("hello", id("linux-5"), version("0.1.92")), 0)
    assert_equal(_live_text(_why(f, "hello", 145)), "none")
    assert_equal(_decide(f, "hostkeeper", "linux-1", 145), Decision.update(version("0.1.245")))

    _linux(f, "linux-5", updating(beat("0.1.91"), "0.1.92"), 160)
    _linux(f, "linux-5", beat("0.1.92"), 175)
    assert_equal(_live_text(_why(f, "hello", 175)), _baking("linux-5"))
    assert_equal(_decide(f, "hostkeeper", "linux-1", 175), Decision.gate(Gate.ROLLOUT_ELSEWHERE))
    var held = _plan(f, "hostkeeper", 175)
    assert_equal(_names_text(held.waiting_on), "hello")
    assert_equal(_lives_text(held.waiting_on_why), "hello:baking@linux-5")


def test_an_order_a_host_never_reports_frees_the_slot_at_its_age() raises:
    """Proves: the coordinator orders `hello` to `linux-1` at 200 s (an update of a host that runs it) and to `linux-2`
    at 300 s (an install, of a host with no word of `hello`, never heard at all). Neither host reports the order:
    `linux-1` goes on heartbeating idle (a beat at the last second of the order's age and one at the age, so it is
    never silent; it runs 0.1.92 and bakes by its two beats while `linux-2`'s order ages) and `linux-2` sends nothing.
    Each order holds `hostkeeper` (the plan names it `ordered` on its host) until it is `ORDER_AGE` old, the last second
    included, and frees the slot at that age. Catches an order to a host that never reports it holding the farm's
    rollout for ever."""
    var f = Fleet(0, QUIET_START)
    _keep_release(f, "hello")
    _keep_release(f, "hostkeeper")
    _linux(f, "linux-1", beat("0.1.91"), 200)
    f.order("hello", id("linux-1"), version("0.1.92"), secs(200))
    var age = ORDER_AGE
    var hosts: List[String] = ["linux-1", "linux-2"]
    var starts: List[Int] = [200, 300]
    for i in range(len(hosts)):
        var host = hosts[i]
        var at = starts[i]
        if host == "linux-2":
            f.order("hello", id(host), version("0.1.92"), secs(at))
        # linux-1 heartbeats idle under its order, then runs 0.1.92 (and bakes) while linux-2's order ages: it is
        # never silent.
        var running = String("0.1.92")
        if host == "linux-1":
            running = String("0.1.91")
        var at_last = at + age - 1
        _linux(f, "linux-1", beat(running), at_last)
        _linux(f, "linux-3", beat("0.1.92"), at_last)
        var label = host + " at " + String(at_last)
        assert_equal(_live_text(_why(f, "hello", at_last)), "ordered@" + host, label)
        assert_equal(_lives_text(_plan(f, "hostkeeper", at_last).waiting_on_why), "hello:ordered@" + host, label)
        var aged = at + age
        _linux(f, "linux-1", beat(running), aged)
        _linux(f, "linux-3", beat("0.1.92"), aged)
        assert_true(_live_host(_why(f, "hello", aged)) != host, host + " at " + String(aged))
    assert_equal(_live_text(_why(f, "hello", 300 + age)), "none")


def test_a_restart_does_not_make_a_converged_service_live() raises:
    """Proves: a restarted coordinator (a new fleet) hears every host of `hello` already at 0.1.92, healthy: `hello` is
    not live on the first beat, nor through the two beats of its bake, and `hostkeeper` is ordered; nor does a host
    first heard unhealthy at the version make it live. A host it hears updating to 0.1.92 and then running it does:
    `hello` is live, baking on that host, until it has beaten healthy twice. A host first heard at the version that is
    then ordered and updates, or is seen at another version, and runs 0.1.92 again bakes like any other. Catches a
    restart that makes a converged service live again for its bake, and a host found at a version whose later move is
    not seen."""
    var f = Fleet(0, QUIET_START)
    _keep_release(f, "hello")
    _keep_release(f, "hostkeeper")
    var linux = _linux_hosts()
    var rounds: List[Int] = [100, 115, 130]
    for r in range(len(rounds)):
        var at = rounds[r]
        for i in range(len(linux)):
            _linux(f, linux[i], _hello_at_92(linux[i]), at)
        assert_equal(_live_text(_why(f, "hello", at)), "none", "at " + String(at))
        assert_equal(
            _decide(f, "hostkeeper", "linux-1", at), Decision.update(version("0.1.245")), "at " + String(at)
        )

    var moved = f.copy()
    _linux(moved, "linux-7", updating(beat("0.1.91"), "0.1.92"), 145)
    _linux(moved, "linux-7", beat("0.1.92"), 160)
    assert_equal(_live_text(_why(moved, "hello", 160)), _baking("linux-7"))
    _linux(moved, "linux-7", beat("0.1.92"), 175)
    assert_equal(_live_text(_why(moved, "hello", 175)), "none", "baked")

    var ordered = f.copy()
    ordered.order("hello", id("linux-2"), version("0.1.92"), secs(145))
    _linux(ordered, "linux-2", updating(beat("0.1.92"), "0.1.92"), 160)
    _linux(ordered, "linux-2", beat("0.1.92"), 175)
    assert_equal(_live_text(_why(ordered, "hello", 175)), _baking("linux-2"), "after an order")
    var back = f.copy()
    _linux(back, "linux-3", beat("0.1.91"), 145)
    _linux(back, "linux-3", beat("0.1.92"), 160)
    assert_equal(_live_text(_why(back, "hello", 160)), _baking("linux-3"), "after 0.1.91")


def _base() raises -> Fleet:
    """A fleet with a release of each service kept and `linux-1` heard at `hello` 0.1.91 at 85 s."""
    var f = Fleet(0, QUIET_START)
    _keep_release(f, "hello")
    _keep_release(f, "hostkeeper")
    _linux(f, "linux-1", beat("0.1.91"), 85)
    return f^


def test_status_names_why_a_service_is_live_and_on_which_host() raises:
    """Proves: `hostkeeper`'s plan names, for the one service that holds it, why it is live and on which host, in each
    way a rollout is live: `linux-1` updating, its promotion pending, under an order the fleet has no word of, baking
    after an update, and a plan under way (`linux-1` baked, `linux-2` left to order), which names no host. Catches a
    reason or a host left out of `Releases.Status`, or given for the wrong one."""
    var pending = beat("0.1.92")
    pending.promotion_pending = True
    var cases = List[String]()
    var fleets = List[Fleet]()
    var reasons = List[LiveWhy]()
    var hosts = List[String]()

    var updating_fleet = _base()
    _linux(updating_fleet, "linux-1", updating(beat("0.1.91"), "0.1.92"), 100)
    cases.append("updating")
    fleets.append(updating_fleet^)
    reasons.append(LiveWhy.UPDATING)
    hosts.append("linux-1")

    var pending_fleet = _base()
    _linux(pending_fleet, "linux-1", pending^, 100)
    cases.append("pending")
    fleets.append(pending_fleet^)
    reasons.append(LiveWhy.PROMOTION_PENDING)
    hosts.append("linux-1")

    var baking_fleet = _base()
    _linux(baking_fleet, "linux-1", beat("0.1.92"), 100)
    cases.append("baking")
    fleets.append(baking_fleet^)
    reasons.append(LiveWhy.BAKING)
    hosts.append("linux-1")

    var unseen = _base()
    unseen.order("hello", id("linux-9"), version("0.1.92"), secs(100))
    _linux(unseen, "linux-1", beat("0.1.92"), 100)
    _linux(unseen, "linux-1", beat("0.1.92"), 100)
    cases.append("ordered")
    fleets.append(unseen^)
    reasons.append(LiveWhy.ORDERED)
    hosts.append("linux-9")

    var under_way = _base()
    var rounds: List[Int] = [100, 115, 130]
    for i in range(len(rounds)):
        _linux(under_way, "linux-1", beat("0.1.92"), rounds[i])
        _linux(under_way, "linux-2", beat("0.1.91"), rounds[i])
    cases.append("plan")
    fleets.append(under_way^)
    reasons.append(LiveWhy.PLAN_UNDER_WAY)
    hosts.append("")

    for i in range(len(cases)):
        _linux(fleets[i], "linux-3", beat("0.1.92"), 130)
        var held = _plan(fleets[i], "hostkeeper", 130)
        assert_equal(held.waiting, "rollout_elsewhere", cases[i])
        assert_equal(_names_text(held.waiting_on), "hello", cases[i])
        assert_equal(
            _lives_text(held.waiting_on_why), "hello:" + String(reasons[i].as_str()) + "@" + hosts[i], cases[i]
        )


def test_an_install_the_coordinator_ordered_bakes_even_when_its_first_beat_runs_the_version() raises:
    """Proves: the coordinator orders `hello` installed on `linux-8`, which has no word of it, and the host's first beat
    of `hello` already runs 0.1.92, healthy: that beat ends the order and is the host's move, so `hello` is live,
    baking on `linux-8`, until it has beaten healthy twice. Catches an install that completes between two beats read as
    a host found at the version, whose bake then holds nothing."""
    var f = Fleet(0, QUIET_START)
    _keep_release(f, "hello")
    _keep_release(f, "hostkeeper")
    _hear(f, "linux-8", "daemon", Platform.LINUX_X86_64, ["hostkeeper"], ["apt"], 100)
    f.record_in("hostkeeper", id("linux-8"), role("daemon"), beat("0.1.244"), secs(100))
    f.order("hello", id("linux-8"), version("0.1.92"), secs(100))
    _linux(f, "linux-8", beat("0.1.92"), 115)
    assert_false(f.is_ordered("hello", id("linux-8"), secs(115)), "the order ended")
    assert_equal(_live_text(_why(f, "hello", 115)), _baking("linux-8"))
    _linux(f, "linux-8", beat("0.1.92"), 130)
    assert_equal(_live_text(_why(f, "hello", 130)), "none", "baked")


def test_a_host_whose_last_heartbeat_no_longer_lists_the_service_bakes_nothing() raises:
    """Proves: `linux-2` was seen updating `hello` to 0.1.92 and runs it, one healthy beat of two, so `hello` is live;
    its next heartbeat no longer lists `hello` (the fleet keeps the old word of it), and `hello` is no longer live: a
    word of a service the host's last heartbeat does not list is no word of it, and a host of the plan with no word of
    the service bakes nothing. Catches a bake read from a record of a service the host dropped."""
    var f = Fleet(0, QUIET_START)
    _keep_release(f, "hello")
    _keep_release(f, "hostkeeper")
    _linux(f, "linux-2", updating(beat("0.1.91"), "0.1.92"), 100)
    _linux(f, "linux-2", beat("0.1.92"), 115)
    assert_equal(_live_text(_why(f, "hello", 115)), _baking("linux-2"))
    _hear(f, "linux-2", "daemon", Platform.LINUX_X86_64, ["hostkeeper"], ["apt"], 130)
    f.record_in("hostkeeper", id("linux-2"), role("daemon"), beat("0.1.244"), secs(130))
    assert_true(Bool(f.get_in("hello", id("linux-2"))), "the old word is kept")
    assert_equal(_live_text(_why(f, "hello", 130)), "none")


def test_a_forgotten_host_is_found_no_longer() raises:
    """Proves: a host found at 0.1.92 (first heard there) is found no longer once the fleet forgets it: when it reports
    `hello` gone after an uninstall (`drop_in`), and when it is released as final (`release_if_final`). Catches a record
    of a forgotten host kept for ever."""
    var f = Fleet(0, QUIET_START)
    var hosts: List[String] = ["linux-1", "linux-2"]
    for i in range(len(hosts)):
        _linux(f, hosts[i], beat("0.1.92"), 100)
        assert_true(f.found_at("hello", id(hosts[i]), version("0.1.92")), hosts[i])
    f.drop_in("hello", id("linux-1"))
    assert_false(f.found_at("hello", id("linux-1"), version("0.1.92")))
    assert_true(f.release_if_final(id("linux-2"), secs(100)))
    assert_false(f.found_at("hello", id("linux-2"), version("0.1.92")))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
