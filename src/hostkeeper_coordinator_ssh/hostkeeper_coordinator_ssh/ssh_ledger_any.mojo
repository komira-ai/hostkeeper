# =============================================================================
# ssh_ledger_any.mojo -- the ledger the coordinator holds: the database's or, in a test, memory.
# =============================================================================
#
# The Rust coordinator holds `Arc<dyn Ledger>`. Here the state the coordinator holds is a concrete closed set (the design page's
# decision on seams: a port is a trait, state held in the coordinator is a struct), so that the coordinator's `Api` takes no new type
# parameter for the ledger: `AnyLedger` is one of the two ledgers and forwards each call to it.
# =============================================================================

from hostkeeper_coordinator_ssh.ssh_ledger import Issue, Issued, Ledger, LedgerError, Revocation
from hostkeeper_coordinator_ssh.ssh_ledger_memory import MemoryLedger
from hostkeeper_coordinator_ssh.ssh_ledger_pg import PgLedger


struct AnyLedger(Copyable, Ledger, Movable):
    """The memory ledger or the Postgres ledger; exactly one is set."""

    var memory: Optional[MemoryLedger]
    var postgres: Optional[PgLedger]

    def __init__(out self, var memory: MemoryLedger):
        self.memory = Optional[MemoryLedger](memory^)
        self.postgres = Optional[PgLedger]()

    def __init__(out self, var postgres: PgLedger):
        self.memory = Optional[MemoryLedger]()
        self.postgres = Optional[PgLedger](postgres^)

    def issue(self, issue: Issue) raises LedgerError -> Issued:
        if self.postgres:
            return self.postgres.value().issue(issue)
        return self.memory.value().issue(issue)

    def revoke(self, by: String, target: Revocation) raises LedgerError -> UInt64:
        if self.postgres:
            return self.postgres.value().revoke(by, target)
        return self.memory.value().revoke(by, target)

    def denied(self, by: String, host_id: String, why: String) raises LedgerError:
        if self.postgres:
            self.postgres.value().denied(by, host_id, why)
            return
        self.memory.value().denied(by, host_id, why)

    def revoked_serials(self, host_id: String) raises LedgerError -> List[UInt64]:
        if self.postgres:
            return self.postgres.value().revoked_serials(host_id)
        return self.memory.value().revoked_serials(host_id)
