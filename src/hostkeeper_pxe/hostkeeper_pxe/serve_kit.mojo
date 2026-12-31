# =============================================================================
# serve_kit.mojo -- the kit of the tests of `serve`: the files a run reads (a sealed directory, the daemon config, the SSH keys,
# the token, the coordinator's CA), the packets of a client (DHCP, TFTP and HTTP, over real loopback sockets), and a run of
# `serve` on its own thread whose log lines the test reads as they come: each wait is for a line, an event, never for a time.
# =============================================================================
#
# The port of crates/hostkeeper-pxe/src/serve/tests/kit.rs. Where this differs from the Rust: a run is started with the flags
# of `serve` parsed by `ServeFlags.parse` (the one parser of them, which the program's command line also uses); its
# stop is a `Stop` handle; its log lines are a `Lines` buffer, stamped by the fixed second `NOW`; the clients are komira's UDP
# sockets and `serve_sys`'s TCP client, and every receive has a guard (`GUARD_MS`) that fails the test where a datagram never
# comes, never a bound a test measures.
# =============================================================================

from async_rt.reactor.graceful_shutdown import install_sigterm_handler
from async_rt.reactor.socket_setup import (
    bind_inet,
    close_fd,
    getsockname_port,
    inet_loopback_be,
    socket_tcp_nonblocking,
    wait_readable,
)
from async_rt.runtime.named_thread import NamedThread, ThreadBody
from libc.owned_fd import OwnedFd
from libc.process_calls import getegid, geteuid
from libc.udp_socket import Ipv4Address, UdpEndpoint, udp_bind, udp_local, udp_recv_from, udp_send_to
from std.memory import ArcPointer
from sync import SpinMutex

from hostkeeper_pxe._sys import write_bytes
from hostkeeper_pxe.platform import BootPlatform
from hostkeeper_pxe.seal import Seal, SealedDeb, SealedFile, SealedNetboot, SealedPlatforms, SealedSet
from hostkeeper_pxe.serve_sealed import deb_name, initrd_name, kernel_name, loader_names
from hostkeeper_pxe.testing import bytes_of, scratch, sha256_hex
from hostkeeper_pxe_seed.inputs import BootServer, LinuxPlatform, SocketAddrV4
from hostkeeper_proto.enrollment import InventoryRecord
from hostkeeper_steps._sys import chmod, join, mkdir_p

from hostkeeper_pxe.serve import ServePorts, serve_with
from hostkeeper_pxe.serve_fake import Coordinator, Fake, Pki, inventory_record, pki
from hostkeeper_pxe.serve_flags import ServeFlags
from hostkeeper_pxe.serve_log import Lines, Log
from hostkeeper_pxe.serve_platforms import boot_of
from hostkeeper_pxe.serve_pool import Stop
from hostkeeper_pxe.serve_sys import recv_some, send_some, tcp_connect, wait_writable
from hostkeeper_pxe.serve_text import find_byte, slice, tail

comptime TOKEN = "operator-token-0123456789abcdef-0123456789"
"""The operator token of the tests."""
comptime NOW: UInt64 = 1_800_000_000
"""The time every log line is stamped with."""
comptime RECORDED = "52:54:00:00:00:01"
"""The MAC of the recorded machine."""
comptime ENROLLED = "52:54:00:00:00:02"
"""The MAC of the enrolled machine."""
comptime SHIM_BYTES: Int = 1500
"""The sizes the parts of a sealed set are made with: the shim takes three TFTP blocks of the default size and a short one."""
comptime ISO_BYTES: Int = (1 << 20) + 4096
"""The ISO is more than one HTTP chunk."""
comptime GUARD_MS: Int = 60_000
"""How long a client waits for a datagram or a byte before it fails the test: a guard against a run that never answers."""
comptime DAEMON_CONFIG = (
    "coordinator     = \"https://192.0.2.1:8443\"\n"
    "ca_sha256       = \"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef\"\n"
    "release_channel = \"https://releases.example\"\n"
    "\n"
    "[trusted_signers]\n"
    "organisation  = \"komira-ai\"\n"
    "workflow      = \".github/workflows/release.yml\"\n"
    "refs          = [\"refs/tags/*\"]\n"
    "hosted_runner = true\n"
)
"""A daemon config the daemon's parser accepts."""
comptime KEY_BLOB = "AAAAC3NzaC1lZDI1NTE5AAAAIAcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcH"
"""The base64 blob of an ed25519 public key whose 32 key bytes are all 7."""


def local_server(port: Int) raises -> BootServer:
    """The boot server a run whose HTTP socket is at 127.0.0.1:`port` names in its menus and seeds."""
    return BootServer.new(SocketAddrV4(127, 0, 0, 1, UInt16(port)))


def all_platforms() -> List[LinuxPlatform]:
    """Both platforms, in the order of the Rust `LinuxPlatform::ALL`."""
    return LinuxPlatform.ALL()


def iso_name(platform: LinuxPlatform) -> String:
    """The ISO name of a platform's set."""
    return String("ubuntu-26.04.1-live-server-", platform.deb_arch(), ".iso")


def content(platform: LinuxPlatform, part: String, length: Int) -> List[UInt8]:
    """The bytes of a sealed file of `platform`: its part's name repeated to `length` bytes."""
    var pattern = bytes_of(String(part, " of ", platform, "; "))
    var out = List[UInt8](capacity=length)
    for i in range(length):
        out.append(pattern[i % len(pattern)])
    return out^


def _write(dir: String, name: String, bytes: List[UInt8]) raises -> SealedFile:
    """Writes `bytes` as `name` under `dir`, and what the seal says of it."""
    var path = join(dir, name)
    var cut = path.rfind("/").or_else(-1)
    mkdir_p(String(path[byte=:cut]))
    write_bytes(path, bytes)
    return SealedFile(UInt64(len(bytes)), name, sha256_hex(bytes))


def seal_dir(dir: String, platforms: List[LinuxPlatform]) raises -> Seal:
    """Writes the sealed directory of `platforms` at `dir`, and its seal."""
    var sets = SealedPlatforms()
    for platform in platforms:
        var boot = boot_of(platform)
        var loaders = loader_names(boot)
        var deb = _write(dir, deb_name(boot), content(platform, "deb", 300))
        var set = SealedSet(
            SealedDeb(deb.bytes, "c0ffee", deb.name, deb.sha256, "refs/tags/v1.2.3"),
            _write(dir, loaders[1], content(platform, "grub", 700)),
            _write(dir, initrd_name(boot), content(platform, "initrd", 400)),
            _write(dir, iso_name(platform), content(platform, "iso", ISO_BYTES)),
            _write(dir, kernel_name(boot), content(platform, "kernel", 200)),
            _write(dir, loaders[0], content(platform, "shim", SHIM_BYTES)),
        )
        sets.insert(platform.as_str(), set^)
    var seal = Seal(SealedNetboot("c0ffee", String("0") * 64, "refs/tags/v1.2.3"), sets^, 1, "26.04.1", "1.2.3")
    write_bytes(join(dir, "seal.json"), bytes_of(seal.to_json()))
    return seal^


def write_file(path: String, text: String, mode: Int) raises:
    """Writes `text` as `path`, with the permission bits `mode`."""
    write_bytes(path, bytes_of(text))
    chmod(path, mode)


struct Kit(Movable):
    """The files of a run, and the fake coordinator it reads."""

    var root: String
    """The scratch directory of the test."""
    var dir: String
    """The sealed directory."""
    var config: String
    """The daemon config."""
    var keys: String
    """The SSH keys file."""
    var ca: String
    """The coordinator's CA."""
    var token: String
    """The token file."""
    var pki: Pki
    var coordinator: Coordinator

    def __init__(out self, name: String, platforms: List[LinuxPlatform] = all_platforms()) raises:
        """A kit named `name` whose directory seals `platforms` (both by default), whose fake coordinator holds the record of
        `RECORDED` (`new-1`, not enrolled) and of `ENROLLED` (`old-1`, enrolled, its host id held as approved)."""
        self.root = scratch(name)
        self.dir = join(self.root, "boot")
        _ = seal_dir(self.dir, platforms)
        self.config = join(self.root, "hostkeeper.toml")
        write_file(self.config, DAEMON_CONFIG, 0o644)
        self.keys = join(self.root, "authorized_keys")
        write_file(self.keys, String("ssh-ed25519 ", KEY_BLOB, " operator@farm\n"), 0o644)
        self.pki = pki()
        self.ca = join(self.root, "ca.pem")
        write_file(self.ca, self.pki.ca, 0o644)
        self.token = join(self.root, "token")
        write_file(self.token, String(TOKEN, "\n"), 0o600)
        var fake = Fake()
        var records = List[InventoryRecord]()
        records.append(inventory_record("new-1", _one(RECORDED), False))
        records.append(inventory_record("old-1", _one(ENROLLED), True))
        fake.set_records(records^)
        self.coordinator = Coordinator.start(self.pki, fake^)

    def alive(self):
        """Marks the point up to which the kit is needed: a value is dropped after its last use, and the fake coordinator stops
        when the kit is dropped, so each test ends with this call."""
        pass

    def fake(self) -> Fake:
        """The fake coordinator's state."""
        return self.coordinator.fake.copy()

    def args(self, mode: String, reply_to: UdpEndpoint, extra: List[String] = List[String]()) -> List[String]:
        """The flags of a run in `mode` whose proxy offers go to `reply_to`, with `extra` after them."""
        var args = List[String]()
        for part in [
            "--mode",
            mode,
            "--address",
            "127.0.0.1",
            "--dhcp-listen",
            "127.0.0.1:0",
            "--proxy-listen",
            "127.0.0.1:0",
            "--tftp-listen",
            "127.0.0.1:0",
            "--http-listen",
            "127.0.0.1:0",
            "--dhcp-reply-to",
            String(reply_to),
            "--coordinator",
            self.coordinator.endpoint(),
            "--user-id",
            String(geteuid()),
            "--group-id",
            String(getegid()),
            "--tftp-timeout-ms",
            "50",
            "--ca-file",
            self.ca,
            "--token-file",
            self.token,
            "--dir",
            self.dir,
            "--daemon-config",
            self.config,
            "--ssh-authorized-keys",
            self.keys,
        ]:
            args.append(part)
        args.extend(extra.copy())
        return args^


def _one(text: String) -> List[String]:
    var out = List[String]()
    out.append(text)
    return out^


def flag_at(args: List[String], flag: String) -> Int:
    """The index of the value of `flag` in `args`; -1 when it is not there."""
    for i in range(len(args) - 1):
        if args[i] == flag:
            return i + 1
    return -1


struct RunEnd(Copyable, Movable):
    """How a run ended: the error it ended with, if any, and every line it logged."""

    var error: Optional[String]
    var lines: List[String]

    def __init__(out self, var error: Optional[String], var lines: List[String]):
        self.error = error^
        self.lines = lines^

    def ok(self) -> Bool:
        """Whether the run ended well."""
        return not self.error

    def why(self) -> String:
        """The error, or the empty text when the run ended well."""
        if self.error:
            return self.error.value()
        return String()


struct _Outcome(Movable):
    var lock: SpinMutex
    var error: Optional[String]

    def __init__(out self):
        self.lock = SpinMutex()
        self.error = None


struct _Serving(ThreadBody):
    var args: List[String]
    var owner: UInt32
    var ports: ServePorts
    var lines: Lines
    var outcome: ArcPointer[_Outcome]

    def __init__(
        out self, var args: List[String], owner: UInt32, var ports: ServePorts, lines: Lines, outcome: ArcPointer[_Outcome]
    ):
        self.args = args^
        self.owner = owner
        self.ports = ports^
        self.lines = lines.copy()
        self.outcome = outcome.copy()

    def run(mut self) raises:
        try:
            var flags = ServeFlags.parse(self.args)
            serve_with(flags, self.owner, self.ports.copy())
        except why:
            self.outcome[].lock.lock()
            self.outcome[].error = Optional[String](String(why))
            self.outcome[].lock.unlock()
        self.lines.close()


def address_in(line: String, label: String) -> Optional[UdpEndpoint]:
    """The address after `label ` in the start line."""
    var parts = line.split(String(label, " "))
    if len(parts) < 2:
        return None
    var rest = parts[1]
    var end = rest.byte_length()
    for i in range(rest.byte_length()):
        var b = rest.as_bytes()[i]
        if b == 44 or b == 32:
            end = i
            break
    return parse_endpoint(slice(String(rest), 0, end))


def parse_endpoint(text: String) -> Optional[UdpEndpoint]:
    """`a.b.c.d:port` as an endpoint."""
    var colon = text.rfind(":").or_else(-1)
    if colon < 0:
        return None
    var octets = slice(text, 0, colon).split(".")
    if len(octets) != 4:
        return None
    var numbers = List[Int]()
    for part in octets:
        try:
            numbers.append(Int(String(part)))
        except:
            return None
    for n in numbers:
        if n < 0 or n > 255:
            return None
    try:
        var port = Int(tail(text, colon + 1))
        return Optional[UdpEndpoint](
            UdpEndpoint(Ipv4Address(UInt8(numbers[0]), UInt8(numbers[1]), UInt8(numbers[2]), UInt8(numbers[3])), UInt16(port))
        )
    except:
        return None


struct Running(Movable):
    """A run of `serve` on its own thread."""

    var lines: Lines
    var cursor: Int
    """The index of the first line `wait` has not looked at."""
    var seen: List[String]
    """The lines `wait` has passed."""
    var stopper: Stop
    var outcome: ArcPointer[_Outcome]
    var thread: Optional[NamedThread[_Serving]]
    var dhcp: UdpEndpoint
    var proxy: Optional[UdpEndpoint]
    var tftp: UdpEndpoint
    var http: UdpEndpoint

    def __init__(out self, args: List[String], notify_socket: Optional[String] = None, host: Bool = False) raises:
        """Starts `args`, with `notify_socket` as the socket systemd named, and waits for the start line. With `host`, SIGINT
        and SIGTERM stop the run, as on a host."""
        if host:
            _ = install_sigterm_handler()
        self.lines = Lines()
        self.cursor = 0
        self.seen = List[String]()
        self.stopper = Stop()
        self.outcome = ArcPointer[_Outcome](_Outcome())
        var ports = ServePorts(Log.to_lines(NOW, self.lines), self.stopper.copy(), notify_socket.copy(), host)
        var zero = UdpEndpoint(Ipv4Address(0, 0, 0, 0), 0)
        self.dhcp = zero
        self.proxy = None
        self.tftp = zero
        self.http = zero
        self.thread = Optional[NamedThread[_Serving]](
            NamedThread[_Serving](
                String("pxe-test-run"), _Serving(args.copy(), geteuid(), ports^, self.lines, self.outcome)
            )
        )
        var started = self.wait("started in ")
        var dhcp = address_in(started, "DHCP")
        var tftp = address_in(started, "TFTP")
        var http = address_in(started, "HTTP")
        if not dhcp or not tftp or not http:
            raise Error(String("the start line names no address: ", started))
        self.dhcp = dhcp.value()
        self.proxy = address_in(started, "proxyDHCP")
        self.tftp = tftp.value()
        self.http = http.value()

    def wait(mut self, needle: String) raises -> String:
        """The next log line that holds `needle`; the lines before it are kept in `seen`. A run that ends first fails the
        test with what it said."""
        try:
            var at = self.lines.wait_for(needle, self.cursor)
            var all = self.lines.all()
            for i in range(self.cursor, at + 1):
                self.seen.append(all[i])
            self.cursor = at + 1
            return all[at]
        except e:
            var why = String()
            self.outcome[].lock.lock()
            if self.outcome[].error:
                why = self.outcome[].error.value()
            self.outcome[].lock.unlock()
            raise Error(String("the run did not say ", String("\"", needle, "\""), " (it ended with: ", why, "): ", e))

    def stop(var self) raises -> RunEnd:
        """Stops the run and waits for its end: its result, and every line it logged."""
        self.stopper.request()
        if self.thread:
            var joined = self.thread.take()
            _ = joined.join()
        var error = Optional[String]()
        self.outcome[].lock.lock()
        error = self.outcome[].error.copy()
        self.outcome[].lock.unlock()
        return RunEnd(error^, self.lines.all())


def refused(args: List[String], notify_socket: Optional[String] = None) raises -> RunEnd:
    """Runs `args` to its end, with `notify_socket` as the socket systemd named, for a start that is refused: its result and
    its lines. The stop is requested before the start, so that a start that is not refused ends at once."""
    var lines = Lines()
    var stop = Stop()
    stop.request()
    var error = Optional[String]()
    try:
        var flags = ServeFlags.parse(args)
        serve_with(flags, geteuid(), ServePorts(Log.to_lines(NOW, lines), stop.copy(), notify_socket.copy()))
    except why:
        error = Optional[String](String(why))
    return RunEnd(error^, lines.all())


struct Client(Movable):
    """A client's UDP socket on loopback."""

    var _fd: OwnedFd

    def __init__(out self) raises:
        self._fd = udp_bind(UdpEndpoint(Ipv4Address.LOOPBACK, 0))

    def local(self) raises -> UdpEndpoint:
        """The address of the socket."""
        return udp_local(self._fd.raw())

    def send_to(self, bytes: List[UInt8], to: UdpEndpoint) raises:
        """Sends the datagram `bytes` to `to`."""
        _ = udp_send_to(self._fd.raw(), Span(bytes), to)

    def receive(self) raises -> Tuple[List[UInt8], UdpEndpoint]:
        """The next datagram: its bytes and its sender."""
        if not wait_readable(self._fd.raw(), -1, GUARD_MS):
            raise Error("no datagram came")
        var buffer = List[UInt8](length=2048, fill=UInt8(0))
        var got = udp_recv_from(self._fd.raw(), Span(buffer))
        buffer.resize(got.byte_count, UInt8(0))
        return (buffer^, got.sender)

    def waiting(self) raises -> Bool:
        """Whether a datagram waits on the socket, without waiting for one."""
        return wait_readable(self._fd.raw(), -1, 0)


def octets(mac: String) raises -> List[UInt8]:
    """The octets of a MAC written `aa:bb:cc:dd:ee:ff`."""
    var out = List[UInt8]()
    for part in mac.split(":"):
        out.append(UInt8(atol(String(part), base=16)))
    return out^


def dhcp(
    kind: Int,
    mac: String,
    class_: Optional[String],
    arch: Optional[Int],
    requested: Optional[List[UInt8]],
) raises -> List[UInt8]:
    """A client's DHCP packet: the message type `kind` (1 DISCOVER, 3 REQUEST), from `mac`, with the vendor class, the
    architecture (option 93) and the requested address (option 50) given."""
    var p = List[UInt8](length=236, fill=UInt8(0))
    p[0] = 1
    p[1] = 1
    p[2] = 6
    p[4] = 0xDE
    p[5] = 0xAD
    p[6] = 0xBE
    p[7] = 0xEF
    var mac_octets = octets(mac)
    for i in range(6):
        p[28 + i] = mac_octets[i]
    p.append(99)
    p.append(130)
    p.append(83)
    p.append(99)
    p.append(53)
    p.append(1)
    p.append(UInt8(kind))
    if class_:
        p.append(60)
        p.append(UInt8(class_.value().byte_length()))
        p.extend(bytes_of(class_.value()))
    if arch:
        p.append(93)
        p.append(2)
        p.append(UInt8((arch.value() >> 8) & 0xFF))
        p.append(UInt8(arch.value() & 0xFF))
    if requested:
        p.append(50)
        p.append(4)
        p.extend(requested.value().copy())
    p.append(255)
    return p^


def address_octets(a: Int, b: Int, c: Int, d: Int) -> List[UInt8]:
    """The four octets of an IPv4 address."""
    var out = List[UInt8]()
    out.append(UInt8(a))
    out.append(UInt8(b))
    out.append(UInt8(c))
    out.append(UInt8(d))
    return out^


struct DhcpOptions(Copyable, Movable):
    """The options of a DHCP reply, by code."""

    var codes: List[Int]
    var values: List[List[UInt8]]

    def __init__(out self):
        self.codes = List[Int]()
        self.values = List[List[UInt8]]()

    def has(self, code: Int) -> Bool:
        """Whether the reply holds option `code`."""
        for c in self.codes:
            if c == code:
                return True
        return False

    def get(self, code: Int) -> List[UInt8]:
        """The value of option `code`; empty when the reply has none."""
        for i in range(len(self.codes)):
            if self.codes[i] == code:
                return self.values[i].copy()
        return List[UInt8]()


def options(reply: List[UInt8]) -> DhcpOptions:
    """The options of a DHCP reply, by code."""
    var out = DhcpOptions()
    var i = 240
    while i < len(reply) and reply[i] != 255:
        if reply[i] == 0:
            i += 1
            continue
        var length = Int(reply[i + 1])
        var value = List[UInt8]()
        for j in range(i + 2, i + 2 + length):
            value.append(reply[j])
        out.codes.append(Int(reply[i]))
        out.values.append(value^)
        i += 2 + length
    return out^


def rrq(name: String, options: List[Tuple[String, String]] = List[Tuple[String, String]]()) -> List[UInt8]:
    """A TFTP read request of `name` with `options`."""
    var p = List[UInt8]()
    p.append(0)
    p.append(1)
    p.extend(bytes_of(name))
    p.append(0)
    p.extend(bytes_of("octet"))
    p.append(0)
    for option in options:
        p.extend(bytes_of(option[0]))
        p.append(0)
        p.extend(bytes_of(option[1]))
        p.append(0)
    return p^


def ack(block: Int) -> List[UInt8]:
    """A TFTP ACK of `block`."""
    var p = List[UInt8]()
    p.append(0)
    p.append(4)
    p.append(UInt8((block >> 8) & 0xFF))
    p.append(UInt8(block & 0xFF))
    return p^


struct TftpResult(Copyable, Movable):
    """What a TFTP read came to: the file, or the error code and message."""

    var ok: Bool
    var file: List[UInt8]
    var code: Int
    var message: String

    def __init__(out self, var file: List[UInt8]):
        self.ok = True
        self.file = file^
        self.code = 0
        self.message = String()

    def __init__(out self, code: Int, message: String):
        self.ok = False
        self.file = List[UInt8]()
        self.code = code
        self.message = message.copy()


def tftp_read(
    server: UdpEndpoint, name: String, options: List[Tuple[String, String]] = List[Tuple[String, String]]()
) raises -> TftpResult:
    """Reads `name` from the TFTP server at `server`, acknowledging every block (and an OACK), from a new socket."""
    var socket = Client()
    return tftp_read_from(socket, server, name, options)


def _opcode(packet: List[UInt8]) -> Int:
    return Int(packet[0]) * 256 + Int(packet[1])


def tftp_read_from(
    socket: Client, server: UdpEndpoint, name: String, options: List[Tuple[String, String]] = List[Tuple[String, String]]()
) raises -> TftpResult:
    """`tftp_read` from `socket`."""
    socket.send_to(rrq(name, options), server)
    var file = List[UInt8]()
    var size = 512
    for option in options:
        if option[0] == "blksize":
            size = Int(option[1])
    while True:
        var got = socket.receive()
        var packet = got[0].copy()
        var from_ = got[1]
        var op = _opcode(packet)
        if op == 3:
            var block = Int(packet[2]) * 256 + Int(packet[3])
            for i in range(4, len(packet)):
                file.append(packet[i])
            socket.send_to(ack(block), from_)
            if len(packet) - 4 < size:
                return TftpResult(file^)
        elif op == 5:
            var code = Int(packet[2]) * 256 + Int(packet[3])
            var text = List[UInt8]()
            for i in range(4, len(packet) - 1):
                text.append(packet[i])
            return TftpResult(code, String(unsafe_from_utf8=Span(text)))
        elif op == 6:
            socket.send_to(ack(0), from_)
        else:
            raise Error(String("TFTP opcode ", op))


struct HttpAnswer(Copyable, Movable):
    """An HTTP answer: its status, its head and its body."""

    var status: Int
    var head: String
    var body: List[UInt8]

    def __init__(out self, status: Int, head: String, var body: List[UInt8]):
        self.status = status
        self.head = head.copy()
        self.body = body^


def http(server: UdpEndpoint, method: String, path: String) raises -> HttpAnswer:
    """`method path` of the HTTP server at `server`, on a connection of its own, which is closed on every path."""
    var connected = tcp_connect(Int(server.address.bits), Int(server.port))
    if connected < 0:
        raise Error(String("connect failed (errno ", -Int(connected), ")"))
    var socket = OwnedFd(connected)
    var fd = socket.raw()
    var request = bytes_of(String(method, " ", path, " HTTP/1.1\r\nHost: boot\r\nConnection: close\r\nContent-Length: 0\r\n\r\n"))
    var sent = 0
    while sent < len(request):
        var n = send_some(fd, Span(request)[sent:])
        if n > 0:
            sent += n
        elif n == -11:
            _ = wait_writable(fd, GUARD_MS)
        else:
            raise Error(String("write failed (errno ", -n, ")"))
    var bytes = List[UInt8]()
    while True:
        if not wait_readable(fd, -1, GUARD_MS):
            raise Error("the server sent no more and did not close")
        var got = recv_some(fd, 256 * 1024)
        if got[1] == 11 or got[1] == 4:
            continue
        if got[1] != 0 or len(got[0]) == 0:
            break
        bytes.extend(got[0].copy())
    _ = socket^
    var split = -1
    for i in range(len(bytes) - 3):
        if bytes[i] == 13 and bytes[i + 1] == 10 and bytes[i + 2] == 13 and bytes[i + 3] == 10:
            split = i
            break
    if split < 0:
        raise Error("an answer with no head")
    var head = String(unsafe_from_utf8=Span(bytes)[0:split])
    var body = List[UInt8]()
    for i in range(split + 4, len(bytes)):
        body.append(bytes[i])
    return HttpAnswer(Int(slice(head, 9, 12)), head, body^)


def header(head: String, name: String) -> Optional[String]:
    """The value of the header `name` in `head`, found without regard to case."""
    var lines = head.split("\r\n")
    for i in range(1, len(lines)):
        var line = String(lines[i])
        var colon = find_byte(line, 58)
        if colon > 0 and slice(line, 0, colon).lower() == name.lower():
            return Optional[String](String(tail(line, colon + 1).strip()))
    return None


def with_flag(args: List[String], flag: String, value: String) -> List[String]:
    """`args` with the value of `flag` replaced by `value`."""
    var out = args.copy()
    var at = flag_at(args, flag)
    if at >= 0:
        out[at] = value.copy()
    return out^


def refusal(args: List[String]) raises -> String:
    """The refusal of `args`: its error, once no line was logged."""
    var end = refused(args)
    if len(end.lines) != 0:
        raise Error(String("a line was logged before the refusal: ", end.lines[0]))
    if end.ok():
        raise Error("the start was not refused")
    return end.why()


def proxy_args(kit: Kit, extra: List[String] = List[String]()) raises -> List[String]:
    """The flags of a proxy-mode run of `kit`, with `extra` after them; its offers go to a socket nobody reads."""
    var sink = Client()
    return kit.args("proxy", sink.local(), extra)


def a_closed_tcp_port() raises -> Int:
    """A port of the loopback address that nothing listens on."""
    var fd = socket_tcp_nonblocking()
    bind_inet(fd, inet_loopback_be(), UInt16(0))
    var port = Int(getsockname_port(fd))
    close_fd(fd)
    return port
