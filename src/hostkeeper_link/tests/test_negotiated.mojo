# =============================================================================
# test_negotiated.mojo -- the link that takes the route the coordinator's last reply advertised.
# =============================================================================
#
# The port of the negotiated tests of crates/hostkeeper-link/src/negotiated.rs and tests/heartbeat/grpc.rs: the first
# heartbeat goes over JSON; gRPC is used only after an Ok reply advertised `grpc-v1`; a gRPC transport error sends the same beat
# over JSON at once; a transport error of the JSON route turns gRPC off; every other error changes nothing. The two routes are
# `FakeLink`s that record their calls.
# =============================================================================

from hostkeeper_config import Version
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_link._errors import ErrorKind
from hostkeeper_link.beat import Heartbeat, Platform, ServiceFacts
from hostkeeper_link.fakes import FakeLink, error_of, identity
from hostkeeper_link.names import Reason
from hostkeeper_link.negotiated import NegotiatedLink
from hostkeeper_link.order import Reply
from hostkeeper_link.ports import LinkError, ReplyFault, TrustFault, Unsendable
from hostkeeper_link.words import Feature


def _beat(sent: UInt64) raises -> Heartbeat:
    return Heartbeat(Platform.LINUX_X86_64, Version.parse("0.9.0"), List[Feature](), List[ServiceFacts](), sent)


def _advertising() -> Reply:
    var reply = Reply()
    reply.features.append(Feature.GRPC_V1)
    return reply^


def _transport() -> LinkError:
    return LinkError.transport(ErrorKind.CONNECTION_REFUSED)


struct _Rig(Movable):
    var json: FakeLink
    var grpc: FakeLink
    var link: NegotiatedLink[FakeLink, FakeLink]

    def __init__(out self):
        self.json = FakeLink()
        self.grpc = FakeLink()
        self.link = NegotiatedLink[FakeLink, FakeLink](self.json.copy(), self.grpc.copy())

    def beat(mut self, sent: UInt64) raises -> Bool:
        """Sends one heartbeat; whether it was answered."""
        try:
            _ = self.link.heartbeat(identity("a"), _beat(sent))
        except:
            return False
        return True


# Proves gRPC is used only after a reply advertised grpc-v1 and for as long as every reply does: the first beat is JSON, the
# next beats follow the last reply. Catches gRPC tried before the coordinator said it serves it, or kept after it stopped saying so.
def test_grpc_is_used_only_after_the_reply_advertised_grpc_v1() raises:
    var rig = _Rig()
    rig.json.answer(_advertising())
    rig.grpc.answer(_advertising())
    rig.grpc.answer(Reply())
    rig.json.answer(Reply())
    assert_false(rig.link.uses_grpc())
    assert_true(rig.beat(1))
    assert_equal(len(rig.json.calls()), 1)
    assert_equal(len(rig.grpc.calls()), 0)
    assert_true(rig.link.uses_grpc())
    assert_true(rig.beat(2))
    assert_equal(len(rig.grpc.calls()), 1)
    assert_equal(len(rig.json.calls()), 1)
    assert_true(rig.link.uses_grpc())
    assert_true(rig.beat(3))
    assert_equal(len(rig.grpc.calls()), 2)
    assert_false(rig.link.uses_grpc())
    assert_true(rig.beat(4))
    assert_equal(len(rig.json.calls()), 2)
    assert_equal(len(rig.grpc.calls()), 2)
    assert_equal(rig.json.beats()[1].sent_unix, UInt64(4))


# Proves a gRPC transport error sends the same beat over JSON at once, and the reply of that decides the route. Catches a beat
# lost with a down gRPC route, or a different beat sent.
def test_a_grpc_transport_error_resends_the_same_beat_over_json_at_once() raises:
    var rig = _Rig()
    rig.json.answer(_advertising())
    assert_true(rig.beat(1))
    rig.grpc.refuse(_transport())
    rig.json.answer(Reply())
    assert_true(rig.beat(2))
    assert_equal(len(rig.grpc.calls()), 1)
    assert_equal(len(rig.json.calls()), 2)
    assert_equal(rig.json.beats()[1].sent_unix, UInt64(2))
    assert_equal(rig.grpc.beats()[0].sent_unix, UInt64(2))
    assert_false(rig.link.uses_grpc())


# Proves a transport error of the JSON route turns gRPC off. Catches a route kept for a coordinator that cannot be reached.
def test_a_json_transport_error_sets_use_grpc_false() raises:
    var rig = _Rig()
    rig.json.answer(_advertising())
    assert_true(rig.beat(1))
    assert_true(rig.link.uses_grpc())
    rig.grpc.refuse(_transport())
    rig.json.refuse(_transport())
    assert_false(rig.beat(2))
    assert_false(rig.link.uses_grpc())


# Proves any other error changes nothing, over either route: the route in use stays and the error reaches the caller. Catches a
# refusal or a bad reply read as a reason to change route.
def test_other_errors_change_nothing() raises:
    var errors = List[LinkError]()
    errors.append(LinkError.refused(Reason.new("forbidden")))
    errors.append(LinkError.bad_reply(ReplyFault.MALFORMED))
    errors.append(LinkError.untrusted(TrustFault.SERVER_CERTIFICATE))
    errors.append(LinkError.unsendable_fact(Unsendable.bytes(1)))
    for i in range(len(errors)):
        var rig = _Rig()
        rig.json.refuse(errors[i].copy())
        var failed = error_of(rig.link, identity("a"), _beat(1))
        assert_true(failed and failed.value() == errors[i])
        assert_false(rig.link.uses_grpc())
        var on = _Rig()
        on.json.answer(_advertising())
        assert_true(on.beat(1))
        on.grpc.refuse(errors[i].copy())
        var again = error_of(on.link, identity("a"), _beat(2))
        assert_true(again and again.value() == errors[i])
        assert_true(on.link.uses_grpc())
        assert_equal(len(on.json.calls()), 1)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
