# =============================================================================
# test_serve_proxy.mojo -- proxy mode, end to end: the proxy offer and ACK go only to a MAC of the answer set, with the boot file
# of the architecture the firmware states; the install menu, the seed, and the MAC leaving the set at its seed fetch.
# =============================================================================
#
# The port of crates/hostkeeper-pxe/src/serve/tests/proxy.rs (proxy_mode_offers_the_boot_file_only_to_a_mac_of_the_answer_set,
# a_mac_leaves_the_answer_set_once_its_seed_is_fetched, the_seed_flags_reach_the_seed_served).
#
# Where this differs from the Rust: the expected menu and seed are made by the seed package's own functions, as in the Rust;
# the daemon config and the keys the seed is made from are read back from the kit's files.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_enrollment.names import MacAddress
from hostkeeper_pxe_seed.inputs import (
    DaemonConfigText,
    InstallDisk,
    LinuxPlatform,
    Record,
    SerialConsole,
)
from hostkeeper_pxe_seed.kernel import KernelParameters
from hostkeeper_pxe_seed.keys import AuthorizedKeys
from hostkeeper_pxe_seed.menu import LOCAL_DISK_MENU, Install, MenuRequest, Mode, install_menu
from hostkeeper_pxe_seed.partitions import ExtraPartitions
from hostkeeper_pxe_seed.rig import AlwaysIn, iso, parameters, partitions, record as seed_record
from hostkeeper_pxe_seed.seed import DebSource, SeedInputs, seed
from hostkeeper_steps._sys import read_text
from hostkeeper_wire import HostId

from hostkeeper_pxe.serve_kit import (
    local_server,
    DAEMON_CONFIG,
    ENROLLED,
    NOW,
    RECORDED,
    Client,
    Kit,
    Running,
    address_octets,
    dhcp,
    http,
    octets,
    options,
    proxy_args,
    tftp_read,
)


def args(*items: String) -> List[String]:
    var out = List[String]()
    for item in items:
        out.append(item)
    return out^


def text_of(bytes: List[UInt8]) -> String:
    return String(unsafe_from_utf8=Span(bytes))


def test_proxy_mode_offers_the_boot_file_only_to_a_mac_of_the_answer_set() raises:
    """Proves that for one recorded and one enrolled MAC, a DISCOVER of each with the PXE vendor class gets, for the recorded
    one alone, the proxy offer, with no address, the echoed vendor class and the TFTP name of the x86-64 shim for architecture
    7, and for the enrolled one nothing, the log saying why; that a REQUEST of the recorded MAC to the proxyDHCP port gets the
    ACK, from that port, to the address it came from; and that an HTTP boot client (architecture 19) gets the `http://` URL of
    the arm64 shim on the run's HTTP port. Catches a proxy that answers an enrolled host (and wipes it), one that gives an
    address and fights the router, and one that names the wrong architecture's shim."""
    var kit = Kit("proxy-offer")
    var firmware = Client()
    var run = Running(kit.args("proxy", firmware.local()))
    var pxe = Optional[String]("PXEClient:Arch:00007:UNDI:003016")
    var dhcp_port = run.dhcp
    firmware.send_to(dhcp(1, ENROLLED, pxe, Optional[Int](7), None), dhcp_port)
    var line = run.wait(String("from ", ENROLLED))
    assert_equal(
        line,
        String(
            NOW,
            " dhcp: DHCPDISCOVER from ",
            ENROLLED,
            ", architecture 7, PXEClient, on the DHCP port: no answer: not in the answer set: the record of host old-1:"
            " a host is enrolled against it",
        ),
    )
    firmware.send_to(dhcp(1, RECORDED, pxe, Optional[Int](7), None), dhcp_port)
    line = run.wait(String("from ", RECORDED))
    assert_equal(
        line,
        String(
            NOW,
            " dhcp: DHCPDISCOVER from ",
            RECORDED,
            ", architecture 7, PXEClient, on the DHCP port: proxy offer sent, boot file hostkeeper/shimx64.efi"
            " (linux-x86_64)",
        ),
    )
    # The first datagram is the recorded MAC's offer: the enrolled one's DISCOVER, sent first, was answered with nothing.
    var got = firmware.receive()
    var offer = got[0].copy()
    assert_true(got[1] == dhcp_port)
    for i in range(16, 20):
        assert_equal(offer[i], 0, "yiaddr")
    var mac = octets(RECORDED)
    for i in range(6):
        assert_equal(offer[28 + i], mac[i])
    var offered = options(offer)
    assert_equal(len(offered.get(53)), 1)
    assert_equal(offered.get(53)[0], 2)
    assert_equal(text_of(offered.get(60)), "PXEClient")
    assert_equal(text_of(offered.get(67)), "hostkeeper/shimx64.efi")
    assert_true(offered.has(43))

    var proxy = run.proxy.value()
    var pxe_client = Client()
    pxe_client.send_to(dhcp(3, RECORDED, pxe, Optional[Int](7), Optional[List[UInt8]](address_octets(10, 0, 0, 9))), proxy)
    var acked = pxe_client.receive()
    assert_true(acked[1] == proxy)
    var acked_options = options(acked[0])
    assert_equal(acked_options.get(53)[0], 5)
    assert_equal(text_of(acked_options.get(67)), "hostkeeper/shimx64.efi")
    _ = run.wait("proxy ACK sent")

    firmware.send_to(dhcp(1, RECORDED, Optional[String]("HTTPClient"), Optional[Int](19), None), dhcp_port)
    var http_offer = firmware.receive()
    var http_options = options(http_offer[0])
    assert_equal(text_of(http_options.get(67)), String("http://127.0.0.1:", run.http.port, "/hostkeeper/shimaa64.efi"))
    assert_equal(text_of(http_options.get(60)), "HTTPClient")
    var end = run^.stop()
    assert_true(end.ok(), end.why())
    assert_false(firmware.waiting())
    kit.alive()


def chosen_install(host: String, mac: String) raises -> Install:
    """The install `pxe serve` chooses in proxy mode for the record of `host`, a MAC `mac` and GRUB's x86_64."""
    var stated = seed_record(host, None, None)
    var request = MenuRequest.parse(String("grub/hostkeeper/x86_64/", mac))
    var answers = AlwaysIn(stated)
    var choice = request.value().choose(Mode.PROXY, answers)
    assert_true(choice.is_install())
    return choice.install.take()


def test_a_mac_leaves_the_answer_set_once_its_seed_is_fetched() raises:
    """Proves that in the install of the recorded MAC, GRUB reads the fixed `grub.cfg` and its menu by TFTP and gets the
    install menu of the platform its path names, which names this server's HTTP port; that the enrolled MAC gets the
    local-disk menu; that the installer then fetches the seed, `meta-data` and `user-data` being served; that that fetch takes
    the MAC out of the answer set, so its next DISCOVER gets no offer and its next menu is the local-disk one; that the seed
    stays readable for the install that started; and that a seed of a MAC that was given no install menu is refused 404.
    Catches a reboot after the install that installs again, a seed served to a machine that was never meant to install, and a
    menu that names another server or port than the run's."""
    var kit = Kit("proxy-install")
    var firmware = Client()
    var run = Running(kit.args("proxy", firmware.local()))
    var grub_cfg = tftp_read(run.tftp, "/grub/grub.cfg")
    assert_true(grub_cfg.ok)
    assert_equal(text_of(grub_cfg.file), "configfile ${prefix}/hostkeeper/${grub_cpu}/${net_default_mac}\n")
    var menu = tftp_read(run.tftp, String("/grub/hostkeeper/x86_64/", RECORDED))
    assert_true(menu.ok)
    var server = local_server(Int(run.http.port))
    var expected = install_menu(server, LinuxPlatform.X86_64, iso(LinuxPlatform.X86_64), MacAddress.parse(RECORDED))
    assert_equal(text_of(menu.file), expected)
    assert_equal(
        run.wait("menu grub/hostkeeper/x86_64/"),
        String(NOW, " menu grub/hostkeeper/x86_64/", RECORDED, ": install linux-x86_64 as host new-1"),
    )
    var other = tftp_read(run.tftp, String("/grub/hostkeeper/x86_64/", ENROLLED))
    assert_true(other.ok)
    assert_equal(text_of(other.file), LOCAL_DISK_MENU)
    assert_equal(http(run.http, "GET", String("/seed/", ENROLLED, "/user-data")).status, 404)
    assert_equal(
        run.wait(String("seed seed/", ENROLLED)),
        String(NOW, " seed seed/", ENROLLED, "/user-data: refused: ", ENROLLED, " was given no install menu in this run"),
    )

    var meta = http(run.http, "GET", String("/seed/", RECORDED, "/meta-data"))
    assert_equal(meta.status, 200)
    assert_equal(text_of(meta.body), "instance-id: hostkeeper-new-1\n")
    assert_equal(
        run.wait("its install started"),
        String(
            NOW,
            " seed seed/",
            RECORDED,
            "/meta-data: fetched by ",
            RECORDED,
            ", host new-1: its install started, and it leaves the answer set for the rest of the run",
        ),
    )
    var user = http(run.http, "GET", String("/seed/", RECORDED, "/user-data"))
    assert_equal(user.status, 200)
    var install = chosen_install("new-1", RECORDED)
    var want = seed(
        SeedInputs(
            install,
            server,
            DebSource.BOOT_SERVER,
            DaemonConfigText.parse(DAEMON_CONFIG),
            AuthorizedKeys.parse(read_text(kit.keys)),
            InstallDisk(),
            None,
            None,
            ExtraPartitions(),
            KernelParameters(),
        )
    )
    assert_equal(text_of(user.body), want.user_data)
    assert_true(
        String("http://127.0.0.1:", run.http.port, "/deb/hostkeeper_amd64.deb") in want.user_data, want.user_data
    )
    firmware.send_to(dhcp(1, RECORDED, Optional[String]("PXEClient"), Optional[Int](7), None), run.dhcp)
    assert_equal(
        run.wait(String("DHCPDISCOVER from ", RECORDED)),
        String(
            NOW,
            " dhcp: DHCPDISCOVER from ",
            RECORDED,
            ", architecture 7, PXEClient, on the DHCP port: no answer: not in the answer set: the record of host new-1:"
            " its seed was fetched in this run, so its install started",
        ),
    )
    var again = tftp_read(run.tftp, String("/grub/hostkeeper/x86_64/", RECORDED))
    assert_true(again.ok)
    assert_equal(text_of(again.file), LOCAL_DISK_MENU)
    var end = run^.stop()
    assert_true(end.ok(), end.why())
    assert_false(firmware.waiting())
    kit.alive()


def test_the_seed_flags_reach_the_seed_served() raises:
    """Proves that `--install-disk`, `--serial-console`, `--extra-partition` and `--kernel-parameter` reach the seed the run
    serves: with `--install-disk serial=S3A*`, `--serial-console ttyAMA0`, two extra partitions and two kernel parameters, the
    `user-data` of the recorded MAC is exactly the seed the generator makes from those values, which matches the disk by its
    serial, sets the kernel console and getty of `ttyAMA0`, lays out the partitions in the order given in a storage config in
    place of `direct`, and writes the parameters in their order. Catches a run that parses the seed flags and then serves the
    default disk, no serial console, the layout `direct` or no kernel parameter, which would write the wrong disk, leave the
    BMC's console blank, or leave a node's cache without its partition."""
    var kit = Kit("proxy-seed-flags")
    var firmware = Client()
    var run = Running(
        kit.args(
            "proxy",
            firmware.local(),
            args(
                "--install-disk",
                "serial=S3A*",
                "--serial-console",
                "ttyAMA0",
                "--extra-partition",
                "tierstore-cache:220GiB:xfs:/var/lib/tierstore-cache:noatime",
                "--kernel-parameter",
                "fuse.enable_uring=1",
                "--extra-partition",
                "tierstore-hot:300GiB:xfs:/var/lib/ts-hot",
                "--kernel-parameter",
                "quiet",
            ),
        )
    )
    var menu = tftp_read(run.tftp, String("/grub/hostkeeper/x86_64/", RECORDED))
    assert_true(menu.ok)
    _ = run.wait("install linux-x86_64 as host new-1")
    var user = http(run.http, "GET", String("/seed/", RECORDED, "/user-data"))
    assert_equal(user.status, 200)
    var install = chosen_install("new-1", RECORDED)
    var server = local_server(Int(run.http.port))
    var want = seed(
        SeedInputs(
            install,
            server,
            DebSource.BOOT_SERVER,
            DaemonConfigText.parse(DAEMON_CONFIG),
            AuthorizedKeys.parse(read_text(kit.keys)),
            InstallDisk.parse("serial=S3A*"),
            Optional[SerialConsole](SerialConsole.parse("ttyAMA0")),
            None,
            partitions(
                args(
                    "tierstore-cache:220GiB:xfs:/var/lib/tierstore-cache:noatime",
                    "tierstore-hot:300GiB:xfs:/var/lib/ts-hot",
                )
            ),
            parameters(args("fuse.enable_uring=1", "quiet")),
        )
    )
    var served = text_of(user.body)
    assert_equal(served, want.user_data)
    assert_true("serial: \"S3A*\"" in served, served)
    assert_false("ssd: true" in served, served)
    assert_true("console=ttyAMA0,115200n8" in served, served)
    assert_true("serial-getty@ttyAMA0" in served, served)
    assert_false("name: direct" in served, served)
    var cache = served.find("partition_name: \"tierstore-cache\"").or_else(-1)
    var hot = served.find("partition_name: \"tierstore-hot\"").or_else(-1)
    assert_true(cache >= 0 and hot >= 0 and cache < hot, served)
    assert_true("$GRUB_CMDLINE_LINUX fuse.enable_uring=1 quiet\\\"" in served, served)
    var end = run^.stop()
    assert_true(end.ok(), end.why())
    kit.alive()


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
