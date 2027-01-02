# =============================================================================
# ssh_tunnel_rig.mojo -- the world the tests of the tunnels are written over.
# =============================================================================
#
# The port of the `Rig` of crates/hostkeeper-coordinator/src/ssh_tunnel_tests.rs and of the fakes of ssh_access_tests.rs: the signing
# world of `ssh_testing_rig.mojo` (a signing over a memory ledger, an operators file, the hosts `node-07`, `node-08` and `nuc` enrolled),
# a memory book over the same ledger, tunnels over the book that dial through the dialer the test gives, and the port that says whether
# a tunnel's credential still holds. The tests of this package import it.
# =============================================================================

from std.memory import ArcPointer

from hostkeeper_coordinator_fleet.caller import Caller
from hostkeeper_coordinator_fleet.credential import Credential, CredentialCheck
from hostkeeper_proto.ssh import TunnelFrame

from hostkeeper_coordinator_ssh.ssh_access import hear_ssh, ssh_tunnel_open
from hostkeeper_coordinator_ssh.ssh_book import TUNNEL_CLOSE, TUNNEL_OPEN
from hostkeeper_coordinator_ssh.ssh_book_any import AnyBook
from hostkeeper_coordinator_ssh.ssh_book_memory import MemoryBook
from hostkeeper_coordinator_ssh.ssh_host_port import Dialer
from hostkeeper_coordinator_ssh.ssh_ledger import Issue
from hostkeeper_coordinator_ssh.ssh_sign import SshRefused
from hostkeeper_coordinator_ssh.ssh_testing_rig import NOW, OPERATORS, Tune, World, operator_caller
from hostkeeper_coordinator_ssh.ssh_tunnel import Limits, Tunnels, open_frame

comptime HOST: StaticString = "node-07"
comptime INSTANCE: StaticString = "inst-a"


def rig_limits(port: UInt16) -> Limits:
    """The limits the tests run under: the flags' defaults (`--ssh-live-s 120`, `--ssh-idle-s 900`, `--ssh-max-session-s 28800`, a dial of
    5 seconds, 4 tunnels of an instance, 4 of an operator, a poll every 10 seconds, a drain of 600), dialling `port`."""
    return Limits(120, 900, 28_800, 5, 4, 4, 10, 600, port)


struct Credentials(Copyable, CredentialCheck, Movable):
    """The port of the poll: which credentials no longer hold. A test marks an operator, or one kind of its credentials, as gone."""

    var _gone: ArcPointer[List[String]]

    def __init__(out self):
        self._gone = ArcPointer[List[String]](List[String]())

    def revoke(self, operator: String):
        """Every credential of `operator` no longer holds."""
        self._gone[].append(operator.copy())

    def revoke_credential(self, operator: String, credential: Credential):
        """This credential of `operator` no longer holds."""
        self._gone[].append(operator + "|" + String(credential.kind) + "|" + credential.name + "|" + credential.key)

    def mend(self):
        """Every credential holds again."""
        self._gone[] = List[String]()

    def credential_holds(self, operator: String, credential: Credential) -> Bool:
        for i in range(len(self._gone[])):
            if self._gone[][i] == operator:
                return False
            if self._gone[][i] == operator + "|" + String(credential.kind) + "|" + credential.name + "|" + credential.key:
                return False
        return True


struct TunnelRig(Movable):
    """A signing world, a memory book over its ledger and the tunnels of one instance over the book."""

    var world: World
    var book: MemoryBook
    var tunnels: Optional[Tunnels]
    var credentials: Credentials

    def __init__(out self, name: String, var limits: Limits, var dialer: Dialer, var tune: Tune = Tune()) raises:
        self.world = World(name, Optional[String](String(OPERATORS)), tune)
        self.book = MemoryBook.over(self.world.ledger)
        self.tunnels = Optional[Tunnels](Tunnels(AnyBook(self.book.copy()), String(INSTANCE), limits^, dialer^))
        self.credentials = Credentials()

    def hear(mut self, host: String, address: String):
        """A heartbeat of `host` from `address`, reporting no host keys."""
        hear_ssh(self.tunnels, host, Optional[String](address.copy()), List[String]())

    def certificate(self, operator: String, host: String, ttl_secs: UInt64) raises -> UInt64:
        """The serial of a certificate of `operator` for `host`, good for `ttl_secs`."""
        var issue = Issue(operator.copy(), Optional[String](), host.copy(), String("SHA256:abc"), ttl_secs, String(""))
        return self.world.ledger.issue(issue).serial

    def open(mut self, caller: Caller, host: String, serial: UInt64) raises SshRefused -> UInt64:
        """Opens a tunnel to `host` with the certificate `serial`, as `caller`, at the ledger's time."""
        return ssh_tunnel_open(
            self.world.ssh, self.tunnels, caller, Optional[TunnelFrame](open_frame(host, serial)), self.world.hosts, NOW
        )

    def open_as_operator(mut self, host: String) raises -> UInt64:
        """A tunnel of `operator` to `host`, with a certificate made for it."""
        var serial = self.certificate("operator", host, 3600)
        return self.open(operator_caller(), host, serial)

    def book_lines(self) -> List[String]:
        """The lines the book wrote, as `by|action|subject|detail`."""
        var out = List[String]()
        var rows = self.world.ledger.audit()
        for i in range(len(rows)):
            var action = rows[i].line.action
            if action != "ssh_cert_signed" and action != "ssh_revoke" and action != "ssh_denied":
                out.append(rows[i].line.by + "|" + action + "|" + rows[i].line.subject.or_else("") + "|" + rows[i].line.detail)
        return out^
