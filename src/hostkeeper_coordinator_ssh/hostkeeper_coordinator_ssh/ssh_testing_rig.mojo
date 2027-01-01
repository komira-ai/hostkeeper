# =============================================================================
# ssh_testing_rig.mojo -- the world the tests of `Ssh.SignUserCert` and `Ssh.Revoke` are written over.
# =============================================================================
#
# The port of the `World` of crates/hostkeeper-coordinator/src/ssh_sign_tests.rs: a signing with two fleet keys and a control-plane key
# over a ledger that writes down the order in which it and the signing were asked (`Watched`), an operators file in a scratch directory
# and the hosts `node-07`, `node-08` and `nuc` enrolled. The tests of this package import it.
# =============================================================================

from std.memory import ArcPointer

from hostkeeper_coordinator_enrollment.random import RandomSource
from hostkeeper_coordinator_fleet.caller import Caller, Operator, TokenName
from hostkeeper_coordinator_groups.seams import EnrolledHost
from hostkeeper_proto.ssh import RevokeRequest, SignUserCertRequest

from hostkeeper_coordinator_ssh.ssh_cert import CaKey, generate
from hostkeeper_coordinator_ssh.ssh_ledger import Issue, Issued, Ledger, LedgerError, Revocation
from hostkeeper_coordinator_ssh.ssh_ledger_memory import MemoryLedger
from hostkeeper_coordinator_ssh.ssh_sign import PasswordAuth, Signing, SshRefused, ssh_revoke, ssh_sign_user_cert
from hostkeeper_coordinator_ssh.ssh_testing import ED25519_KEY, FakeHosts, TestRandom, scratch, write_file

comptime NOW: UInt64 = 1_800_000_000
comptime OPERATORS: StaticString = """
[[operator]]
name = "operator"
classes = ["fleet"]

[[operator]]
name = "bob"
hosts = ["node-08"]

[[operator]]
name = "carol"
classes = ["control-plane"]
"""


struct Watched(Copyable, Ledger, Movable):
    """The memory ledger, and the order in which it and the signing were asked."""

    var inner: MemoryLedger
    var steps: ArcPointer[List[String]]

    def __init__(out self, inner: MemoryLedger, steps: ArcPointer[List[String]]):
        self.inner = inner.copy()
        self.steps = steps

    def issue(self, issue: Issue) raises LedgerError -> Issued:
        self.steps[].append(String("issue"))
        return self.inner.issue(issue)

    def revoke(self, by: String, target: Revocation) raises LedgerError -> UInt64:
        return self.inner.revoke(by, target)

    def denied(self, by: String, host_id: String, why: String) raises LedgerError:
        self.inner.denied(by, host_id, why)

    def revoked_serials(self, host_id: String) raises LedgerError -> List[UInt64]:
        return self.inner.revoked_serials(host_id)


struct Watching(Copyable, Movable, RandomSource):
    """A random source that fills with 7 and writes down that the key asked, or gives nothing."""

    var steps: ArcPointer[List[String]]
    var fails: Bool

    def __init__(out self, steps: ArcPointer[List[String]], fails: Bool):
        self.steps = steps
        self.fails = fails

    def fill(mut self, mut dst: List[UInt8]) -> Bool:
        self.steps[].append(String("sign"))
        for i in range(len(dst)):
            dst[i] = 7
        return not self.fails


struct Tune(Copyable, Movable):
    """What a test changes in the signing before it starts."""

    var signing: Int
    var no_control_plane_key: Bool
    var random_fails: Bool
    var login_macos: String

    def __init__(out self):
        self.signing = 0
        self.no_control_plane_key = False
        self.random_fails = False
        self.login_macos = String("admin")


struct World(Movable):
    var ssh: Optional[Signing[Watched, Watching]]
    var ledger: MemoryLedger
    var steps: ArcPointer[List[String]]
    var hosts: FakeHosts
    var fleet: List[String]
    """The public lines of the fleet keys."""
    var control_plane: String
    var operators: String
    """The path of the operators file."""

    def __init__(out self, name: String, file: Optional[String], tune: Tune) raises:
        var dir = scratch(name)
        self.operators = dir + "/operators.toml"
        if file:
            write_file(self.operators, file.value(), 0o644)
        self.steps = ArcPointer[List[String]](List[String]())
        self.ledger = MemoryLedger(NOW)
        self.hosts = FakeHosts()
        self.hosts.hosts.append(EnrolledHost("node-07", "node", ""))
        self.hosts.hosts.append(EnrolledHost("node-08", "node", ""))
        self.hosts.hosts.append(EnrolledHost("nuc", "node", ""))
        var first = TestRandom.counting(1)
        var second = TestRandom.counting(40)
        var third = TestRandom.counting(80)
        var fleet = List[CaKey]()
        fleet.append(generate("t", first).into_key())
        fleet.append(generate("t", second).into_key())
        var plane = generate("t", third).into_key()
        self.fleet = List[String]()
        self.fleet.append(fleet[0].public_line())
        self.fleet.append(fleet[1].public_line())
        self.control_plane = plane.public_line()
        var control_plane = Optional[CaKey]()
        if not tune.no_control_plane_key:
            control_plane = Optional[CaKey](plane^)
        var hosts = List[String]()
        hosts.append(String("nuc"))
        self.ssh = Optional[Signing[Watched, Watching]](
            Signing[Watched, Watching](
                fleet^,
                tune.signing,
                control_plane^,
                Optional[String](),
                PasswordAuth.KEEP,
                hosts^,
                self.operators.copy(),
                3600,
                String("root"),
                tune.login_macos.copy(),
                Watched(self.ledger, self.steps),
                Watching(self.steps, tune.random_fails),
            )
        )

    def sign(mut self, caller: Caller, host: String, key: String, reason: String) -> Optional[Int]:
        """The number of the refusal the call got, or none when a certificate was signed."""
        try:
            _ = ssh_sign_user_cert(self.ssh, caller, SignUserCertRequest(key.copy(), reason.copy(), host.copy()), self.hosts)
        except refused:
            return Optional[Int](refused.number)
        return Optional[Int]()

    def revoke(mut self, caller: Caller, name: String, serial: UInt64) -> Optional[Int]:
        try:
            _ = ssh_revoke(self.ssh, caller, RevokeRequest(name.copy(), serial))
        except refused:
            return Optional[Int](refused.number)
        return Optional[Int]()


def operator_caller() raises -> Caller:
    return named("operator")


def named(name: String) raises -> Caller:
    return Caller.of_operator(Operator.named(TokenName.parse(name)))


def by_token(owner: String, token: String) raises -> Caller:
    return Caller.of_operator(Operator.with_token(TokenName.parse(owner), TokenName.parse(token)))


def denied_lines(world: World) -> List[String]:
    """The detail of every `ssh_denied` line of the ledger with who it is by and the host, as `by|host|detail`."""
    var out = List[String]()
    var rows = world.ledger.audit()
    for i in range(len(rows)):
        if rows[i].line.action == "ssh_denied":
            out.append(rows[i].line.by + "|" + rows[i].line.subject.or_else("") + "|" + rows[i].line.detail)
    return out^
