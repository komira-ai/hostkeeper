# =============================================================================
# test_agent_service_rig.mojo -- the service an agent is, over a coordinator answering heartbeats (agent_service.mojo, orders.mojo).
# =============================================================================
#
# The port of the rig tests of crates/hostkeeper-coordinator/src/agent_service_tests.rs: a_bootstrapped_host_runs_its_agents_service_at_the_agents_version_and_is_installed_it,
# a_selector_counts_a_bootstrapped_host_it_selects, an_agent_that_installed_its_release_without_running_it_waits_for_the_next,
# a_verdict_of_another_release_or_no_success_does_not_hold_an_old_daemon,
# the_agents_own_service_is_counted_at_the_agents_version_and_no_other, an_order_with_no_verdict_is_followed_one_try_past_it
# and an_already_installed_refusal_at_the_desired_version_is_no_failure_of_the_host. The convergence the Rust reads from the
# status is read from `convergence_of_def`. only_an_order_v1_agent_named_after_a_managed_service_runs_it is test_agent_service.mojo's,
# and an_order_of_the_other_kind_to_the_same_version_takes_the_next_try is hostkeeper_decide's (test_fleet_model.mojo).
#
# Differences from the Rust: CI's set of a version is the set of the release of the entry `n` pins, with no package digest in the
# desired state (the order's digest is the entry's).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire import Agent, AgentName, Health, Heartbeat, Outcome, ServiceBeat, ServiceReply, Token, UpdateResult

from hostkeeper_coordinator_store.registry import Digest

from hostkeeper_coordinator_fleet.converge_types import Convergence, HostCounts, State

from hostkeeper_decide.consts import DOWN_AFTER, ORDER_AGE
from hostkeeper_decide.decide_types import Skip, Why
from hostkeeper_decide.services import Services
from hostkeeper_decide.testing import beat, digest, id, version

from hostkeeper_coordinator_fleet.core_read import convergence_of_def
from hostkeeper_coordinator_fleet.orders import Order, install_order_id
from hostkeeper_coordinator_fleet.testing import Rig, rig_of
from hostkeeper_coordinator_fleet.testing_calls import ask_typed, set_plain, why_of

comptime HK: StaticString = "hostkeeper"
comptime WEB: StaticString = "web"


def _deployed() -> List[String]:
    """What a 0.1.83 and a 0.1.92 daemon announce, in their order, and `target-v1` of a daemon of this release."""
    var out = List[String]()
    out.append(String("deferred-v1"))
    out.append(String("halt-v1"))
    out.append(String("heartbeat-v2"))
    out.append(String("forced-v1"))
    out.append(String("order-v1"))
    out.append(String("verdict-acks-v1"))
    out.append(String("grpc-v1"))
    out.append(String("install-v1"))
    out.append(String("abort-v1"))
    out.append(String("target-v1"))
    return out^


def _services(selector: String) raises -> Services:
    """hostkeeper and web on the role `daemon`, with `selector` lines under hostkeeper's entry."""
    return Services.parse(
        String('[[service]]\nname = "hostkeeper"\nroles = ["daemon"]\n', selector, '\n\n[[service]]\nname = "web"\nroles = ["daemon"]\n')
    )


def _rig(selector: String = "") raises -> Rig:
    """A rig past the quiet start running `_services` with no legacy service."""
    return rig_of(_services(selector), Optional[String]())


def _daemon(running: String, var services: List[ServiceBeat]) raises -> Heartbeat:
    """The heartbeat of a deployed daemon of version `running` that lists `services`."""
    var out = beat(running)
    out.agent_features = _deployed()
    out.agent = Optional[Agent](Agent(AgentName.parse(String(HK)).value().copy(), version(running)))
    out.services = Optional[List[ServiceBeat]](services^)
    return out^


def _entry(service: String, listed: String, last: Optional[UpdateResult]) raises -> ServiceBeat:
    """An entry of `service` at `listed`, healthy, with `last` as its last update."""
    var one = ServiceBeat(service.copy(), version(listed), Health.HEALTHY)
    one.last_update = last.copy()
    return one^


def _verdict(target: String, outcome: Outcome, order_try: UInt64) raises -> UpdateResult:
    """A verdict of `outcome` of the order of try `order_try` to `target`."""
    var out = UpdateResult(version(target), outcome)
    out.order_try = Optional[UInt64](order_try)
    return out^


def _refusal(target: String, reason: String) raises -> UpdateResult:
    """A refusal of an install of `target` for `reason`: failed, no phase, no class."""
    var out = UpdateResult(version(target), Outcome.FAILED)
    out.reason = Token.parse(reason)
    return out^


def _one(var item: ServiceBeat) -> List[ServiceBeat]:
    var out = List[ServiceBeat]()
    out.append(item^)
    return out^


def _none() -> List[ServiceBeat]:
    return List[ServiceBeat]()


def _counted_at(rig: Rig, service: String, host: String) raises -> Optional[String]:
    """The version the fleet counts `host` at for `service`."""
    var state = rig.core.fleet_state()
    var held = state.fleet.get_in(service, id(host))
    if held:
        return Optional[String](held.value().beat.version.as_str())
    return Optional[String]()


def _is_install(order: Optional[Order], service: String, to: String, order_try: UInt64) raises -> Bool:
    """Whether `order` is the install of `service` at `to` from the package of `digest(7)`, at `order_try`."""
    if not order:
        return False
    var got = order.value().copy()
    return (
        got.kind == Order.INSTALL
        and got.service == service
        and got.version.value().as_str() == to
        and got.digest == digest(7)
        and got.order_id == install_order_id(Digest.parse(digest(7)))
        and got.order_try == order_try
    )


def _converged(mut rig: Rig, service: String) raises -> Convergence:
    var def_ = rig.core.services.get(service).value().copy()
    return convergence_of_def(rig.core, rig.seams, def_)


def _ordered(mut rig: Rig) raises -> Optional[Order]:
    return ask_typed(rig, String("d1"), String("daemon"), _daemon(String("0.1.83"), _none())).order.copy()


# Proves: a fleet built by bootstrap that never self-updates is counted: a daemon the deb or the pkg installed lists no service
# `hostkeeper` (no package of it is installed), and the coordinator counted it `missing`, never at the version it runs. It is one
# of hostkeeper's hosts at its agent's version (0.1.83), the convergence leaves no host out (no `hosts` block), the service is
# in progress while the host is behind, and the host is ordered the install of the desired release, the order a daemon with no
# package of hostkeeper takes.
# Catches: a bootstrapped host counted `missing` and left out of the service, so that it never receives its own release.
def test_a_bootstrapped_host_runs_its_agents_service_at_the_agents_version_and_is_installed_it() raises:
    """A bootstrapped host runs its agent's service at the agent's version and is installed it."""
    var rig = _rig()
    set_plain(rig, String(HK), String("0.2.0"), 7)

    var told = ask_typed(rig, String("d1"), String("daemon"), _daemon(String("0.1.83"), _none()))
    assert_true(told.reply == ServiceReply.nothing())
    assert_true(_is_install(told.order, String(HK), String("0.2.0"), 1))
    assert_equal(_counted_at(rig, String(HK), String("d1")).value(), "0.1.83")
    var c = _converged(rig, String(HK))
    assert_true(c.state == State.IN_PROGRESS)
    assert_false(Bool(c.hosts))


# Proves: a selector that names the bootstrapped host's role counts it, with no host left out, the `hosts` block saying so, and
# the host is ordered the install.
# Catches: a selector that leaves the bootstrapped host `missing` (or `unmanaged`) and drops it from the service's hosts.
def test_a_selector_counts_a_bootstrapped_host_it_selects() raises:
    """A selector counts a bootstrapped host it selects."""
    var rig = _rig(String('[service.selector]\nroles = ["daemon"]\n'))
    set_plain(rig, String(HK), String("0.2.0"), 7)

    var told = ask_typed(rig, String("d1"), String("daemon"), _daemon(String("0.1.92"), _none()))
    assert_true(_is_install(told.order, String(HK), String("0.2.0"), 1))
    assert_equal(_counted_at(rig, String(HK), String("d1")).value(), "0.1.92")
    var c = _converged(rig, String(HK))
    assert_true(c.hosts.value() == HostCounts.none())


# Proves: an old daemon is not ordered, again and again, the update to the release it installed but cannot switch to: a daemon
# before the install of hostkeeper ran the self-update installs the package and keeps running its binary, and its `update` to
# the release `current` already names replaces no release, so its success is written at once and the binary never moves. After
# the install of 0.2.0 succeeded (its verdict reported), the daemon lists hostkeeper at 0.2.0 while its agent is 0.1.83: the
# host is counted at 0.1.83, is told nothing, and the gate says `unsupported`; the service stays in progress. The next release
# (0.3.0) is ordered as an update, one try past the install, which such a daemon runs as its self-update, since it replaces the
# release installed.
# Catches: an old daemon ordered again and again the release it installed already.
def test_an_agent_that_installed_its_release_without_running_it_waits_for_the_next() raises:
    """An agent that installed its release without running it waits for the next."""
    var rig = _rig()
    set_plain(rig, String(HK), String("0.2.0"), 7)

    var told = ask_typed(
        rig,
        String("d1"),
        String("daemon"),
        _daemon(String("0.1.83"), _one(_entry(String(HK), String("0.2.0"), Optional[UpdateResult](_verdict("0.2.0", Outcome.SUCCEEDED, 1))))),
    )
    assert_true(told.reply == ServiceReply.nothing())
    assert_false(Bool(told.order))
    assert_true(why_of(rig, String(HK), String("d1")).value() == Why.skip(Skip.UNSUPPORTED))
    assert_equal(_counted_at(rig, String(HK), String("d1")).value(), "0.1.83")
    assert_true(_converged(rig, String(HK)).state == State.IN_PROGRESS)

    set_plain(rig, String(HK), String("0.3.0"), 7)
    var next = ask_typed(
        rig,
        String("d1"),
        String("daemon"),
        _daemon(String("0.1.83"), _one(_entry(String(HK), String("0.2.0"), Optional[UpdateResult](_verdict("0.2.0", Outcome.SUCCEEDED, 1))))),
    )
    assert_true(next.reply == ServiceReply.update(Optional[String](String(HK)), version("0.3.0")))
    assert_equal(next.answer_try.value(), 2)


# Proves: an old daemon is not taken for one that installed its release when its last verdict is of another release or is no
# success: a daemon whose agent runs 0.1.83 and lists hostkeeper at 0.2.0 after a verdict of 0.1.9, succeeded or failed, is still
# ordered the update to 0.2.0.
# Catches: an old daemon held back by a verdict that is not the install of the desired release.
def test_a_verdict_of_another_release_or_no_success_does_not_hold_an_old_daemon() raises:
    """A verdict of another release or no success does not hold an old daemon."""
    var outcomes = List[Outcome]()
    outcomes.append(Outcome.SUCCEEDED)
    outcomes.append(Outcome.FAILED)
    for i in range(len(outcomes)):
        var rig = _rig()
        set_plain(rig, String(HK), String("0.2.0"), 7)
        var told = ask_typed(
            rig,
            String("d1"),
            String("daemon"),
            _daemon(String("0.1.83"), _one(_entry(String(HK), String("0.2.0"), Optional[UpdateResult](_verdict("0.1.9", outcomes[i], 1))))),
        )
        assert_true(told.reply == ServiceReply.update(Optional[String](String(HK)), version("0.2.0")))


# Proves: a host is counted at the version of the binary that runs, not of the package its daemon lists (after a self-update
# fell back, or before an old daemon switched), and the rule of the agent's own service is applied to no other service: a daemon
# whose agent runs 0.2.0 and lists hostkeeper at 0.2.0 is up to date, one whose agent runs 0.1.83 and lists it at 0.2.0 with no
# verdict is counted at 0.1.83 and ordered the update, and `web`, listed at 1.0 with a succeeded install of 2.0 on the same
# host, is counted at 1.0 and ordered its update.
# Catches: a host counted at the version of the package its daemon lists, and the agent's rule applied to another service.
def test_the_agents_own_service_is_counted_at_the_agents_version_and_no_other() raises:
    """The agent's own service is counted at the agent's version and no other."""
    var rig = _rig()
    set_plain(rig, String(HK), String("0.2.0"), 7)
    set_plain(rig, String(WEB), String("2.0"), 7)

    var both = List[ServiceBeat]()
    both.append(_entry(String(HK), String("0.2.0"), Optional[UpdateResult]()))
    both.append(_entry(String(WEB), String("2.0"), Optional[UpdateResult]()))
    var first = ask_typed(rig, String("d1"), String("daemon"), _daemon(String("0.2.0"), both^))
    assert_true(first.reply == ServiceReply.nothing())
    assert_true(why_of(rig, String(HK), String("d1")).value() == Why.skip(Skip.UP_TO_DATE))

    var second = ask_typed(
        rig,
        String("d2"),
        String("daemon"),
        _daemon(String("0.1.83"), _one(_entry(String(HK), String("0.2.0"), Optional[UpdateResult]()))),
    )
    assert_true(second.reply == ServiceReply.update(Optional[String](String(HK)), version("0.2.0")))
    assert_equal(_counted_at(rig, String(HK), String("d2")).value(), "0.1.83")

    rig.at(2_000 + ORDER_AGE * 10)
    # d2 reports its update done (a silent ordered host would keep the farm's one slot) and then goes silent, which ends its
    # bake's hold on the farm.
    var done = ask_typed(
        rig,
        String("d2"),
        String("daemon"),
        _daemon(String("0.2.0"), _one(_entry(String(HK), String("0.2.0"), Optional[UpdateResult]()))),
    )
    assert_true(done.reply == ServiceReply.nothing())
    rig.at(2_000 + ORDER_AGE * 10 + DOWN_AFTER)
    var third = ask_typed(
        rig,
        String("d3"),
        String("daemon"),
        _daemon(
            String("0.1.83"),
            _one(_entry(String(WEB), String("1.0"), Optional[UpdateResult](_verdict("2.0", Outcome.SUCCEEDED, 1)))),
        ),
    )
    assert_equal(_counted_at(rig, String(WEB), String("d3")).value(), "1.0")
    assert_true(third.reply == ServiceReply.update(Optional[String](String(WEB)), version("2.0")))


# Proves: an install is not ordered at a try the host already holds, for ever: a host that never reports a verdict of an install
# (refused `try_conflict` because its step record holds try 1 of an earlier install, for a service its heartbeat does not list)
# was ordered the next install at try 1 again, since the coordinator numbered tries from verdicts it heard only. An order asked
# again within `ORDER_AGE` keeps its try; once it aged out with no word, the next is one try past it; and an order replaced by
# one of another version (a new desired version while the first is outstanding) is one past it too.
# Catches: an install ordered at a try the host already holds, for ever.
def test_an_order_with_no_verdict_is_followed_one_try_past_it() raises:
    """An order with no verdict is followed one try past it."""
    var rig = _rig()
    set_plain(rig, String(HK), String("0.2.0"), 7)

    assert_true(_is_install(_ordered(rig), String(HK), String("0.2.0"), 1))
    assert_true(_is_install(_ordered(rig), String(HK), String("0.2.0"), 1))
    rig.at(2_000 + ORDER_AGE)
    assert_true(_is_install(_ordered(rig), String(HK), String("0.2.0"), 2))

    set_plain(rig, String(HK), String("0.2.1"), 7)
    assert_true(_is_install(_ordered(rig), String(HK), String("0.2.1"), 3))


# Proves: an install refused `already_installed` is not counted a failed update of a host that runs the desired version: a
# daemon that lists its own service present at that version, with the refusal as its last update, is ordered nothing, up to
# date, and the service converged.
# Catches: an `already_installed` refusal counted as a failure of a host that already runs the release.
def test_an_already_installed_refusal_at_the_desired_version_is_no_failure_of_the_host() raises:
    """An `already_installed` refusal at the desired version is no failure of the host."""
    var rig = _rig()
    set_plain(rig, String(HK), String("0.2.0"), 7)
    var refused = _entry(String(HK), String("0.2.0"), Optional[UpdateResult](_refusal("0.2.0", "already_installed")))

    var told = ask_typed(rig, String("d1"), String("daemon"), _daemon(String("0.2.0"), _one(refused^)))

    assert_true(told.reply == ServiceReply.nothing())
    assert_false(Bool(told.order))
    assert_true(why_of(rig, String(HK), String("d1")).value() == Why.skip(Skip.UP_TO_DATE))
    assert_true(_converged(rig, String(HK)).state == State.CONVERGED)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
