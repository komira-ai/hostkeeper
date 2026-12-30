# =============================================================================
# verbs_maintain.mojo -- `maintain`: a host's turn of a maintenance run. This daemon does not run one yet.
# =============================================================================
#
# The seam of crates/hostkeeper-daemon/src/verbs/maintain.rs (docs/design/maintenance-updates.md, sections 4.2 and 5.1 to 5.7).
# The order is checked as it is decoded (`order_types.Maintained`, `verb.Verb.decode`); what answers it is this module, so the
# step that ports the sequencer (H22) replaces this one module and not the executor's dispatch.
#
# Deviations from the Rust: the sequencer, the run record and the maintenance hook are not ported (step H22), so every
# `maintain` is refused `not_implemented`, whatever its action, its try or the state of the host, and nothing is written.
# =============================================================================

from hostkeeper_daemon.order_types import Maintained
from hostkeeper_daemon.refusal import Refusal
from hostkeeper_daemon.reply import Reply

comptime MAINTAIN_NOT_IMPLEMENTED = "maintain is not implemented by this daemon"
"""The detail of the refusal every `maintain` gets until the maintenance sequencer is ported."""


def run(maintained: Maintained) -> Reply:
    """Answers `maintained`: refused `not_implemented`; nothing runs and nothing is written."""
    return Reply.refused(Refusal.NOT_IMPLEMENTED, String(MAINTAIN_NOT_IMPLEMENTED))
