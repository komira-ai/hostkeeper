# =============================================================================
# test_router.mojo -- router mode: what is learned from the clients' broadcasts, and that nothing is ever sent.
# =============================================================================
#
# The port of crates/hostkeeper-pxe-packets/tests/packets/router.rs (a_selecting_request_yields_its_address_mac_and_architecture,
# a_request_with_no_option_93_takes_the_architecture_of_its_discover, an_init_reboot_request_is_learned,
# a_request_option_93_wins_over_the_discover, a_request_with_no_option_93_and_no_discover_yields_no_architecture,
# a_request_with_no_option_50_yields_nothing, the_last_request_for_an_address_holds_it,
# learning_is_bounded_and_drops_the_oldest_first, router_mode_never_sends_a_packet). The bound test sends the same 4096 DISCOVERs and
# 4096 REQUESTs the Rust test sends. No file is read.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire import Platform

from hostkeeper_pxe_packets.arch import ClientArch
from hostkeeper_pxe_packets.dhcp import DhcpService, Ignored, Mode, Outcome, Port
from hostkeeper_pxe_packets.dhcp_learn import MAX_LEARNED, Lease
from hostkeeper_pxe_packets.dhcp_packet import MessageType
from hostkeeper_pxe_packets.ipv4 import Ipv4
from hostkeeper_pxe_packets.mac import Mac
from hostkeeper_pxe_packets.testkit import (
    INFORM,
    REQUEST,
    DhcpClient,
    answers,
    bs,
    both_sets,
    enrolled,
    http_class,
    offered,
    pxe_class,
    recorded,
    service,
    zeros,
)


@fieldwise_init
struct _Learned(Copyable, Movable):
    var outcomes: List[Outcome]
    var dhcp: DhcpService


def _send(mut dhcp: DhcpService, packet: DhcpClient) raises -> Outcome:
    return dhcp.on_packet(Port.DHCP, packet.bytes(), answers(Optional[Platform]()), both_sets())


def _learn(packets: List[DhcpClient]) raises -> _Learned:
    """What router mode makes of `packets`, in order, on the DHCP port."""
    var dhcp = service(Mode.ROUTER)
    var outcomes = List[Outcome]()
    for i in range(len(packets)):
        outcomes.append(_send(dhcp, packets[i]))
    return _Learned(outcomes^, dhcp^)


def _arch(value: Int) -> Optional[ClientArch]:
    return Optional[ClientArch](ClientArch.new(value))


def _lease(address: Ipv4, mac: Mac, arch: Optional[ClientArch]) -> Lease:
    return Lease(address, mac, arch)


def _one(packet: DhcpClient) -> List[DhcpClient]:
    var packets = List[DhcpClient]()
    packets.append(packet.copy())
    return packets^


def test_a_selecting_request_yields_its_address_mac_and_architecture() raises:
    """Proves a selecting REQUEST yields the lease of its address, its MAC and its option 93 architecture, which the
    service then gives for that address and for no other. Catches a lease filed under another address."""
    var request = DhcpClient.selecting(recorded()).plus(93, bs(0, 11))
    var learned = _learn(_one(request))
    var lease = _lease(offered(), recorded(), _arch(11))
    assert_equal(len(learned.outcomes), 1)
    assert_equal(learned.outcomes[0], Outcome.of_lease(lease.copy()))
    assert_equal(learned.dhcp.lease(offered()).value(), lease)
    assert_false(Bool(learned.dhcp.lease(Ipv4.of(192, 0, 2, 78))))


def test_a_request_with_no_option_93_takes_the_architecture_of_its_discover() raises:
    """Proves a REQUEST with no option 93 takes the architecture of the last DISCOVER with its `chaddr` that stated one,
    and another MAC's DISCOVER does not count. Catches a DISCOVER with no architecture that clears the one before it,
    and an architecture taken from another client."""
    var packets = List[DhcpClient]()
    packets.append(DhcpClient.discover(recorded(), pxe_class(), 9))
    packets.append(DhcpClient.discover(recorded(), pxe_class(), 11))
    packets.append(DhcpClient.discover(recorded(), pxe_class(), 7).without(93))
    packets.append(DhcpClient.discover(enrolled(), pxe_class(), 9))
    packets.append(DhcpClient.selecting(recorded()))
    var learned = _learn(packets)
    assert_equal(learned.outcomes[0], Outcome.discover(recorded(), _arch(9)))
    assert_equal(learned.outcomes[1], Outcome.discover(recorded(), _arch(11)))
    assert_equal(learned.outcomes[2], Outcome.discover(recorded(), Optional[ClientArch]()))
    assert_equal(learned.outcomes[3], Outcome.discover(enrolled(), _arch(9)))
    var want = _lease(offered(), recorded(), _arch(11))
    assert_equal(learned.outcomes[4], Outcome.of_lease(want.copy()))
    assert_equal(learned.dhcp.lease(offered()).value(), want)


def test_an_init_reboot_request_is_learned() raises:
    """Proves a REQUEST in the INIT-REBOOT state (option 50, no server identifier) is learned as a selecting one is: the
    client takes that address unless the router refuses it. Catches an INIT-REBOOT REQUEST that teaches nothing."""
    var request = DhcpClient.selecting(recorded()).without(54).plus(93, bs(0, 9))
    var learned = _learn(_one(request))
    var want = _lease(offered(), recorded(), _arch(9))
    assert_equal(learned.outcomes[0], Outcome.of_lease(want.copy()))
    assert_equal(learned.dhcp.lease(offered()).value(), want)


def test_a_request_option_93_wins_over_the_discover() raises:
    """Proves a REQUEST's own option 93 wins over its DISCOVER's. Catches the older architecture kept."""
    var packets = List[DhcpClient]()
    packets.append(DhcpClient.discover(recorded(), http_class(), 16))
    packets.append(DhcpClient.selecting(recorded()).plus(93, bs(0, 19)))
    var learned = _learn(packets)
    assert_equal(
        learned.outcomes[1],
        Outcome.of_lease(_lease(offered(), recorded(), Optional[ClientArch](ClientArch.ARM64_UEFI_HTTP))),
    )


def test_a_request_with_no_option_93_and_no_discover_yields_no_architecture() raises:
    """Proves a REQUEST with no option 93 and no DISCOVER before it yields a lease with no architecture. Catches an
    architecture invented for a client that stated none."""
    var learned = _learn(_one(DhcpClient.selecting(recorded())))
    var want = _lease(offered(), recorded(), Optional[ClientArch]())
    assert_equal(learned.outcomes[0], Outcome.of_lease(want.copy()))
    assert_equal(learned.dhcp.lease(offered()).value(), want)


def test_a_request_with_no_option_50_yields_nothing() raises:
    """Proves a REQUEST with no option 50 (a renewal from its own address) teaches nothing and is ignored for naming no
    address. Catches a lease taught from the `ciaddr` of a renewal."""
    var renewal = DhcpClient(REQUEST, recorded()).plus(93, bs(0, 7))
    renewal.ciaddr = offered()
    var learned = _learn(_one(renewal))
    assert_equal(learned.outcomes[0], Outcome.of_ignored(Ignored.no_address(recorded())))
    assert_false(Bool(learned.dhcp.lease(offered())))


def test_the_last_request_for_an_address_holds_it() raises:
    """Proves an address the router gives again to another client is that client's, with the architecture that client
    stated (none here), not the earlier lease's. Catches the first client's lease kept, or its architecture inherited."""
    var packets = List[DhcpClient]()
    packets.append(DhcpClient.selecting(recorded()).plus(93, bs(0, 7)))
    packets.append(DhcpClient.selecting(enrolled()))
    var learned = _learn(packets)
    assert_equal(
        learned.dhcp.lease(offered()).value(), _lease(offered(), enrolled(), Optional[ClientArch]())
    )


def _address(n: Int) -> Ipv4:
    return Ipv4(0xC0000200 + n)


def _mac(n: Int) -> Mac:
    return Mac.of(0x02, 0, (n // 16777216) % 256, (n // 65536) % 256, (n // 256) % 256, n % 256)


def _request_for(n: Int) -> DhcpClient:
    return DhcpClient.selecting(_mac(n)).without(50).plus(50, _address(n).octets())


def test_learning_is_bounded_and_drops_the_oldest_first() raises:
    """Proves a run keeps at most `MAX_LEARNED` addresses and MACs: past that the one learned longest ago goes, the newest
    stays, and one learned again counts as new. Catches memory that grows without bound under a flood of made-up
    addresses, and a flood that stops a real client being learned."""
    var dhcp = service(Mode.ROUTER)
    for n in range(MAX_LEARNED):
        _ = _send(dhcp, DhcpClient.discover(_mac(n), pxe_class(), 11))
        _ = _send(dhcp, _request_for(n))
    # Learned again, the first is now the newest; one more pushes out the second.
    _ = _send(dhcp, DhcpClient.discover(_mac(0), pxe_class(), 11))
    _ = _send(dhcp, _request_for(0))
    var last = MAX_LEARNED
    _ = _send(dhcp, DhcpClient.discover(_mac(last), pxe_class(), 11))
    _ = _send(dhcp, _request_for(last))
    assert_false(Bool(dhcp.lease(_address(1))), "the oldest address is dropped")
    assert_equal(dhcp.lease(_address(0)).value().mac, _mac(0), "address 0 is kept")
    assert_equal(dhcp.lease(_address(2)).value().mac, _mac(2), "address 2 is kept")
    assert_equal(dhcp.lease(_address(last)).value().mac, _mac(last), "address 4096 is kept")
    # The second MAC's DISCOVER was dropped too: a REQUEST from it now learns no architecture.
    var got = _send(dhcp, _request_for(1))
    assert_equal(got, Outcome.of_lease(_lease(_address(1), _mac(1), Optional[ClientArch]())))
    got = _send(dhcp, _request_for(3))
    assert_equal(got, Outcome.of_lease(_lease(_address(3), _mac(3), _arch(11))))


def test_router_mode_never_sends_a_packet() raises:
    """Proves no input of the proxy-mode and router-mode tests, on either port, in router mode, is ever answered, and the
    proxyDHCP port, which router mode does not use, is ignored and teaches nothing either. Catches a router-mode server
    that sends DHCP packets, which guarding drops at best and which fight the router at worst."""
    var relayed = DhcpClient.discover(recorded(), pxe_class(), 7)
    relayed.giaddr = Ipv4.of(198, 51, 100, 1)
    var packets = List[DhcpClient]()
    packets.append(DhcpClient.discover(recorded(), pxe_class(), 7))
    packets.append(DhcpClient.discover(recorded(), http_class(), 16))
    packets.append(DhcpClient.discover(recorded(), pxe_class(), 0))
    packets.append(DhcpClient.discover(recorded(), pxe_class(), 10))
    packets.append(DhcpClient.discover(enrolled(), pxe_class(), 11))
    packets.append(DhcpClient.discover(recorded(), pxe_class(), 7).without(60))
    packets.append(DhcpClient.proxy_request(recorded(), pxe_class(), 7))
    packets.append(DhcpClient.selecting(recorded()))
    packets.append(DhcpClient.selecting(recorded()).plus(93, bs(0, 11)))
    packets.append(DhcpClient(REQUEST, recorded()))
    packets.append(DhcpClient(INFORM, recorded()))
    packets.append(relayed^)
    var inputs = List[List[UInt8]]()
    for i in range(len(packets)):
        inputs.append(packets[i].bytes())
    inputs.append(List[UInt8]())
    inputs.append(zeros(239))
    inputs.append(zeros(2000))
    for port_index in range(2):
        var port = Port.DHCP
        if port_index == 1:
            port = Port.PROXY_DHCP
        var dhcp = service(Mode.ROUTER)
        for i in range(len(inputs)):
            var got = dhcp.on_packet(port, inputs[i], answers(Optional[Platform]()), both_sets())
            assert_true(got.kind != Outcome.REPLY, String(got))
            if port == Port.PROXY_DHCP:
                assert_true(got.kind == Outcome.IGNORED, String(got))
    var request = DhcpClient.selecting(recorded()).bytes()
    var proxy_side = service(Mode.ROUTER)
    assert_equal(
        proxy_side.on_packet(Port.PROXY_DHCP, request, answers(Optional[Platform]()), both_sets()),
        Outcome.of_ignored(
            Ignored.not_answered(recorded(), MessageType.REQUEST, Port.PROXY_DHCP, Mode.ROUTER)
        ),
    )
    var inform = DhcpClient(INFORM, recorded()).bytes()
    var dhcp_side = service(Mode.ROUTER)
    assert_equal(
        dhcp_side.on_packet(Port.DHCP, inform, answers(Optional[Platform]()), both_sets()),
        Outcome.of_ignored(Ignored.not_answered(recorded(), MessageType.other(INFORM), Port.DHCP, Mode.ROUTER)),
    )


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
