# =============================================================================
# reload.mojo -- one look of the tick that reads the coordinator's files again.
# =============================================================================
#
# The port of `reload_all` of crates/hostkeeper-coordinator/src/listen.rs: each TLS source is looked at (a renewed certificate is then the listener's to swap in),
# then the operator tokens file, then the operator keys file, then the console files. Each look reports its outcome and none can fail the others: a look that cannot make its change keeps
# what is in use and says so in its outcome (`REJECTED`), which is what the Rust's `let _ = ...` stood for.
#
# Differences from the Rust, stated:
#   * The periodic driver (`reload_every`: the first tick passes at once, then one look per interval) and the lane that runs a look off the I/O threads are step H14's.
#   * The look at the host prerequisites file and at the enrollment's server certificate (`renew_server`, `expire_requests`) are not here:
#     `HostPrerequisites` is a value of the program (step H14) and the enrollment renews its own file (src/hostkeeper_coordinator_enrollment). The look at the
#     console files is (`ConsoleFiles.reload`: each file read and accepted replaces the one in use, a refused one is logged and the one in use stays).
# =============================================================================

from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_oidc import Clock, KeySource, SpentJtis

from hostkeeper_coordinator_groups.prerequisites import Reload

from hostkeeper_coordinator_api.api import Api
from hostkeeper_coordinator_api.enrolling import Enrolling
from hostkeeper_coordinator_api.tls_source import Outcome, TlsSource


struct ReloadReport(Copyable, Movable):
    """What one look did: the outcome of the tokens file, of the operator keys file, and of each TLS source in the order they were given."""

    var tokens: Reload
    var keys: Reload
    var tls: List[Outcome]

    def __init__(out self, tokens: Reload, keys: Reload, var tls: List[Outcome]):
        self.tokens = tokens
        self.keys = keys
        self.tls = tls^


def reload_all[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], mut sources: List[TlsSource]) -> ReloadReport:
    """Looks at each TLS source in order, then at the tokens file and the operator keys file; one that cannot be applied does not stop the rest."""
    var tls = List[Outcome]()
    for i in range(len(sources)):
        tls.append(sources[i].reload())
    var tokens = api.tokens.reload()
    var keys = api.keys.reload()
    api.console.files.reload()
    return ReloadReport(tokens, keys, tls^)
