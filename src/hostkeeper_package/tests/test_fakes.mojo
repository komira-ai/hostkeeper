# =============================================================================
# test_fakes.mojo -- what the tests of this package stand on: the writer of DER, the generator of the synthetic bundles, the
# scripted fetcher, the writer that fails, and the host of the fetch rows.
# =============================================================================
#
# The port of `the_test_der_writer_uses_each_length_form` and `the_test_writer_fails_every_write` of
# crates/hostkeeper-package/src/crate_tests.rs, with the same names (the third, `the_test_clock_moves_only_when_told`,
# is hostkeeper_steps' own test_fakes.mojo: the clock of these tests is that package's `FakeClock`), and tests of the
# fakes that Rust's `testing.rs` and `tests/fetch/support.rs` have no test for: the scripted fetcher, the generator of the
# bundles, and the host.
#
# New in the Mojo port: every test below but the two named above.
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_package.fakes import (
    ARCHIVE,
    ARTIFACT_AT,
    CHANNEL,
    EACCES,
    ENOSPC,
    Act,
    BundleSpec,
    FailingWriter,
    FakeFetcher,
    Host,
    Serve,
    artifact_url,
    assert_bytes,
    assert_strings,
    base64,
    bundle_json,
    bytes_of,
    certificate,
    entry,
    extension,
    mirror_url,
    published,
    service_dir,
    sha256_hex,
    signers,
    stamp_at,
    statement,
    tlv,
    wrong,
)
from hostkeeper_package.ports import Got, Limit, NetError, Sink, Stop, Url
from hostkeeper_package.stage import create
from hostkeeper_package._sys import IoError, join, list_names, lstat, read_file, read_text
from hostkeeper_steps.fakes import FakeClock, scratch


struct _Collect(Sink, Movable):
    """A sink that keeps the length it was announced and the size of each chunk, and refuses the chunk after `accept`."""

    var length: Optional[UInt64]
    var began: Int
    var sizes: List[Int]
    var accept: Int
    var refuse_begin: Bool

    def __init__(out self, accept: Int, refuse_begin: Bool = False):
        self.length = None
        self.began = 0
        self.sizes = List[Int]()
        self.accept = accept
        self.refuse_begin = refuse_begin

    def begin(mut self, content_length: Optional[UInt64]) raises Stop:
        self.began += 1
        self.length = content_length
        if self.refuse_begin:
            raise Stop()

    def chunk(mut self, bytes: List[UInt8]) raises Stop:
        if self.accept == 0:
            raise Stop()
        self.accept -= 1
        self.sizes.append(len(bytes))


def _limit(clock: FakeClock) -> Limit:
    return Limit(UInt64(30), stamp_at(clock, clock.mono_secs() + 100))


def _spec() -> BundleSpec:
    return BundleSpec(
        "example-org",
        "tool-a",
        ".github/workflows/artifacts.yml",
        "refs/heads/main",
        "0123456789abcdef0123456789abcdef01234567",
        "89abcdef0123456789abcdef0123456789abcdef",
        "github-hosted",
        "good.tar.zst",
        "0945ab7be8afba90be37c6f80edcac4bc03ef09e31a0c4d616b19541e50de412",
    )


def _serve(clock: FakeClock, var serve: Serve, mut sink: _Collect) raises -> Got:
    """The fetcher of `serve` at the URL `u`, asked for it through `get`; the answer, the net error raised as `Optional` aside."""
    var fetcher = FakeFetcher(clock.copy())
    fetcher.route("u", serve^)
    return fetcher.get(Url.new("u"), sink, _limit(clock))


def _net_error(clock: FakeClock, var serve: Serve) raises -> NetError:
    var fetcher = FakeFetcher(clock.copy())
    fetcher.route("u", serve^)
    var sink = _Collect(10)
    try:
        _ = fetcher.get(Url.new("u"), sink, _limit(clock))
    except e:
        return e.copy()
    raise Error("taken: the fetch of u was answered")


def _body(count: Int) -> List[UInt8]:
    return bytes_of(String(String("abcdefghij")[byte=0:count]))


def _sevens(count: Int) -> List[UInt8]:
    """`count` bytes of 7."""
    var out = List[UInt8]()
    for _ in range(count):
        out.append(7)
    return out^


# Proves the writer of the tests' DER spells a length in the short form below 128, in one length byte below 256, and in two
# above. Catches the tests' DER writer spelling a length wrongly, which would make every synthetic certificate unreadable.
def test_the_test_der_writer_uses_each_length_form() raises:
    var five = tlv(0x04, _sevens(5))
    assert_equal(five[0], UInt8(0x04))
    assert_equal(five[1], UInt8(5))
    var two_hundred = tlv(0x04, _sevens(200))
    assert_equal(two_hundred[1], UInt8(0x81))
    assert_equal(two_hundred[2], UInt8(200))
    assert_equal(len(two_hundred), 203)
    var three_hundred = tlv(0x04, _sevens(300))
    assert_equal(three_hundred[1], UInt8(0x82))
    assert_equal(three_hundred[2], UInt8(1))
    assert_equal(three_hundred[3], UInt8(44))
    assert_equal(len(three_hundred), 304)


# Proves an extension entry is a SEQUENCE of the identifier and an OCTET STRING of a UTF8String. Catches an entry the DER
# reader would not read.
def test_an_extension_is_a_sequence_of_an_identifier_and_its_text() raises:
    var entry_bytes = extension(14, "x")
    assert_equal(len(entry_bytes), 19)
    assert_equal(entry_bytes[0], UInt8(0x30))
    assert_equal(entry_bytes[1], UInt8(17))
    assert_equal(entry_bytes[2], UInt8(0x06))
    assert_equal(entry_bytes[14], UInt8(0x04))
    assert_equal(entry_bytes[16], UInt8(0x0C))
    assert_equal(entry_bytes[18], UInt8(ord("x")))


# Proves the SHA-256 and the base64 of the tests are the standard ones, on the vectors of their specifications. Catches a
# digest or an encoding that agrees with itself and not with the world.
def test_the_digest_and_the_base64_are_the_standard_ones() raises:
    assert_equal(sha256_hex(bytes_of("abc")), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    assert_equal(sha256_hex(List[UInt8]()), "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
    assert_equal(base64(List[UInt8]()), "")
    assert_equal(base64(bytes_of("M")), "TQ==")
    assert_equal(base64(bytes_of("Ma")), "TWE=")
    assert_equal(base64(bytes_of("Man")), "TWFu")
    assert_equal(base64(bytes_of("Many hands")), "TWFueSBoYW5kcw==")


# Proves the statement of a specification is the in-toto statement the fixtures hold, and the bundle is the one line of JSON
# with the certificate and the statement in base64 that the fixtures hold. Catches a generator that drifted from the
# committed fixtures.
def test_the_statement_and_the_bundle_are_the_fixtures_text() raises:
    var spec = _spec()
    var expected = (
        '{"_type":"https://in-toto.io/Statement/v1","subject":[{"name":"good.tar.zst","digest":{"sha256":"'
        + spec.subject_sha256
        + '"}}],"predicateType":"https://slsa.dev/provenance/v1","predicate":{"buildDefinition":{"resolvedDependencies":'
        + '[{"uri":"git+https://github.com/example-org/tool-a@refs/heads/main","digest":{"gitCommit":"'
        + spec.provenance_commit
        + '"}}]}}}'
    )
    assert_equal(statement(spec), expected)
    var bundle = (
        '{"mediaType":"application/vnd.dev.sigstore.bundle.v0.3+json","verificationMaterial":{"certificate":{"rawBytes":"'
        + base64(certificate(spec))
        + '"}},"dsseEnvelope":{"payload":"'
        + base64(bytes_of(expected))
        + '","payloadType":"application/vnd.in-toto+json","signatures":[]}}\n'
    )
    assert_equal(bundle_json(spec), bundle)


# Proves a URL no route names is a 404, every request is recorded with its URL, its limit and no credential when it came
# through `get`, and `urls` lists them in order. Catches a fake that answers what it was not told or forgets what it was
# asked.
def test_a_fetcher_answers_404_for_an_unknown_url_and_records_every_request() raises:
    var clock = FakeClock()
    var fetcher = FakeFetcher(clock.copy())
    fetcher.route("known", Serve.bytes(bytes_of("abcd"), True, 4))
    var sink = _Collect(10)
    var refused: Optional[NetError] = None
    try:
        _ = fetcher.get(Url.new("other"), sink, _limit(clock))
    except e:
        refused = e.copy()
    assert_true(refused.value() == NetError.status(404))
    assert_equal(sink.began, 0)
    var got = fetcher.get(Url.new("known"), sink, _limit(clock))
    assert_true(got == Got.complete())
    var urls = fetcher.urls()
    assert_equal(len(urls), 2)
    assert_equal(urls[0], "other")
    assert_equal(urls[1], "known")
    var calls = fetcher.calls()
    assert_false(Bool(calls[0].authorization))
    assert_equal(calls[0].origin, "")
    assert_equal(calls[0].redirects, UInt32(0))
    assert_false(calls[0].answer_challenge)
    assert_true(calls[1].limit.deadline == stamp_at(clock, 1100))
    assert_equal(calls[1].given, UInt64(4))
    assert_equal(len(calls[1].accepted), 2)
    assert_true(calls[1].accepted[0] and calls[1].accepted[1])
    var copy = fetcher.copy()
    copy.route("later", Serve.status(500))
    var shared: Optional[NetError] = None
    try:
        _ = fetcher.get(Url.new("later"), sink, _limit(clock))
    except e:
        shared = e.copy()
    assert_true(shared.value() == NetError.status(500))


# Proves a body is given as the adapter gives it: the length when announced, then chunks of the size asked for, the last one
# shorter; unannounced, no length; a sink that refuses a chunk ends it with `Stopped` and the bytes handed over counted up to
# and with that chunk; a sink that refuses the length gets no chunk. Catches a fake that does not behave as an adapter must.
def test_a_body_is_given_in_chunks_and_stops_when_the_sink_says_so() raises:
    var clock = FakeClock()
    var whole = _Collect(10)
    assert_true(_serve(clock, Serve.bytes(_body(10), True, 4), whole) == Got.complete())
    assert_equal(whole.length.value(), UInt64(10))
    assert_equal(len(whole.sizes), 3)
    assert_equal(whole.sizes[0], 4)
    assert_equal(whole.sizes[1], 4)
    assert_equal(whole.sizes[2], 2)

    var unannounced = _Collect(10)
    assert_true(_serve(clock, Serve.unannounced(_body(10)), unannounced) == Got.complete())
    assert_false(Bool(unannounced.length))
    assert_equal(len(unannounced.sizes), 2)
    assert_equal(unannounced.sizes[0], 7)

    var fetcher = FakeFetcher(clock.copy())
    fetcher.route("u", Serve.bytes(_body(10), True, 4))
    var stopping = _Collect(1)
    assert_true(fetcher.get(Url.new("u"), stopping, _limit(clock)) == Got.stopped())
    assert_equal(fetcher.calls()[0].given, UInt64(8))

    var refusing = _Collect(10, True)
    var second = FakeFetcher(clock.copy())
    second.route("u", Serve.bytes(_body(10), True, 4))
    assert_true(second.get(Url.new("u"), refusing, _limit(clock)) == Got.stopped())
    assert_equal(len(refusing.sizes), 0)
    assert_equal(second.calls()[0].given, UInt64(0))


# Proves a status answers the net error of that status, `net` answers the error it is given, `stopped` claims the sink
# stopped it without calling the sink, and `hang` moves the clock past any deadline and then sends a chunk. Catches a fake
# that cannot play the failures the rows need.
def test_a_serve_can_play_a_status_a_net_error_a_claim_and_a_hang() raises:
    var clock = FakeClock()
    assert_true(_net_error(clock, Serve.status(503)) == NetError.status(503))
    assert_true(_net_error(clock, Serve.net(NetError.truncated())) == NetError.truncated())

    var untouched = _Collect(10)
    assert_true(_serve(clock, Serve.stopped(), untouched) == Got.stopped())
    assert_equal(untouched.began, 0)
    assert_equal(len(untouched.sizes), 0)

    var before = clock.mono_secs()
    var hung = _Collect(10)
    assert_true(_serve(clock, Serve.hang(), hung) == Got.complete())
    assert_equal(clock.mono_secs(), before + 100000)
    assert_equal(hung.began, 0)
    assert_equal(len(hung.sizes), 1)
    assert_equal(hung.sizes[0], 4)

    var refused = _Collect(0)
    assert_true(_serve(clock, Serve.hang(), refused) == Got.stopped())


# Proves a script plays its acts in order against the sink and the fetcher's clock and records whether the sink accepted
# each; one that stops at a refusal answers `Stopped` and plays no more, one that does not plays them all and answers
# `Complete`. Catches a script that skips an act or lets a refusal pass unrecorded.
def test_a_script_plays_its_acts_and_records_what_the_sink_said() raises:
    var clock = FakeClock()
    var acts = List[Act]()
    acts.append(Act.begin(Optional[UInt64](UInt64(3))))
    acts.append(Act.chunk(bytes_of("ab")))
    acts.append(Act.advance(7))
    acts.append(Act.chunk(bytes_of("c")))
    acts.append(Act.chunk(bytes_of("d")))
    var stops = _Collect(1)
    var fetcher = FakeFetcher(clock.copy())
    fetcher.route("u", Serve.script(acts.copy(), True))
    var start = clock.mono_secs()
    assert_true(fetcher.get(Url.new("u"), stops, _limit(clock)) == Got.stopped())
    assert_equal(clock.mono_secs(), start + 7)
    var accepted = fetcher.calls()[0].accepted.copy()
    assert_equal(len(accepted), 3)
    assert_true(accepted[0])
    assert_true(accepted[1])
    assert_false(accepted[2])

    var plays_on = _Collect(1)
    var second = FakeFetcher(clock.copy())
    second.route("u", Serve.script(acts.copy(), False))
    assert_true(second.get(Url.new("u"), plays_on, _limit(clock)) == Got.complete())
    var all = second.calls()[0].accepted.copy()
    assert_equal(len(all), 4)
    assert_false(all[2])
    assert_false(all[3])


# Proves the writer that fails fails every write with its errno and leaves the file empty. Catches a failing writer that
# fails to fail.
def test_the_test_writer_fails_every_write() raises:
    var dir = scratch(test_tmpdir(), "fakes_writer")
    var names = List[String]()
    names.append(".fetch-x")
    var made = create(dir, names)
    var refused = List[Int]()
    var errnos = List[Int]()
    errnos.append(ENOSPC)
    errnos.append(EACCES)
    for i in range(len(errnos)):
        try:
            FailingWriter(errnos[i]).write_all(made.file, bytes_of("x"))
        except e:
            refused.append(e.errno)
    assert_equal(len(refused), 2)
    assert_equal(refused[0], ENOSPC)
    assert_equal(refused[1], EACCES)
    assert_equal(len(read_file(made.temp.path())), 0)
    _ = made^


# Proves `service_dir` makes the directory and its parents and sets the mode of the directory to 0755 whatever the umask.
# Catches a service directory the fetch would refuse as open or closed by the umask of the test run.
def test_a_service_directory_is_mode_0755_whatever_the_umask() raises:
    var dir = scratch(test_tmpdir(), "fakes_service_dir")
    service_dir(join(dir, "a/b"))
    assert_equal(lstat(join(dir, "a/b")).value().mode & 0o7777, 0o755)


# Proves the comparisons of the tests say what differs: equal bytes and equal strings pass, and any difference in length or
# content is an error. Catches a comparison that passes on a prefix.
def test_the_comparisons_refuse_a_difference() raises:
    assert_bytes(bytes_of("ab"), bytes_of("ab"))
    var strings = List[String]()
    strings.append("a")
    var same = List[String]()
    same.append("a")
    assert_strings(strings, same)
    var differs = List[String]()
    differs.append("b")
    var longer = List[String]()
    longer.append("a")
    longer.append("b")
    var raised = 0
    try:
        assert_bytes(bytes_of("ab"), bytes_of("ac"))
    except:
        raised += 1
    try:
        assert_bytes(bytes_of("ab"), bytes_of("abc"))
    except:
        raised += 1
    try:
        assert_strings(strings, differs)
    except:
        raised += 1
    try:
        assert_strings(strings, longer)
    except:
        raised += 1
    assert_equal(raised, 4)


# Proves the trusted signer of the tests is the organisation, the workflow and the refs it is given, with a hosted runner
# required. Catches a signer that does not hold what the fixtures' README says.
def test_the_signer_of_the_tests_requires_a_hosted_runner() raises:
    var refs = List[String]()
    refs.append("refs/heads/main")
    var signer = signers("example-org", ".github/workflows/artifacts.yml", refs)
    assert_equal(signer.organisation, "example-org")
    assert_equal(signer.workflow, ".github/workflows/artifacts.yml")
    assert_true(signer.hosted_runner)
    assert_true(signer.allows_ref("refs/heads/main"))
    assert_false(signer.allows_ref("refs/tags/v1"))


# Proves the host of the fetch rows: a scratch directory with a packages root, a stores file read from it (the mirrors `m1`
# and `m2` as mirrors or not, the https stores `a` and `b` with one redirect, the oci store `lan` with a basic credential of
# mode 0600), the bounds of the rows (64 bytes, 50 seconds), the service `svc`, and a staging list that is empty when the
# service has no directory. Catches a host that is not the one the rows say.
def test_the_host_is_the_one_the_rows_describe() raises:
    var mirrors = Host.new(test_tmpdir(), "fakes_host_mirrors", True)
    var plain = Host.new(test_tmpdir(), "fakes_host_plain", False)
    assert_equal(len(mirrors.stores.all()), 5)
    assert_equal(len(mirrors.stores.mirrors()), 2)
    assert_equal(len(plain.stores.mirrors()), 0)
    assert_equal(mirrors.bounds.max_package_bytes, UInt64(64))
    assert_equal(mirrors.bounds.fetch_timeout_secs, UInt64(50))
    assert_equal(mirrors.service().as_str(), "svc")
    assert_true(mirrors.root().endswith("/packages"))
    assert_equal(len(mirrors.staged()), 0)
    assert_equal(lstat(join(mirrors.dir, "lan.basic")).value().mode & 0o7777, 0o600)
    assert_equal(mirrors.stores.get("lan").value().authorization().value(), "Basic dXNlcjpzZWNyZXQ=")
    assert_equal(mirrors.stores.get("b").value().redirects(), UInt32(1))
    assert_equal(mirrors.stores.get("m1").value().repository().value(), "rel")


# Proves the entries and URLs of the rows: the usual entry is the 30-byte archive at store `a`, an artifact URL is at `a`,
# a mirror's URL is its oci blob address, `wrong` has the archive's length and another first byte, and `published` serves
# the archive at the artifact URL. Catches an entry that is not the one the rows are written against.
def test_the_entries_and_urls_of_the_rows() raises:
    var target = entry()
    assert_equal(target.installer, "macos-pkg")
    assert_equal(target.bytes, UInt64(30))
    assert_equal(target.digest, sha256_hex(bytes_of(ARCHIVE)))
    assert_equal(len(target.locations), 1)
    assert_equal(target.locations[0].store, "a")
    assert_equal(target.locations[0].locator, ARTIFACT_AT)
    assert_equal(artifact_url(), "https://a.example/" + String(ARTIFACT_AT))
    assert_equal(mirror_url("m2"), "https://m2.example/v2/rel/blobs/sha256:" + sha256_hex(bytes_of(ARCHIVE)))
    var other = wrong()
    var archive = bytes_of(ARCHIVE)
    assert_equal(len(other), len(archive))
    assert_true(other[0] != archive[0])
    assert_equal(other[1], archive[1])
    assert_equal(CHANNEL, "https://releases.example")

    var host = Host.new(test_tmpdir(), "fakes_published", False)
    var fetcher = published(host)
    var sink = _Collect(100)
    var clock = host.clock.copy()
    assert_true(fetcher.get(Url.new(artifact_url()), sink, _limit(clock)) == Got.complete())
    assert_equal(sink.length.value(), UInt64(30))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
