# =============================================================================
# test_apt_mirror.mojo -- `stage` of a private repository: its entry's URI is in the mirror
# root, and the mirror port is called before the index is read and before the package is
# downloaded.
# =============================================================================
#
# The port of crates/hostkeeper-install/tests/apt/mirror.rs (all six tests, under the same names).
# The Rust `FakeMirror` behind an `Arc` is a handle here (`FakeMirror`: its copies share the log
# of calls through an `ArcPointer`), a type parameter of the installer
# (`Env.stage_using(mirror, order)`; `Env.stage(order)` is the installer of a host with no mirror
# port, the Rust `env.mirror = None`). `MirrorError` is one struct with a kind whose text is the
# message it was made with.
#
# New in the Mojo port: the text and the kind of each `MirrorError`, and the mirror is not asked
# by a stage that fails before the index (an unknown repository).
#
# No fixture file is read.
# =============================================================================

from std.memory import ArcPointer
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_steps._sys import join

from hostkeeper_install.fakes_env import (
    REPO,
    RUN1,
    URI,
    V1,
    Env,
    assert_failure,
    deb,
    listing,
    order,
)
from hostkeeper_install.repository_config import Repositories, Repository, parse
from hostkeeper_install.repository_mirror import Mirror, MirrorError, mirrored_name
from hostkeeper_install.repository_outcome import Class, Outcome, Reason


struct _Seen(Copyable, Movable):
    """What the work directory held when the mirror was called."""

    var call: String
    """`index <arch>` or `pool <filename> <sha256> <size>`."""
    var repository: String
    var suite: String
    var listed: Bool
    """Whether the lists directory held files."""
    var archived: Bool
    """Whether the archives directory held files."""

    def __init__(out self, call: String, repository: String, suite: String, listed: Bool, archived: Bool):
        self.call = call.copy()
        self.repository = repository.copy()
        self.suite = suite.copy()
        self.listed = listed
        self.archived = archived


struct _Calls(Movable):
    var seen: List[_Seen]

    def __init__(out self):
        self.seen = List[_Seen]()


struct FakeMirror(Mirror, Copyable, Movable):
    """A mirror that records each call with the state of the work directory, and fails as told. A handle: its copies
    share one log."""

    var work: String
    var log: ArcPointer[_Calls]
    var index_error: Optional[MirrorError]
    var pool_error: Optional[MirrorError]

    def __init__(out self, work: String, index_error: Optional[MirrorError], pool_error: Optional[MirrorError]):
        self.work = work.copy()
        self.log = ArcPointer[_Calls](_Calls())
        self.index_error = index_error.copy()
        self.pool_error = pool_error.copy()

    def _seen(self, repository: Repository, call: String) raises:
        var files = List[Int]()
        var subs: List[String] = ["lists", "archives"]
        for sub in subs:
            var count = 0
            for name in listing(join(self.work, sub)):
                if not name.endswith("/"):
                    count += 1
            files.append(count)
        self.log[].seen.append(_Seen(call, repository.name, repository.suite, files[0] > 0, files[1] > 0))

    def calls(self) -> List[_Seen]:
        return self.log[].seen.copy()

    def index(self, repository: Repository, architecture: String) raises MirrorError:
        try:
            self._seen(repository, "index " + architecture)
        except e:
            raise MirrorError.io(String(e))
        if self.index_error:
            raise self.index_error.value().copy()

    def pool(self, repository: Repository, filename: String, sha256: String, size: UInt64) raises MirrorError:
        try:
            self._seen(repository, "pool " + filename + " " + sha256 + " " + String(size))
        except e:
            raise MirrorError.io(String(e))
        if self.pool_error:
            raise self.pool_error.value().copy()


struct _Private(Movable):
    var env: Env
    var mirror: FakeMirror
    var uri: String

    def __init__(out self, var env: Env, var mirror: FakeMirror, uri: String):
        self.env = env^
        self.mirror = mirror^
        self.uri = uri.copy()


def _entry_text(uri: String, keys: String) -> String:
    return (
        "Types: deb\nURIs: " + uri + "\nSuites: stable\nComponents: main\nSigned-By: " + join(keys, "main.gpg") + "\n"
    )


def _private(name: String, index_error: Optional[MirrorError], pool_error: Optional[MirrorError]) raises -> _Private:
    """A host whose one repository is private: its URI is the mirror of the repository `acme`, and its mirror port is a
    `FakeMirror` failing as given."""
    var env = Env(name)
    var uri = "file:" + env.dirs.mirror + "/acme"
    var keys = join(env.scratch, "keys")
    var entries = List[Repository]()
    entries.append(parse(REPO, _entry_text(uri, keys), keys))
    env.repositories = Repositories(entries^)
    var mirror = FakeMirror(env.work(), index_error, pool_error)
    return _Private(env^, mirror^, uri)


def _kinds() -> List[MirrorError]:
    var out = List[MirrorError]()
    out.append(MirrorError.not_published("no suite"))
    out.append(MirrorError.unreachable("down"))
    out.append(MirrorError.digest("other bytes"))
    out.append(MirrorError.io("full"))
    return out^


def _reason_of(which: Int) -> Reason:
    if which == 0:
        return Reason.NOT_IN_REPOSITORY
    if which == 1:
        return Reason.FETCH_FAILED
    if which == 2:
        return Reason.STORE_DIGEST_MISMATCH
    return Reason.IO_ERROR


def _outcome_of(which: Int) -> Outcome:
    if which == 3:
        return Outcome.FAILED
    return Outcome.DEFERRED


# Proves a private repository's stage asks the mirror for the index (with the host's
# architecture) before `apt-get update`, with the work directory still empty of lists, and for
# the package file (the stanza's `Filename`, the index's SHA-256 and size) before the download,
# with the lists read and no archive yet; and that the stage then succeeds.
# Catches a mirror asked after apt read the index, or for a file other than the stanza's.
def test_a_private_repository_fills_the_mirror_before_the_update_and_before_the_download() raises:
    var p = _private("apt-mirror-ok", Optional[MirrorError](), Optional[MirrorError]())
    var package = deb(V1)
    _ = p.env.host.publish(p.uri, package.copy())
    var wanted = order(package, RUN1())
    _ = p.env.stage_using(p.mirror, wanted).ok()
    var pool = "pool pool/main/mdm_" + String(V1) + "_amd64.deb " + package.pin() + " " + String(package.size())
    var calls = p.mirror.calls()
    assert_equal(len(calls), 2)
    assert_equal(calls[0].call, "index amd64")
    assert_equal(calls[0].repository, REPO)
    assert_equal(calls[0].suite, "stable")
    assert_false(calls[0].listed)
    assert_false(calls[0].archived)
    assert_equal(calls[1].call, pool)
    assert_equal(calls[1].repository, REPO)
    assert_equal(calls[1].suite, "stable")
    assert_true(calls[1].listed)
    assert_false(calls[1].archived)
    var labels = p.env.host.labels()
    assert_equal(labels[0], "dpkg --print-architecture")
    assert_equal(labels[1], "apt-get update")
    assert_equal(labels[2], "apt-cache show")
    var architectures = 0
    for label in labels:
        if label == "dpkg --print-architecture":
            architectures += 1
    assert_equal(architectures, 1)


# Proves a public repository is not mirrored: a host with a mirror port that stages from an
# `https` entry never calls it.
# Catches a mirror asked for a repository that is read over the network.
def test_a_public_repository_never_calls_the_mirror() raises:
    var p = _private("apt-mirror-public", Optional[MirrorError](), Optional[MirrorError]())
    var keys = join(p.env.scratch, "keys")
    var entries = List[Repository]()
    entries.append(parse(REPO, _entry_text(URI, keys), keys))
    p.env.repositories = Repositories(entries^)
    var wanted = p.env.publish(deb(V1))
    _ = p.env.stage_using(p.mirror, wanted).ok()
    assert_equal(len(p.mirror.calls()), 0)


# Proves each way the mirror fails maps to its reason: a suite not published to
# `not_in_repository`, an origin that cannot be read to `fetch_failed` (both deferred), a pool
# file that is not the pin to `store_digest_mismatch` (deferred) and a mirror that cannot be
# written to `io_error` (failed); at the index nothing is fetched by apt, at the pool nothing is
# downloaded; and the failure's text names the mirror.
# Catches a mirror failure of one kind reported as another's reason, or a stage that goes on.
def test_a_mirror_failure_is_the_reason_of_its_kind_and_stops_the_stage_where_it_happened() raises:
    var kinds = _kinds()
    for which in range(len(kinds)):
        var error = kinds[which].copy()
        var reason = _reason_of(which)
        var outcome = _outcome_of(which)
        var at_index = _private("apt-mirror-index-fault", Optional[MirrorError](error.copy()), Optional[MirrorError]())
        var package = deb(V1)
        _ = at_index.env.host.publish(at_index.uri, package.copy())
        var failure = at_index.env.stage_using(at_index.mirror, order(package, RUN1())).refusal()
        assert_failure(failure, reason, Class.ENVIRONMENT, outcome)
        assert_equal(failure.detail(), "the mirror: " + String(error))
        var labels = at_index.env.host.labels()
        assert_equal(len(labels), 1)
        assert_equal(labels[0], "dpkg --print-architecture")

        var at_pool = _private("apt-mirror-pool-fault", Optional[MirrorError](), Optional[MirrorError](error.copy()))
        _ = at_pool.env.host.publish(at_pool.uri, package.copy())
        var refused = at_pool.env.stage_using(at_pool.mirror, order(package, RUN1())).refusal()
        assert_failure(refused, reason, Class.ENVIRONMENT, outcome)
        assert_false(at_pool.env.has_run("apt-get download"))
        assert_true(at_pool.env.has_run("apt-get simulate"))


# Proves a stanza with no `Filename` cannot be fetched into the mirror: `manifest_invalid`,
# the pool is not asked and nothing is downloaded.
# Catches a pool asked for a file with no name.
def test_a_stanza_without_a_filename_is_refused_before_the_pool() raises:
    var p = _private("apt-mirror-no-filename", Optional[MirrorError](), Optional[MirrorError]())
    var package = deb(V1)
    _ = p.env.host.publish(p.uri, package.copy())
    p.env.host.drop_entries_filename()
    var failure = p.env.stage_using(p.mirror, order(package, RUN1())).refusal()
    assert_failure(failure, Reason.MANIFEST_INVALID, Class.RELEASE, Outcome.FAILED)
    assert_equal(len(p.mirror.calls()), 1, "only the index was asked")
    assert_false(p.env.has_run("apt-get download"))


# Proves a mirrored entry on a host with no mirror port is `fetch_failed`, deferred, before any
# tool runs.
# Catches a mirrored repository read as a missing directory by apt, which is a failure of the
# release's signature or index.
def test_a_mirrored_repository_without_a_mirror_port_defers() raises:
    var p = _private("apt-mirror-none", Optional[MirrorError](), Optional[MirrorError]())
    var package = deb(V1)
    _ = p.env.host.publish(p.uri, package.copy())
    var failure = p.env.stage(order(package, RUN1())).refusal()
    assert_failure(failure, Reason.FETCH_FAILED, Class.ENVIRONMENT, Outcome.DEFERRED)
    assert_equal(len(p.env.host.labels()), 0)


def _name_at(env: Env, uri: String) raises -> Optional[String]:
    var entry = env.repositories.get(REPO).value().copy()
    entry.uri = uri.copy()
    return mirrored_name(entry, env.dirs.mirror)


# Proves the mirror's repository is read off the entry's URI: one directory of the mirror root
# gives its name (the entry's own name is its channel); an `https` URI, another directory, the
# root itself and a path below a directory of it give none.
# Catches a name read from a URI outside the mirror root, or from a path below a directory.
def test_the_mirrored_name_is_the_directory_of_the_mirror_the_uri_names() raises:
    var p = _private("apt-mirror-name", Optional[MirrorError](), Optional[MirrorError]())
    var base = "file:" + p.env.dirs.mirror
    assert_equal(_name_at(p.env, base + "/acme").value(), "acme")
    assert_false(Bool(_name_at(p.env, base + "/")))
    assert_false(Bool(_name_at(p.env, base + "/acme/deeper")))
    assert_false(Bool(_name_at(p.env, "file:/elsewhere/acme")))
    assert_false(Bool(_name_at(p.env, URI)))


# New in the Mojo port. Proves each kind of `MirrorError` writes the message it was made with and
# the kinds differ, and that an order for an unknown repository never asks the mirror. Catches a
# kind whose text is respelled, or a mirror asked before the repository is found.
def test_a_mirror_error_writes_its_message_and_an_unknown_repository_asks_nothing() raises:
    var kinds = _kinds()
    assert_equal(String(kinds[0]), "no suite")
    assert_equal(String(kinds[1]), "down")
    assert_equal(String(kinds[2]), "other bytes")
    assert_equal(String(kinds[3]), "full")
    assert_true(kinds[0].kind == MirrorError.NOT_PUBLISHED)
    assert_true(kinds[1].kind == MirrorError.UNREACHABLE)
    assert_true(kinds[2].kind == MirrorError.DIGEST)
    assert_true(kinds[3].kind == MirrorError.IO)
    assert_true(kinds[0] != kinds[1])
    var p = _private("apt-mirror-unknown", Optional[MirrorError](), Optional[MirrorError]())
    var package = deb(V1)
    _ = p.env.host.publish(p.uri, package.copy())
    var wanted = order(package, RUN1())
    wanted.repository = "elsewhere"
    var failure = p.env.stage_using(p.mirror, wanted).refusal()
    assert_true(failure.reason() == Reason.REPOSITORY_UNKNOWN)
    assert_equal(len(p.mirror.calls()), 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
