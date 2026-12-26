# =============================================================================
# spent.mojo -- the seams of the verifier: the clock, the spent token ids and the caller's judge of a run.
# =============================================================================
#
# The ports of `Clock`, `SpentJtis` and `RunJudge` of crates/hostkeeper-oidc/src/lib.rs. The Rust ones were an
# `Arc<dyn Fn() -> u64>`, a trait object and a closure; here each is a trait the verifier is generic over. `SpentJtis`
# answers `SpentError` in place of an `io::Error`: its two kinds are the two the verifier tells apart,
# `io::ErrorKind::AlreadyExists` (a replay, `Refusal.REPLAYED`) and any other (`Refusal.REPLAY_CACHE_UNAVAILABLE`).
# =============================================================================

from hostkeeper_oidc.refusal import Refusal


trait Clock(Movable, Deinitable):
    """The current time in seconds since the epoch: the caller's (the system clock in production)."""

    def now_unix(self) -> UInt64:
        """Seconds since the epoch."""
        ...


@fieldwise_init
struct SpentEntry(Copyable, Movable):
    """A token id spent, and the second (since the epoch) until which it is refused."""

    var jti: String
    """The token's `jti`."""
    var until: UInt64
    """Until when it is refused."""


struct SpentError(Copyable, ImplicitlyCopyable, Movable, Writable):
    """Why a spent token id was not recorded."""

    comptime ALREADY_EXISTS: Int = 0
    """The records hold the id spent and not yet past: a replay."""
    comptime UNAVAILABLE: Int = 1
    """The id could not be recorded."""

    var kind: Int
    """`ALREADY_EXISTS` or `UNAVAILABLE`."""

    def __init__(out self, kind: Int):
        self.kind = kind

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.ALREADY_EXISTS:
            writer.write("the token id is already recorded as spent")
        else:
            writer.write("the spent token ids cannot be recorded")


trait SpentJtis(Movable, Deinitable):
    """Where the spent `jti`s are kept beyond the verifier's memory, so that a restart does not forget them: the caller's
    port (the coordinator keeps them in a file)."""

    def load(self) -> List[SpentEntry]:
        """Every id spent before, each with the second (since the epoch) until which it is refused. The verifier reads it
        once, when it is made, and drops the ids already expired."""
        ...

    def record(mut self, jti: String, until: UInt64) raises SpentError:
        """Records that `jti` is spent until `until`, durably, before the token is accepted. What it answers decides: the
        verifier's memory only refuses an id earlier, and an id spent through another verifier on the same records is
        refused here. Raises `SpentError.ALREADY_EXISTS` when the records hold the id spent and not yet past, a replay
        (`Refusal.REPLAYED`), which the verifier then remembers; any other error when the id could not be recorded, and
        the verifier refuses the token (`Refusal.REPLAY_CACHE_UNAVAILABLE`)."""
        ...


@fieldwise_init
struct Verified(Copyable, Movable):
    """What a verified token says about its run (for the log; none of it decides anything after `Verifier.verify`)."""

    var jti: String
    """The token's `jti`."""
    var job_workflow_ref: String
    """The workflow run's `job_workflow_ref`."""
    var git_ref: Optional[String]
    """The `ref`, if the token had one."""
    var sha: Optional[String]
    """The `sha` of the commit, if the token had one."""
    var repository: Optional[String]
    """The `repository` claim (`owner/name`), if the token had one."""
    var repository_id: String
    """The `repository_id` claim: the repository's numeric id, as GitHub sets it."""
    var workflow_ref: Optional[String]
    """The `workflow_ref` claim, if the token had one: the workflow that started the run (the caller's, when
    `job_workflow_ref` is a reusable workflow it calls)."""
    var environment: Optional[String]
    """The `environment` claim, if the job ran in one."""
    var entry: Int
    """Which entry of the allow-list admitted the token (its place in the file, from 0)."""
    var services: Optional[List[String]]
    """The services that entry lets the token set; absent when the entry has no `services` key, which the caller reads as
    its legacy service; present and empty when it names none. Always absent of a token `Verifier.verify_open` checked:
    the caller decides who may set what."""
    var host_groups: Optional[List[String]]
    """The host groups that entry lets the token deploy to; absent when the entry has no `host_groups` key; present and
    empty when it names none. Always absent of a token `Verifier.verify_open` checked."""


trait RunJudge(Movable, Deinitable):
    """What `Verifier.verify_open` asks about the run of a token before it is spent."""

    def admits(mut self, who: Verified) raises Refusal:
        """Returns when the caller admits the run `who` names; raises the refusal (`Refusal.REPOSITORY`,
        `Refusal.WORKFLOW`, `Refusal.REF` or `Refusal.ENVIRONMENT`, as the file's own rules would) when it does not."""
        ...
