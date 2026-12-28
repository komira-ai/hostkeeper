# =============================================================================
# fakes.mojo -- what the tests of this package (and of the packages built on it) stand on: the writer of DER, the generator of
# the synthetic attestation bundles, the scripted fetcher, the writer that fails, and the host of the fetch rows.
# =============================================================================
#
# The port of crates/hostkeeper-package/src/testing.rs (the DER writer, the bundle generator, the scripted fetcher, the
# failing writer, the service directory) and of tests/fetch/support.rs (the host with a real `stores.toml`, the entries and
# the URLs of the rows). The clock of the tests is `hostkeeper_steps.fakes.FakeClock`, which starts at 1000 seconds.
#
# Deviations from the Rust: a closure that serves a URL (`Serve`) is a value: the well-behaved adapter (`Serve.bytes`,
# `Serve.unannounced`), an answer that fails (`Serve.status`, `Serve.net()`), a claim that the sink stopped it (`Serve.stopped`),
# a transfer that takes longer than any deadline (`Serve.hang`) or a script of what the adapter does to the sink
# (`Serve.script` of `Act`s); what a `Cell` counts in Rust is a field of the `Call` the fetcher records (`given`, `accepted`).
# A fetcher is a handle: its copies share its routes and its calls, as Rust's shared reference does. `Serve.bytes` and
# `Serve.script` record every answer of the sink in `Call.accepted` (the length, then each chunk) and, in `Call.given`, how
# many bytes they handed over, the chunk that was refused included.
# =============================================================================

from crypto import sha256, hex_lower_array_32
from encoding import base64_encode
from runtime_paths import test_tmpdir
from std.memory import ArcPointer
from std.testing import assert_equal

from hostkeeper_config.daemon import Bounds, TrustedSigners
from hostkeeper_config.names import ServiceName
from hostkeeper_package._sys import IoError, chmod, join, list_names, lstat, mkdir, mkdir_p, write_atomic
from hostkeeper_package.der import SOURCE_REPOSITORY_REF, fulcio
from hostkeeper_package.entry import Pinned, PinnedEnv, fetch_pinned
from hostkeeper_package.failure import PackageFailure
from hostkeeper_package.ports import Fetcher, Got, Limit, NetError, Request, Sink, Url
from hostkeeper_package.stage import StageWriter, StagingFile
from hostkeeper_package.stores import Stores, load
from hostkeeper_proto.release import Location, Target
from hostkeeper_steps.clock import BootId, Stamp, StepClock
from hostkeeper_steps.fakes import FakeClock, scratch

comptime ARCHIVE = "the archive of svc 1.0.0 bytes"
"""The bytes of the artifact the fetch rows ask for."""
comptime ARTIFACT_AT = "svc/1.0.0/svc.pkg"
"""Where the artifact is, in each of the stores `a` and `b`."""
comptime CHANNEL = "https://releases.example"
"""The release channel of the tests."""

comptime ENOSPC: Int = 28
"""A full disk."""
comptime EACCES: Int = 13
"""A write that is refused."""
comptime EDQUOT: Int = 122
"""A quota that is reached."""
comptime EROFS: Int = 30
"""A read-only file system."""

comptime BUILD_SIGNER_URI: UInt8 = 9
"""The Fulcio extension of the signing workflow's URI, which the fake `gh` reads."""
comptime RUNNER_ENVIRONMENT: UInt8 = 11
"""The Fulcio extension of the kind of runner."""
comptime SOURCE_REPOSITORY_DIGEST: UInt8 = 13
"""The Fulcio extension of the commit."""
comptime SOURCE_REPOSITORY_OWNER_URI: UInt8 = 16
"""The Fulcio extension of the organisation."""


def bytes_of(text: String) -> List[UInt8]:
    """The bytes of `text`."""
    var out = List[UInt8]()
    out.extend(text.as_bytes())
    return out^


def sha256_hex(bytes: List[UInt8]) -> String:
    """The lower-case hex SHA-256 of `bytes`."""
    return hex_lower_array_32(sha256(Span(bytes)))


def base64(bytes: List[UInt8]) -> String:
    """`bytes` in standard base64, padded."""
    return base64_encode(Span(bytes))


def signers(organisation: String, workflow: String, refs: List[String]) -> TrustedSigners:
    """The trusted signer of the tests' configs: a hosted runner required."""
    return TrustedSigners(organisation.copy(), workflow.copy(), refs.copy(), True)


def stamp_at[C: StepClock](clock: C, mono_secs: UInt64) -> Stamp:
    """A stamp of `mono_secs` of `clock`'s boot (of an unknown one when the clock cannot say)."""
    var id = Optional[BootId]()
    try:
        id = Optional[BootId](clock.boot_id())
    except:
        pass
    return Stamp(id^, mono_secs)


def assert_bytes(got: List[UInt8], want: List[UInt8]) raises:
    """`got` and `want` are the same bytes."""
    assert_equal(len(got), len(want))
    for i in range(len(want)):
        assert_equal(got[i], want[i])


def assert_strings(got: List[String], want: List[String]) raises:
    """`got` and `want` are the same strings."""
    assert_equal(len(got), len(want))
    for i in range(len(want)):
        assert_equal(got[i], want[i])


def service_dir(path: String) raises:
    """Makes the directory `path` (and its parents) and sets the mode of `path` to 0755, whatever the umask of the test run: a
    service directory the fetch will accept."""
    mkdir_p(path)
    chmod(path, 0o755)


# --- DER and the synthetic bundles ------------------------------------------


struct BundleSpec(Copyable, Movable):
    """What a synthetic attestation bundle says."""

    var organisation: String
    var repository: String
    var workflow: String
    var source_ref: String
    var certificate_commit: String
    """The commit in the certificate."""
    var provenance_commit: String
    """The commit in the provenance."""
    var runner: String
    var subject_name: String
    var subject_sha256: String

    def __init__(
        out self,
        organisation: String,
        repository: String,
        workflow: String,
        source_ref: String,
        certificate_commit: String,
        provenance_commit: String,
        runner: String,
        subject_name: String,
        subject_sha256: String,
    ):
        self.organisation = organisation.copy()
        self.repository = repository.copy()
        self.workflow = workflow.copy()
        self.source_ref = source_ref.copy()
        self.certificate_commit = certificate_commit.copy()
        self.provenance_commit = provenance_commit.copy()
        self.runner = runner.copy()
        self.subject_name = subject_name.copy()
        self.subject_sha256 = subject_sha256.copy()


def tlv(tag: UInt8, content: List[UInt8]) -> List[UInt8]:
    """A DER element: `tag`, the length (short form, or long form of one or two bytes), `content`."""
    var length = len(content)
    var out = List[UInt8]()
    out.append(tag)
    if length < 0x80:
        out.append(UInt8(length))
    elif length < 0x100:
        out.append(0x81)
        out.append(UInt8(length))
    else:
        out.append(0x82)
        out.append(UInt8((length >> 8) & 0xFF))
        out.append(UInt8(length & 0xFF))
    out.extend(Span(content))
    return out^


def extension(arc: UInt8, value: String) -> List[UInt8]:
    """One Fulcio extension whose value is the UTF8String `value`."""
    var body = tlv(0x06, fulcio(arc))
    body.extend(tlv(0x04, tlv(0x0C, bytes_of(value))))
    return tlv(0x30, body)


def certificate(spec: BundleSpec) -> List[UInt8]:
    """A certificate with only what this package and the fake `gh` read: a `tbsCertificate` with a version, a serial number
    and the five Fulcio extensions of `spec`. No key, no signature."""
    var signer = (
        "https://github.com/" + spec.organisation + "/" + spec.repository + "/" + spec.workflow + "@" + spec.source_ref
    )
    var owner = "https://github.com/" + spec.organisation
    var extensions = List[UInt8]()
    extensions.extend(extension(BUILD_SIGNER_URI, signer))
    extensions.extend(extension(RUNNER_ENVIRONMENT, spec.runner))
    extensions.extend(extension(SOURCE_REPOSITORY_DIGEST, spec.certificate_commit))
    extensions.extend(extension(SOURCE_REPOSITORY_REF, spec.source_ref))
    extensions.extend(extension(SOURCE_REPOSITORY_OWNER_URI, owner))
    var version = List[UInt8]()
    version.append(0x02)
    var tbs = tlv(0xA0, tlv(0x02, version))
    var serial = List[UInt8]()
    serial.append(0x01)
    tbs.extend(tlv(0x02, serial))
    tbs.extend(tlv(0xA3, tlv(0x30, extensions)))
    return tlv(0x30, tlv(0x30, tbs))


def statement(spec: BundleSpec) -> String:
    """The in-toto statement of `spec`: one subject, SLSA provenance naming one commit."""
    return (
        '{"_type":"https://in-toto.io/Statement/v1","subject":[{"name":"'
        + spec.subject_name
        + '","digest":{"sha256":"'
        + spec.subject_sha256
        + '"}}],"predicateType":"https://slsa.dev/provenance/v1","predicate":{"buildDefinition":{"resolvedDependencies":'
        + '[{"uri":"git+https://github.com/'
        + spec.organisation
        + "/"
        + spec.repository
        + "@"
        + spec.source_ref
        + '","digest":{"gitCommit":"'
        + spec.provenance_commit
        + '"}}]}}}'
    )


def bundle_json(spec: BundleSpec) -> String:
    """The bundle of `spec`, as the files under `tests/fixtures/` hold it: one line of JSON."""
    return (
        '{"mediaType":"application/vnd.dev.sigstore.bundle.v0.3+json","verificationMaterial":{"certificate":{"rawBytes":"'
        + base64(certificate(spec))
        + '"}},"dsseEnvelope":{"payload":"'
        + base64(bytes_of(statement(spec)))
        + '","payloadType":"application/vnd.in-toto+json","signatures":[]}}\n'
    )


# --- the scripted fetcher ----------------------------------------------------


struct Act(Copyable, Movable):
    """One thing a scripted adapter does: announce the length to the sink, give it a chunk, or let time pass."""

    comptime BEGIN: Int = 0
    comptime CHUNK: Int = 1
    comptime ADVANCE: Int = 2
    var kind: Int
    var length: Optional[UInt64]
    var bytes: List[UInt8]
    var secs: UInt64

    def __init__(out self, kind: Int, var length: Optional[UInt64], var bytes: List[UInt8], secs: UInt64):
        self.kind = kind
        self.length = length^
        self.bytes = bytes^
        self.secs = secs

    @staticmethod
    def begin(length: Optional[UInt64]) -> Self:
        """Announces `length` to the sink."""
        return Self(Self.BEGIN, length.copy(), List[UInt8](), 0)

    @staticmethod
    def chunk(var bytes: List[UInt8]) -> Self:
        """Gives `bytes` to the sink as one chunk."""
        return Self(Self.CHUNK, None, bytes^, 0)

    @staticmethod
    def advance(secs: UInt64) -> Self:
        """Moves the fetcher's clock by `secs`."""
        return Self(Self.ADVANCE, None, List[UInt8](), secs)


struct Serve(Copyable, Movable):
    """How the fake network answers one URL."""

    comptime BYTES: Int = 0
    comptime STATUS: Int = 1
    comptime NET: Int = 2
    comptime STOPPED: Int = 3
    comptime HANG: Int = 4
    comptime SCRIPT: Int = 5
    var kind: Int
    var body: List[UInt8]
    var announce: Bool
    var chunk: Int
    var error: NetError
    var acts: List[Act]
    var stop_on_refusal: Bool

    def __init__(
        out self,
        kind: Int,
        var body: List[UInt8],
        announce: Bool,
        chunk: Int,
        var error: NetError,
        var acts: List[Act],
        stop_on_refusal: Bool,
    ):
        self.kind = kind
        self.body = body^
        self.announce = announce
        self.chunk = chunk
        self.error = error^
        self.acts = acts^
        self.stop_on_refusal = stop_on_refusal

    @staticmethod
    def bytes(var body: List[UInt8], announce: Bool, chunk: Int) -> Self:
        """200, `body` in chunks of `chunk` bytes, its length announced when `announce`."""
        return Self(Self.BYTES, body^, announce, chunk, NetError.connect(), List[Act](), True)

    @staticmethod
    def unannounced(var body: List[UInt8]) -> Self:
        """200, not announced, in chunks of 7 bytes."""
        return Self.bytes(body^, False, 7)

    @staticmethod
    def status(code: UInt16) -> Self:
        """A status other than 2xx."""
        return Self(Self.STATUS, List[UInt8](), False, 0, NetError.status(code), List[Act](), True)

    @staticmethod
    def net(var error: NetError) -> Self:
        """The network fails with `error`."""
        return Self(Self.NET, List[UInt8](), False, 0, error^, List[Act](), True)

    @staticmethod
    def stopped() -> Self:
        """Answers `Stopped` without calling the sink: an adapter that claims the sink stopped it."""
        return Self(Self.STOPPED, List[UInt8](), False, 0, NetError.connect(), List[Act](), True)

    @staticmethod
    def hang() -> Self:
        """Takes more than any deadline: moves the clock past it, then sends a chunk."""
        return Self(Self.HANG, List[UInt8](), False, 0, NetError.connect(), List[Act](), True)

    @staticmethod
    def script(var acts: List[Act], stop_on_refusal: Bool) -> Self:
        """Plays `acts` in order; at a refusal of the sink it answers `Stopped` when `stop_on_refusal`, and goes on when not."""
        return Self(Self.SCRIPT, List[UInt8](), False, 0, NetError.connect(), acts^, stop_on_refusal)


struct Call(Copyable, Movable):
    """One request the fake fetcher saw, and what became of it."""

    var url: String
    var authorization: Optional[String]
    var origin: String
    var redirects: UInt32
    var answer_challenge: Bool
    var limit: Limit
    var given: UInt64
    """How many bytes were handed to the sink, the chunk it refused included."""
    var accepted: List[Bool]
    """What the sink answered to each of the length and the chunks it was given: true when it took it."""

    def __init__(
        out self,
        url: String,
        var authorization: Optional[String],
        origin: String,
        redirects: UInt32,
        answer_challenge: Bool,
        var limit: Limit,
    ):
        self.url = url.copy()
        self.authorization = authorization^
        self.origin = origin.copy()
        self.redirects = redirects
        self.answer_challenge = answer_challenge
        self.limit = limit^
        self.given = 0
        self.accepted = List[Bool]()


struct _Routes(Movable):
    var urls: List[String]
    var serves: List[Serve]
    var calls: List[Call]

    def __init__(out self):
        self.urls = List[String]()
        self.serves = List[Serve]()
        self.calls = List[Call]()


struct FakeFetcher(Fetcher, Copyable, Movable):
    """A fetcher that answers each URL as a test says, records every request, and answers a URL it was not told about with a
    404. Its copies share its routes and its calls."""

    var _state: ArcPointer[_Routes]
    var _clock: FakeClock

    def __init__(out self, var clock: FakeClock):
        self._state = ArcPointer[_Routes](_Routes())
        self._clock = clock^

    def route(self, url: String, var serve: Serve):
        """Answers `url` with `serve`; a route for a URL that has one replaces nothing: the first is used."""
        self._state[].urls.append(url.copy())
        self._state[].serves.append(serve^)

    def calls(self) -> List[Call]:
        """Every request seen, in order."""
        return self._state[].calls.copy()

    def urls(self) -> List[String]:
        """The URL of every request seen, in order."""
        var out = List[String]()
        for i in range(len(self._state[].calls)):
            out.append(self._state[].calls[i].url.copy())
        return out^

    def _offer[S: Sink](self, index: Int, mut sink: S, length: Optional[UInt64]) -> Bool:
        """Gives `length` to the sink, and records its answer."""
        var taken = True
        try:
            sink.begin(length)
        except:
            taken = False
        self._state[].calls[index].accepted.append(taken)
        return taken

    def _give[S: Sink](self, index: Int, mut sink: S, bytes: List[UInt8]) -> Bool:
        """Gives a chunk to the sink, and records its answer and the bytes handed over."""
        self._state[].calls[index].given += UInt64(len(bytes))
        var taken = True
        try:
            sink.chunk(bytes)
        except:
            taken = False
        self._state[].calls[index].accepted.append(taken)
        return taken

    def _answer[
        S: Sink
    ](self, request: Request, mut sink: S, limit: Limit) raises NetError -> Got:
        var index = len(self._state[].calls)
        self._state[].calls.append(
            Call(
                request.url.as_str(),
                request.authorization.copy(),
                request.origin,
                request.redirects,
                request.answer_challenge,
                limit.copy(),
            )
        )
        var found = -1
        var wanted = request.url.as_str()
        for i in range(len(self._state[].urls)):
            if self._state[].urls[i] == wanted:
                found = i
                break
        if found < 0:
            raise NetError.status(404)
        var serve = self._state[].serves[found].copy()
        if serve.kind == Serve.STATUS or serve.kind == Serve.NET:
            raise serve.error.copy()
        if serve.kind == Serve.STOPPED:
            return Got.stopped()
        if serve.kind == Serve.HANG:
            self._clock.advance(100000)
            if self._give(index, sink, bytes_of("late")):
                return Got.complete()
            return Got.stopped()
        if serve.kind == Serve.SCRIPT:
            for i in range(len(serve.acts)):
                var act = serve.acts[i].copy()
                var taken = True
                if act.kind == Act.BEGIN:
                    taken = self._offer(index, sink, act.length)
                elif act.kind == Act.CHUNK:
                    taken = self._give(index, sink, act.bytes)
                else:
                    self._clock.advance(act.secs)
                if not taken and serve.stop_on_refusal:
                    return Got.stopped()
            return Got.complete()
        var length: Optional[UInt64] = None
        if serve.announce:
            length = Optional[UInt64](UInt64(len(serve.body)))
        if not self._offer(index, sink, length):
            return Got.stopped()
        var at = 0
        while at < len(serve.body):
            var piece = List[UInt8]()
            var end = at + serve.chunk
            if end > len(serve.body):
                end = len(serve.body)
            piece.extend(Span(serve.body)[at:end])
            if not self._give(index, sink, piece):
                return Got.stopped()
            at = end
        return Got.complete()

    def get[S: Sink](self, url: Url, mut sink: S, limit: Limit) raises NetError -> Got:
        return self._answer(Request.plain(url.copy()), sink, limit)

    def get_request[S: Sink](self, request: Request, mut sink: S, limit: Limit) raises NetError -> Got:
        return self._answer(request, sink, limit)


# --- the writer that fails ---------------------------------------------------


struct FailingWriter(StageWriter, Copyable, Movable):
    """A staging-file writer whose every write fails with its errno: a disk that is full, read-only or refuses the writer."""

    var errno: Int

    def __init__(out self, errno: Int):
        self.errno = errno

    def write_all(self, file: StagingFile, bytes: List[UInt8]) raises IoError:
        raise IoError.os(self.errno)


# --- the host of the fetch rows ----------------------------------------------


def locations(stores: List[String], locators: List[String]) -> List[Location]:
    """The locations of `stores`, each with the locator of the same place in `locators`."""
    var out = List[Location]()
    for i in range(len(stores)):
        out.append(Location(stores[i], locators[i]))
    return out^


def entry_of(archive: List[UInt8], var locs: List[Location]) -> Target:
    """An entry for `archive` with its locations."""
    return Target("macos-pkg", locs^, sha256_hex(archive), UInt64(len(archive)), None, None, None, None)


def entry() -> Target:
    """The usual entry: the artifact at store `a`."""
    var stores = List[String]()
    stores.append("a")
    var locators = List[String]()
    locators.append(String(ARTIFACT_AT))
    return entry_of(bytes_of(ARCHIVE), locations(stores, locators))


def artifact_url() -> String:
    """The artifact's URL at store `a`."""
    return "https://a.example/" + String(ARTIFACT_AT)


def mirror_url(mirror: String) -> String:
    """A mirror's URL for the artifact."""
    return "https://" + mirror + ".example/v2/rel/blobs/sha256:" + sha256_hex(bytes_of(ARCHIVE))


def wrong() -> List[UInt8]:
    """Wrong bytes of the same size as the artifact."""
    var out = bytes_of(ARCHIVE)
    out[0] = out[0] ^ 0xFF
    return out^


struct Host(Movable):
    """A host: a scratch directory with the packages root, the stores file read from it, the bounds (a package of at most 64
    bytes, 50 s per source) and a clock that moves only when a test moves it."""

    var dir: String
    var clock: FakeClock
    var stores: Stores
    var bounds: Bounds

    def __init__(out self, dir: String, var clock: FakeClock, var stores: Stores, var bounds: Bounds):
        self.dir = dir.copy()
        self.clock = clock^
        self.stores = stores^
        self.bounds = bounds^

    @staticmethod
    def with_stores(base: String, name: String, text: String) raises -> Self:
        """A host whose `stores.toml` is `text`, with `{dir}` standing for its scratch directory."""
        var dir = scratch(base, name)
        mkdir(join(dir, "packages"))
        var credential = bytes_of("user:secret\n")
        write_atomic(dir, "lan.basic", Span(credential))
        chmod(join(dir, "lan.basic"), 0o600)
        var file = bytes_of(text.replace("{dir}", dir))
        write_atomic(dir, "stores.toml", Span(file))
        chmod(join(dir, "stores.toml"), 0o644)
        var owner = lstat(dir).value().uid
        var stores = load(join(dir, "stores.toml"), owner)
        var bounds = Bounds()
        bounds.max_package_bytes = 64
        bounds.fetch_timeout_secs = 50
        return Self(dir, FakeClock(), stores^, bounds^)

    @staticmethod
    def new(base: String, name: String, mirrors: Bool) raises -> Self:
        """The stores of most rows: two oci mirrors `m1` and `m2` (when `mirrors`), the https stores `a` and `b`, and the oci
        store `lan` with a basic credential."""
        var flag = String("false")
        if mirrors:
            flag = "true"
        var text = String()
        var mirror_names = List[String]()
        mirror_names.append("m1")
        mirror_names.append("m2")
        for k in range(len(mirror_names)):
            var n = mirror_names[k].copy()
            text += (
                '[[store]]\nname = "' + n + '"\nkind = "oci"\nbase = "https://' + n + '.example/"\nmirror = ' + flag
                + '\nrepository = "rel"\n'
            )
        text += '[[store]]\nname = "a"\nkind = "https"\nbase = "https://a.example/"\n'
        text += '[[store]]\nname = "b"\nkind = "https"\nbase = "https://b.example/"\nredirects = 1\n'
        text += '[[store]]\nname = "lan"\nkind = "oci"\nbase = "https://lan.example/"\nbasic_auth_file = "{dir}/lan.basic"\n'
        return Self.with_stores(base, name, text)

    def root(self) -> String:
        """The packages root."""
        return join(self.dir, "packages")

    def service(self) raises -> ServiceName:
        """The service of the rows: `svc`."""
        return ServiceName.parse("svc")

    def run[F: Fetcher](self, var fetcher: F, entry: Target) raises PackageFailure -> Pinned:
        """The fetch of `entry` from this host through `fetcher`, with no coordinator."""
        var env = PinnedEnv[F, FakeFetcher, FakeClock](
            fetcher^, Optional[FakeFetcher](), self.clock.copy(), self.bounds.copy(), self.stores.copy(), self.root()
        )
        var service: ServiceName
        try:
            service = self.service()
        except:
            raise PackageFailure.environment("fetch_failed")
        return fetch_pinned(env, service, entry)

    def staged(self) -> List[String]:
        """The staging files in the service's directory, sorted; none when it has no directory."""
        try:
            return list_names(join(self.root(), "svc"))
        except:
            return List[String]()


def published(host: Host) -> FakeFetcher:
    """The fetcher of a good host: the artifact at store `a`."""
    var fetcher = FakeFetcher(host.clock.copy())
    fetcher.route(artifact_url(), Serve.bytes(bytes_of(ARCHIVE), True, 7))
    return fetcher^
