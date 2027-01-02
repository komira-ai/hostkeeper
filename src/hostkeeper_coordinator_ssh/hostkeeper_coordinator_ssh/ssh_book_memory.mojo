# =============================================================================
# ssh_book_memory.mojo -- the book of the SSH tunnels in memory, for tests that do not need a database.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/ssh_book_memory.rs: the twin of the Postgres book (`ssh_book_pg.mojo`), which passes the
# same suite (`ssh_book_conformance.mojo`). It is built over the memory ledger (`ssh_ledger_memory.mojo`): it reads the certificates and
# revocations from it, takes its clock, and appends its lines to its chain, a refused write of which changes nothing here either.
#
# Differences from the Rust code: the state is behind an `ArcPointer`, so that the copy the tunnels hold and the copy a test reads see
# the same rows (Rust shares an `Arc`); the tables are lists searched in order, which is enough for a test double, and the tunnels are
# kept in the order of their ids. There is no lock, for there are no threads.
# =============================================================================

from std.memory import ArcPointer

from hostkeeper_coordinator_ssh.ssh_book import (
    ADDRESS_CHANGED,
    Book,
    BookError,
    COORDINATOR,
    Cause,
    Closing,
    HOSTKEY_CHANGED,
    HOSTKEY_PINNED,
    HostKeys,
    OpenRefused,
    Opened,
    Opening,
    PinRefused,
    Polled,
    TUNNEL_CLOSE,
    TUNNEL_OPEN,
    address_detail,
    close_detail,
    keys_detail,
    open_detail,
    same_set,
)
from hostkeeper_coordinator_ssh.ssh_ledger import Line
from hostkeeper_coordinator_ssh.ssh_ledger_memory import MemoryLedger


struct _Host(Copyable, Movable):
    var host_id: String
    var address: String
    var seen_unix: UInt64
    var reported: List[String]

    def __init__(out self, var host_id: String):
        self.host_id = host_id^
        self.address = String()
        self.seen_unix = 0
        self.reported = List[String]()


struct _Pin(Copyable, Movable):
    var host_id: String
    var fingerprints: List[String]

    def __init__(out self, var host_id: String, var fingerprints: List[String]):
        self.host_id = host_id^
        self.fingerprints = fingerprints^


struct _Tunnel(Copyable, Movable):
    var id: UInt64
    var operator: String
    var host_id: String
    var serial: UInt64
    var instance: String
    var opened_unix: UInt64
    var last_seen_unix: UInt64

    def __init__(
        out self,
        id: UInt64,
        var operator: String,
        var host_id: String,
        serial: UInt64,
        var instance: String,
        opened_unix: UInt64,
    ):
        self.id = id
        self.operator = operator^
        self.host_id = host_id^
        self.serial = serial
        self.instance = instance^
        self.opened_unix = opened_unix
        self.last_seen_unix = opened_unix


struct _State(Movable):
    var hosts: List[_Host]
    var pins: List[_Pin]
    var tunnels: List[_Tunnel]
    """In the order of the ids."""
    var last_id: UInt64

    def __init__(out self):
        self.hosts = List[_Host]()
        self.pins = List[_Pin]()
        self.tunnels = List[_Tunnel]()
        self.last_id = 0

    def host(self, host_id: String) -> Int:
        for i in range(len(self.hosts)):
            if self.hosts[i].host_id == host_id:
                return i
        return -1

    def pin(self, host_id: String) -> Int:
        for i in range(len(self.pins)):
            if self.pins[i].host_id == host_id:
                return i
        return -1

    def tunnel(self, id: UInt64) -> Int:
        for i in range(len(self.tunnels)):
            if self.tunnels[i].id == id:
                return i
        return -1


def _sub(a: UInt64, b: UInt64) -> UInt64:
    if a < b:
        return 0
    return a - b


def _has(ids: List[UInt64], id: UInt64) -> Bool:
    for i in range(len(ids)):
        if ids[i] == id:
            return True
    return False


def _close_line(now: UInt64, by: String, host_id: String, var detail: String) -> Line:
    return Line(now, by.copy(), String(TUNNEL_CLOSE), Optional[String](host_id.copy()), detail^)


struct MemoryBook(Book, Copyable, Movable):
    """The book in memory, over a memory ledger. Copies share one state."""

    var ledger: MemoryLedger
    var _state: ArcPointer[_State]

    def __init__(out self, var ledger: MemoryLedger):
        self.ledger = ledger^
        self._state = ArcPointer[_State](_State())

    @staticmethod
    def over(ledger: MemoryLedger) -> MemoryBook:
        """A book that reads the certificates of `ledger`, takes its clock and appends its lines to its chain."""
        return MemoryBook(ledger.copy())

    # ---- what a test reads and moves ----

    def tunnel_ids(self) -> List[UInt64]:
        """The ids of the tunnels held, ascending."""
        var out = List[UInt64]()
        for i in range(len(self._state[].tunnels)):
            out.append(self._state[].tunnels[i].id)
        return out^

    def seen(self, host_id: String) -> Optional[UInt64]:
        """When the host was last heard from, if it was."""
        var at = self._state[].host(host_id)
        if at < 0:
            return Optional[UInt64]()
        return Optional[UInt64](self._state[].hosts[at].seen_unix)

    def address(self, host_id: String) -> Optional[String]:
        """The address the host was last heard from, if it was."""
        var at = self._state[].host(host_id)
        if at < 0:
            return Optional[String]()
        return Optional[String](self._state[].hosts[at].address.copy())

    def shift_host(self, host_id: String, secs: UInt64, back: Bool):
        """Moves the host's last heartbeat `secs` back, or forward when `back` is false; a host not held is left."""
        var at = self._state[].host(host_id)
        if at < 0:
            return
        if back:
            self._state[].hosts[at].seen_unix = _sub(self._state[].hosts[at].seen_unix, secs)
        else:
            self._state[].hosts[at].seen_unix += secs

    def age_tunnel(self, id: UInt64, secs: UInt64):
        """Moves the time the tunnel was opened and last refreshed `secs` back; a tunnel not held is left."""
        var at = self._state[].tunnel(id)
        if at < 0:
            return
        self._state[].tunnels[at].opened_unix = _sub(self._state[].tunnels[at].opened_unix, secs)
        self._state[].tunnels[at].last_seen_unix = _sub(self._state[].tunnels[at].last_seen_unix, secs)

    # ---- the book ----

    def heard(self, host_id: String, address: String, reported: List[String]) raises BookError:
        var now = self.ledger.now()
        var at = self._state[].host(host_id)
        var lines = List[Line]()
        if at >= 0 and self._state[].hosts[at].address != address:
            lines.append(
                Line(
                    now,
                    String(COORDINATOR),
                    String(ADDRESS_CHANGED),
                    Optional[String](host_id.copy()),
                    address_detail(self._state[].hosts[at].address, address),
                )
            )
        var pin = self._state[].pin(host_id)
        if len(reported) > 0 and pin >= 0:
            var was = List[String]()
            if at >= 0:
                was = self._state[].hosts[at].reported.copy()
            ref pinned = self._state[].pins[pin].fingerprints
            if not same_set(pinned, reported) and not same_set(was, reported):
                lines.append(
                    Line(
                        now,
                        String(COORDINATOR),
                        String(HOSTKEY_CHANGED),
                        Optional[String](host_id.copy()),
                        keys_detail(pinned, reported),
                    )
                )
        if len(lines) > 0:
            try:
                self.ledger.append_lines(lines^)
            except e:
                raise BookError(String(e))
        if at < 0:
            self._state[].hosts.append(_Host(host_id.copy()))
            at = len(self._state[].hosts) - 1
        self._state[].hosts[at].address = address.copy()
        if now > self._state[].hosts[at].seen_unix:
            self._state[].hosts[at].seen_unix = now
        if len(reported) > 0:
            self._state[].hosts[at].reported = reported.copy()

    def host_keys(self, host_id: String) raises BookError -> HostKeys:
        var keys = HostKeys()
        var pin = self._state[].pin(host_id)
        if pin >= 0:
            keys.pinned = Optional[List[String]](self._state[].pins[pin].fingerprints.copy())
        var at = self._state[].host(host_id)
        if at >= 0:
            keys.reported = self._state[].hosts[at].reported.copy()
        return keys^

    def pin(self, by: String, host_id: String, fingerprints: List[String]) raises PinRefused:
        var now = self.ledger.now()
        var at = self._state[].host(host_id)
        var reported = List[String]()
        if at >= 0:
            reported = self._state[].hosts[at].reported.copy()
        if len(reported) == 0 or not same_set(reported, fingerprints):
            raise PinRefused.not_reported()
        try:
            self.ledger.append_line(
                Line(
                    now,
                    by.copy(),
                    String(HOSTKEY_PINNED),
                    Optional[String](host_id.copy()),
                    keys_detail(fingerprints, reported),
                )
            )
        except e:
            raise PinRefused.unwritten(String(e))
        var held = self._state[].pin(host_id)
        if held >= 0:
            self._state[].pins[held].fingerprints = fingerprints.copy()
        else:
            self._state[].pins.append(_Pin(host_id.copy(), fingerprints.copy()))

    def open(self, opening: Opening) raises OpenRefused -> Opened:
        var now = self.ledger.now()
        var good = False
        var certs = self.ledger.certs()
        for i in range(len(certs)):
            if (
                certs[i].serial == opening.serial
                and certs[i].operator == opening.operator
                and certs[i].host_id == opening.host_id
                and certs[i].expires_unix > now
            ):
                good = True
        if good:
            var revoked = self.ledger.revoked()
            for i in range(len(revoked)):
                if revoked[i].serial == opening.serial:
                    good = False
        if not good:
            raise OpenRefused(OpenRefused.BAD_SERIAL, String())
        var at = self._state[].host(opening.host_id)
        if at < 0:
            raise OpenRefused(OpenRefused.NO_ADDRESS, String())
        if self._state[].hosts[at].seen_unix < _sub(now, opening.live_secs):
            raise OpenRefused(OpenRefused.HOST_NOT_LIVE, String())
        var address = self._state[].hosts[at].address.copy()
        var held = UInt64(0)
        var to_host = False
        for i in range(len(self._state[].tunnels)):
            ref tunnel = self._state[].tunnels[i]
            if tunnel.operator == opening.operator:
                held += 1
                if tunnel.host_id == opening.host_id:
                    to_host = True
        if held >= opening.per_operator or to_host:
            raise OpenRefused(OpenRefused.TOO_MANY, String())
        var id = self._state[].last_id + 1
        try:
            self.ledger.append_line(
                Line(
                    now,
                    opening.operator.copy(),
                    String(TUNNEL_OPEN),
                    Optional[String](opening.host_id.copy()),
                    open_detail(id, opening.serial, address, opening.instance),
                )
            )
        except e:
            raise OpenRefused.unwritten(String(e))
        self._state[].last_id = id
        self._state[].tunnels.append(
            _Tunnel(id, opening.operator.copy(), opening.host_id.copy(), opening.serial, opening.instance.copy(), now)
        )
        return Opened(id, address^, now)

    def close(self, closing: Closing) raises BookError:
        var now = self.ledger.now()
        var at = self._state[].tunnel(closing.id)
        if at < 0:
            return
        ref tunnel = self._state[].tunnels[at]
        var line = _close_line(
            now,
            tunnel.operator,
            tunnel.host_id,
            close_detail(
                closing.id,
                closing.cause,
                True,
                closing.bytes_up,
                closing.bytes_down,
                _sub(now, tunnel.opened_unix),
            ),
        )
        try:
            self.ledger.append_line(line^)
        except e:
            raise BookError(String(e))
        _ = self._state[].tunnels.pop(at)

    def poll(self, instance: String, ids: List[UInt64], stale_secs: UInt64) raises BookError -> Polled:
        var now = self.ledger.now()
        var revoked_rows = self.ledger.revoked()
        var revoked = List[UInt64]()
        for i in range(len(ids)):
            var at = self._state[].tunnel(ids[i])
            if at < 0 or self._state[].tunnels[at].instance != instance:
                continue
            for j in range(len(revoked_rows)):
                if revoked_rows[j].serial == self._state[].tunnels[at].serial:
                    revoked.append(ids[i])
                    break
        var lost = List[UInt64]()
        var lines = List[Line]()
        var limit = _sub(now, stale_secs)
        for i in range(len(self._state[].tunnels)):
            ref tunnel = self._state[].tunnels[i]
            if not _has(ids, tunnel.id) and tunnel.last_seen_unix < limit:
                lost.append(tunnel.id)
                lines.append(
                    _close_line(
                        now,
                        tunnel.operator,
                        tunnel.host_id,
                        close_detail(tunnel.id, Cause.INSTANCE_LOST, False, 0, 0, _sub(now, tunnel.opened_unix)),
                    )
                )
        if len(lines) > 0:
            try:
                self.ledger.append_lines(lines^)
            except e:
                raise BookError(String(e))
        for i in range(len(lost)):
            _ = self._state[].tunnels.pop(self._state[].tunnel(lost[i]))
        for i in range(len(ids)):
            var at = self._state[].tunnel(ids[i])
            if at >= 0 and self._state[].tunnels[at].instance == instance:
                self._state[].tunnels[at].last_seen_unix = now
        var gone = List[UInt64]()
        for i in range(len(ids)):
            if self._state[].tunnel(ids[i]) < 0:
                gone.append(ids[i])
        return Polled(revoked^, gone^, UInt64(len(lost)))
