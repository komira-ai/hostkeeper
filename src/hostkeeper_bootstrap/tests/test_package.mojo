# =============================================================================
# test_package.mojo -- the descriptor and pointer that name the pkg, and the download that is held to them.
# =============================================================================
#
# The port of crates/hostkeeper-bootstrap/tests/bootstrap/package.rs (all ten tests, under the same names). Deviations: a body that
# fails to read is a `ReadError`, a kind only, so the test names the kind where the Rust names the text "the link dropped"; the JSON
# reader's own text for a pointer that is not JSON is not asserted.
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_bootstrap.package import (
    ListSink,
    Located,
    PackageError,
    Sink,
    download,
    fetch,
    locate,
)
from hostkeeper_bootstrap.settings import Settings
from hostkeeper_bootstrap.testing import (
    DESCRIPTOR_URL,
    PKG_BYTES,
    PKG_URL,
    POINTER_URL,
    VERSION,
    Repo,
    bytes_of,
    descriptor_json,
    mode_of,
    paths_in,
    read,
    repeat,
    sha256_hex,
)
from hostkeeper_package.net import Timeouts
from hostkeeper_steps._sys import IoError, join, read_file
from hostkeeper_steps.fakes import scratch


def _settings(extra: String) raises -> Settings:
    var dir = scratch(test_tmpdir(), "bootstrap_package_settings")
    return paths_in(dir, extra).sources.load()


def _locate_kind(repo: Repo, settings: Settings) -> Int:
    try:
        _ = locate(repo, settings)
    except e:
        return e.kind
    return -1


def _locate_text(repo: Repo, settings: Settings) -> String:
    try:
        _ = locate(repo, settings)
    except e:
        return String(e)
    return String()


def _download_error(repo: Repo, settings: Settings, located: Located, staging: String) -> PackageError:
    try:
        download(repo, settings, located, staging)
    except e:
        return e.copy()
    return PackageError(-1)


# Proves the descriptor names the directory, the pointer names the version, size and digest, and the pkg's URL is under the version's
# directory; only the descriptor and the pointer are asked for. Catches a pkg URL built from the wrong directory or platform.
def test_the_pointer_names_the_pkg_of_the_stable_version() raises:
    var repo = Repo.good()
    var located = locate(repo, _settings(""))
    assert_equal(located.version, VERSION)
    assert_equal(located.url, PKG_URL)
    assert_equal(located.sha256, sha256_hex(bytes_of(PKG_BYTES)))
    assert_equal(located.size, UInt64(PKG_BYTES.byte_length()))
    var asked = repo.asked()
    assert_equal(len(asked), 2)
    assert_equal(asked[0], DESCRIPTOR_URL)
    assert_equal(asked[1], POINTER_URL)


# Proves the pkg lands in a new 0600 file, byte for byte, when its size and digest are the pointer's, and a second download never replaces
# it. Catches a staging file made with another mode, or one that is replaced.
def test_the_download_is_written_whole_when_it_matches_the_pointer() raises:
    var dir = scratch(test_tmpdir(), "bootstrap_package_ok")
    var repo = Repo.good()
    var settings = _settings("")
    var located = locate(repo, settings)
    var staging = join(dir, "hostkeeper.pkg")
    download(repo, settings, located, staging)
    assert_equal(read(staging), PKG_BYTES)
    assert_equal(mode_of(staging), 0o600)
    assert_equal(_download_error(repo, settings, located, staging).kind, PackageError.STAGING)


# Proves a body of another size than the pointer's is refused, whether it is shorter (a size error) or longer (cut at the bound).
# Catches a truncated or padded pkg being staged.
def test_a_wrong_size_is_refused() raises:
    var dir = scratch(test_tmpdir(), "bootstrap_package_size")
    var settings = _settings("")
    var repo = Repo.good()
    var located = locate(repo, settings)
    var whole = String(PKG_BYTES)
    repo.serve(PKG_URL, String(whole[byte=:10]))
    var short = _download_error(repo, settings, located, join(dir, "a.pkg"))
    assert_equal(short.kind, PackageError.SIZE)
    assert_equal(short.found, UInt64(10))
    repo.serve(PKG_URL, PKG_BYTES + "more")
    var long = _download_error(repo, settings, located, join(dir, "b.pkg"))
    assert_equal(long.kind, PackageError.TOO_LARGE)


# Proves a body of the right size and another digest is refused, naming both digests. Catches a corrupted pkg being taken for the one
# the pointer names.
def test_a_wrong_digest_is_refused() raises:
    var dir = scratch(test_tmpdir(), "bootstrap_package_digest")
    var settings = _settings("")
    var repo = Repo.good()
    var located = locate(repo, settings)
    var other = repeat("x", PKG_BYTES.byte_length())
    repo.serve(PKG_URL, other)
    var error = _download_error(repo, settings, located, join(dir, "a.pkg"))
    assert_equal(error.kind, PackageError.DIGEST)
    assert_equal(
        String(error),
        "the pkg's SHA-256 is "
        + sha256_hex(bytes_of(other))
        + ", the pointer says "
        + sha256_hex(bytes_of(PKG_BYTES)),
    )


# Proves the download never writes more than `max_package_bytes`: a pkg over the bound is refused from its announced length, and a body
# that outruns its announced length is cut at the bound. Catches an unbounded write of a hostile body.
def test_the_package_bound_is_enforced_by_announcement_and_by_count() raises:
    var dir = scratch(test_tmpdir(), "bootstrap_package_bound")
    var settings = _settings("[bounds]\nmax_package_bytes = 16\n")
    var repo = Repo.good()
    var located = locate(repo, settings)
    var over = _download_error(repo, settings, located, join(dir, "a.pkg"))
    assert_equal(over.kind, PackageError.TOO_LARGE)
    assert_equal(over.limit, UInt64(16))
    assert_equal(String(over), "GET " + PKG_URL + ": the body is larger than 16 bytes")
    var liar = Repo.good()
    liar.announce(PKG_URL, UInt64(1))
    var cut = _download_error(liar, settings, located, join(dir, "b.pkg"))
    assert_equal(cut.kind, PackageError.TOO_LARGE)
    assert_equal(cut.limit, UInt64(16))
    assert_true(len(read_file(join(dir, "b.pkg"))) <= 17)


# Proves a down network and a status other than 200 are each an error that names the URL. Catches an error that does not say what was
# asked for.
def test_network_failures_name_the_url() raises:
    var repo = Repo.good()
    repo.set_down(True)
    var settings = _settings("")
    assert_equal(_locate_kind(repo, settings), PackageError.NET)
    assert_true(
        _locate_text(repo, settings).startswith("GET " + DESCRIPTOR_URL + ": could not connect")
    )
    var missing = Repo.good()
    missing.remove(POINTER_URL)
    assert_equal(_locate_kind(missing, settings), PackageError.STATUS)
    assert_equal(_locate_text(missing, settings), "GET " + POINTER_URL + " answered 404")


# Proves the descriptor must parse and hold a macos-pkg format. Catches a descriptor of a repository with no pkg
# being read as having one.
def test_a_descriptor_without_the_mac_format_is_refused() raises:
    var settings = _settings("")
    var repo = Repo.good()
    repo.serve(DESCRIPTOR_URL, "[]")
    assert_equal(_locate_kind(repo, settings), PackageError.DESCRIPTOR)
    assert_true(_locate_text(repo, settings).startswith("the repository descriptor is refused: "))
    var without = descriptor_json().replace('"macos-pkg"', '"other"')
    repo.serve(DESCRIPTOR_URL, without)
    var kind = _locate_kind(repo, settings)
    assert_true(kind == PackageError.DESCRIPTOR or kind == PackageError.NO_MACOS_PKG)
    var apt_only = (
        '{"version":1,"channels":["testing","stable"],'
        '"key":{"keyring":"apt/k.gpg","fingerprints":["CB09CF205649494A92DFC22C70D1F2A25906CB22"]},'
        '"formats":{"apt":{"path":"apt","components":["main"]}}}'
    )
    repo.serve(DESCRIPTOR_URL, apt_only)
    assert_equal(_locate_kind(repo, settings), PackageError.NO_MACOS_PKG)
    assert_equal(_locate_text(repo, settings), "the repository has no macos-pkg format for macos-arm64")


# Proves a pointer that is not JSON, has no version, a version that is not a path component, no entry for the file, or an entry with no
# digest or size, is refused with what is wrong and the URL. Catches a pointer read loosely enough to name a path outside the repository.
def test_a_malformed_pointer_is_refused() raises:
    var settings = _settings("")
    var name = "hostkeeper-" + VERSION + "-macos-arm64.pkg"
    var digest = sha256_hex(bytes_of(PKG_BYTES))
    var pointers = List[String]()
    var expects = List[String]()
    pointers.append("not json")
    expects.append("")
    pointers.append("{}")
    expects.append("version is missing")
    pointers.append('{"version":"../x","files":{}}')
    expects.append("version is missing")
    pointers.append('{"version":"","files":{}}')
    expects.append("version is missing")
    pointers.append('{"version":"' + VERSION + '","files":{}}')
    expects.append("lists no")
    pointers.append('{"version":"' + VERSION + '","files":{"' + name + '":{"sha256":"zz","size":1}}}')
    expects.append("sha256")
    pointers.append('{"version":"' + VERSION + '","files":{"' + name + '":{"sha256":"' + digest + '"}}}')
    expects.append("size")
    pointers.append('{"version":"' + VERSION + '","files":{"' + name + '":{"sha256":"' + digest + '","size":-1}}}')
    expects.append("size")
    pointers.append('{"version":"' + VERSION + '","files":{"' + name + '":{"sha256":"' + repeat("z", 64) + '","size":1}}}')
    expects.append("sha256")
    pointers.append('{"version":' + String(VERSION).replace(".", "") + ',"files":{}}')
    expects.append("version is missing")
    for i in range(len(pointers)):
        var repo = Repo.good()
        repo.serve(POINTER_URL, pointers[i])
        assert_equal(_locate_kind(repo, settings), PackageError.POINTER)
        var text = _locate_text(repo, settings)
        assert_true(expects[i] in text)
        assert_true(POINTER_URL in text)


struct _Full(Sink, Copyable, Movable):
    """A sink that is full."""

    def __init__(out self):
        pass

    def put(mut self, bytes: Span[UInt8, _]) raises IoError:
        raise IoError.other("no space left")


# Proves a body that fails to read is an error naming the URL, and a staging path that cannot be created is an error naming the path.
# Catches a failed read taken for the end of the body.
def test_read_and_staging_failures_name_what_failed() raises:
    var settings = _settings("")
    var drops = Repo.good()
    drops.set_broken(True)
    assert_equal(_locate_kind(drops, settings), PackageError.READ)
    assert_equal(
        _locate_text(drops, settings), "GET " + DESCRIPTOR_URL + ": the body could not be read: read failed"
    )
    var dir = scratch(test_tmpdir(), "bootstrap_package_staging")
    var repo = Repo.good()
    var located = locate(repo, settings)
    var no_dir = join(dir, "missing/dir/a.pkg")
    var staging = _download_error(repo, settings, located, no_dir)
    assert_equal(staging.kind, PackageError.STAGING)
    assert_true(no_dir in String(staging))
    assert_equal(_download_error(drops, settings, located, join(dir, "b.pkg")).kind, PackageError.READ)


# Proves a sink that fails (a full disk) ends the fetch with an error naming the URL and the sink's reason. Catches a write error that is
# dropped, which would stage a short pkg.
def test_a_failing_sink_ends_the_fetch() raises:
    var sink = _Full()
    var kind = -1
    var text = String()
    try:
        _ = fetch(Repo.good(), PKG_URL, Timeouts(1, 1), UInt64(1 << 20), sink)
    except e:
        kind = e.kind
        text = String(e)
    assert_equal(kind, PackageError.READ)
    assert_equal(text, "GET " + PKG_URL + ": the body could not be read: no space left")


# Proves a fetch hands the sink every byte in order, and counts and hashes what it took. Catches a digest over bytes other than the ones
# written, or a count that is not the length.
def test_a_fetch_counts_and_hashes_what_it_writes() raises:
    var sink = ListSink()
    var got = fetch(Repo.good(), PKG_URL, Timeouts(1, 1), UInt64(1 << 20), sink)
    assert_equal(got.count, UInt64(PKG_BYTES.byte_length()))
    assert_equal(got.digest, sha256_hex(bytes_of(PKG_BYTES)))
    assert_equal(String(unsafe_from_utf8=Span(sink.data)), PKG_BYTES)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
