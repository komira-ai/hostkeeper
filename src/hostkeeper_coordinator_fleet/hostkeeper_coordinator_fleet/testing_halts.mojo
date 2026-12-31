# =============================================================================
# testing_halts.mojo -- builders the halt, reconcile and clear-record tests share.
# =============================================================================
#
# Test support, as testing.mojo is: services, hosts, heartbeats and reports of the halt rules (halt.mojo, halt_heal.mojo) and of
# the rollback (reconcile.mojo). Nothing here is a Rust file's; the Rust tests build the same hosts through the coordinator's
# rig (`halt_support`, `rollback_support`).
# =============================================================================

from hostkeeper_wire import Health, Heartbeat, HostId, LocalHalt, Outcome, Phase, Platform, ServiceBeat, Token, UpdateResult

from hostkeeper_decide.consts import HEARTBEAT_V2
from hostkeeper_decide.fleet import Fleet
from hostkeeper_decide.host import Node
from hostkeeper_decide.services import Services
from hostkeeper_decide.testing import version

comptime WEB_SERVICES: StaticString = """[[service]]
name = "web"
roles = ["daemon"]
"""
"""A rollout file of one service, `web`, on the daemon role."""

comptime AUTOMATIC_WEB: StaticString = """[[service]]
name = "web"
roles = ["daemon"]
rollback = "automatic"
"""
"""`web` with the automatic rollback and its default threshold."""


def web_services() raises -> Services:
    """The services of `WEB_SERVICES`."""
    return Services.parse(String(WEB_SERVICES))


def daemon_node(now: Int) -> Node:
    """The node of a daemon host heard at `now`: its heartbeat lists `web`, so `web` counts it among its hosts."""
    var node = Node("daemon", Platform.LINUX_X86_64, now)
    node.features.append(String(HEARTBEAT_V2))
    node.announced.put(String("web"), Health.HEALTHY)
    return node^


def halting(target: String, reason: String) raises -> UpdateResult:
    """A failed update of `web` to `target` in the `halt` phase, for the check `reason`; no reason when it is empty."""
    var report = UpdateResult(version(target), Outcome.FAILED)
    report.phase = Optional[Phase](Phase.HALT)
    if reason.byte_length() > 0:
        report.reason = Token.parse(reason)
    return report^


def _listed(var one: ServiceBeat) -> List[ServiceBeat]:
    var out = List[ServiceBeat]()
    out.append(one^)
    return out^


def web_says(version_text: String, last: Optional[UpdateResult], health: Health) raises -> Heartbeat:
    """A heartbeat that lists `web` alone: it runs `version_text`, is `health`, with `last` behind it."""
    var one = ServiceBeat(String("web"), version(version_text), health)
    one.last_update = last.copy()
    var beat = Heartbeat(Platform.LINUX_X86_64, version(version_text), health)
    beat.services = Optional[List[ServiceBeat]](_listed(one^))
    return beat^


def web_holds(version_text: String, last: Optional[UpdateResult], generation: UInt64) raises -> Heartbeat:
    """A heartbeat that lists `web` held by a halt of its own at `generation`."""
    var one = ServiceBeat(String("web"), version(version_text), Health.HEALTHY)
    one.last_update = last.copy()
    one.local_halt = Optional[LocalHalt](LocalHalt(Optional[Token](), generation, Optional[UInt64]()))
    var beat = Heartbeat(Platform.LINUX_X86_64, version(version_text), Health.HEALTHY)
    beat.services = Optional[List[ServiceBeat]](_listed(one^))
    return beat^
