# =============================================================================
# test_answer_bytes.mojo: the coordinator's answer to a heartbeat encodes,
# through komira's proto_codec, to the bytes prost writes for it in Rust, and
# an order whose verb this schema does not have reads as an order with no verb.
#
# The fixture is crates/hostkeeper-proto/tests/fixtures/agent_wire.hex, which
# the Rust tests of crates/hostkeeper-proto/tests/agent_wire.rs hold prost to:
# so this answer, as a Mojo coordinator sends it, is the one a Rust coordinator
# sends, byte for byte, and a Mojo daemon reads an answer of a newer coordinator as
# the Rust daemon reads it.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from proto_codec import decode_proto, encode_proto

from hostkeeper_proto.agent import (
    HeartbeatResponse,
    HostFacts,
    OperatorKeys,
    Order,
    Update,
    VerdictAck,
)

comptime GOLDEN = "golden/agent_wire.hex"

# The case of `Order.verb` that `update` sets: the arms are numbered from 1 in
# the order agent.proto declares them, 0 being no verb.
comptime VERB_UPDATE = 1


@fieldwise_init
struct _Entry(Copyable, Movable):
    """One entry of the fixture: its name and its bytes."""

    var name: String
    var bytes: List[UInt8]


def _hex_digit(c: UInt8) raises -> Int:
    var n = Int(c)
    if n >= ord("0") and n <= ord("9"):
        return n - ord("0")
    if n >= ord("a") and n <= ord("f"):
        return n - ord("a") + 10
    if n >= ord("A") and n <= ord("F"):
        return n - ord("A") + 10
    raise Error(String("not a hex digit: ") + chr(n))


def _golden(path: String) raises -> List[_Entry]:
    """The entries of the fixture `path`, as crates/hostkeeper-proto reads it
    (tests/agent_wire.rs): an entry starts at a line `Name:`, the hex pairs
    after the colon and on the lines below it, up to the next entry, are its
    bytes, and what follows `#` on a line is a comment."""
    var text: String
    with open(path, "r") as f:
        text = f.read()
    var b = text.as_bytes()
    var n = len(b)
    var entries = List[_Entry]()
    var i = 0
    while i < n:
        var end = i
        while end < n and Int(b[end]) != ord("\n"):
            end += 1
        var stop = i
        while stop < end and Int(b[stop]) != ord("#"):
            stop += 1
        var start = i
        for k in range(i, stop):
            if Int(b[k]) == ord(":"):
                var name = String()
                for c in range(i, k):
                    if Int(b[c]) != ord(" "):
                        name += chr(Int(b[c]))
                entries.append(_Entry(name^, List[UInt8]()))
                start = k + 1
                break
        var high = -1
        for k in range(start, stop):
            var c = Int(b[k])
            if c == ord(" ") or c == ord("\t") or c == ord("\r"):
                if high >= 0:
                    raise Error(String("half a byte in ") + path)
                continue
            if len(entries) == 0:
                raise Error(String("bytes before the first entry of ") + path)
            if high < 0:
                high = _hex_digit(b[k])
            else:
                entries[len(entries) - 1].bytes.append(UInt8(high * 16 + _hex_digit(b[k])))
                high = -1
        if high >= 0:
            raise Error(String("half a byte in ") + path)
        i = end + 1
    return entries^


def _entry(name: String) raises -> List[UInt8]:
    var entries = _golden(GOLDEN)
    for i in range(len(entries)):
        if entries[i].name == name:
            return entries[i].bytes.copy()
    raise Error(String("no entry ") + name + " in " + GOLDEN)


def _strings(a: String) -> List[String]:
    var out = List[String]()
    out.append(a)
    return out^


def _answer() -> HeartbeatResponse:
    """The answer of the entry `HeartbeatResponse`, as the Rust test builds it:
    an update order, a clear generation, an acknowledged verdict, the host's
    facts and the operator keys."""
    var halts = Dict[String, UInt64]()
    halts["hello"] = 4
    var acks = List[VerdictAck]()
    acks.append(VerdictAck(String("hello"), String("o-1"), UInt64(2)))
    var labels = Dict[String, String]()
    labels["rack"] = "r1"
    return HeartbeatResponse(
        Optional[Order](
            Order(
                String("o-2"),  # order_id
                UInt64(1),  # try
                VERB_UPDATE,
                Optional[Update](
                    Update(String("hello"), String("2.1"), String("sha256:aa"), String("sha256:bb"), None)
                ),
                None,  # install
                None,  # force_rollback
                None,  # force
                None,  # uninstall
                None,  # abort
                None,  # clear_halt
                None,  # clear_record
                None,  # maintain
            )
        ),
        _strings("halt-v1"),  # features
        halts^,
        acks^,
        None,  # repositories
        Optional[HostFacts](HostFacts(UInt64(5), String("host-1"), String("lab"), labels^)),
        Optional[OperatorKeys](
            OperatorKeys(String("sha256:cc"), _strings("ssh-ed25519 AAAAC3NzaC1lZDI1NTE5"))
        ),
        None,  # prerequisites
        None,  # ssh
        _strings("hello"),  # health_written
    )


def test_an_answer_is_the_rust_bytes() raises:
    assert_equal(encode_proto(_answer()), _entry("HeartbeatResponse"))


def test_the_rust_answer_reads_back() raises:
    var decoded = decode_proto[HeartbeatResponse](_entry("HeartbeatResponse"))
    var order = decoded.order.value().copy()
    assert_equal(order.order_id, "o-2")
    assert_equal(order.try_, UInt64(1))
    assert_equal(order._oneof0_case, VERB_UPDATE)
    var update = order.update.value().copy()
    assert_equal(update.service, "hello")
    assert_equal(update.version, "2.1")
    assert_equal(update.package_digest, "sha256:aa")
    assert_equal(update.index_digest, "sha256:bb")
    assert_false(Bool(update.target))
    assert_false(Bool(order.install))
    assert_equal(len(decoded.features), 1)
    assert_equal(decoded.features[0], "halt-v1")
    assert_equal(len(decoded.halt_generations), 1)
    assert_equal(decoded.halt_generations["hello"], UInt64(4))
    assert_equal(len(decoded.acks), 1)
    assert_equal(decoded.acks[0].service, "hello")
    assert_equal(decoded.acks[0].order_id, "o-1")
    assert_equal(decoded.acks[0].order_try, UInt64(2))
    assert_false(Bool(decoded.repositories))
    var facts = decoded.facts.value().copy()
    assert_equal(facts.generation, UInt64(5))
    assert_equal(facts.host_id, "host-1")
    assert_equal(facts.host_group, "lab")
    assert_equal(facts.labels["rack"], "r1")
    assert_equal(decoded.operator_keys.value().digest, "sha256:cc")
    assert_equal(decoded.operator_keys.value().keys[0], "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5")
    assert_false(Bool(decoded.prerequisites))
    assert_false(Bool(decoded.ssh))
    assert_equal(len(decoded.health_written), 1)
    assert_equal(decoded.health_written[0], "hello")
    # Read and written again, it is the same bytes.
    assert_equal(encode_proto(decoded), _entry("HeartbeatResponse"))


def test_an_unknown_verb_reads_as_no_verb() raises:
    # Field 12 of `Order`, which a newer coordinator might add as a verb: the
    # order is read with its id and try and no verb, so the daemon runs
    # nothing for it, and the rest of the answer is read.
    var decoded = decode_proto[HeartbeatResponse](_entry("HeartbeatResponseUnknownVerb"))
    var order = decoded.order.value().copy()
    assert_equal(order.order_id, "o-3")
    assert_equal(order.try_, UInt64(1))
    assert_equal(order._oneof0_case, 0)
    assert_false(Bool(order.update))
    assert_false(Bool(order.maintain))
    assert_equal(len(decoded.features), 1)
    assert_equal(decoded.features[0], "halt-v1")


def main() raises:
    test_an_answer_is_the_rust_bytes()
    test_the_rust_answer_reads_back()
    test_an_unknown_verb_reads_as_no_verb()
    print("test_answer_bytes: PASS")
