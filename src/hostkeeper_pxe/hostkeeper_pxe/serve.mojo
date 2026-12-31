# =============================================================================
# serve.mojo -- `pxe serve` (docs/design/network-install.md, section 3, item N9): it serves a directory the `prepare` step
# sealed to the machines the coordinator's inventory may install, in one of two modes, until it is stopped. It keeps no durable
# state: what it learns in a run is in memory, and it reads the inventory from the coordinator for each answer.
# =============================================================================
#
# The port of crates/hostkeeper-pxe/src/serve.rs. The start, in this order (`serve_with`):
#
#   0. With `--notify-systemd`, the socket systemd named must be known (`ServePorts`): a start without it is refused before
#      anything is bound.
#   1. The extra partitions and the kernel parameters are checked as a whole: a GPT label, a mount point or a parameter's name
#      given twice, or too many of either, refuses the start. The files the flags name are read as the starting user (root on
#      a host): the daemon config, with the daemon's own loader (a config the daemon would refuse is refused here, before a
#      seed is made), the repository directory `--repositories` names, if given, with the daemon's loader of repository
#      entries (`repositories.mojo`), the SSH keys file, and the coordinator's CA; the token file is opened and checked, not
#      read.
#   2. Every socket is bound (`serve_sockets.mojo`): the ports are below 1024.
#   3. The process drops to `--user-id` and `--group-id` (`hostkeeper_pxe.privilege`).
#   4. The token is read from the descriptor opened in step 1, and the sealed directory is checked against its seal: any
#      difference refuses the start, naming the file.
#   5. The threads start. The coordinator is read once: a read that fails refuses the start (the operator is there to see the
#      token or the address is wrong), and so does a `--reinstall` that names no record. The start is logged, with the
#      platforms that have a boot set. With `--notify-systemd`, `READY=1` is then sent to systemd's notify socket
#      (`serve_notify.mojo`); a send that fails refuses the run.
#   6. DHCP, TFTP and HTTP are served (`serve_dhcp.mojo`, `serve_tftp.mojo`, `serve_http.mojo`, over `serve_server.mojo`)
#      until the stop.
#
# No packet is read before step 6, so none is parsed as root.
#
# Where this differs from the Rust: there is no async runtime. A run has one listener thread for each socket (the DHCP, the
# proxyDHCP, the TFTP and the HTTP), and a lane of `Pool.WORKERS` worker threads, all started in step 5 and never added to
# (design section 3.2): a datagram, a TFTP request or an HTTP connection is one job of the lane, and a job that finds no idle
# worker is dropped (a datagram is lost as on a full socket queue; a connection is closed). The stop is a `Stop` handle: on a
# host, SIGINT or SIGTERM request it (the host's handler of komira's `graceful_shutdown`), and a test requests it itself.
# `serve_with` takes the notify socket in `ServePorts` and reads no environment. The program's own `serve` verb is `HostServe`
# of cli.mojo, which calls it.
# =============================================================================

from async_rt.reactor.graceful_shutdown import install_sigterm_handler, shutdown_requested
from async_rt.reactor.socket_io import try_io_accept
from async_rt.reactor.socket_setup import close_fd, wait_readable
from async_rt.runtime.named_thread import NamedThread, ThreadBody
from libc.udp_socket import UdpEndpoint, udp_recv_from

from hostkeeper_config import debug_str
from hostkeeper_enrollment.names import MacAddress
from hostkeeper_pxe.privilege import DropTo, drop_to
from hostkeeper_pxe.serve_sealed import Sealed
from hostkeeper_pxe.trust import read_trusted
from hostkeeper_pxe_packets.dhcp import Mode, Port
from hostkeeper_pxe_packets.dhcp_packet import MAX_PACKET
from hostkeeper_pxe_seed.inputs import (
    BootServer,
    LinuxPlatform,
    DaemonConfigText,
    InstallDisk,
    RepositoryFiles,
    SerialConsole,
    SocketAddrV4,
)
from hostkeeper_pxe_seed.kernel import KernelParameters
from hostkeeper_pxe_seed.keys import AuthorizedKeys
from hostkeeper_pxe_seed.partitions import ExtraPartitions
from hostkeeper_steps._sys import read_file, read_text
from hostkeeper_wire import HostId
from hostkeeper_wire.secret import OpenToken, open_token

from hostkeeper_pxe import repositories
from hostkeeper_pxe.serve_answers import RunFacts, answers
from hostkeeper_pxe.serve_dhcp import answer as dhcp_answer
from hostkeeper_pxe.serve_flags import ServeFlags
from hostkeeper_pxe.serve_http import serve_connection
from hostkeeper_pxe.serve_inventory import Coordinator, Snapshot
from hostkeeper_pxe.serve_log import Log
from hostkeeper_pxe.serve_notify import ready
from hostkeeper_pxe.serve_platforms import linux_of_boot
from hostkeeper_pxe.serve_pool import Lane, Pool, Stop, Work
from hostkeeper_pxe.serve_server import Server, Settings
from hostkeeper_pxe.serve_sockets import Addresses, Bound, endpoint_of
from hostkeeper_pxe.serve_tftp import MAX_DATAGRAM, request as tftp_request
from hostkeeper_pxe.serve_text import Why, is_utf8, join


comptime _DHCP: Int = 0
comptime _TFTP: Int = 1
comptime _HTTP: Int = 2
comptime _FAILED_POLLS: Int = 100
"""How many polls in a row may fail before a listener gives up: a signal ends a poll with an error, which is no reason to stop
listening; a descriptor that stays broken is."""


struct ServePorts(Copyable, Movable):
    """What a run of `serve` takes from its host: where its log goes and by which clock, when it stops, and the notify socket
    systemd named for the process (`NOTIFY_SOCKET`, read by `main`), used only with `--notify-systemd`."""

    var log: Log
    var stop: Stop
    var notify_socket: Optional[String]
    var host: Bool
    """Whether SIGINT and SIGTERM stop the run."""

    def __init__(out self, var log: Log, var stop: Stop, var notify_socket: Optional[String], host: Bool = False):
        self.log = log^
        self.stop = stop^
        self.notify_socket = notify_socket^
        self.host = host

    @staticmethod
    def host_ports(var notify_socket: Optional[String]) raises Why -> ServePorts:
        """The host's: the system clock, standard error, SIGINT or SIGTERM, and the notify socket `main` read from the
        environment. Raises when the stop cannot be made."""
        try:
            _ = install_sigterm_handler()
            return ServePorts(Log(), Stop(), notify_socket^, True)
        except e:
            raise Why(String("cannot make the run's stop: ", e))


def shown(path: String, why: String) -> Why:
    """`path`, then why it was refused."""
    return Why(String(path, ": ", why))


struct SeedCommon(Copyable, Movable):
    """What every seed of a run is made from besides its install, its boot server and where its deb is taken from, as the flags
    of `serve` name it."""

    var daemon_config: DaemonConfigText
    """`--daemon-config`, checked by the daemon's parser."""
    var keys: AuthorizedKeys
    """`--ssh-authorized-keys`."""
    var install_disk: InstallDisk
    """`--install-disk`; the smallest SSD when not given."""
    var serial_console: Optional[SerialConsole]
    """`--serial-console`."""
    var repositories: Optional[RepositoryFiles]
    """`--repositories`, checked by the daemon's loader."""
    var extra_partitions: ExtraPartitions
    """`--extra-partition`, checked as a whole."""
    var kernel_parameters: KernelParameters
    """`--kernel-parameter`, checked as a whole."""

    def __init__(
        out self,
        daemon_config: DaemonConfigText,
        keys: AuthorizedKeys,
        install_disk: InstallDisk,
        serial_console: Optional[SerialConsole],
        repositories: Optional[RepositoryFiles],
        extra_partitions: ExtraPartitions,
        kernel_parameters: KernelParameters,
    ):
        self.daemon_config = daemon_config.copy()
        self.keys = keys.copy()
        self.install_disk = install_disk.copy()
        self.serial_console = serial_console.copy()
        self.repositories = repositories.copy()
        self.extra_partitions = extra_partitions.copy()
        self.kernel_parameters = kernel_parameters.copy()


def read_seed_common(flags: ServeFlags, owner: UInt32) raises Why -> SeedCommon:
    """Step 1 of the start up to the coordinator's CA: the extra partitions and the kernel parameters checked as a whole,
    then the daemon config (with the daemon's own loader, the file owned by `owner`), the repository directory, if named, and
    the SSH keys file, read as the starting user; with the install disk and the serial console of the flags. Raises the line
    that says why, naming the flag's value or the file."""
    var extra_partitions: ExtraPartitions
    try:
        extra_partitions = ExtraPartitions.new(flags.extra_partition)
    except e:
        raise Why(String(e))
    var kernel_parameters: KernelParameters
    try:
        kernel_parameters = KernelParameters.new(flags.kernel_parameter)
    except e:
        raise Why(String(e))
    var bytes: List[UInt8]
    try:
        bytes = read_trusted(flags.daemon_config, owner)
    except e:
        raise shown(flags.daemon_config, String(e))
    if not is_utf8(bytes):
        raise shown(flags.daemon_config, "not UTF-8")
    var config = String(unsafe_from_utf8=Span(bytes))
    var daemon_config: DaemonConfigText
    try:
        daemon_config = DaemonConfigText.parse(config)
    except e:
        raise shown(flags.daemon_config, String(e))
    var files = Optional[RepositoryFiles]()
    if flags.repositories:
        files = Optional[RepositoryFiles](repositories.read(flags.repositories.value(), owner))
    var text: String
    try:
        text = read_text(flags.ssh_authorized_keys)
    except e:
        raise shown(flags.ssh_authorized_keys, String(e))
    var keys: AuthorizedKeys
    try:
        keys = AuthorizedKeys.parse(text)
    except e:
        raise shown(flags.ssh_authorized_keys, String(e))
    var disk = InstallDisk()
    if flags.install_disk:
        disk = flags.install_disk.value().copy()
    return SeedCommon(
        daemon_config,
        keys,
        disk,
        flags.serial_console,
        files,
        extra_partitions,
        kernel_parameters,
    )


def check_reinstall(reinstall: List[HostId], snapshot: Snapshot) raises Why:
    """Refuses a `--reinstall` that names no record of `snapshot`, naming the first such host id. Raises the line that says
    which host id."""
    for i in range(len(reinstall)):
        var found = False
        for j in range(len(snapshot.records)):
            if snapshot.records[j].host_id == reinstall[i]:
                found = True
        if not found:
            raise Why(String("--reinstall ", reinstall[i], ": no inventory record has that host id"))


def sorted_unique(ids: List[HostId]) -> List[HostId]:
    """`ids` in order, each once: the set the Rust keeps them in."""
    var out = List[HostId]()
    for i in range(len(ids)):
        var at = 0
        var present = False
        while at < len(out) and out[at] < ids[i]:
            at += 1
        if at < len(out) and out[at] == ids[i]:
            present = True
        if not present:
            out.insert(at, ids[i].copy())
    return out^


def serve_with(flags: ServeFlags, owner: UInt32, var ports: ServePorts) raises Why:
    """Runs `serve` as `flags` say, the daemon config owned by `owner` (root, 0, on a host), over `ports`, until the stop.
    Raises the line the command prints: why the start was refused, or why a socket of the run failed."""
    var notify = Optional[String]()
    if flags.notify_systemd:
        if not ports.notify_socket:
            raise Why("--notify-systemd was given, but systemd set no notify socket (NOTIFY_SOCKET)")
        notify = ports.notify_socket.copy()
    var common = read_seed_common(flags, owner)
    var ca_pem: List[UInt8]
    try:
        ca_pem = read_file(flags.ca_file)
    except e:
        raise shown(flags.ca_file, String(e))
    if not is_utf8(ca_pem):
        raise shown(flags.ca_file, "not UTF-8")
    var token: OpenToken
    try:
        token = open_token(flags.token_file)
    except e:
        raise Why(String(e))
    var proxy = Optional[SocketAddrV4]()
    if flags.mode == Mode.PROXY:
        proxy = Optional[SocketAddrV4](flags.proxy_listen)
    var bound: Bound
    try:
        bound = Bound.bind(Addresses(flags.dhcp_listen, proxy, flags.tftp_listen, flags.http_listen, flags.interface))
    except e:
        raise Why(String(e))
    var to = DropTo(flags.user_id, flags.group_id)
    try:
        drop_to(to)
    except e:
        raise Why(String(e))
    var secret: String
    try:
        secret = token^.read()
    except e:
        raise Why(String(e))
    var sealed: Sealed
    try:
        sealed = Sealed.open(flags.dir)
    except e:
        raise shown(flags.dir, String(e))
    var settings = Settings(
        flags.mode,
        flags.address,
        common.daemon_config,
        common.keys,
        common.install_disk,
        common.serial_console,
        common.extra_partitions,
        common.kernel_parameters,
        common.repositories,
        sorted_unique(flags.reinstall),
        flags.tftp_timeout_ms,
    )
    var start = Start(settings^, bound^, flags.coordinator, ca_pem^, secret^, flags.dhcp_reply_to, to, notify^)
    _run(start^, sealed^, ports^)


struct Start(Movable):
    """Everything a run starts from, once the privileges are dropped."""

    var settings: Settings
    var bound: Bound
    var coordinator: String
    var ca_pem: List[UInt8]
    var token: String
    var reply_to: SocketAddrV4
    var dropped: DropTo
    var notify: Optional[String]
    """The notify socket to send `READY=1` to once started; none without `--notify-systemd`."""

    def __init__(
        out self,
        var settings: Settings,
        var bound: Bound,
        coordinator: String,
        var ca_pem: List[UInt8],
        var token: String,
        reply_to: SocketAddrV4,
        dropped: DropTo,
        var notify: Optional[String],
    ):
        self.settings = settings^
        self.bound = bound^
        self.coordinator = coordinator.copy()
        self.ca_pem = ca_pem^
        self.token = token^
        self.reply_to = reply_to
        self.dropped = dropped.copy()
        self.notify = notify^


struct Job(Work):
    """One datagram, one request or one connection, for a worker of the lane."""

    var kind: Int
    var server: Server
    var fd: Int32
    """For a datagram, the socket it came in on (the listener's, which outlives the lane); for a connection, the connection."""
    var port: Port
    var reply_to: UdpEndpoint
    var bytes: List[UInt8]
    var from_: UdpEndpoint

    def __init__(
        out self,
        kind: Int,
        server: Server,
        fd: Int32,
        port: Port,
        reply_to: UdpEndpoint,
        var bytes: List[UInt8],
        from_: UdpEndpoint,
    ):
        self.kind = kind
        self.server = server.copy()
        self.fd = fd
        self.port = port
        self.reply_to = reply_to
        self.bytes = bytes^
        self.from_ = from_

    def run(mut self, stop: Stop):
        if self.kind == _DHCP:
            dhcp_answer(self.server, self.fd, self.port, self.reply_to, self.bytes, self.from_)
        elif self.kind == _TFTP:
            tftp_request(self.server, self.bytes, self.from_, stop)
        else:
            serve_connection(self.server, self.fd, stop)


struct _Listener(ThreadBody):
    """The thread that takes what one socket receives, and gives each datagram, request or connection to the lane."""

    var kind: Int
    var server: Server
    var fd: Int32
    var port: Port
    var reply_to: UdpEndpoint
    var pool: Pool[Job]
    var stop: Stop

    def __init__(
        out self,
        kind: Int,
        server: Server,
        fd: Int32,
        port: Port,
        reply_to: UdpEndpoint,
        pool: Pool[Job],
        stop: Stop,
    ):
        self.kind = kind
        self.server = server.copy()
        self.fd = fd
        self.port = port
        self.reply_to = reply_to
        self.pool = pool.copy()
        self.stop = stop.copy()

    def run(mut self) raises:
        var size = MAX_PACKET + 1
        if self.kind == _TFTP:
            size = MAX_DATAGRAM
        var buffer = List[UInt8](length=size, fill=UInt8(0))
        var failed = 0
        while not self.stop.requested():
            var ready = False
            try:
                ready = wait_readable(self.fd, self.stop.fd(), -1)
                failed = 0
            except:
                failed += 1
                if failed >= _FAILED_POLLS:
                    return
                continue
            if not ready or self.stop.requested():
                continue
            if self.kind == _HTTP:
                var accepted = try_io_accept(self.fd)
                if accepted.is_ready():
                    var connection = Int32(accepted.value())
                    var job = Job(_HTTP, self.server, connection, self.port, self.reply_to, List[UInt8](), self.reply_to)
                    if not self.pool.submit(job^):
                        close_fd(connection)
                continue
            try:
                var got = udp_recv_from(self.fd, Span(buffer))
                var bytes = List[UInt8](capacity=got.byte_count)
                for i in range(got.byte_count):
                    bytes.append(buffer[i])
                var job = Job(self.kind, self.server, self.fd, self.port, self.reply_to, bytes^, got.sender)
                _ = self.pool.submit(job^)
            except:
                continue


def _ready(start: Start) raises Why:
    """Tells systemd the start is complete, when the flag asked for it."""
    if start.notify:
        try:
            ready(start.notify.value())
        except e:
            raise Why(String("cannot tell systemd the start is complete, on ", start.notify.value(), ": ", e))


def _run(var start: Start, var sealed: Sealed, var ports: ServePorts) raises Why:
    """Steps 5 and 6 of the module documentation."""
    var log = ports.log.copy()
    var http_address = SocketAddrV4(0, 0, 0, 0, 0)
    var octets = start.settings.address.octets()
    http_address = SocketAddrV4(octets[0], octets[1], octets[2], octets[3], UInt16(start.bound.http_port()))
    var http: BootServer
    try:
        http = BootServer.new(http_address)
    except e:
        raise Why(String("--address ", start.settings.address, ": ", e))
    var coordinator: Coordinator
    try:
        coordinator = Coordinator.new(start.coordinator, start.ca_pem, start.token)
    except e:
        raise Why(String(e))
    var snapshot: Snapshot
    try:
        snapshot = coordinator.snapshot()
    except e:
        raise Why(String("the coordinator could not be read: ", e))
    check_reinstall(start.settings.reinstall, snapshot)
    var platforms = List[LinuxPlatform]()
    var boot_platforms = sealed.platforms()
    for i in range(len(boot_platforms)):
        platforms.append(linux_of_boot(boot_platforms[i]))
    var at_start = answers(
        snapshot,
        RunFacts(start.settings.mode, platforms.copy(), start.settings.reinstall.copy(), List[MacAddress]()),
    )
    var names = List[String]()
    for i in range(len(platforms)):
        names.append(String(platforms[i]))
    log.line(
        String(
            "started in ",
            start.settings.mode,
            " mode as uid ",
            start.dropped.uid,
            " gid ",
            start.dropped.gid,
            ", answering as ",
            start.settings.address,
            ": the boot sets of hostkeeper ",
            sealed.version(),
            " for ",
            join(names, " and "),
            "; DHCP ",
            start.bound.dhcp_local(),
            ", proxyDHCP ",
            start.bound.proxy_local(),
            ", TFTP ",
            start.bound.tftp_local(),
            ", HTTP ",
            start.bound.http_local(),
        )
    )
    _ready(start)
    var skipped = sealed.skipped()
    for i in range(len(skipped)):
        log.line(
            String(
                "the seal names the platform ",
                debug_str(skipped[i]),
                ", which this release does not serve: it is not served",
            )
        )
    for i in range(len(start.settings.reinstall)):
        log.line(
            String(
                "--reinstall ",
                start.settings.reinstall[i],
                ": its record is installed even while a host or a pending request holds it",
            )
        )
    log.line(
        String(
            "the coordinator holds ",
            len(snapshot.records),
            " records and ",
            len(snapshot.pending),
            " pending requests; ",
            len(at_start.menus),
            " MACs are in the answer set",
        )
    )
    var reply_to = endpoint_of(start.reply_to)
    var server = Server(start.settings.copy(), http, sealed^, coordinator^, log.copy())
    var stop = ports.stop.copy()
    var pool = Pool[Job]()
    var threads = List[NamedThread[_Listener]]()
    var lane: Lane[Job]
    try:
        lane = Lane[Job](pool, stop)
        threads.append(
            NamedThread[_Listener](
                String("pxe-dhcp"),
                _Listener(_DHCP, server, start.bound.dhcp.raw(), Port.DHCP, reply_to, pool, stop),
            )
        )
        threads.append(
            NamedThread[_Listener](
                String("pxe-tftp"),
                _Listener(_TFTP, server, start.bound.tftp.raw(), Port.DHCP, reply_to, pool, stop),
            )
        )
        threads.append(
            NamedThread[_Listener](
                String("pxe-http"),
                _Listener(_HTTP, server, start.bound.http.raw(), Port.DHCP, reply_to, pool, stop),
            )
        )
        if start.bound.proxy:
            threads.append(
                NamedThread[_Listener](
                    String("pxe-proxy"),
                    _Listener(_DHCP, server, start.bound.proxy.value().raw(), Port.PROXY_DHCP, reply_to, pool, stop),
                )
            )
    except e:
        stop.request()
        raise Why(String("a thread of the run cannot be started: ", e))
    _wait_for_stop(ports.host, stop)
    stop.request()
    for i in range(len(threads)):
        try:
            _ = threads[i].join()
        except:
            pass
    lane.finish(pool)
    # The sockets the listeners read are closed with `start`, which is dropped after its last use: here, once they ended.
    start.bound.alive()
    log.line("stopped")


def _wait_for_stop(host: Bool, stop: Stop):
    """Waits until the stop is requested: by a copy of the handle, or on a host by SIGINT or SIGTERM."""
    while not stop.requested():
        if host and shutdown_requested():
            return
        try:
            _ = wait_readable(stop.fd(), -1, 100)
        except:
            pass
