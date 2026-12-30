# =============================================================================
# dhcp.mojo -- DHCP on the farm LAN, in each of `pxe`'s two modes.
# =============================================================================
#
# The port of crates/hostkeeper-pxe-packets/src/dhcp/mod.rs. `DhcpService.on_packet` takes one datagram, the port it came
# in on, the answer set and the boot sets, and gives one `Outcome`:
#
#   - Proxy mode. A DISCOVER on the DHCP port, and a REQUEST on the proxyDHCP port (4011), from a client whose vendor class
#     is `PXEClient` or `HTTPClient`, whose MAC is in the answer set, and whose platform has a boot set, gets a `Reply`: an
#     offer, or an ACK, that gives no address and names the boot file of its platform (a TFTP name for `PXEClient`, an
#     `http://` URL for `HTTPClient`). Every other packet is `Outcome.IGNORED`, with the reason.
#   - Router mode. Nothing is ever sent. A DISCOVER's architecture is kept for its MAC (the outcome `DISCOVER`); a REQUEST that
#     names the address the router offered (option 50) teaches the address, its client's MAC and its architecture
#     (the outcome `LEASE`), which `DhcpService.lease(...)` then gives for that address. A REQUEST that states no architecture takes
#     the one of the last DISCOVER with its MAC.
#
# The platform a client is installed as is that of its architecture (option 93, first value), or, when it states none, the
# platform of its record in the answer set. A record whose platform disagrees with the firmware's is answered with nothing.
#
# Where this differs from the Rust: `Outcome` and `Ignored` are each one struct of a `kind` with the fields of every kind
# (the fields a kind does not use hold fixed placeholders, so two values compare field by field); `Ignored` is the error
# of the proxy rules and its `Display` is `write_to`; the answer set is `AnswerSet` (`mac_map.mojo`).
# =============================================================================

from hostkeeper_wire import Platform

from hostkeeper_pxe_packets.arch import BootSets, ClientArch, same_arch
from hostkeeper_pxe_packets.dhcp_learn import Lease, Learner
from hostkeeper_pxe_packets.dhcp_packet import BootClass, DhcpError, MessageType, Packet
from hostkeeper_pxe_packets.ipv4 import Ipv4
from hostkeeper_pxe_packets.mac import Mac
from hostkeeper_pxe_packets.mac_map import AnswerSet


@fieldwise_init
struct Mode(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """How `pxe` offers network boot (its flag `--mode`)."""

    var _index: Int

    comptime PROXY = Mode(0)
    """A proxyDHCP server: the router gives the address, this answers with the boot file."""
    comptime ROUTER = Mode(1)
    """The router names the boot server and `hostkeeper/boot.efi`; this sends no DHCP packet."""

    def __eq__(self, other: Self) -> Bool:
        return self._index == other._index

    def write_to(self, mut writer: Some[Writer]):
        """`proxy` or `router`."""
        if self._index == 0:
            writer.write("proxy")
        else:
            writer.write("router")


@fieldwise_init
struct Port(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """The socket a datagram came in on."""

    var _index: Int

    comptime DHCP = Port(0)
    """The DHCP server port (67 by default): broadcasts from clients."""
    comptime PROXY_DHCP = Port(1)
    """The proxyDHCP port (4011 by default): a PXE client's REQUEST to the proxy after its offer. Router mode does not
    use it."""

    def __eq__(self, other: Self) -> Bool:
        return self._index == other._index

    def write_to(self, mut writer: Some[Writer]):
        """`DHCP` or `proxyDHCP`."""
        if self._index == 0:
            writer.write("DHCP")
        else:
            writer.write("proxyDHCP")


@fieldwise_init
struct Server(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """This server, as its replies name it."""

    var address: Ipv4
    """The address on the farm LAN: `siaddr` and option 54 of each reply, the TFTP server, and the host of each `http://`
    boot file."""
    var http_port: Int
    """The port of the HTTP server, in each `http://` boot file."""

    def __eq__(self, other: Self) -> Bool:
        return self.address == other.address and self.http_port == other.http_port

    def write_to(self, mut writer: Some[Writer]):
        """The address and the port."""
        writer.write(self.address, ":", self.http_port)


@fieldwise_init
struct ReplyTo(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Where a `Reply` is sent."""

    var _index: Int

    comptime BROADCAST = ReplyTo(0)
    """The limited broadcast address, to the client port 68: the answer to a DISCOVER, whose client has no address yet."""
    comptime SENDER = ReplyTo(1)
    """The address and port the request came from: the answer to a REQUEST on UDP 4011, sent from the address the router
    gave."""

    def __eq__(self, other: Self) -> Bool:
        return self._index == other._index

    def write_to(self, mut writer: Some[Writer]):
        """`Broadcast` or `Sender`."""
        if self._index == 0:
            writer.write("Broadcast")
        else:
            writer.write("Sender")


struct Reply(Copyable, Equatable, Movable, Writable):
    """A packet to send, in proxy mode."""

    var mac: Mac
    """The client it answers."""
    var platform: Platform
    """The platform whose boot loader it names."""
    var boot_file: String
    """The boot file it names: a TFTP name, or an `http://` URL."""
    var bytes: List[UInt8]
    """The packet."""
    var to: ReplyTo
    """Where to send it."""

    def __init__(out self, mac: Mac, platform: Platform, boot_file: String, var bytes: List[UInt8], to: ReplyTo):
        self.mac = mac
        self.platform = platform
        self.boot_file = boot_file.copy()
        self.bytes = bytes^
        self.to = to

    def __eq__(self, other: Self) -> Bool:
        if len(self.bytes) != len(other.bytes):
            return False
        for i in range(len(self.bytes)):
            if self.bytes[i] != other.bytes[i]:
                return False
        return (
            self.mac == other.mac
            and self.platform == other.platform
            and self.boot_file == other.boot_file
            and self.to == other.to
        )

    def write_to(self, mut writer: Some[Writer]):
        """A form for a failed assertion: the client, the platform, the boot file, the length of the packet and where it
        goes."""
        writer.write(
            "Reply { mac: ",
            self.mac,
            ", platform: ",
            self.platform,
            ", boot_file: ",
            self.boot_file,
            ", bytes: ",
            len(self.bytes),
            " bytes, to: ",
            self.to,
            " }",
        )


struct Ignored(Copyable, Equatable, Movable, Writable):
    """Why a datagram got no reply, or taught nothing."""

    comptime MALFORMED: Int = 0
    """Not a DHCP packet this crate reads (`error`)."""
    comptime NOT_REQUEST: Int = 1
    """A BOOTREPLY (`op` 2): from a server, not a client (`mac`)."""
    comptime NOT_ANSWERED: Int = 2
    """A message type this mode does not answer or learn from on this port (`mac`, `message_type`, `port`, `mode`)."""
    comptime RELAYED: Int = 3
    """Forwarded by a relay agent: this server answers only its own broadcast domain (`mac`, `relay`)."""
    comptime NOT_NETWORK_BOOT: Int = 4
    """No `PXEClient` or `HTTPClient` vendor class: an ordinary client, or the installer's own (`mac`)."""
    comptime NOT_IN_ANSWER_SET: Int = 5
    """The MAC is not in the answer set (`mac`)."""
    comptime NO_PLATFORM: Int = 6
    """The client states no architecture and its record no platform (`mac`)."""
    comptime UNSUPPORTED_ARCH: Int = 7
    """The architecture is one this design does not install (`mac`, `arch`)."""
    comptime PLATFORM_DISAGREES: Int = 8
    """The record's platform is not the firmware's (`mac`, `record`, `firmware`)."""
    comptime NO_BOOT_SET: Int = 9
    """The platform has no boot set (`mac`, `platform`)."""
    comptime OTHER_SERVER: Int = 10
    """A REQUEST to UDP 4011 that names another server in option 54 (`mac`, `server`)."""
    comptime NO_ADDRESS: Int = 11
    """Router mode: a REQUEST with no requested address (option 50), such as a renewal (`mac`)."""

    var kind: Int
    """Which reason this is."""
    var error: DhcpError
    """The error of `MALFORMED`."""
    var mac: Mac
    """The client, of every kind but `MALFORMED`."""
    var message_type: MessageType
    """The message type of `NOT_ANSWERED`."""
    var port: Port
    """The port of `NOT_ANSWERED`."""
    var mode: Mode
    """The mode of `NOT_ANSWERED`."""
    var relay: Ipv4
    """The relay's address (`giaddr`) of `RELAYED`."""
    var arch: ClientArch
    """The option 93 of `UNSUPPORTED_ARCH`."""
    var record: Platform
    """The record's platform of `PLATFORM_DISAGREES`."""
    var firmware: Platform
    """The platform of the architecture the firmware states, of `PLATFORM_DISAGREES`."""
    var platform: Platform
    """The platform of `NO_BOOT_SET`."""
    var server: Ipv4
    """The server `OTHER_SERVER` names."""

    def __init__(
        out self,
        kind: Int,
        error: DhcpError,
        mac: Mac,
        message_type: MessageType,
        port: Port,
        mode: Mode,
        relay: Ipv4,
        arch: ClientArch,
        record: Platform,
        firmware: Platform,
        platform: Platform,
        server: Ipv4,
    ):
        self.kind = kind
        self.error = error.copy()
        self.mac = mac
        self.message_type = message_type
        self.port = port
        self.mode = mode
        self.relay = relay
        self.arch = arch
        self.record = record
        self.firmware = firmware
        self.platform = platform
        self.server = server

    @staticmethod
    def _blank(kind: Int, mac: Mac) -> Self:
        """A value of `kind` for `mac` whose other fields hold their placeholders."""
        return Self(
            kind,
            DhcpError.no_cookie(),
            mac,
            MessageType.DISCOVER,
            Port.DHCP,
            Mode.PROXY,
            Ipv4.unspecified(),
            ClientArch(0),
            Platform.LINUX_X86_64,
            Platform.LINUX_X86_64,
            Platform.LINUX_X86_64,
            Ipv4.unspecified(),
        )

    @staticmethod
    def malformed(error: DhcpError) -> Self:
        """Not a DHCP packet this crate reads (Rust's `From<DhcpError>`)."""
        var out = Self._blank(Self.MALFORMED, Mac(0))
        out.error = error.copy()
        return out^

    @staticmethod
    def not_request(mac: Mac) -> Self:
        """A BOOTREPLY from `mac`."""
        return Self._blank(Self.NOT_REQUEST, mac)

    @staticmethod
    def not_answered(mac: Mac, message_type: MessageType, port: Port, mode: Mode) -> Self:
        """A message of `message_type` from `mac` on `port` that `mode` does not answer."""
        var out = Self._blank(Self.NOT_ANSWERED, mac)
        out.message_type = message_type
        out.port = port
        out.mode = mode
        return out^

    @staticmethod
    def relayed(mac: Mac, relay: Ipv4) -> Self:
        """A packet from `mac` forwarded by `relay`."""
        var out = Self._blank(Self.RELAYED, mac)
        out.relay = relay
        return out^

    @staticmethod
    def not_network_boot(mac: Mac) -> Self:
        """`mac` is not a network-boot client."""
        return Self._blank(Self.NOT_NETWORK_BOOT, mac)

    @staticmethod
    def not_in_answer_set(mac: Mac) -> Self:
        """`mac` is not in the answer set."""
        return Self._blank(Self.NOT_IN_ANSWER_SET, mac)

    @staticmethod
    def no_platform(mac: Mac) -> Self:
        """`mac` states no architecture and its record no platform."""
        return Self._blank(Self.NO_PLATFORM, mac)

    @staticmethod
    def unsupported_arch(mac: Mac, arch: ClientArch) -> Self:
        """`mac` states the architecture `arch`, which is not installed."""
        var out = Self._blank(Self.UNSUPPORTED_ARCH, mac)
        out.arch = arch
        return out^

    @staticmethod
    def platform_disagrees(mac: Mac, record: Platform, firmware: Platform) -> Self:
        """The record of `mac` is `record`, and its firmware states `firmware`."""
        var out = Self._blank(Self.PLATFORM_DISAGREES, mac)
        out.record = record
        out.firmware = firmware
        return out^

    @staticmethod
    def no_boot_set(mac: Mac, platform: Platform) -> Self:
        """`mac` is `platform`, which has no boot set."""
        var out = Self._blank(Self.NO_BOOT_SET, mac)
        out.platform = platform
        return out^

    @staticmethod
    def other_server(mac: Mac, server: Ipv4) -> Self:
        """The request of `mac` names the server `server`."""
        var out = Self._blank(Self.OTHER_SERVER, mac)
        out.server = server
        return out^

    @staticmethod
    def no_address(mac: Mac) -> Self:
        """The request of `mac` names no address."""
        return Self._blank(Self.NO_ADDRESS, mac)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and self.error == other.error
            and self.mac == other.mac
            and self.message_type == other.message_type
            and self.port == other.port
            and self.mode == other.mode
            and self.relay == other.relay
            and self.arch == other.arch
            and self.record == other.record
            and self.firmware == other.firmware
            and self.platform == other.platform
            and self.server == other.server
        )

    def write_to(self, mut writer: Some[Writer]):
        """The Rust `Display`: what `serve` logs when a machine got no answer."""
        if self.kind == Self.MALFORMED:
            writer.write(self.error)
        elif self.kind == Self.NOT_REQUEST:
            writer.write("a BOOTREPLY from ", self.mac, ", not a client's request")
        elif self.kind == Self.NOT_ANSWERED:
            writer.write(
                "a ",
                self.message_type,
                " from ",
                self.mac,
                " on the ",
                self.port,
                " port is not answered in ",
                self.mode,
                " mode",
            )
        elif self.kind == Self.RELAYED:
            writer.write("a packet from ", self.mac, " forwarded by the relay ", self.relay)
        elif self.kind == Self.NOT_NETWORK_BOOT:
            writer.write(self.mac, " is not a network-boot client")
        elif self.kind == Self.NOT_IN_ANSWER_SET:
            writer.write(self.mac, " is not in the answer set")
        elif self.kind == Self.NO_PLATFORM:
            writer.write(self.mac, " states no architecture and its record no platform")
        elif self.kind == Self.UNSUPPORTED_ARCH:
            writer.write(self.mac, " states the architecture ", self.arch, ", which is not installed")
        elif self.kind == Self.PLATFORM_DISAGREES:
            writer.write(
                "the record of ", self.mac, " is ", self.record, ", and its firmware states ", self.firmware
            )
        elif self.kind == Self.NO_BOOT_SET:
            writer.write(self.mac, " is ", self.platform, ", which has no boot set")
        elif self.kind == Self.OTHER_SERVER:
            writer.write("the request of ", self.mac, " names the server ", self.server)
        else:
            writer.write("the request of ", self.mac, " names no address")


struct Outcome(Copyable, Equatable, Movable, Writable):
    """What a datagram came to."""

    comptime REPLY: Int = 0
    """Proxy mode: send `reply`."""
    comptime DISCOVER: Int = 1
    """Router mode: a DISCOVER; its architecture `arch`, when it states one, is kept for its MAC `mac`."""
    comptime LEASE: Int = 2
    """Router mode: a REQUEST taught the address its client takes (`lease`)."""
    comptime IGNORED: Int = 3
    """Nothing is sent or learned, for the reason `ignored`."""

    var kind: Int
    """Which outcome this is."""
    var reply: Reply
    """The reply of `REPLY`."""
    var mac: Mac
    """The client of `DISCOVER`."""
    var arch: Optional[ClientArch]
    """Its option 93, if any, of `DISCOVER`."""
    var lease: Lease
    """The lease of `LEASE`."""
    var ignored: Ignored
    """The reason of `IGNORED`."""

    def __init__(
        out self,
        kind: Int,
        var reply: Reply,
        mac: Mac,
        arch: Optional[ClientArch],
        var lease: Lease,
        var ignored: Ignored,
    ):
        self.kind = kind
        self.reply = reply^
        self.mac = mac
        self.arch = arch.copy()
        self.lease = lease^
        self.ignored = ignored^

    @staticmethod
    def _reply_blank() -> Reply:
        return Reply(Mac(0), Platform.LINUX_X86_64, String(), List[UInt8](), ReplyTo.BROADCAST)

    @staticmethod
    def _lease_blank() -> Lease:
        return Lease(Ipv4.unspecified(), Mac(0), Optional[ClientArch]())

    @staticmethod
    def of_reply(var reply: Reply) -> Self:
        """Proxy mode: send `reply`."""
        return Self(
            Self.REPLY, reply^, Mac(0), Optional[ClientArch](), Self._lease_blank(), Ignored.no_address(Mac(0))
        )

    @staticmethod
    def discover(mac: Mac, arch: Optional[ClientArch]) -> Self:
        """Router mode: a DISCOVER from `mac` that states `arch`, if any."""
        return Self(
            Self.DISCOVER, Self._reply_blank(), mac, arch.copy(), Self._lease_blank(), Ignored.no_address(Mac(0))
        )

    @staticmethod
    def of_lease(var lease: Lease) -> Self:
        """Router mode: a REQUEST taught `lease`."""
        return Self(
            Self.LEASE, Self._reply_blank(), Mac(0), Optional[ClientArch](), lease^, Ignored.no_address(Mac(0))
        )

    @staticmethod
    def of_ignored(var ignored: Ignored) -> Self:
        """Nothing is sent or learned, for the reason `ignored`."""
        return Self(
            Self.IGNORED, Self._reply_blank(), Mac(0), Optional[ClientArch](), Self._lease_blank(), ignored^
        )

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and self.reply == other.reply
            and self.mac == other.mac
            and same_arch(self.arch, other.arch)
            and self.lease == other.lease
            and self.ignored == other.ignored
        )

    def write_to(self, mut writer: Some[Writer]):
        """A form for a failed assertion: the kind and what it carries."""
        if self.kind == Self.REPLY:
            writer.write("Reply(", self.reply, ")")
        elif self.kind == Self.DISCOVER:
            writer.write("Discover { mac: ", self.mac, ", arch: ")
            if self.arch:
                writer.write(self.arch.value().debug())
            else:
                writer.write("None")
            writer.write(" }")
        elif self.kind == Self.LEASE:
            writer.write("Lease(", self.lease, ")")
        else:
            writer.write("Ignored(", self.ignored, ")")


def _platform_of(mac: Mac, arch: Optional[ClientArch], record: Optional[Platform]) raises Ignored -> Platform:
    """The platform `mac` is installed as: its firmware's (from `arch`), which must agree with the record's when the
    record has one; the record's when the firmware states none."""
    if not arch:
        if not record:
            raise Ignored.no_platform(mac)
        return record.value()
    var firmware = arch.value().platform()
    if not firmware:
        raise Ignored.unsupported_arch(mac, arch.value())
    if record and record.value() != firmware.value():
        raise Ignored.platform_disagrees(mac, record.value(), firmware.value())
    return firmware.value()


struct DhcpService(Copyable, Movable):
    """The DHCP side of one run of `pxe`. It holds what router mode learned in this run, in memory only: a run starts
    with nothing learned."""

    var _mode: Mode
    var _server: Server
    var _learner: Learner

    def __init__(out self, mode: Mode, server: Server):
        """A service of `mode` that names `server` in its replies, having learned nothing."""
        self._mode = mode
        self._server = server
        self._learner = Learner()

    def on_packet(mut self, port: Port, bytes: List[UInt8], answers: AnswerSet, boot: BootSets) -> Outcome:
        """What the datagram `bytes`, which came in on `port`, comes to. `answers` and `boot` are those read for this
        answer; router mode reads neither."""
        try:
            var packet = Packet.parse(bytes)
            return self._on_parsed(packet, port, answers, boot)
        except error:
            return Outcome.of_ignored(Ignored.malformed(error))

    def _on_parsed(mut self, packet: Packet, port: Port, answers: AnswerSet, boot: BootSets) -> Outcome:
        """What a packet that was read comes to."""
        var mac = packet.mac()
        if not packet.is_request():
            return Outcome.of_ignored(Ignored.not_request(mac))
        var kind = packet.message_type()
        if self._mode == Mode.PROXY and (
            (port == Port.DHCP and kind == MessageType.DISCOVER)
            or (port == Port.PROXY_DHCP and kind == MessageType.REQUEST)
        ):
            try:
                return Outcome.of_reply(self._proxy(packet, port, answers, boot))
            except ignored:
                return Outcome.of_ignored(ignored.copy())
        if self._mode == Mode.ROUTER and port == Port.DHCP and kind == MessageType.DISCOVER:
            var arch = packet.arch()
            self._learner.discover(mac, arch)
            return Outcome.discover(mac, arch)
        if self._mode == Mode.ROUTER and port == Port.DHCP and kind == MessageType.REQUEST:
            var lease = self._learner.request(mac, packet.requested_address(), packet.arch())
            if lease:
                return Outcome.of_lease(lease.value().copy())
            return Outcome.of_ignored(Ignored.no_address(mac))
        return Outcome.of_ignored(Ignored.not_answered(mac, kind, port, self._mode))

    def lease(self, address: Ipv4) -> Optional[Lease]:
        """What router mode learned for `address` in this run: the client that took it last, and its architecture; none
        when no REQUEST named it."""
        return self._learner.lease(address)

    def _proxy(self, packet: Packet, port: Port, answers: AnswerSet, boot: BootSets) raises Ignored -> Reply:
        """The proxy reply to a DISCOVER on the DHCP port or a REQUEST on the proxyDHCP port."""
        var mac = packet.mac()
        var relay = packet.relay()
        if not relay.is_unspecified():
            raise Ignored.relayed(mac, relay)
        var found_class = packet.boot_class()
        if not found_class:
            raise Ignored.not_network_boot(mac)
        var boot_class = found_class.value()
        var found_record = answers.get(mac)
        if not found_record:
            raise Ignored.not_in_answer_set(mac)
        var platform = _platform_of(mac, packet.arch(), found_record.value().copy())
        var found_loaders = boot.loaders(platform)
        if not found_loaders:
            raise Ignored.no_boot_set(mac, platform)
        var loaders = found_loaders.value().copy()
        var kind = MessageType.OFFER
        var to = ReplyTo.BROADCAST
        if port == Port.PROXY_DHCP:
            var server_id = packet.server_id()
            if server_id and server_id.value() != self._server.address:
                raise Ignored.other_server(mac, server_id.value())
            kind = MessageType.ACK
            to = ReplyTo.SENDER
        var boot_file = loaders.shim.copy()
        if boot_class == BootClass.HTTP:
            boot_file = (
                String("http://")
                + String(self._server.address)
                + ":"
                + String(self._server.http_port)
                + "/"
                + loaders.shim
            )
        var bytes = packet.reply(kind, self._server.address, boot_class, boot_file)
        return Reply(mac, platform, boot_file, bytes^, to)
