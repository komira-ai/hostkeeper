# =============================================================================
# ports.mojo -- what the updater asks of the machine and of the network, as
# ports, and the values that cross them.
# =============================================================================
#
# The port of the traits of crates/xtask/src/coordinator_update (`Releases`,
# `Pause`), its `engine.rs` (`Engine`, `Probe`, `Probed`), `public.rs` (`Web`,
# `Get`, `Head`, `FetchError`), `offline.rs` (`FileTrust`) and of what it
# reads of crates/xtask/src/release/ports.rs (`PortError`, `Release`,
# `StoredAsset`, `Attestation`, `Verifier`, `Exec`, `Ran`, `Sealed`,
# `ExecSealed`). Each port is a small trait with the machine's conformer in
# this package (engine.mojo, public.mojo, web.mojo, offline.mojo,
# system.mojo) and a fake in fakes.mojo. The steps take the ports and never
# reach for the machine themselves.
#
# Rust's trait objects are generic parameters here, and Rust's `Result` of a
# port is a typed `raises`.
# =============================================================================

from json import JsonValue

from hostkeeper_coordinator_update.contract import Commit, Signer, Version


struct PortError(Copyable, Equatable, Movable, Writable):
    """Why a port could not answer: what was asked and why it failed. It
    writes `<what>: <why>`."""

    var what: String
    """What was asked (`docker GET /containers/x/json`, `GET <url>`)."""
    var why: String
    """Why it failed."""

    def __init__(out self, what: String, why: String):
        self.what = what.copy()
        self.why = why.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.what == other.what and self.why == other.why

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.what, ": ", self.why)


struct FetchError(Copyable, Equatable, Movable, Writable):
    """Why a release list or an asset could not be fetched. It writes the
    text of the limit, or the port's error."""

    comptime RATE_LIMITED: Int = 0
    """GitHub's limit of requests without a token is used up: try again at
    the next run. `text` says so."""
    comptime FAILED: Int = 1
    """Anything else: `failure` says what."""

    var kind: Int
    """`RATE_LIMITED` or `FAILED`."""
    var text: String
    """The reason of a `RATE_LIMITED`; empty for a `FAILED`."""
    var failure: PortError
    """The error of a `FAILED`; empty for a `RATE_LIMITED`."""

    def __init__(out self, kind: Int, text: String, failure: PortError):
        self.kind = kind
        self.text = text.copy()
        self.failure = failure.copy()

    @staticmethod
    def rate_limited(text: String) -> FetchError:
        """The limit is used up, as `text` says."""
        return FetchError(FetchError.RATE_LIMITED, text, PortError("", ""))

    @staticmethod
    def failed(failure: PortError) -> FetchError:
        """The fetch failed with `failure`."""
        return FetchError(FetchError.FAILED, "", failure)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.text == other.text and self.failure == other.failure

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.RATE_LIMITED:
            writer.write(self.text)
        else:
            writer.write(self.failure)


@fieldwise_init
struct StoredAsset(Copyable, Equatable, Movable):
    """One asset of a release, as GitHub lists it."""

    var name: String
    """The file name."""
    var sha256: Optional[String]
    """The SHA-256 GitHub computed, 64 lowercase hex digits; none when it
    gives none."""

    def __eq__(self, other: Self) -> Bool:
        if self.name != other.name or Bool(self.sha256) != Bool(other.sha256):
            return False
        return not self.sha256 or self.sha256.value() == other.sha256.value()

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct Release(Copyable, Equatable, Movable):
    """One release, draft or published."""

    var tag: String
    """Its tag (`v0.1.219`, `nightly`)."""
    var commit: String
    """The commit the release was created at (`target_commitish`)."""
    var draft: Bool
    """Whether it is a draft, which the updater never installs."""
    var assets: List[StoredAsset]
    """Its assets."""

    def __eq__(self, other: Self) -> Bool:
        return (
            self.tag == other.tag
            and self.commit == other.commit
            and self.draft == other.draft
            and self.assets == other.assets
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct Attestation(Copyable, Equatable, Movable):
    """What a verified attestation says, as the verifier read it from the
    signing certificate and the statement."""

    var signer_workflow: String
    """The workflow that signed, `<owner>/<repo>/.github/workflows/<file>`."""
    var source_ref: String
    """The ref the signing run ran on (`refs/heads/main`)."""
    var source_commit: String
    """The commit the signing run built."""
    var subjects: List[String]
    """The SHA-256 digests of the statement's subjects."""

    def __eq__(self, other: Self) -> Bool:
        return (
            self.signer_workflow == other.signer_workflow
            and self.source_ref == other.source_ref
            and self.source_commit == other.source_commit
            and self.subjects == other.subjects
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct Ran(Copyable, Movable):
    """How a program that ran ended: success or not, and what it printed."""

    var success: Bool
    """Whether it exited with status 0."""
    var stdout: List[UInt8]
    """Its standard output."""
    var stderr: List[UInt8]
    """Its standard error."""


@fieldwise_init
struct Sealed(Copyable, Movable):
    """One run of a program that inherits nothing: its environment is exactly
    `env`, and it runs in `cwd`."""

    var program: String
    """An absolute path."""
    var args: List[String]
    """Its arguments, after the program."""
    var env: List[String]
    """Its whole environment, `NAME=value` each."""
    var cwd: String
    """The directory it runs in."""


struct Probed(Copyable, Equatable, Movable, Writable):
    """What the coordinator's `GET /v1/version` said."""

    comptime RUNNING: Int = 0
    """200: it runs `version` (and, with `at_least`, that version is at
    least it)."""
    comptime OLDER: Int = 1
    """409: it runs an older version than `at_least`."""
    comptime NOT_FOUND: Int = 2
    """404: an older coordinator that has no such route."""
    comptime FAILED: Int = 3
    """Anything else: `why` says why no answer counts."""

    var kind: Int
    """One of the four above."""
    var version: Version
    """The version of a `RUNNING`; 0.0.0 for the others."""
    var why: String
    """The reason of a `FAILED`; empty for the others."""

    def __init__(out self, kind: Int, version: Version, why: String):
        self.kind = kind
        self.version = version
        self.why = why.copy()

    @staticmethod
    def running(version: Version) -> Probed:
        return Probed(Probed.RUNNING, version, "")

    @staticmethod
    def older() -> Probed:
        return Probed(Probed.OLDER, Version(0, 0, 0), "")

    @staticmethod
    def not_found() -> Probed:
        return Probed(Probed.NOT_FOUND, Version(0, 0, 0), "")

    @staticmethod
    def failed(why: String) -> Probed:
        return Probed(Probed.FAILED, Version(0, 0, 0), why)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.version == other.version and self.why == other.why

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.RUNNING:
            writer.write("Running(", self.version, ")")
        elif self.kind == Self.OLDER:
            writer.write("Older")
        elif self.kind == Self.NOT_FOUND:
            writer.write("NotFound")
        else:
            writer.write("Failed(", self.why, ")")


@fieldwise_init
struct Get(Copyable, Movable):
    """One GET."""

    var url: String
    """The URL, `https://...`."""
    var accept: String
    """The value of `Accept`."""
    var if_none_match: Optional[String]
    """The value of `If-None-Match`, when one is sent."""
    var limit: Optional[UInt64]
    """The most bytes of the body that are read; more is an error."""


@fieldwise_init
struct Head(Copyable, Equatable, Movable):
    """The status and the headers of an answer that the updater reads."""

    var status: Int
    """The HTTP status."""
    var etag: Optional[String]
    """`ETag`."""
    var remaining: Optional[String]
    """`x-ratelimit-remaining`."""
    var reset: Optional[String]
    """`x-ratelimit-reset`: when the limit is reset, in seconds since the
    Unix epoch."""
    var retry_after: Optional[String]
    """`retry-after`, in seconds."""

    @staticmethod
    def of(status: Int) -> Head:
        """An answer of `status` with none of the headers."""
        return Head(status, Optional[String](), Optional[String](), Optional[String](), Optional[String]())

    def __eq__(self, other: Self) -> Bool:
        return (
            self.status == other.status
            and _same(self.etag, other.etag)
            and _same(self.remaining, other.remaining)
            and _same(self.reset, other.reset)
            and _same(self.retry_after, other.retry_after)
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def _same(a: Optional[String], b: Optional[String]) -> Bool:
    if Bool(a) != Bool(b):
        return False
    return not a or a.value() == b.value()


@fieldwise_init
struct Answer(Movable):
    """What a `Web.get` got: the final answer's head, and its body when the
    status is 200 and the body was asked for in memory."""

    var head: Head
    """The status and the headers."""
    var body: List[UInt8]
    """The body of a 200 asked for in memory; empty otherwise."""


trait Releases(Movable, Deinitable):
    """Where the update reads the published releases of a repository and
    their assets: reads only, of public release assets, with no token
    (`PublicReleases`)."""

    def list(mut self, repo: String) raises FetchError -> List[Release]:
        """Every release of `repo`, drafts included (the caller leaves drafts
        out)."""
        ...

    def download(mut self, repo: String, tag: String, name: String, dir: String) raises FetchError:
        """Writes the asset `name` of the release `tag` to `<dir>/<name>`.
        `name` is a plain file name; `dir` exists and does not hold it. An
        error leaves no `<dir>/<name>`."""
        ...


trait Verifier(Movable, Deinitable):
    """Verifies the attestations of a file offline, from a bundle file."""

    def verify(
        mut self, signer: Signer, file: String, bundle: Optional[String], commit: Commit
    ) raises PortError -> List[Attestation]:
        """The attestations of `file` that verify as attestations by `signer`
        of the source commit `commit`, read from `bundle`. An error is a file
        with no attestation that verifies, or a verifier that could not run."""
        ...


trait Engine(Movable, Deinitable):
    """What the program asks of Docker. Every method answers what it did or
    the error of the call; a container or image that is not there is none,
    not an error."""

    def container(mut self, name_or_id: String) raises PortError -> Optional[JsonValue]:
        """The inspect JSON of the container `name_or_id`."""
        ...

    def image(mut self, reference: String) raises PortError -> Optional[JsonValue]:
        """The inspect JSON of the image `reference` (a tag or an id)."""
        ...

    def load(mut self, tar: String) raises PortError:
        """Loads the image tarball `tar`; an error line in docker's stream is
        an error."""
        ...

    def create(mut self, name: String, body: JsonValue) raises PortError -> String:
        """Creates the container `name` from `body`; its id."""
        ...

    def stop(mut self, id: String, timeout_secs: UInt64) raises PortError:
        """Stops the container, SIGKILL after `timeout_secs`."""
        ...

    def start(mut self, id: String) raises PortError:
        """Starts the container."""
        ...

    def remove(mut self, id: String) raises PortError:
        """Deletes the container; its volumes are kept."""
        ...

    def rename(mut self, id: String, name: String) raises PortError:
        """Renames the container."""
        ...

    def logs(mut self, id: String, tail: UInt32) raises PortError -> String:
        """The last `tail` lines the container wrote, standard output and
        error together."""
        ...


trait Probe(Movable, Deinitable):
    """The coordinator's version route."""

    def version(mut self, at_least: Optional[Version]) -> Probed:
        """`GET /v1/version`, with `?at_least=` when given."""
        ...


trait Pause(Movable, Deinitable):
    """What waits between two readiness checks."""

    def pause(mut self, secs: UInt64):
        """Waits `secs` seconds. A fake counts it and waits for nothing."""
        ...


trait Exec(Movable, Deinitable):
    """Starts a program with arguments in the current directory and waits for
    it."""

    def spawn(mut self, program: String, args: List[String]) raises -> Ran:
        """How `program` ended. Raises when it could not be started."""
        ...


trait ExecSealed(Movable, Deinitable):
    """Starts a `Sealed` run and waits for it (the offline `gh`)."""

    def spawn_sealed(mut self, run: Sealed) raises -> Ran:
        """How the run ended. Raises when it could not be started."""
        ...


trait FileTrust(Movable, Deinitable):
    """Whether a file may be believed without reading its content."""

    def check(mut self, path: String) -> Optional[String]:
        """Why `path` is not trusted, when it is not; none when it is."""
        ...


trait Web(Movable, Deinitable):
    """Sends a GET and follows its redirects."""

    def get(mut self, get: Get, to_file: Optional[String]) raises PortError -> Answer:
        """The final answer. Its body, when, and only when, its status is
        200, goes to the new file `to_file` when one is given (created here;
        it must not exist), else into the answer. An error is a request that
        got no answer (no connection, TLS, a redirect to a URL that is not
        `https://`, a body cut short or longer than the limit)."""
        ...
