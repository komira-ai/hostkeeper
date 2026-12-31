# =============================================================================
# reach.mojo -- the addresses the coordinator's name is dialed at, and the one it was last reached at.
# =============================================================================
#
# The port of crates/hostkeeper-link/src/reach.rs, with the lookup of dial.rs (`SystemLookup`).
#
# The coordinator is the name of the daemon config's `coordinator`; its certificate is checked against that name whatever
# address is dialed. Each call asks `Reach.candidates()` for the addresses to try, in order, and tells `Reach.reached()` the
# one whose TLS handshake completed:
#
#  1. the addresses the name looks up to, in the lookup's order but for the address remembered, which goes first when it is one
#     of them (a name of several addresses, which a resolver may give in another order at each lookup, keeps being reached at
#     the one it was reached at);
#  2. the address remembered: the last one whose handshake completed as the coordinator, in this run or (given by the daemon
#     with `Reach.remembering()`) in an earlier one;
#  3. the daemon config's `coordinator_ip`, at the URL's port.
#
# Each address is given once, at its first place. A lookup that fails leaves the other two. A new address of the lookup is
# tried first, and is remembered only once its handshake completes. A URL whose host is an address is that address, and
# nothing is looked up. One log line is written at each change of how the coordinator is reached; reaching it through its
# name, the state a daemon starts in, writes nothing.
#
# Deviations from the Rust: a `Reach` is a handle (its copies share what it remembers), and its lookup is called by one
# thread at a time, the thread of the heartbeat. `SystemLookup` is komira's resolver called inline (IPv4 only at the pin, so
# an IPv6 name has no address until K55's dial lands) and there is no background lookup: a resolver that hangs holds the
# heartbeat up for as long as the resolver waits. A lookup that fails with an operating-system number keeps its kind through
# that number (`link_error_of`).
# =============================================================================

from std.memory import ArcPointer

from net.dns import SockAddr as NetSockAddr, resolve_host
from sync import SpinMutex

from hostkeeper_config.daemon import DaemonConfig
from hostkeeper_config.ip import IpAddr
from hostkeeper_steps._sys import IoError

from hostkeeper_link._errors import ErrorKind
from hostkeeper_link.port_traits import Lookup, SockAddr4
from hostkeeper_link.ports import LinkError, Log
from hostkeeper_link.trust import Endpoint, EndpointError


def link_error_of(error: IoError) -> LinkError:
    """The link's error of a lookup that failed: the kind of the file layer's error, or the kind of its operating-system
    number when the file layer has no kind of its own for it."""
    var kind = ErrorKind.of_io(error)
    if kind == ErrorKind.OTHER and error.errno != 0:
        kind = ErrorKind.from_errno(error.errno)
    return LinkError.transport(kind)


def socket_text(addr: SockAddr4) -> String:
    """`addr` as a socket address is written: `192.0.2.1:443`, or `[::1]:443` for an IPv6 address."""
    if addr.ip.is_v4():
        return String(addr.ip) + ":" + String(addr.port)
    return "[" + String(addr.ip) + "]:" + String(addr.port)


def _same(a: SockAddr4, b: SockAddr4) -> Bool:
    return a.ip == b.ip and a.port == b.port


def _packed(ip: IpAddr) -> UInt32:
    """The IPv4 address in the order komira's socket layer wants: the first octet in the lowest byte."""
    var octets = ip.octets()
    return (
        UInt32(octets[0]) | (UInt32(octets[1]) << 8) | (UInt32(octets[2]) << 16) | (UInt32(octets[3]) << 24)
    )


def ipv4_be(ip: IpAddr) -> UInt32:
    """The network-order IPv4 address komira dials; 0 for an IPv6 address, which cannot be dialed."""
    if not ip.is_v4():
        return 0
    return _packed(ip)


struct Source(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Where an address the coordinator is dialed at came from."""

    var _value: Int

    comptime NAME = Source(0)
    """The lookup of the coordinator's name, or the URL's address."""
    comptime REMEMBERED = Source(1)
    """The last address whose handshake completed as the coordinator."""
    comptime CONFIGURED = Source(2)
    """The daemon config's `coordinator_ip`."""

    def __init__(out self, value: Int):
        self._value = value

    def __eq__(self, other: Self) -> Bool:
        return self._value == other._value

    def __ne__(self, other: Self) -> Bool:
        return self._value != other._value

    def write_to(self, mut writer: Some[Writer]):
        if self._value == 0:
            writer.write("name")
        elif self._value == 1:
            writer.write("remembered")
        else:
            writer.write("configured")


struct Candidate(Copyable, Movable):
    """An address to dial, and where it came from."""

    var addr: SockAddr4
    var source: Source

    def __init__(out self, addr: SockAddr4, source: Source):
        self.addr = addr.copy()
        self.source = source


def _push(mut candidates: List[Candidate], addr: SockAddr4, source: Source):
    """Adds `addr` unless it is among `candidates` already: each address is given once, at its first place."""
    for i in range(len(candidates)):
        if _same(candidates[i].addr, addr):
            return
    candidates.append(Candidate(addr, source))


struct _ReachState(Movable):
    """What the reach knows between calls."""

    var lock: SpinMutex
    var remembered: Optional[SockAddr4]
    """The last address whose handshake completed as the coordinator."""
    var via: Source
    """Where the address last reached came from: the name until another is reached."""
    var lookup_failed: Optional[String]
    """Why the last lookup failed; none when it answered."""

    def __init__(out self):
        self.lock = SpinMutex()
        self.remembered = None
        self.via = Source.NAME
        self.lookup_failed = None


struct _LookupCell[L: Lookup](Movable):
    var lookup: Self.L

    def __init__(out self, var lookup: Self.L):
        self.lookup = lookup^


struct Reach[L: Lookup, G: Log](Copyable, Movable):
    """The coordinator's name, and where it is dialed. A handle: its copies share what it remembers."""

    var _endpoint: Endpoint
    var _configured: Optional[SockAddr4]
    var _log: Self.G
    var _state: ArcPointer[_ReachState]
    var _lookup: ArcPointer[_LookupCell[Self.L]]

    def __init__(
        out self,
        var endpoint: Endpoint,
        var configured: Optional[SockAddr4],
        var lookup: Self.L,
        var log: Self.G,
    ):
        self._endpoint = endpoint^
        self._configured = configured^
        self._log = log^
        self._state = ArcPointer[_ReachState](_ReachState())
        self._lookup = ArcPointer[_LookupCell[Self.L]](_LookupCell[Self.L](lookup^))

    @staticmethod
    def new(config: DaemonConfig, var lookup: Self.L, var log: Self.G) raises EndpointError -> Self:
        """The reach of the coordinator of `config`: its name, looked up through `lookup`, and its `coordinator_ip`; logging
        to `log`. Nothing is remembered yet. Raises `EndpointError` when the config's coordinator address is not one the
        links dial."""
        var endpoint = Endpoint.of(config.coordinator)
        var configured = Optional[SockAddr4]()
        if config.coordinator_ip:
            configured = Optional[SockAddr4](SockAddr4(config.coordinator_ip.value().copy(), endpoint.port))
        return Self(endpoint^, configured^, lookup^, log^)

    def remembering(self, addr: SockAddr4) -> Self:
        """The same reach, remembering `addr` as the address last reached: the one an earlier run kept. It is dialed as any
        remembered address is."""
        self._state[].lock.lock()
        self._state[].remembered = Optional[SockAddr4](addr.copy())
        self._state[].lock.unlock()
        return self.copy()

    def name(self) -> String:
        """The coordinator's name, as the URL writes it (an address without brackets when the URL's host is one)."""
        return self._endpoint.host.copy()

    def port(self) -> UInt16:
        """The port the coordinator is dialed on."""
        return self._endpoint.port

    def remembered(self) -> Optional[SockAddr4]:
        """The last address whose handshake completed as the coordinator; none before the first."""
        self._state[].lock.lock()
        var out = self._state[].remembered.copy()
        self._state[].lock.unlock()
        return out^

    def endpoint(self) -> Endpoint:
        """Where the coordinator is: its authority, host and port."""
        return self._endpoint.copy()

    def candidates(self) raises IoError -> List[Candidate]:
        """The addresses to dial, in order: the name's, the remembered one, the configured one. Raises the lookup's error when
        it failed and there is no other address."""
        var named = List[SockAddr4]()
        var failure = Optional[IoError]()
        var literal = IpAddr.parse(self._endpoint.host)
        if literal:
            named.append(SockAddr4(literal.value().copy(), self._endpoint.port))
        else:
            try:
                named = self._lookup[].lookup.lookup(self._endpoint.host, self._endpoint.port)
            except e:
                failure = Optional[IoError](e^)
        self._state[].lock.lock()
        if failure:
            self._state[].lookup_failed = Optional[String](String(failure.value()))
        else:
            self._state[].lookup_failed = None
        var remembered = self._state[].remembered.copy()
        self._state[].lock.unlock()
        if remembered:
            for at in range(len(named)):
                if _same(named[at], remembered.value()):
                    var moved = named[at].copy()
                    var j = at
                    while j > 0:
                        named[j] = named[j - 1].copy()
                        j -= 1
                    named[0] = moved^
                    break
        var candidates = List[Candidate]()
        for i in range(len(named)):
            _push(candidates, named[i], Source.NAME)
        if remembered:
            # A remembered address that is the configured one is the configured one: where it came from does not change from
            # one call to the next.
            var source = Source.REMEMBERED
            if self._configured and _same(self._configured.value(), remembered.value()):
                source = Source.CONFIGURED
            _push(candidates, remembered.value(), source)
        if self._configured:
            _push(candidates, self._configured.value(), Source.CONFIGURED)
        if len(candidates) == 0:
            if failure:
                raise failure.take()
            raise IoError.own(IoError.NOT_FOUND, "the name has no address")
        return candidates^

    def reached(self, candidate: Candidate):
        """Records that `candidate`'s handshake completed as the coordinator: it is remembered, and a line is logged when
        that changes where the address came from."""
        self._state[].lock.lock()
        var changed = self._state[].via != candidate.source
        self._state[].remembered = Optional[SockAddr4](candidate.addr.copy())
        self._state[].via = candidate.source
        var failed = self._state[].lookup_failed.copy()
        self._state[].lock.unlock()
        if not changed:
            return
        var why = String("no address its name looks up to answered as it")
        if failed:
            why = String("its name cannot be looked up: ") + failed.value()
        var name = self._endpoint.host.copy()
        var addr = socket_text(candidate.addr)
        var line = String()
        if candidate.source == Source.NAME:
            line = "the coordinator " + name + " answers at " + addr
        elif candidate.source == Source.REMEMBERED:
            line = (
                "the coordinator " + name + " answers at " + addr + ", the last address that answered as it (" + why + ")"
            )
        else:
            line = (
                "the coordinator "
                + name
                + " answers at "
                + addr
                + ", the daemon config's coordinator_ip ("
                + why
                + ")"
            )
        self._log.line(line)


struct SystemLookup(Lookup, Copyable, Movable):
    """The system resolver, as komira calls it: an address (IPv4 or IPv6) is itself, and a name is looked up by
    `getaddrinfo`, IPv4 only. It waits as long as the resolver does."""

    def __init__(out self):
        pass

    def lookup(mut self, host: String, port: UInt16) raises IoError -> List[SockAddr4]:
        var literal = IpAddr.parse(host)
        var out = List[SockAddr4]()
        if literal:
            out.append(SockAddr4(literal.value().copy(), port))
            return out^
        var found: List[NetSockAddr]
        try:
            found = resolve_host(host, port)
        except e:
            raise IoError.other(String(e))
        for i in range(len(found)):
            var be = found[i].ip.v4_be
            var ip = IpAddr.v4(
                UInt8(be & 0xFF), UInt8((be >> 8) & 0xFF), UInt8((be >> 16) & 0xFF), UInt8((be >> 24) & 0xFF)
            )
            out.append(SockAddr4(ip^, port))
        return out^
