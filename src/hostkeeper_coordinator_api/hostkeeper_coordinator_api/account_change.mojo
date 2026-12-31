# =============================================================================
# account_change.mojo -- a change of the accounts that is audited first: the part the users and the API tokens calls share.
# =============================================================================
#
# The port of `Coordinator::change_accounts` and `Stopped` of crates/hostkeeper-coordinator/src/operator_accounts.rs. The edit is judged on a
# snapshot of the accounts first, so a change that would be refused writes and audits nothing; then each audit entry is written, one
# commit each and before the change; then the accounts are changed. A change that fails after its audit line was written leaves the line.
#
# Differences from the Rust: the closure is the trait `AccountsEdit` (account_store.mojo); the Rust holds the judging and the committing in one
# place too, here they are the first and last lines of `change_accounts`.
# =============================================================================

from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.errors import OpsError
from hostkeeper_coordinator_store.errors_accounts import AccountsError
from hostkeeper_coordinator_store.ops_store import Write
from hostkeeper_oidc import Clock, KeySource, SpentJtis

from hostkeeper_coordinator_api.account_store import AccountsEdit
from hostkeeper_coordinator_api.api import Api
from hostkeeper_coordinator_api.enrolling import Enrolling


struct Stopped(Copyable, Movable, Writable):
    """Why a change of the accounts did not happen: the change was refused or the store could not write it (`ACCOUNTS`), or the audit line
    could not be written (`AUDIT`)."""

    comptime ACCOUNTS: UInt8 = 0
    comptime AUDIT: UInt8 = 1

    var kind: UInt8
    var accounts: AccountsError
    """For `ACCOUNTS`, why."""
    var audit: OpsError
    """For `AUDIT`, why."""

    def __init__(out self, var why: AccountsError):
        self.kind = Self.ACCOUNTS
        self.accounts = why^
        self.audit = OpsError(OpsError.IO)

    def __init__(out self, var why: OpsError):
        self.kind = Self.AUDIT
        self.accounts = AccountsError(AccountsError.IO)
        self.audit = why^

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.ACCOUNTS:
            writer.write(self.accounts)
        else:
            writer.write(self.audit)


def change_accounts[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock, X: AccountsEdit
](mut api: Api[B, E, K, S, C], var entries: List[AuditEntry], mut edit: X) raises Stopped:
    """Makes the change `edit` of the accounts, audited as `entries` first, in order. Nothing is written when `edit` is refused."""
    try:
        _ = edit.apply(api.accounts.snapshot())
    except why:
        raise Stopped(why^)
    for i in range(len(entries)):
        try:
            var open = api.coordinator.core.ops.open_change(Write.BEFORE_MEMORY)
            _ = api.coordinator.core.ops.land(open^, entries[i].copy())
        except why:
            raise Stopped(why^)
    try:
        api.accounts.change(edit)
    except why:
        raise Stopped(why^)
