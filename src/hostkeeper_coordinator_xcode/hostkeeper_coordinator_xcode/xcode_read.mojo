# =============================================================================
# xcode_read.mojo -- the read of the list of Xcode releases, and the daily job `xcode-feed`.
# =============================================================================
#
# Ports `Coordinator::read_xcode_feed` and `xcode_feed_job` of crates/hostkeeper-coordinator/src/xcode_feed.rs. One read of the list is
# fetched over HTTPS by the origin client (at most `MAX_FEED_BYTES`, within `FEED_WITHIN_SECS`, no redirect), parsed (`parse`) and kept
# whole; how many releases it holds. Without `--xcode-feed-url` it reads nothing and keeps nothing. The job is that read, whose failure
# is a warning and no alert, then the prune of the Xcode store (so that a group's lowered `xcode_keep` takes effect within a day) and the
# removal of the partial uploads not written for 24 hours.
#
# Differences from the Rust:
# - The origin client is the `Origin` seam the caller gives (`NoOrigin` answers the Rust's `the coordinator has no HTTPS client`), read
#   through the groups' `read_file`; the read is blocking, where the Rust's is `async` and keeps the list on a blocking thread.
# - The job is a tick the caller drives (the timer `read_every` is step H14's): `xcode_feed_job` runs once and answers `FeedJobRan`: the
#   failure of the read, the archives pruned and the partial uploads removed; `FeedJobRan.warning` is the line the Rust logs of a failure.
# - The installed Xcode ids the prune keeps are a parameter: the maintenance package's `xcodes_installed` (maintenance_xcode.mojo)
#   computes them from the reports it keeps.
# =============================================================================

from log import ArgStr, ArgU64, Field, info

from hostkeeper_coordinator_fleet.core import Core
from hostkeeper_coordinator_groups.repository_origin import FileError, OriginError, read_file
from hostkeeper_coordinator_groups.seams import Origin
from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_xcode.xcode_feed import FEED_WITHIN_SECS, MAX_FEED_BYTES, FeedError, parse
from hostkeeper_coordinator_xcode.xcode_fs import StoreFs
from hostkeeper_coordinator_xcode.xcode_keep import lapse_xcode_uploads, prune_xcode_store
from hostkeeper_coordinator_xcode.xcode_known import KnownReleases, XcodeHeld
from hostkeeper_coordinator_xcode.xcode_state import Xcode
from hostkeeper_coordinator_xcode.xcode_version import Channel, XcodeId


comptime FAILED_TEXT: StaticString = "the list of Xcode releases could not be read; the job reads it again at its next run"
"""What the job says of a read that failed."""


def read_xcode_feed[
    K: KnownReleases, H: XcodeHeld, F: StoreFs, O: Origin
](mut xcode: Xcode[K, H, F], mut origin: O) raises FeedError -> Int:
    """One read of the list: fetched over HTTPS by `origin`, parsed and kept whole; how many releases it holds. Without a feed
    address it reads nothing and keeps nothing (0). Raises `FeedError`: nothing is kept, and the list kept before stands."""
    if not xcode.feed:
        return 0
    var feed = xcode.feed.value().copy()
    var body: List[UInt8]
    try:
        body = read_file(origin, feed.base(), feed.file(), Optional[String](), MAX_FEED_BYTES, FEED_WITHIN_SECS)
    except why:
        if why.kind == FileError.ORIGIN and why.origin.kind == OriginError.NO_CLIENT:
            raise FeedError(FeedError.READ, "the coordinator has no HTTPS client")
        raise FeedError(FeedError.READ, String(why))
    var parsed = parse(body)
    var count = len(parsed.releases)
    var newest = String("none")
    for i in range(count):
        if parsed.releases[i].channel.kind == Channel.RELEASE:
            newest = String(parsed.releases[i].id.version) + " (" + parsed.releases[i].id.build + ")"
            break
    try:
        xcode.known.keep(parsed.releases)
    except why:
        raise FeedError(FeedError.KEEP, why.why)
    info["the list of Xcode releases was read", "hostkeeper_coordinator_xcode.xcode_read"](
        Field("releases", ArgU64(UInt64(count))),
        Field("skipped", ArgU64(UInt64(parsed.skipped))),
        Field("newest", ArgStr(newest)),
    )
    return count


struct FeedJobRan(Movable):
    """What one run of the job `xcode-feed` did."""

    var read: Optional[FeedError]
    """Why the read of the list failed; none when it was read, or the job is off."""
    var url: String
    """The address of the list, empty without one."""
    var pruned: List[String]
    """The SHA-256 of each archive the prune removed."""
    var lapsed: List[String]
    """The name of each file the lapse removed."""

    def __init__(out self, var read: Optional[FeedError], var url: String, var pruned: List[String], var lapsed: List[String]):
        self.read = read^
        self.url = url^
        self.pruned = pruned^
        self.lapsed = lapsed^

    def warning(self) -> Optional[String]:
        """The warning line of a read that failed (none when it did not): what the job says, then its fields `why` and `url`."""
        if not self.read:
            return Optional[String]()
        return Optional[String](String(FAILED_TEXT) + " why=" + String(self.read.value()) + " url=" + self.url)


def xcode_feed_job[
    B: Backend, K: KnownReleases, H: XcodeHeld, F: StoreFs, O: Origin
](
    core: Core[B], mut xcode: Xcode[K, H, F], mut origin: O, installed: List[XcodeId]
) -> FeedJobRan:
    """The job `xcode-feed`: `read_xcode_feed`, whose failure is a warning and no alert (the next run is a period later); then the
    prune of the Xcode store (`prune_xcode_store`, which keeps each of `installed`), and the removal of the partial uploads not written
    for 24 hours (`lapse_xcode_uploads`)."""
    var failure = Optional[FeedError]()
    try:
        _ = read_xcode_feed(xcode, origin)
    except why:
        failure = Optional[FeedError](why^)
    var pruned = prune_xcode_store(core, xcode, installed)
    var lapsed = lapse_xcode_uploads(core, xcode)
    var url = String()
    if xcode.feed:
        url = String(xcode.feed.value())
    return FeedJobRan(failure^, url^, pruned^, lapsed^)
