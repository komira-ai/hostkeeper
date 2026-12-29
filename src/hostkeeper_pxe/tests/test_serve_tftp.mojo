# =============================================================================
# test_serve_tftp.mojo -- TFTP, end to end: the boot loaders and the fixed `grub.cfg` are served by their names, in blocks, with
# the options of RFC 2347; every other request is refused with its TFTP error and logged; a transfer sends a block again until
# it is acknowledged, and ends when the client stops, errs or sends a packet that is not an ACK.
# =============================================================================
#
# The port of crates/hostkeeper-pxe/src/serve/tests/tftp.rs (a_boot_loader_is_sent_whole_with_or_without_options,
# every_other_request_is_refused_and_logged, an_unacknowledged_block_is_sent_again_until_the_transfer_gives_up,
# a_stranger_to_a_transfer_gets_unknown_transfer_id, a_client_error_or_an_illegal_packet_ends_the_transfer), and the Mojo-only
# check of the generated menu by TFTP.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from libc.udp_socket import UdpEndpoint

from hostkeeper_pxe_seed.inputs import LinuxPlatform
from hostkeeper_pxe_seed.menu import GRUB_CFG, LOCAL_DISK_MENU

from hostkeeper_pxe.serve_kit import (
    NOW,
    RECORDED,
    SHIM_BYTES,
    Client,
    Kit,
    RunEnd,
    Running,
    ack,
    content,
    proxy_args,
    rrq,
    tftp_read,
)


struct Started(Movable):
    """A run in proxy mode whose offers go nowhere the tests read, and the kit it reads."""

    var kit: Kit
    var run: Running

    def __init__(out self, name: String) raises:
        var kit = Kit(name)
        var run = Running(proxy_args(kit))
        self.kit = kit^
        self.run = run^

    def finish(deinit self) raises -> RunEnd:
        """Stops the run and waits for its end."""
        return self.run^.stop()


def parts(items: List[String]) -> List[UInt8]:
    """Each of `items` followed by a zero byte."""
    var out = List[UInt8]()
    for item in items:
        out.extend(item.as_bytes())
        out.append(0)
    return out^


def packet(code: Int, word: Int, items: List[String]) -> List[UInt8]:
    """A TFTP packet of opcode `code`, its first word `word` and `items` as zero-ended strings."""
    var out = List[UInt8]()
    out.append(UInt8(code >> 8))
    out.append(UInt8(code & 0xFF))
    out.append(UInt8(word >> 8))
    out.append(UInt8(word & 0xFF))
    out.extend(parts(items))
    return out^


def same(a: List[UInt8], b: List[UInt8]) -> Bool:
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i] != b[i]:
            return False
    return True


def slice_of(bytes: List[UInt8], start: Int, end: Int) -> List[UInt8]:
    var out = List[UInt8]()
    for i in range(start, min(end, len(bytes))):
        out.append(bytes[i])
    return out^


def head_op(packet: List[UInt8]) -> Int:
    """The opcode of a TFTP packet."""
    return Int(packet[0]) * 256 + Int(packet[1])


def head_word(packet: List[UInt8]) -> Int:
    """The first word (block or error code) of a TFTP packet."""
    return Int(packet[2]) * 256 + Int(packet[3])


def first(socket: Client, server: UdpEndpoint, name: String) raises -> Tuple[List[UInt8], UdpEndpoint]:
    """Sends a read request of `name` from `socket` and returns the first packet and its sender (the transfer's port)."""
    socket.send_to(rrq(name), server)
    return socket.receive()


def test_a_boot_loader_is_sent_whole_with_or_without_options() raises:
    """Proves that the shim, read by its name with the default block size, is its exact bytes: two full blocks of 512 and a
    short third; that with `blksize 1024` and `tsize 0` the OACK carries both, the size being the file's, and the file comes
    in a full block and a short one; and that each transfer is logged with its size once its last block is acknowledged.
    Catches a transfer that loses or repeats a block, one that ignores the block size asked for, and an OACK that names
    another size than the file's."""
    var started = Started("tftp-whole")
    ref run = started.run
    var shim = content(LinuxPlatform.X86_64, "shim", SHIM_BYTES)
    var got = tftp_read(run.tftp, "hostkeeper/shimx64.efi")
    assert_true(got.ok)
    assert_true(same(got.file, shim))
    var line = run.wait("sent hostkeeper/shimx64.efi")
    assert_true(line.startswith(String(NOW, " tftp 127.0.0.1:")), line)
    assert_true(line.endswith(": sent hostkeeper/shimx64.efi (1500 bytes)"), line)

    var socket = Client()
    var options = List[Tuple[String, String]]()
    options.append(("blksize", "1024"))
    options.append(("tsize", "0"))
    socket.send_to(rrq("hostkeeper/shimx64.efi", options), run.tftp)
    var oack = socket.receive()
    var expected = List[UInt8]()
    expected.append(0)
    expected.append(6)
    expected.extend(parts(["blksize", "1024", "tsize", "1500"]))
    assert_true(same(oack[0], expected))
    var transfer = oack[1]
    socket.send_to(ack(0), transfer)
    var one = socket.receive()
    assert_equal(head_op(one[0]), 3)
    assert_equal(head_word(one[0]), 1)
    assert_true(same(slice_of(one[0], 4, 100000), slice_of(shim, 0, 1024)))
    socket.send_to(ack(1), transfer)
    var two = socket.receive()
    assert_equal(head_op(two[0]), 3)
    assert_equal(head_word(two[0]), 2)
    assert_true(same(slice_of(two[0], 4, 100000), slice_of(shim, 1024, 100000)))
    socket.send_to(ack(2), transfer)
    _ = run.wait("sent hostkeeper/shimx64.efi")
    var arm = content(LinuxPlatform.ARM64, "grub", 700)
    var second = tftp_read(run.tftp, "/hostkeeper/grubaa64.efi")
    assert_true(second.ok)
    assert_true(same(second.file, arm))
    var end = started^.finish()
    assert_true(end.ok(), end.why())


def test_every_other_request_is_refused_and_logged() raises:
    """Proves that a write request is refused "access violation" (2), a name that climbs out of the tree is refused as unsafe
    (2), an unknown name and the kernel (served by HTTP only) "file not found" (1); each refusal is logged with the reader's
    address and the reason. Catches a TFTP server that accepts a write, follows `..` out of its tree, or serves by TFTP a file
    only HTTP serves."""
    var started = Started("tftp-refused")
    ref run = started.run
    var socket = Client()
    var me = socket.local()
    var write = rrq("hostkeeper/shimx64.efi")
    write[1] = 2
    socket.send_to(write, run.tftp)
    assert_equal(
        run.wait("refused"),
        String(NOW, " tftp ", me, ": refused: a write request for \"hostkeeper/shimx64.efi\""),
    )
    var error = socket.receive()
    assert_true(same(error[0], packet(5, 2, ["access violation"])))
    var names: List[String] = ["../etc/passwd", "missing.efi", "vmlinuz-linux-x86_64"]
    var codes: List[Int] = [2, 1, 1]
    var said: List[String] = [
        "the name \"../etc/passwd\" is not a relative path of plain components",
        "\"missing.efi\" is not served",
        "\"vmlinuz-linux-x86_64\" is not served",
    ]
    for i in range(3):
        socket.send_to(rrq(names[i]), run.tftp)
        assert_equal(run.wait("refused"), String(NOW, " tftp ", me, ": refused: ", said[i]), names[i])
        var refusal = socket.receive()
        assert_equal(head_op(refusal[0]), 5, names[i])
        assert_equal(head_word(refusal[0]), codes[i], names[i])
    var end = started^.finish()
    assert_true(end.ok(), end.why())


def test_an_unacknowledged_block_is_sent_again_until_the_transfer_gives_up() raises:
    """Proves that a block that is not acknowledged is sent again, the same bytes, and that after the retransmits the transfer
    gives up, and logs that the client stopped acknowledging. Catches a transfer that sends a block once and waits for ever on
    a lost packet, and one that retransmits without end."""
    var started = Started("tftp-again")
    ref run = started.run
    var socket = Client()
    var once = first(socket, run.tftp, "hostkeeper/shimx64.efi")
    var again = socket.receive()
    assert_equal(head_op(once[0]), 3)
    assert_equal(head_word(once[0]), 1)
    assert_true(same(again[0], once[0]))
    assert_true(again[1] == once[1])
    var line = run.wait("not sent")
    assert_true(line.endswith(": hostkeeper/shimx64.efi not sent: the client stopped acknowledging"), line)
    var end = started^.finish()
    assert_true(end.ok(), end.why())


def test_a_stranger_to_a_transfer_gets_unknown_transfer_id() raises:
    """Proves that a packet to a transfer's port from another socket is answered "unknown transfer ID" (5) and changes
    nothing: the transfer goes on with its client and completes. Catches a transfer another host on the LAN can steer or
    end."""
    var started = Started("tftp-stranger")
    ref run = started.run
    var socket = Client()
    var one = first(socket, run.tftp, "hostkeeper/shimx64.efi")
    var transfer = one[1]
    var stranger = Client()
    stranger.send_to(ack(1), transfer)
    var error = stranger.receive()
    assert_true(error[1] == transfer)
    assert_true(same(error[0], packet(5, 5, ["unknown transfer ID"])))
    var file = slice_of(one[0], 4, 100000)
    socket.send_to(ack(1), transfer)
    while True:
        var data = socket.receive()
        assert_equal(head_op(data[0]), 3)
        file.extend(slice_of(data[0], 4, 100000))
        socket.send_to(ack(head_word(data[0])), transfer)
        if len(data[0]) - 4 < 512:
            break
    assert_true(same(file, content(LinuxPlatform.X86_64, "shim", SHIM_BYTES)))
    _ = run.wait("sent hostkeeper/shimx64.efi (1500 bytes)")
    var end = started^.finish()
    assert_true(end.ok(), end.why())


def test_a_client_error_or_an_illegal_packet_ends_the_transfer() raises:
    """Proves that a client's ERROR ends its transfer, logged with its code and message, and that a packet that is neither an
    ACK nor an ERROR is answered "illegal TFTP operation" (4) and ends it too. Catches a transfer that keeps sending to a
    client that gave up, and one that takes any packet as an acknowledgement."""
    var started = Started("tftp-abort")
    ref run = started.run
    var socket = Client()
    var transfer = first(socket, run.tftp, "hostkeeper/shimx64.efi")[1]
    socket.send_to(packet(5, 0, ["stop"]), transfer)
    var line = run.wait("not sent")
    assert_true(line.endswith(": hostkeeper/shimx64.efi not sent: the client sent error 0: \"stop\""), line)
    var other = Client()
    var next = first(other, run.tftp, "hostkeeper/grubx64.efi")[1]
    other.send_to(rrq("hostkeeper/grubx64.efi"), next)
    var error = List[UInt8]()
    while True:
        var got = other.receive()
        if head_op(got[0]) == 5:
            error = got[0].copy()
            break
    assert_true(same(error, packet(5, 4, ["illegal TFTP operation"])))
    var last = run.wait("not sent")
    assert_true(
        last.endswith(
            ": hostkeeper/grubx64.efi not sent: the client sent a packet that is neither an ACK nor an ERROR"
        ),
        last,
    )
    var end = started^.finish()
    assert_true(end.ok(), end.why())


def test_the_fixed_grub_cfg_and_a_menu_are_read_by_tftp() raises:
    """Proves that `grub/grub.cfg` and the menu of a MAC are read by TFTP as the bytes the menu crate makes, and that a menu
    of an enrolled MAC is the local-disk one. Catches a GRUB that reads another file than the one the install runs by."""
    var started = Started("tftp-menus")
    ref run = started.run
    var cfg = tftp_read(run.tftp, "grub/grub.cfg")
    assert_true(cfg.ok)
    assert_true(same(cfg.file, List[UInt8](GRUB_CFG.as_bytes())))
    var menu = tftp_read(run.tftp, String("grub/hostkeeper/x86_64/", "52:54:00:00:00:02"))
    assert_true(menu.ok)
    assert_true(same(menu.file, List[UInt8](LOCAL_DISK_MENU.as_bytes())))
    var end = started^.finish()
    assert_true(end.ok(), end.why())


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
