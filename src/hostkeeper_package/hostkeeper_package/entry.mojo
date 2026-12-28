# =============================================================================
# entry.mojo -- step 1 of section 5.5 through an order's entry (docs/design/packages.md, section 7.4): fetch the entry's
# artifact from the host's stores by its pin alone, for an entry with no attestation (a `macos-pkg` entry, whose package the
# installer checks the signature of itself). `fetch_pinned` is the whole of it, and `Pinned` is what it gives: the staging
# file with the entry's size and SHA-256.
# =============================================================================
#
# The port of crates/hostkeeper-package/src/entry.rs.
#
# The sources are the host's `mirror` stores in file order (asked for the digest, listed in the order or not), then the
# artifact's own locations in order. A location of a store the host does not define, whose locator breaks the locator
# grammar, or in the `coordinator` store when `PinnedEnv.coordinator` is none, is skipped. Each source is asked with its
# store's credential and redirects (`stores`) and has its own deadline, `fetch_timeout_secs`, from the start of that source's
# request. The first source whose bytes have the entry's size and SHA-256 wins; a source that sends more than the size is
# stopped and counts as having given other bytes. An entry whose `bytes` is over `max_package_bytes` is refused before
# anything is asked.
#
# | what happened | outcome, class, reason |
# |---|---|
# | some source gave the right bytes | go on; the stores that gave other bytes first are in `Pinned.other_bytes` |
# | no source is defined | `Failure`, `environment`, `no_store` |
# | every source failed to answer | `Deferred`, `environment`, `fetch_failed` |
# | every source that answered gave other bytes, and one was a location | `Failure`, `release`, `package_digest_mismatch` |
# | only mirrors answered, all with other bytes | `Deferred`, `environment`, `store_digest_mismatch` |
# | the entry's digest or size is not one a fetch can ask for (a size of 0, over `max_package_bytes`) | `Failure`, `release`, `package_digest_mismatch` |
# | the disk is full while a staging file is written | `Deferred`, `environment`, `no_space` |
# | the service directory is a link, is not a directory, or is writable by group or others; a staging file cannot be made or written for another reason (a storage fault stops at once: it is the host's, not the source's) | `Deferred`, `environment`, `fetch_failed` |
#
# The staging files are `packages/<service>/.fetch-<pid>-<n>`; orphans are removed first (`remove_orphan_fetches`), and every
# refusal removes them all.
#
# Deviations from the Rust: the ports of `PinnedEnv` are type parameters (`PinnedEnv[F, K, C]`: the web's fetcher, the
# coordinator's, the clock) and its stores and bounds are values it holds; the fetcher of a source is chosen by a helper that
# is generic over its type (`_download`), since the two fetchers are of two types; `fetch_pinned_with` is public, for the
# tests' writer that fails.
# =============================================================================

from hostkeeper_config.daemon import Bounds, Sha256Hex
from hostkeeper_config.names import ServiceName
from hostkeeper_package._sys import IoError, join
from hostkeeper_package.failure import (
    FETCH_FAILED,
    NO_SPACE,
    NO_STORE,
    PACKAGE_DIGEST_MISMATCH,
    STORE_DIGEST_MISMATCH,
    PackageFailure,
)
from hostkeeper_package.ports import Fetcher, Request, Url, after
from hostkeeper_package.stage import (
    Download,
    Fault,
    Job,
    PlainWriter,
    StageWriter,
    TempFile,
    download,
    is_full,
    make_dir,
    remove_orphan_fetches,
)
from hostkeeper_package.stores import Kind, Store, Stores
from hostkeeper_proto.release import Location, Target
from hostkeeper_release.grammar import check_locator
from hostkeeper_steps.clock import Stamp, StepClock


struct PinnedEnv[F: Fetcher, K: Fetcher, C: StepClock](Copyable, Movable):
    """What a fetch of an entry's artifact by its pin alone (`fetch_pinned`) needs: the network, the clock, the config's
    bounds, the host's stores and where packages live (`/var/lib/hostkeeper/packages` on a host). No verifier and no trusted
    signer: nothing is proven."""

    var fetcher: Self.F
    """The web's fetcher."""
    var coordinator: Optional[Self.K]
    """The fetcher of the `coordinator` store (`stores.COORDINATOR_STORE`): it is given the path of the blob (`/` and the
    locator). Without one, a location in that store is no source."""
    var clock: Self.C
    """The clock the deadlines are on."""
    var bounds: Bounds
    """The config's bounds."""
    var stores: Stores
    """The host's stores."""
    var packages_root: String
    """Where packages live."""

    def __init__(
        out self,
        var fetcher: Self.F,
        var coordinator: Optional[Self.K],
        var clock: Self.C,
        var bounds: Bounds,
        var stores: Stores,
        packages_root: String,
    ):
        self.fetcher = fetcher^
        self.coordinator = coordinator^
        self.clock = clock^
        self.bounds = bounds^
        self.stores = stores^
        self.packages_root = packages_root.copy()


struct Pinned(Movable):
    """An entry's artifact fetched by its pin alone: the staging file holds the bytes with the entry's size and SHA-256, and
    nothing says who made them. It is removed when this is destroyed."""

    var _file: TempFile
    var _sha256: Sha256Hex
    var _size: UInt64
    var other_bytes: List[String]
    """The store of each source that gave bytes other than the expected ones, in the order asked, each once. The caller logs
    `store_digest_mismatch` for each."""

    def __init__(out self, var file: TempFile, var sha256: Sha256Hex, size: UInt64, var other_bytes: List[String]):
        self._file = file^
        self._sha256 = sha256^
        self._size = size
        self.other_bytes = other_bytes^

    def path(self) -> String:
        """The staging file."""
        return self._file.path()

    def sha256(self) -> Sha256Hex:
        """The artifact's SHA-256, which is the entry's."""
        return self._sha256.copy()

    def size(self) -> UInt64:
        """The artifact's size in bytes, which is the entry's."""
        return self._size


def fetch_pinned[
    F: Fetcher, K: Fetcher, C: StepClock
](env: PinnedEnv[F, K, C], service: ServiceName, entry: Target) raises PackageFailure -> Pinned:
    """Fetches the artifact `entry` names, for `service`, by its pin alone. See the module's table for every refusal. The
    caller holds the service's lock (see `remove_orphan_fetches`)."""
    return fetch_pinned_with(env, service, entry, PlainWriter())


def fetch_pinned_with[
    F: Fetcher, K: Fetcher, C: StepClock, W: StageWriter
](env: PinnedEnv[F, K, C], service: ServiceName, entry: Target, writer: W) raises PackageFailure -> Pinned:
    """`fetch_pinned`, writing the staging file through `writer`."""
    var parsed = Sha256Hex.parse(entry.digest)
    if not parsed or entry.bytes < 1 or entry.bytes > env.bounds.max_package_bytes:
        raise PackageFailure.release(PACKAGE_DIGEST_MISMATCH)
    var digest = parsed.take()
    var dir = _staging_dir(env, service)
    var other_bytes = List[String]()
    var got = _fetch_artifact(env, dir, digest, entry, writer, other_bytes)
    var size = got.size
    return Pinned(got.file.copy(), digest^, size, other_bytes^)


def _staging_dir[
    F: Fetcher, K: Fetcher, C: StepClock
](env: PinnedEnv[F, K, C], service: ServiceName) raises PackageFailure -> String:
    """The service's directory under the packages root, made if need be, with the orphans of earlier fetches removed."""
    var dir = join(env.packages_root, service.as_str())
    try:
        make_dir(dir)
        remove_orphan_fetches(env.packages_root, service)
    except e:
        raise _storage_failure(e)
    return dir^


def _storage_failure(e: IoError) -> PackageFailure:
    """The refusal of a fault of the host's files: `no_space` for a full disk, `fetch_failed` for any other."""
    if is_full(e):
        return PackageFailure.deferred(NO_SPACE)
    return PackageFailure.deferred(FETCH_FAILED)


struct _Source(Copyable, Movable):
    """One place to ask: a store and the URL of the blob in it."""

    var store: Store
    var url: Url
    var named: Bool
    """Whether the entry named this store (a mirror is asked whether it is named or not)."""

    def __init__(out self, var store: Store, var url: Url, named: Bool):
        self.store = store^
        self.url = url^
        self.named = named


def _sources(stores: Stores, coordinator: Bool, digest: Sha256Hex, locations: List[Location]) -> List[_Source]:
    """The sources of a blob whose SHA-256 is `digest`, in the order they are asked."""
    var out = List[_Source]()
    var mirrors = stores.mirrors()
    for i in range(len(mirrors)):
        var url = mirrors[i].mirror_url(digest.as_str())
        if url:
            out.append(_Source(mirrors[i].copy(), url.take(), False))
    for i in range(len(locations)):
        var found = stores.get(locations[i].store)
        if not found:
            continue
        var store = found.take()
        if store.kind() == Kind.COORDINATOR and not coordinator:
            continue
        try:
            check_locator(locations[i].locator)
        except:
            continue
        var url = store.blob_url(locations[i].locator, digest.as_str())
        out.append(_Source(store^, url^, True))
    return out^


def _download[
    D: Fetcher, C: StepClock, W: StageWriter
](
    fetcher: D, clock: C, dir: String, var request: Request, cap: UInt64, var deadline: Stamp, writer: W
) raises Fault -> Download:
    """One source's download through `fetcher`."""
    var job = Job(fetcher.copy(), clock.copy(), dir, request^, cap, deadline^)
    return download(job, writer)


def _fetch_artifact[
    F: Fetcher, K: Fetcher, C: StepClock, W: StageWriter
](
    env: PinnedEnv[F, K, C],
    dir: String,
    digest: Sha256Hex,
    entry: Target,
    writer: W,
    mut other_bytes: List[String],
) raises PackageFailure -> Download:
    """Downloads `entry`'s artifact, whose SHA-256 is `digest`, into a staging file in `dir` from the first source that gives
    its size and SHA-256, and notes in `other_bytes` the store of each source that gave other bytes."""
    var sources = _sources(env.stores, Bool(env.coordinator), digest, entry.locations)
    if len(sources) == 0:
        raise PackageFailure.environment(NO_STORE)
    var named_wrong = False
    var any_wrong = False
    for i in range(len(sources)):
        var source = sources[i].copy()
        var start = Stamp.now(env.clock)
        var request = Request(
            source.url.copy(),
            source.store.authorization(),
            source.store.origin(),
            source.store.redirects(),
            source.store.kind() == Kind.OCI,
        )
        var deadline = after(start, env.bounds.fetch_timeout_secs)
        var got: Download
        try:
            if source.store.kind() == Kind.COORDINATOR and env.coordinator:
                got = _download(
                    env.coordinator.value().copy(), env.clock.copy(), dir, request^, entry.bytes, deadline^, writer
                )
            else:
                got = _download(env.fetcher.copy(), env.clock.copy(), dir, request^, entry.bytes, deadline^, writer)
        except fault:
            if fault.kind == Fault.TOO_LARGE:
                any_wrong = True
                named_wrong = named_wrong or source.named
                _note(other_bytes, source.store.name())
            elif fault.kind == Fault.STORAGE:
                # A storage fault is the host's: no other source would fare better.
                raise _storage_failure(fault.io)
            continue
        if got.size == entry.bytes and got.sha256 == digest.as_str():
            return got^
        any_wrong = True
        named_wrong = named_wrong or source.named
        _note(other_bytes, source.store.name())
    if named_wrong:
        raise PackageFailure.release(PACKAGE_DIGEST_MISMATCH)
    if any_wrong:
        raise PackageFailure.deferred(STORE_DIGEST_MISMATCH)
    raise PackageFailure.deferred(FETCH_FAILED)


def _note(mut other_bytes: List[String], name: String):
    """Notes the store `name` as one that gave other bytes, once."""
    for i in range(len(other_bytes)):
        if other_bytes[i] == name:
            return
    other_bytes.append(name.copy())
