# =============================================================================
# seams.mojo -- what the groups' rows ask of the steps that come after them: enrollment and the HTTP reads.
# =============================================================================
#
# Three seams, each a trait the coordinator's calls are generic over (a function takes the implementation as a parameter, as
# the fleet's calls take their `Seams`; the `Coordinator` holds none):
#
# - `EnrolledHosts`: the enrollment store as the host groups, the hosts and the inventory read it. The Rust `Coordinator` holds
#   `Option<Arc<Enrollment>>` (`--enrollment-dir`) and asks it what a host is enrolled as; the store is step H10's, so the groups
#   package says what it asks as plain data (`EnrolledHost`), over a trait that H10 implements and that a later row of this
#   package widens when it needs more. `NoEnrollment` is a coordinator with no enrollment directory: no host is enrolled.
#   The in-memory implementation is `FakeEnrolled` of testing.mojo.
# - `Fetch`: one GET of an `http://` address, of at most so many bytes (`job_server.read`'s `Dial` and hyper client in the Rust).
#   The production form is `ClientFetch`, over komira's `http_client` (http_get.mojo).
# - `Origin`: one GET of a path under a repository origin's base URL (origin_https.rs's URL, TLS client and dial), with the
#   `Authorization` header of a private repository when there is one. The production form is `ClientOrigin`
#   (origin_https.mojo), which trusts the roots it is given.
#
# - `Baselines`: the host capacity baselines as the inventory reads them (the installed memory each record says) and writes
#   them (`Enrollment.UpdateRecord`). The baseline store is step H12's, so the groups package says what it asks as plain data
#   (`Memory`) over a trait; `NoBaselines` holds none.
#
# `ReadError` is the error of both reads: job_server.rs's `ReadError`, word for word.
#
# Differences from the Rust: the reads are blocking (komira's client is driven on a reactor of its own for each request), and the
# seam hands back bytes where the Rust hands back a stream; the streaming origin route is step H11's.
# =============================================================================

from hostkeeper_coordinator_store.inventory import InventoryRecord

from hostkeeper_proto.enrollment import HostHeld

from hostkeeper_coordinator_groups.claims import Claims
from hostkeeper_coordinator_groups.origin_url import OriginUrl

comptime READ_WITHIN_SECS: Int = 30
"""The longest one read may take (job_server.rs `READ_WITHIN`)."""


struct ReadError(Copyable, Equatable, Movable, Writable):
    """Why a read of the job server or of an origin failed. Its text names the kind of failure."""

    comptime CONNECT: UInt8 = 0
    """The connection could not be made."""
    comptime HTTP: UInt8 = 1
    """The HTTP exchange failed."""
    comptime STATUS: UInt8 = 2
    """The server answered a status other than 200: `number` is the status."""
    comptime TOO_LARGE: UInt8 = 3
    """The answer was longer than the most the coordinator reads: `number` is that most."""
    comptime NOT_TEXT: UInt8 = 4
    """The answer is not UTF-8 text."""
    comptime TIMED_OUT: UInt8 = 5
    """The read took longer than it was given (at most `READ_WITHIN_SECS`)."""
    comptime NO_LENGTH: UInt8 = 6
    """The origin answered 200 with no `Content-Length` that is a number (an origin read needs one)."""
    comptime NO_CLIENT: UInt8 = 7
    """The coordinator has no client to read an origin with."""

    var kind: UInt8
    var number: Int

    def __init__(out self, kind: UInt8, number: Int = 0):
        self.kind = kind
        self.number = number

    @staticmethod
    def status(code: Int) -> Self:
        """The server answered `code`."""
        return Self(Self.STATUS, code)

    @staticmethod
    def too_large(max: Int) -> Self:
        """The answer is longer than `max` bytes."""
        return Self(Self.TOO_LARGE, max)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.number == other.number

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.CONNECT:
            writer.write("the connection failed")
        elif self.kind == Self.HTTP:
            writer.write("the HTTP exchange failed")
        elif self.kind == Self.STATUS:
            writer.write("the job server answered ", self.number)
        elif self.kind == Self.TOO_LARGE:
            writer.write("the answer is longer than ", self.number, " bytes")
        elif self.kind == Self.NOT_TEXT:
            writer.write("the answer is not text")
        elif self.kind == Self.NO_LENGTH:
            writer.write("the origin gave no Content-Length")
        elif self.kind == Self.NO_CLIENT:
            writer.write("the coordinator has no origin client")
        else:
            writer.write("the read took longer than ", READ_WITHIN_SECS, " s")


trait Fetch:
    """One GET of an `http://` address."""

    def get(mut self, url: String, max_bytes: Int) raises ReadError -> List[UInt8]:
        """The body of the 200 `url` answers, of at most `max_bytes` bytes. Raises `ReadError`: `CONNECT`, `HTTP`, `STATUS`
        (any answer other than 200), `TOO_LARGE` or `TIMED_OUT`."""
        ...


trait Origin:
    """One GET under a repository origin."""

    def get(
        mut self,
        origin: OriginUrl,
        path: String,
        authorization: Optional[String],
        max_bytes: Int,
        within_secs: Int,
    ) raises ReadError -> List[UInt8]:
        """The body of the 200 the origin answers for `path`, of at most `max_bytes` bytes, with `authorization` as the header
        of that name when there is one, within `within_secs` seconds (at most `READ_WITHIN_SECS`). The length the origin gives
        is judged before a byte of the body is read. Raises `ReadError` as `Fetch` does, and `NO_LENGTH` for a 200 with no
        `Content-Length` that is a number; a 404 is `STATUS` 404."""
        ...


struct KeptBmc(Copyable, Equatable, Movable, Writable):
    """A host's BMC as its daemon last reported it and the enrollment store kept it (the Rust `KeptBmc`): the address and the
    MAC each in their one spelling, and when the coordinator accepted the report, in unix seconds."""

    var ip: String
    var mac: String
    var at_unix: UInt64

    def __init__(out self, ip: String, mac: String, at_unix: UInt64):
        self.ip = ip.copy()
        self.mac = mac.copy()
        self.at_unix = at_unix

    def __eq__(self, other: Self) -> Bool:
        return self.ip == other.ip and self.mac == other.mac and self.at_unix == other.at_unix

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.ip, " ", self.mac, " @", self.at_unix)


struct EnrolledHost(Copyable, Equatable, Movable, Writable):
    """A host the enrollment store holds, as the groups' rows read it."""

    var node_id: String
    """The host's id."""
    var role: String
    """The role its certificate was issued for."""
    var host_group: String
    """The host group it was approved into: empty for none."""
    var moving_from: Optional[String]
    """The group the host moves from, when its record says it is moving into `host_group`: empty for a host that was in none."""
    var claims: Claims
    """What the host claimed in the request its key was approved from."""
    var approved_unix: UInt64
    """When that request was last approved, in unix seconds."""
    var first_heartbeat_unix: Optional[UInt64]
    """When the coordinator accepted the host's first heartbeat since that approval."""
    var first_serving_unix: Optional[UInt64]
    """When the coordinator accepted the host's first heartbeat since that approval that reported a managed service serving."""
    var bmc: Optional[KeptBmc]
    """The host's BMC as its daemon last reported it (what the console's discovery reads); none until a heartbeat after the
    approval carries one."""

    def __init__(out self, node_id: String, role: String, host_group: String):
        """A host that is not moving, with no claim."""
        self.node_id = node_id.copy()
        self.role = role.copy()
        self.host_group = host_group.copy()
        self.moving_from = Optional[String]()
        self.claims = Claims()
        self.approved_unix = 0
        self.first_heartbeat_unix = Optional[UInt64]()
        self.first_serving_unix = Optional[UInt64]()
        self.bmc = Optional[KeptBmc]()

    def __init__(out self, node_id: String, role: String, host_group: String, var moving_from: Optional[String]):
        self.node_id = node_id.copy()
        self.role = role.copy()
        self.host_group = host_group.copy()
        self.moving_from = moving_from^
        self.claims = Claims()
        self.approved_unix = 0
        self.first_heartbeat_unix = Optional[UInt64]()
        self.first_serving_unix = Optional[UInt64]()
        self.bmc = Optional[KeptBmc]()

    def __eq__(self, other: Self) -> Bool:
        return (
            self.node_id == other.node_id
            and self.role == other.role
            and self.host_group == other.host_group
            and self.moving_from == other.moving_from
            and self.claims == other.claims
            and self.approved_unix == other.approved_unix
            and self.first_heartbeat_unix == other.first_heartbeat_unix
            and self.first_serving_unix == other.first_serving_unix
            and self.bmc == other.bmc
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.node_id, " (", self.role, ", ", self.host_group, ")")


struct EnrolledError(Copyable, Movable, Writable):
    """The enrollment store could not be read or written."""

    var why: String
    var unknown: Bool
    """Whether the store holds no such host (a write about a host that was never approved)."""

    def __init__(out self, why: String):
        self.why = why.copy()
        self.unknown = False

    def __init__(out self, why: String, unknown: Bool):
        self.why = why.copy()
        self.unknown = unknown

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.why)


trait EnrolledHosts:
    """The enrollment store as the host groups, the hosts and the inventory ask of it."""

    def has_enrollment(self) -> Bool:
        """Whether the coordinator holds an enrollment (`--enrollment-dir`); without it no host is enrolled and nothing can be
        retired."""
        ...

    def enrolled_hosts(self) raises EnrolledError -> List[EnrolledHost]:
        """Every enrolled host; none without enrollment. A denied host is not enrolled."""
        ...

    def enrolled_host(self, node_id: String) raises EnrolledError -> Optional[EnrolledHost]:
        """The host `node_id` as enrolled; none without enrollment, and for a host not enrolled."""
        ...

    def held(self, node_id: String) raises EnrolledError -> Int:
        """What the store holds for the host id `node_id`, as the number of a `HostHeld`: `HOST_HELD_UNSPECIFIED` without
        enrollment, which has no store to read, and `HOST_HELD_NONE` for an id the store cannot hold. Raises when the id's
        records cannot be read."""
        ...

    def set_membership(
        mut self, node_id: String, group: String, var moving_from: Optional[String]
    ) raises EnrolledError -> EnrolledHost:
        """Writes the record of the host `node_id`: its group `group` (empty: none) and the group it moves from, if it moves.
        Answers the host as it was before, so that a write can be put back. Raises when the host is not enrolled or the
        record cannot be written."""
        ...

    def forget_updating(mut self, node_id: String, service: String):
        """Forgets that the host `node_id` was updating `service`, so that a restart does not hold its slot again."""
        ...

    def deny_host(mut self, node_id: String) raises EnrolledError -> Bool:
        """Writes the deny row of the enrolled host `node_id`: its heartbeats and its renewal are refused from now on. Answers
        whether the row is new (false for a host denied already). Raises with `unknown` set when the store approved no host
        with the id, and otherwise when the row cannot be written."""
        ...

    def retire(mut self, node_id: String):
        """Makes the deny row of the host `node_id` final: its update slot is freed."""
        ...

    def approve_matching(mut self, host_id: String, records: List[InventoryRecord]):
        """Tries the pending requests that match the record of `host_id` against `records`: a request that matches it exactly
        is approved by it."""
        ...


struct NoEnrollment(EnrolledHosts, Copyable, Movable):
    """A coordinator with no enrollment directory: no host is enrolled."""

    def __init__(out self):
        pass

    def has_enrollment(self) -> Bool:
        return False

    def enrolled_hosts(self) raises EnrolledError -> List[EnrolledHost]:
        return List[EnrolledHost]()

    def enrolled_host(self, node_id: String) raises EnrolledError -> Optional[EnrolledHost]:
        return Optional[EnrolledHost]()

    def held(self, node_id: String) raises EnrolledError -> Int:
        return HostHeld.HOST_HELD_UNSPECIFIED

    def set_membership(
        mut self, node_id: String, group: String, var moving_from: Optional[String]
    ) raises EnrolledError -> EnrolledHost:
        raise EnrolledError(String("there is no enrollment"))

    def forget_updating(mut self, node_id: String, service: String):
        pass

    def deny_host(mut self, node_id: String) raises EnrolledError -> Bool:
        raise EnrolledError(String("there is no enrollment"), True)

    def retire(mut self, node_id: String):
        pass

    def approve_matching(mut self, host_id: String, records: List[InventoryRecord]):
        pass


struct Memory(Copyable, Equatable, Movable, Writable):
    """The memory the host capacity baseline holds of one host: what the inventory says is installed."""

    var host_id: String
    var bytes: UInt64
    var modules: UInt32

    def __init__(out self, host_id: String, bytes: UInt64, modules: UInt32):
        self.host_id = host_id.copy()
        self.bytes = bytes
        self.modules = modules

    def __eq__(self, other: Self) -> Bool:
        return self.host_id == other.host_id and self.bytes == other.bytes and self.modules == other.modules

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.host_id, ": ", self.bytes, " bytes in ", self.modules, " modules")


struct BaselineError(Copyable, Movable, Writable):
    """The baseline store could not be read or written."""

    var why: String

    def __init__(out self, why: String):
        self.why = why.copy()

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.why)


trait Baselines:
    """The host capacity baselines as the inventory asks of them."""

    def installed_memories(self) raises BaselineError -> List[Memory]:
        """The installed memory of every host that has a baseline."""
        ...

    def set_installed_memory(mut self, host_id: String, bytes: UInt64, modules: UInt32) raises BaselineError:
        """Sets the installed memory of the host `host_id`, keeping the rest of its baseline. A host the coordinator holds no
        baseline of and whose memory is cleared (0 and 0) is left with none."""
        ...


struct NoBaselines(Baselines, Copyable, Movable):
    """A coordinator that keeps no baselines: no host has installed memory, and a memory set is not kept."""

    def __init__(out self):
        pass

    def installed_memories(self) raises BaselineError -> List[Memory]:
        return List[Memory]()

    def set_installed_memory(mut self, host_id: String, bytes: UInt64, modules: UInt32) raises BaselineError:
        pass
