# =============================================================================
# test_serve_router.mojo -- router mode, end to end: no DHCP packet is ever sent; DISCOVERs and REQUESTs teach which client took
# which address and its architecture; `hostkeeper/boot.efi` is the shim of that architecture or, when a REQUEST states none, the
# platform of its record; and every MAC gets the fixed `grub.cfg` and, for a record with no platform, the local-disk menu.
# =============================================================================
#
# The port of crates/hostkeeper-pxe/src/serve/tests/router.rs (router_mode_learns_the_architecture_sends_no_dhcp_and_serves_its_shim,
# boot_efi_is_refused_with_no_lease_or_an_architecture_not_installed, router_mode_installs_the_platform_the_record_states).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.agent import Platform as ProtoPlatform
from hostkeeper_pxe_seed.inputs import LinuxPlatform
from hostkeeper_pxe_seed.menu import LOCAL_DISK_MENU

from hostkeeper_pxe.serve_kit import (
    ENROLLED,
    NOW,
    RECORDED,
    SHIM_BYTES,
    Client,
    Kit,
    Running,
    address_octets,
    content,
    dhcp,
    http,
    tftp_read,
    tftp_read_from,
)

comptime PXE = "PXEClient:Arch:00007:UNDI:003016"


def same(a: List[UInt8], b: List[UInt8]) -> Bool:
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i] != b[i]:
            return False
    return True


def text_of(bytes: List[UInt8]) -> String:
    return String(unsafe_from_utf8=Span(bytes))


def here() -> Optional[List[UInt8]]:
    return Optional[List[UInt8]](address_octets(127, 0, 0, 1))


def pxe() -> Optional[String]:
    return Optional[String](PXE)


def test_router_mode_learns_the_architecture_sends_no_dhcp_and_serves_its_shim() raises:
    """Proves that for one recorded and one enrolled MAC in router mode the start binds no proxyDHCP socket; that the DISCOVER
    and the selecting REQUEST of each are logged as learned, and nothing is sent for any of them; that `hostkeeper/boot.efi`
    read from the address a REQUEST named is the x86-64 shim for architecture 7 and the arm64 shim for architecture 11, a
    REQUEST with no option 93 taking the architecture of its MAC's DISCOVER; and that both MACs get the fixed `grub.cfg` and
    the local-disk menu, the recorded one because router mode needs the record's platform (here it states none). Catches a
    router-mode server that answers DHCP and fights the router, one that serves an arm64 machine the x86-64 shim, and one
    that installs a record whose platform is not stated."""
    var kit = Kit("router-learn")
    var reply_to = Client()
    var run = Running(kit.args("router", reply_to.local()))
    assert_true(", proxyDHCP not bound, " in run.seen[0], run.seen[0])
    assert_false(Bool(run.proxy))
    var firmware = Client()

    firmware.send_to(dhcp(1, RECORDED, pxe(), Optional[Int](7), None), run.dhcp)
    assert_equal(
        run.wait(String("DHCPDISCOVER from ", RECORDED)),
        String(
            NOW,
            " dhcp: DHCPDISCOVER from ",
            RECORDED,
            ", architecture 7, PXEClient, on the DHCP port: its architecture is kept for its REQUEST",
        ),
    )
    firmware.send_to(dhcp(3, RECORDED, pxe(), Optional[Int](7), here()), run.dhcp)
    assert_equal(
        run.wait(String("DHCPREQUEST from ", RECORDED)),
        String(
            NOW,
            " dhcp: DHCPREQUEST from ",
            RECORDED,
            ", architecture 7, PXEClient, on the DHCP port: it takes 127.0.0.1",
        ),
    )
    var reader = Client()
    var at = reader.local()
    var shim = tftp_read_from(reader, run.tftp, "hostkeeper/boot.efi")
    assert_true(shim.ok)
    assert_true(same(shim.file, content(LinuxPlatform.X86_64, "shim", SHIM_BYTES)))
    assert_equal(
        run.wait("hostkeeper/boot.efi is"),
        String(NOW, " tftp ", at, ": hostkeeper/boot.efi is hostkeeper/shimx64.efi for ", RECORDED, " (linux-x86_64)"),
    )
    assert_equal(
        run.wait("sent hostkeeper/shimx64.efi"),
        String(NOW, " tftp ", at, ": sent hostkeeper/shimx64.efi (", SHIM_BYTES, " bytes)"),
    )

    # The enrolled machine is arm64: its DISCOVER states 11, its REQUEST nothing.
    firmware.send_to(dhcp(1, ENROLLED, pxe(), Optional[Int](11), None), run.dhcp)
    _ = run.wait(String("DHCPDISCOVER from ", ENROLLED))
    firmware.send_to(dhcp(3, ENROLLED, pxe(), None, here()), run.dhcp)
    assert_equal(
        run.wait(String("DHCPREQUEST from ", ENROLLED)),
        String(
            NOW,
            " dhcp: DHCPREQUEST from ",
            ENROLLED,
            ", architecture none, PXEClient, on the DHCP port: it takes 127.0.0.1",
        ),
    )
    var arm = tftp_read(run.tftp, "/hostkeeper/boot.efi")
    assert_true(arm.ok)
    assert_true(same(arm.file, content(LinuxPlatform.ARM64, "shim", SHIM_BYTES)))
    _ = run.wait(String("hostkeeper/boot.efi is hostkeeper/shimaa64.efi for ", ENROLLED, " (linux-arm64)"))

    for mac in [RECORDED, ENROLLED]:
        var cfg = tftp_read(run.tftp, "/grub/grub.cfg")
        assert_true(cfg.ok)
        assert_equal(text_of(cfg.file), "configfile ${prefix}/hostkeeper/${grub_cpu}/${net_default_mac}\n")
        var menu = tftp_read(run.tftp, String("/grub/hostkeeper/x86_64/", mac))
        assert_true(menu.ok)
        assert_equal(text_of(menu.file), LOCAL_DISK_MENU)
    var end = run^.stop()
    var menus = List[String]()
    for line in end.lines:
        if " menu " in line:
            menus.append(line)
    assert_equal(len(menus), 2)
    assert_equal(
        menus[0],
        String(
            NOW,
            " menu grub/hostkeeper/x86_64/",
            RECORDED,
            ": local disk: ",
            RECORDED,
            ": not in the answer set: the record of host new-1 has no platform, which router mode needs",
        ),
    )
    assert_equal(
        menus[1],
        String(
            NOW,
            " menu grub/hostkeeper/x86_64/",
            ENROLLED,
            ": local disk: ",
            ENROLLED,
            ": not in the answer set: the record of host old-1: a host is enrolled against it",
        ),
    )
    assert_false(reply_to.waiting(), "router mode sent a DHCP packet")
    assert_false(firmware.waiting(), "router mode sent a DHCP packet")
    kit.alive()


def test_boot_efi_is_refused_with_no_lease_or_an_architecture_not_installed() raises:
    """Proves that `hostkeeper/boot.efi` is refused with TFTP error 1 (file not found), and logged with the reader's address,
    for an address no REQUEST named, and for a client whose REQUEST stated architecture 0 (legacy BIOS), which this design
    does not install. Catches a server that guesses a shim for a client it learned nothing of, or hands a BIOS firmware an
    EFI binary."""
    var kit = Kit("router-refuse")
    var reply_to = Client()
    var run = Running(kit.args("router", reply_to.local()))
    var reader = Client()
    var at = reader.local()
    var refused = tftp_read_from(reader, run.tftp, "hostkeeper/boot.efi")
    assert_false(refused.ok)
    assert_equal(refused.code, 1)
    assert_equal(refused.message, "file not found")
    assert_equal(
        run.wait("refused"),
        String(NOW, " tftp ", at, ": refused: hostkeeper/boot.efi from an address with no lease"),
    )

    var firmware = Client()
    firmware.send_to(dhcp(3, RECORDED, pxe(), Optional[Int](0), here()), run.dhcp)
    _ = run.wait("it takes 127.0.0.1")
    var again = tftp_read_from(reader, run.tftp, "hostkeeper/boot.efi")
    assert_false(again.ok)
    assert_equal(again.code, 1)
    assert_equal(again.message, "file not found")
    assert_equal(
        run.wait("refused"),
        String(
            NOW, " tftp ", at, ": refused: hostkeeper/boot.efi for ", RECORDED, ", whose architecture 0 is not installed"
        ),
    )
    var end = run^.stop()
    assert_true(end.ok(), end.why())
    assert_false(reply_to.waiting())
    kit.alive()


def test_router_mode_installs_the_platform_the_record_states() raises:
    """Proves that in router mode a record whose platform the coordinator states (arm64) is installed as that platform: a
    REQUEST stating no architecture, from a MAC that sent no DISCOVER, is served `hostkeeper/boot.efi` as the arm64 shim from
    the record; GRUB's menu is the install menu of linux-arm64 as the record's host, and the seed it then fetches names the
    arm64 deb: the record's platform, read from the coordinator, is what router mode installs. Catches a router-mode install
    that ignores the record and serves the x86-64 shim."""
    var kit = Kit("router-record")
    var fake = kit.fake()
    var records = fake.records()
    records[0].platform = ProtoPlatform(ProtoPlatform.PLATFORM_LINUX_ARM64)
    fake.set_records(records^)
    var reply_to = Client()
    var run = Running(kit.args("router", reply_to.local()))
    var firmware = Client()
    firmware.send_to(dhcp(3, RECORDED, pxe(), None, here()), run.dhcp)
    _ = run.wait("it takes 127.0.0.1")
    var shim = tftp_read(run.tftp, "/hostkeeper/boot.efi")
    assert_true(shim.ok)
    assert_true(same(shim.file, content(LinuxPlatform.ARM64, "shim", SHIM_BYTES)))
    _ = run.wait(String("hostkeeper/boot.efi is hostkeeper/shimaa64.efi for ", RECORDED, " (linux-arm64)"))
    var menu = tftp_read(run.tftp, String("/grub/hostkeeper/arm64/", RECORDED))
    assert_true(menu.ok)
    assert_true(text_of(menu.file) != LOCAL_DISK_MENU)
    assert_true(String(":", run.http.port, "/") in text_of(menu.file), "the menu names this server's HTTP port")
    assert_equal(
        run.wait("menu grub/"),
        String(NOW, " menu grub/hostkeeper/arm64/", RECORDED, ": install linux-arm64 as host new-1"),
    )
    var user = http(run.http, "GET", String("/seed/", RECORDED, "/user-data"))
    assert_equal(user.status, 200)
    var text = text_of(user.body)
    assert_true("hostkeeper_arm64.deb" in text, text)
    assert_false("hostkeeper_amd64.deb" in text, text)
    var end = run^.stop()
    assert_true(end.ok(), end.why())
    kit.alive()


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
