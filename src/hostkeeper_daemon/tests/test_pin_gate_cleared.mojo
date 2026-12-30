# =============================================================================
# test_pin_gate_cleared.mojo -- what happens to a pin after the `force` the gate let through: removed when the force ran to a
# verdict of its own, and left when it was refused, stopped without a verdict, or answered from the record as a resend.
# =============================================================================
#
# The port of `cleared` of crates/hostkeeper-daemon/src/pin.rs (lines 177-243). The Rust tests of the pin (ported in test_pin.mojo)
# run whole orders through the daemon; these call `cleared` on its own with each kind of reply, so that the answers that leave the
# pin are asserted as the one that removes it is.
#
# Not ported: none.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_config.names import ServiceName, Version
from hostkeeper_hook import Verdict

from hostkeeper_daemon.pin import Look, look, path
from hostkeeper_daemon.pin import write as write_pin
from hostkeeper_daemon.pin_gate import cleared
from hostkeeper_daemon.refusal import Refusal
from hostkeeper_daemon.reply import Reply
from hostkeeper_daemon.testing_assert import name
from hostkeeper_daemon.testing_host import StdHost


def _pinned(state: String, service: ServiceName) -> Bool:
    """Whether `service` is pinned at `2.0.0` now."""
    var looked = look(path(state, service))
    return looked.kind == Look.PINNED and looked.version.value().as_str() == "2.0.0"


# Proves a pin stays after a `force` that was refused, one that was interrupted before a verdict, one still running, and one
# answered from the record as a resend, and goes after one that ran to a verdict of its own. Catches a pin removed for a force that
# did not run, which would hand the service back to the coordinator over an operator's hold.
def test_a_pin_stays_unless_the_force_ran_to_a_verdict_of_its_own() raises:
    var host = StdHost.new("pin-gate-cleared")
    var daemon = host.daemon()
    var web = name("web")
    var state = daemon.ctx.dirs.state.copy()
    write_pin(state, web, Version.parse("2.0.0"))
    assert_true(_pinned(state, web))

    var stays = List[Reply]()
    stays.append(Reply.refused(Refusal.BUSY, "busy"))
    stays.append(Reply.interrupted(Refusal.BUSY, "stopped"))
    stays.append(Reply.running())
    stays.append(Reply.finished(Verdict.succeeded(False), Optional[String](), True))
    for i in range(len(stays)):
        cleared(daemon.ctx, Optional[ServiceName](web.copy()), stays[i])
        assert_true(_pinned(state, web), String(stays[i]))

    cleared(daemon.ctx, Optional[ServiceName](), Reply.finished(Verdict.succeeded(False), Optional[String](), False))
    assert_true(_pinned(state, web), "no service to clear")

    cleared(daemon.ctx, Optional[ServiceName](web.copy()), Reply.finished(Verdict.succeeded(False), Optional[String](), False))
    assert_equal(look(path(state, web)).kind, Look.ABSENT)
    _ = host^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
