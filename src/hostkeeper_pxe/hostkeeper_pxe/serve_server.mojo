# =============================================================================
# serve_server.mojo -- what one run of `serve` decides, apart from its sockets: the answer of a DHCP packet, and the content
# of a name read by TFTP or HTTP.
# =============================================================================
#
# The port of crates/hostkeeper-pxe/src/serve/server.rs.
#
#   - The answer set is read for each answer (`Server.answers`): a proxy offer or ACK, a boot menu, a seed's first fetch and
#     the `hostkeeper/boot.efi` of a client that stated no architecture each read the coordinator first. A read that fails is
#     logged, and that answer is made from the empty set: no offer, the local-disk menu, no seed, no record platform.
#   - A menu is chosen by `hostkeeper_pxe_seed` from the answer set and the mode; the install chosen is kept for the MAC,
#     because its seed is made from it.
#   - A seed is served only to a MAC that was given an install menu in this run. Its first fetch reads the answer set again
#     and is refused unless the MAC is still in it, as the record of the same host; that fetch takes the MAC out of the set
#     for the rest of the run, and the later fetches of the same seed are served from the install kept.
#   - A sealed file is served by its name: by TFTP only the boot loaders (the shim and GRUB of each set), by HTTP every sealed
#     file.
#
# The fixed `grub.cfg` and the menus are served under `GRUB_PREFIX`, by TFTP (GRUB's network `$prefix` on the TFTP server,
# network-install.md section 4) and by HTTP alike (the same path below the server, for a GRUB loaded by UEFI HTTP boot).
#
# Where this differs from the Rust: `Server` is a handle on one shared run (an `ArcPointer`), where Rust passes `Arc<Server>`;
# the run state is behind a `SpinMutex`, which never poisons; the coordinator is read on the thread that asks, with no
# `async`; `Content` is one struct of a kind, where Rust has an enum; a reply is `DhcpAnswer`, where Rust has a tuple.
# =============================================================================

from std.memory import ArcPointer
from sync import SpinMutex

from hostkeeper_enrollment.names import MacAddress
from hostkeeper_pxe.serve_sealed import OpenFile, Sealed
from hostkeeper_pxe_packets.arch import BootSets, ClientArch
from hostkeeper_pxe_packets.dhcp import DhcpService, Mode, Outcome, Port, ReplyTo, Server as DhcpServer
from hostkeeper_pxe_packets.dhcp import Ignored
from hostkeeper_pxe_packets.dhcp_learn import Lease
from hostkeeper_pxe_packets.dhcp_packet import MessageType, Packet
from hostkeeper_pxe_packets.ipv4 import Ipv4
from hostkeeper_pxe_packets.mac import Mac
from hostkeeper_pxe_packets.tftp import FileSet
from hostkeeper_pxe_seed.inputs import (
    BootServer,
    DaemonConfigText,
    InstallDisk,
    IsoName,
    LinuxPlatform,
    RepositoryFiles,
    SerialConsole,
)
from hostkeeper_pxe_seed.kernel import KernelParameters
from hostkeeper_pxe_seed.keys import AuthorizedKeys
from hostkeeper_pxe_seed.layout import MENU_DIR
from hostkeeper_pxe_seed.menu import GRUB_CFG, Install, LOCAL_DISK_MENU, LocalDiskReason, MenuChoice, MenuRequest
from hostkeeper_pxe_seed.menu import Mode as MenuMode
from hostkeeper_pxe_seed.partitions import ExtraPartitions
from hostkeeper_pxe_seed.seed import DebSource, SeedInputs, seed
from hostkeeper_steps._sys import IoError
from hostkeeper_wire import HostId

from hostkeeper_pxe.serve_answers import Answers, MenuAnswers, RunFacts, answers, packet_mac
from hostkeeper_pxe.serve_inventory import Coordinator
from hostkeeper_pxe.serve_log import Log
from hostkeeper_pxe.serve_platforms import boot_of, boot_sets, linux_of_boot, menu_mode
from hostkeeper_pxe.serve_text import find_byte, split, tail

comptime GRUB_PREFIX = "grub"
"""The directory, below the root of the TFTP and HTTP trees, that GRUB's `$prefix` names: it holds `grub.cfg` and, under
`MENU_DIR`, the menus."""


struct Settings(Copyable, Movable):
    """What the flags and the files they name fix for the run."""

    var mode: Mode
    """`--mode`."""
    var address: Ipv4
    """`--address`: what the machines reach this server at."""
    var daemon_config: DaemonConfigText
    """`--daemon-config`, checked by the daemon's parser."""
    var keys: AuthorizedKeys
    """`--ssh-authorized-keys`."""
    var install_disk: InstallDisk
    """`--install-disk`."""
    var serial_console: Optional[SerialConsole]
    """`--serial-console`."""
    var extra_partitions: ExtraPartitions
    """`--extra-partition`, each in the order given."""
    var kernel_parameters: KernelParameters
    """`--kernel-parameter`, each in the order given."""
    var repositories: Optional[RepositoryFiles]
    """`--repositories`, checked by the daemon's loader: the files the seeds write to `/etc/hostkeeper/repositories/`."""
    var reinstall: List[HostId]
    """`--reinstall`."""
    var tftp_timeout_ms: Int
    """`--tftp-timeout-ms`: how long a TFTP transfer waits for an ACK before it sends again."""

    def __init__(
        out self,
        mode: Mode,
        address: Ipv4,
        daemon_config: DaemonConfigText,
        keys: AuthorizedKeys,
        install_disk: InstallDisk,
        serial_console: Optional[SerialConsole],
        extra_partitions: ExtraPartitions,
        kernel_parameters: KernelParameters,
        repositories: Optional[RepositoryFiles],
        var reinstall: List[HostId],
        tftp_timeout_ms: Int,
    ):
        self.mode = mode
        self.address = address
        self.daemon_config = daemon_config.copy()
        self.keys = keys.copy()
        self.install_disk = install_disk.copy()
        self.serial_console = serial_console.copy()
        self.extra_partitions = extra_partitions.copy()
        self.kernel_parameters = kernel_parameters.copy()
        self.repositories = repositories.copy()
        self.reinstall = reinstall^
        self.tftp_timeout_ms = tftp_timeout_ms


struct Protocol(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Which protocol a name is read by."""

    var _index: Int

    comptime TFTP = Protocol(0)
    """TFTP."""
    comptime HTTP = Protocol(1)
    """An HTTP `GET`."""
    comptime HEAD = Protocol(2)
    """An HTTP `HEAD`: it reads a name's size, and is not a seed's fetch."""

    def __init__(out self, index: Int):
        self._index = index

    def __eq__(self, other: Self) -> Bool:
        return self._index == other._index

    def __ne__(self, other: Self) -> Bool:
        return self._index != other._index

    def write_to(self, mut writer: Some[Writer]):
        if self._index == 0:
            writer.write("Tftp")
        elif self._index == 1:
            writer.write("Http")
        else:
            writer.write("Head")


struct Content(Copyable, Movable):
    """What a name reads: a sealed file, or a generated text (`grub.cfg`, a menu, a seed)."""

    var _file: Optional[ArcPointer[OpenFile]]
    var _text: List[UInt8]

    def __init__(out self, var text: List[UInt8]):
        """A generated text."""
        self._file = None
        self._text = text^

    def __init__(out self, file: ArcPointer[OpenFile]):
        """A sealed file."""
        self._file = Optional[ArcPointer[OpenFile]](file.copy())
        self._text = List[UInt8]()

    def is_file(self) -> Bool:
        """Whether this is a sealed file."""
        return Bool(self._file)

    def size(self) -> UInt64:
        """Its size in bytes."""
        if self._file:
            return self._file.value()[].bytes()
        return UInt64(len(self._text))

    def read(self, start: UInt64, count: Int) raises IoError -> List[UInt8]:
        """The `count` bytes from `start`, fewer where the content ends.

        Raises the sealed file's read error."""
        if self._file:
            return self._file.value()[].read(start, count)
        var from_at = len(self._text) if start > UInt64(len(self._text)) else Int(start)
        var to_at = from_at + count
        if to_at > len(self._text):
            to_at = len(self._text)
        var out = List[UInt8]()
        for i in range(from_at, to_at):
            out.append(self._text[i])
        return out^


def _text_content(text: String) -> Content:
    var bytes = List[UInt8]()
    for b in text.as_bytes():
        bytes.append(b)
    return Content(bytes^)


struct DhcpAnswer(Copyable, Movable):
    """A packet to send, and where it goes."""

    var bytes: List[UInt8]
    var to: ReplyTo

    def __init__(out self, var bytes: List[UInt8], to: ReplyTo):
        self.bytes = bytes^
        self.to = to


struct _RunState(Movable):
    """What this run learned: router mode's leases, the installs given, the seeds fetched."""

    var lock: SpinMutex
    var dhcp: DhcpService
    var install_macs: List[MacAddress]
    var installs: List[Install]
    var seeded: List[MacAddress]

    def __init__(out self, var dhcp: DhcpService):
        self.lock = SpinMutex()
        self.dhcp = dhcp^
        self.install_macs = List[MacAddress]()
        self.installs = List[Install]()
        self.seeded = List[MacAddress]()


struct _Cell(Movable):
    var settings: Settings
    var http: BootServer
    var sealed: Sealed
    var platforms: List[LinuxPlatform]
    var boot: BootSets
    var tftp: FileSet
    var coordinator: Coordinator
    var log: Log
    var state: _RunState

    def __init__(
        out self,
        var settings: Settings,
        http: BootServer,
        var sealed: Sealed,
        var coordinator: Coordinator,
        var log: Log,
    ):
        var platforms = List[LinuxPlatform]()
        var boot_platforms = sealed.platforms()
        for i in range(len(boot_platforms)):
            var platform = linux_of_boot(boot_platforms[i])
            var seen = False
            for j in range(len(platforms)):
                if platforms[j] == platform:
                    seen = True
            if not seen:
                platforms.append(platform)
        var boot = boot_sets(platforms)
        var tftp = FileSet()
        var names = List[String]()
        names.append(String(GRUB_PREFIX, "/grub.cfg"))
        for i in range(len(boot_platforms)):
            var found = sealed.set(boot_platforms[i])
            if found:
                names.append(found.value().shim.copy())
                names.append(found.value().grub.copy())
        for i in range(len(names)):
            # Every name here is a constant of this package or of the packet package's table, all of which `add_file` takes.
            try:
                tftp.add_file(names[i])
            except:
                pass
        var cpus = LinuxPlatform.ALL()
        for i in range(len(cpus)):
            try:
                tftp.add_generated_dir(String(GRUB_PREFIX, "/", MENU_DIR, "/", cpus[i].grub_cpu()))
            except:
                pass
        var dhcp = DhcpService(settings.mode, DhcpServer(settings.address, Int(http.address().port)))
        self.settings = settings^
        self.http = http
        self.sealed = sealed^
        self.platforms = platforms^
        self.boot = boot^
        self.tftp = tftp^
        self.coordinator = coordinator^
        self.log = log^
        self.state = _RunState(dhcp^)


struct Server(Copyable, Movable):
    """One run of `serve`, shared by every thread that serves it."""

    var _cell: ArcPointer[_Cell]

    def __init__(
        out self,
        var settings: Settings,
        http: BootServer,
        var sealed: Sealed,
        var coordinator: Coordinator,
        var log: Log,
    ):
        """The run of `settings` over `sealed`, whose HTTP server the machines reach at `http`, reading `coordinator`,
        writing `log`; it has learned nothing yet."""
        self._cell = ArcPointer[_Cell](_Cell(settings^, http, sealed^, coordinator^, log^))

    def tftp_timeout_ms(self) -> Int:
        """`--tftp-timeout-ms`."""
        return self._cell[].settings.tftp_timeout_ms

    def address(self) -> Ipv4:
        """`--address`."""
        return self._cell[].settings.address

    def log(self) -> Log:
        """The log of the run."""
        return self._cell[].log.copy()

    def boot(self) -> BootSets:
        """The boot sets, as the packet crate takes them."""
        return self._cell[].boot.copy()

    def tftp_files(self) -> FileSet:
        """The names TFTP serves."""
        return self._cell[].tftp.copy()

    def lease(self, address: Ipv4) -> Optional[Lease]:
        """What router mode learned for `address` in this run."""
        self._cell[].state.lock.lock()
        var found = self._cell[].state.dhcp.lease(address)
        self._cell[].state.lock.unlock()
        return found^

    def answers(self) -> Answers:
        """The answer set, read now; the empty set, logged, when the read fails."""
        try:
            var snapshot = self._cell[].coordinator.snapshot()
            self._cell[].state.lock.lock()
            var seeded = self._cell[].state.seeded.copy()
            self._cell[].state.lock.unlock()
            return answers(
                snapshot,
                RunFacts(
                    self._cell[].settings.mode,
                    self._cell[].platforms.copy(),
                    self._cell[].settings.reinstall.copy(),
                    seeded^,
                ),
            )
        except error:
            self._cell[].log.line(
                String(
                    "the coordinator could not be read (",
                    error,
                    "): this answer is made from the empty answer set",
                )
            )
            return Answers()

    def on_dhcp(self, port: Port, bytes: List[UInt8]) -> Optional[DhcpAnswer]:
        """The answer to the datagram `bytes` that came in on `port`, and where it goes; none when nothing is sent. Each
        packet of a network-boot client is logged with what it came to; no other packet is."""
        var is_client = False
        var mac = Mac.of(0, 0, 0, 0, 0, 0)
        var kind = MessageType.DISCOVER
        var arch = Optional[ClientArch]()
        var class_name = String()
        try:
            var packet = Packet.parse(bytes)
            if packet.is_request():
                var boot_class = packet.boot_class()
                if boot_class:
                    is_client = True
                    mac = packet.mac()
                    kind = packet.message_type()
                    arch = packet.arch()
                    class_name = boot_class.value().name()
        except:
            pass
        var found = Answers()
        if self._cell[].settings.mode == Mode.PROXY and is_client:
            found = self.answers()
        self._cell[].state.lock.lock()
        var outcome = self._cell[].state.dhcp.on_packet(port, bytes, found.dhcp, self._cell[].boot)
        self._cell[].state.lock.unlock()
        if not is_client:
            return None
        var arch_text = String("none")
        if arch:
            arch_text = String(arch.value())
        var said = String()
        var reply = Optional[DhcpAnswer]()
        if outcome.kind == Outcome.REPLY:
            var which = String("proxy ACK")
            if outcome.reply.to == ReplyTo.BROADCAST:
                which = String("proxy offer")
            said = String(which, " sent, boot file ", outcome.reply.boot_file, " (", outcome.reply.platform, ")")
            reply = Optional[DhcpAnswer](DhcpAnswer(outcome.reply.bytes.copy(), outcome.reply.to))
        elif outcome.kind == Outcome.DISCOVER:
            said = String("its architecture is kept for its REQUEST")
        elif outcome.kind == Outcome.LEASE:
            said = String("it takes ", outcome.lease.address)
        elif outcome.ignored.kind == Ignored.NOT_IN_ANSWER_SET:
            said = String("no answer: not in the answer set: ", found.why_not(outcome.ignored.mac))
        elif outcome.ignored.kind == Ignored.PLATFORM_DISAGREES:
            var hosts = found.host_of(outcome.ignored.mac)
            var names = String()
            for i in range(len(hosts)):
                if i > 0:
                    names += ", "
                names += String(hosts[i])
            said = String("no answer: host ", names, ": ", outcome.ignored)
        else:
            said = String("no answer: ", outcome.ignored)
        self._cell[].log.line(
            String(
                "dhcp: ", kind, " from ", mac, ", architecture ", arch_text, ", ", class_name, ", on the ", port, " port: ", said
            )
        )
        return reply^

    def content(self, name: String, protocol: Protocol) -> Optional[Content]:
        """What the relative name `name` reads by `protocol`, or none when it is not served (a refused seed included, which
        is logged)."""
        if name == String(GRUB_PREFIX, "/grub.cfg"):
            return Optional[Content](_text_content(String(GRUB_CFG)))
        var request = _menu_request(name)
        if request:
            return Optional[Content](_text_content(self._menu(name, request.value())))
        if protocol != Protocol.TFTP:
            var wanted = _seed_request(name)
            if wanted:
                var made = self._seed(name, wanted.value().mac, wanted.value().file, protocol == Protocol.HEAD)
                if made:
                    return Optional[Content](_text_content(made.value()))
                return None
        var tftp_served = False
        var platforms = self._cell[].sealed.platforms()
        for i in range(len(platforms)):
            var set = self._cell[].sealed.set(platforms[i])
            if set and (set.value().shim == name or set.value().grub == name):
                tftp_served = True
        if protocol == Protocol.TFTP and not tftp_served:
            return None
        var file = self._cell[].sealed.file(name)
        if file:
            return Optional[Content](Content(file.value()))
        return None

    def shim(self, name: String) -> Optional[Content]:
        """The sealed shim `hostkeeper/boot.efi` stands for."""
        var file = self._cell[].sealed.file(name)
        if file:
            return Optional[Content](Content(file.value()))
        return None

    def _menu(self, name: String, request: MenuRequest) -> String:
        """The menu GRUB asked for at `name`, chosen from the answer set read now."""
        var found = self.answers()
        var lookup = MenuAnswers(found.menus.copy())
        var choice = request.choose(menu_mode_of(self._cell[].settings.mode), lookup)
        if choice.is_install():
            var install = choice.install.value().copy()
            var set = self._cell[].sealed.set(boot_of(install.platform()))
            var iso = Optional[IsoName]()
            if set:
                iso = _iso_name(set.value().iso)
            if iso:
                var menu = install.menu(self._cell[].http, iso.value())
                self._cell[].log.line(
                    String("menu ", name, ": install ", install.platform(), " as host ", install.record().host_id)
                )
                self._cell[].state.lock.lock()
                self._note_install(install)
                self._cell[].state.lock.unlock()
                return menu
            self._cell[].log.line(
                String("menu ", name, ": local disk: ", install.platform(), " has no boot set here")
            )
            return String(LOCAL_DISK_MENU)
        var reason = choice.reason.value().copy()
        var detail = String()
        if reason.kind == LocalDiskReason.NOT_IN_ANSWER_SET and reason.mac:
            detail = String(": ", found.why_not(packet_mac(reason.mac.value())))
        self._cell[].log.line(String("menu ", name, ": local disk: ", reason, detail))
        return String(LOCAL_DISK_MENU)

    def _note_install(self, install: Install):
        """Keeps `install` for its MAC, replacing an earlier one; the caller holds the lock."""
        var mac = install.mac()
        for i in range(len(self._cell[].state.install_macs)):
            if self._cell[].state.install_macs[i] == mac:
                self._cell[].state.installs[i] = install.copy()
                return
        self._cell[].state.install_macs.append(mac^)
        self._cell[].state.installs.append(install.copy())

    def _seed(self, name: String, mac: MacAddress, file: Int, probe: Bool) -> Optional[String]:
        """The seed file `file` of `mac`, or none when it is refused. A `probe` (an HTTP `HEAD`) is answered as a fetch is,
        but does not count as the seed's fetch."""
        var install = Optional[Install]()
        var seeded = False
        self._cell[].state.lock.lock()
        for i in range(len(self._cell[].state.install_macs)):
            if self._cell[].state.install_macs[i] == mac:
                install = Optional[Install](self._cell[].state.installs[i].copy())
        for i in range(len(self._cell[].state.seeded)):
            if self._cell[].state.seeded[i] == mac:
                seeded = True
        self._cell[].state.lock.unlock()
        if not install:
            self._cell[].log.line(String("seed ", name, ": refused: ", mac, " was given no install menu in this run"))
            return None
        var kept = install.value().copy()
        if not seeded:
            var found = self.answers()
            var current = found.menus.get(packet_mac(mac))
            var same = Bool(current) and current.value().host_id == kept.record().host_id
            # A fetch of the same seed that came in meanwhile may have taken the MAC out of the set already: that is the same
            # install, not a refusal.
            var refused = not same and not self._is_seeded(mac)
            if refused:
                self._cell[].log.line(
                    String(
                        "seed ",
                        name,
                        ": refused: ",
                        mac,
                        " is no longer in the answer set as host ",
                        kept.record().host_id,
                        ": ",
                        found.why_not(packet_mac(mac)),
                    )
                )
                return None
            var first = False
            if not probe:
                first = self._mark_seeded(mac)
            if first:
                self._cell[].log.line(
                    String(
                        "seed ",
                        name,
                        ": fetched by ",
                        mac,
                        ", host ",
                        kept.record().host_id,
                        ": its install started, and it leaves the answer set for the rest of the run",
                    )
                )
        var settings = self._cell[].settings.copy()
        var made = seed(
            SeedInputs(
                kept,
                self._cell[].http,
                DebSource.BOOT_SERVER,
                settings.daemon_config,
                settings.keys,
                settings.install_disk,
                settings.serial_console,
                settings.repositories,
                settings.extra_partitions,
                settings.kernel_parameters,
            )
        )
        if file == _USER_DATA:
            return Optional[String](made.user_data.copy())
        return Optional[String](made.meta_data.copy())

    def _is_seeded(self, mac: MacAddress) -> Bool:
        self._cell[].state.lock.lock()
        var seeded = False
        for i in range(len(self._cell[].state.seeded)):
            if self._cell[].state.seeded[i] == mac:
                seeded = True
        self._cell[].state.lock.unlock()
        return seeded

    def _mark_seeded(self, mac: MacAddress) -> Bool:
        """Notes the seed of `mac` as fetched; whether this is the first time."""
        self._cell[].state.lock.lock()
        var first = True
        for i in range(len(self._cell[].state.seeded)):
            if self._cell[].state.seeded[i] == mac:
                first = False
        if first:
            self._cell[].state.seeded.append(mac.copy())
        self._cell[].state.lock.unlock()
        return first


comptime _USER_DATA: Int = 0
comptime _META_DATA: Int = 1


def menu_mode_of(mode: Mode) -> MenuMode:
    """The menu crate's spelling of the mode."""
    return menu_mode(mode)


struct _SeedWanted(Copyable, Movable):
    var mac: MacAddress
    var file: Int

    def __init__(out self, var mac: MacAddress, file: Int):
        self.mac = mac^
        self.file = file


def _menu_request(name: String) -> Optional[MenuRequest]:
    """The menu request of `name` when it is `grub/hostkeeper/<cpu>/<mac>`, one component each."""
    var prefix = String(GRUB_PREFIX, "/", MENU_DIR, "/")
    if not name.startswith(prefix):
        return None
    var rest = tail(name, prefix.byte_length())
    if len(split(rest, 47)) != 2:
        return None
    return MenuRequest.parse(name)


def _seed_request(name: String) -> Optional[_SeedWanted]:
    """The seed file `name` names: `seed/<mac>/user-data` or `seed/<mac>/meta-data`."""
    if not name.startswith("seed/"):
        return None
    var rest = tail(name, 5)
    var slash = find_byte(rest, 47)
    if slash < 0:
        return None
    var file_name = tail(rest, slash + 1)
    var file = _USER_DATA
    if file_name == "user-data":
        file = _USER_DATA
    elif file_name == "meta-data":
        file = _META_DATA
    else:
        return None
    try:
        var mac = MacAddress.parse(String(rest[byte=0:slash]))
        return Optional[_SeedWanted](_SeedWanted(mac^, file))
    except:
        return None


def _iso_name(name: String) -> Optional[IsoName]:
    """The ISO name a sealed set holds: checked by the seal at the start, so it is always a name; a name that is not is no
    boot set."""
    try:
        return Optional[IsoName](IsoName.parse(name))
    except:
        return None
